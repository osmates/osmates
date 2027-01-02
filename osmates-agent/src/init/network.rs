// The machine's one network card. Its address comes by DHCP, which is also how the host's egress filter learns it
// (ADR-0086), and is renewed for as long as the machine runs.

use std::io::{self, Read};
use std::net::{Ipv4Addr, SocketAddrV4, UdpSocket};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::path::{Path, PathBuf};
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use std::{fs, thread};

use osmates_agent::dhcp_wire::{
    Ask, CLIENT_PORT, Kind, MAX_MESSAGE, Reply, SERVER_PORT, Times, message, reply,
};

use super::{check, replace};

const FIRST_WAIT: Duration = Duration::from_millis(500);
const LAST_WAIT: Duration = Duration::from_secs(16);
// RFC 2131 4.4.5: a renewal is sent again no sooner than this.
const RENEW_AGAIN: u32 = 60;

// Says on `addressed` that the machine has its address. The sender goes away with a machine that has no card.
pub fn hold(addressed: &Sender<()>) {
    if let Err(error) = up("lo") {
        eprintln!("The loopback interface didn't come up: {error}");
    }
    let card = match Card::find(Path::new("/sys/class/net")) {
        Ok(Some(card)) => card,
        Ok(None) => return,
        Err(error) => {
            eprintln!("The network card can't be read: {error}");
            return;
        }
    };
    let mut wait = FIRST_WAIT;
    loop {
        if let Err(error) = card.lease(addressed) {
            eprintln!("No address on {}: {error}", card.name);
            thread::sleep(wait);
            wait = (wait * 2).min(LAST_WAIT);
        } else {
            wait = FIRST_WAIT;
        }
    }
}

struct Card {
    name: String,
    hardware: [u8; 6],
}

impl Card {
    // The first with a device behind it: the kernel makes others, such as tunnels' fallbacks.
    fn find(folder: &Path) -> io::Result<Option<Card>> {
        let mut cards: Vec<PathBuf> = fs::read_dir(folder)?
            .filter_map(|entry| Some(entry.ok()?.path()))
            .filter(|path| path.join("device").exists())
            .collect();
        cards.sort();
        let Some(path) = cards.first() else {
            return Ok(None);
        };
        let text = fs::read_to_string(path.join("address"))?;
        let hardware = hardware(text.trim())
            .ok_or_else(|| io::Error::other(format!("{text:?} is no Ethernet address")))?;
        let name = path.file_name().unwrap_or_default().to_string_lossy();
        Ok(Some(Card {
            name: name.into_owned(),
            hardware,
        }))
    }

    // Returns once the lease is gone, for the next one to start anew.
    fn lease(&self, addressed: &Sender<()>) -> io::Result<()> {
        up(&self.name)?;
        let socket = self.socket()?;
        let mut held = self.take(&socket)?;
        self.configure(&held)?;
        // Nothing waits for it after the first.
        let _ = addressed.send(());
        while let Some(times) = held.times() {
            let clock = Alarm::new()?;
            let start = now();
            let mut at = times.renew;
            held = loop {
                // The guest's clock jumps when the host sets it after a suspend, which counts as time of the lease.
                clock.wait(start + u64::from(at))?;
                let passed = u32::try_from(now().saturating_sub(start)).unwrap_or(u32::MAX);
                let passed = passed.max(at);
                if passed >= times.lease {
                    clear(&self.name)?;
                    return Ok(());
                }
                match self.extend(&socket, &held, passed >= times.rebind)? {
                    Some(answer) if answer.kind == Kind::Ack => break answer,
                    Some(_) => {
                        clear(&self.name)?;
                        return Ok(());
                    }
                    None => at = again(passed, times),
                }
            };
            self.configure(&held)?;
        }
        // A lease without an end: the address stays.
        loop {
            thread::park();
        }
    }

    fn socket(&self) -> io::Result<UdpSocket> {
        let socket = UdpSocket::bind(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, CLIENT_PORT))?;
        socket.set_broadcast(true)?;
        // SAFETY: the pointer and the length are the name's, which needs no terminator (socket(7)).
        check(unsafe {
            libc::setsockopt(
                socket.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_BINDTODEVICE,
                self.name.as_ptr().cast(),
                self.name.len() as libc::socklen_t,
            )
        })?;
        Ok(socket)
    }

    fn take(&self, socket: &UdpSocket) -> io::Result<Reply> {
        let mut wait = FIRST_WAIT;
        loop {
            let offer = self.ask(
                socket,
                Ask::Discover,
                Ipv4Addr::BROADCAST,
                wait,
                &[Kind::Offer],
            )?;
            if let Some(offer) = offer
                && let Some(server) = offer.server
            {
                let select = Ask::Select {
                    address: offer.address,
                    server,
                };
                let answers = [Kind::Ack, Kind::Nak];
                let answer = self.ask(socket, select, Ipv4Addr::BROADCAST, wait, &answers)?;
                if let Some(answer) = answer
                    && answer.kind == Kind::Ack
                {
                    return Ok(answer);
                }
            }
            wait = (wait * 2).min(LAST_WAIT);
        }
    }

    fn extend(&self, socket: &UdpSocket, held: &Reply, anyone: bool) -> io::Result<Option<Reply>> {
        let server = held
            .server
            .filter(|_| !anyone)
            .unwrap_or(Ipv4Addr::BROADCAST);
        let ask = Ask::Extend {
            address: held.address,
        };
        let wait = Duration::from_secs(4);
        match self.ask(socket, ask, server, wait, &[Kind::Ack, Kind::Nak]) {
            // The server is out of reach for now, such as while the Mac's network is down.
            Err(error) if error.kind() != io::ErrorKind::InvalidInput => Ok(None),
            answer => answer,
        }
    }

    // None when no answer of these kinds came within `wait`.
    fn ask(
        &self,
        socket: &UdpSocket,
        ask: Ask,
        to: Ipv4Addr,
        wait: Duration,
        kinds: &[Kind],
    ) -> io::Result<Option<Reply>> {
        let exchange = random()?;
        let request = message(exchange, self.hardware, ask);
        socket.send_to(&request, SocketAddrV4::new(to, SERVER_PORT))?;
        let deadline = Instant::now() + wait;
        let mut buffer = [0; MAX_MESSAGE];
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Ok(None);
            }
            socket.set_read_timeout(Some(left))?;
            let length = match socket.recv(&mut buffer) {
                Ok(length) => length,
                Err(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::WouldBlock
                            | io::ErrorKind::TimedOut
                            | io::ErrorKind::Interrupted
                    ) =>
                {
                    continue;
                }
                Err(error) => return Err(error),
            };
            if let Some(answer) = reply(&buffer[..length], exchange, self.hardware)
                && kinds.contains(&answer.kind)
            {
                return Ok(Some(answer));
            }
        }
    }

    fn configure(&self, lease: &Reply) -> io::Result<()> {
        let mask = lease.mask.unwrap_or(Ipv4Addr::new(255, 255, 255, 0));
        set(&self.name, libc::SIOCSIFADDR as _, lease.address)?;
        set(&self.name, libc::SIOCSIFNETMASK as _, mask)?;
        let broadcast = Ipv4Addr::from(u32::from(lease.address) | !u32::from(mask));
        set(&self.name, libc::SIOCSIFBRDADDR as _, broadcast)?;
        if let Some(router) = lease.router {
            default_route(&self.name, router)?;
        }
        replace(Path::new("/etc/resolv.conf"), &resolver(lease))
    }
}

// RFC 2131 4.4.5: half of what is left until the next stage, and no sooner than a minute.
fn again(passed: u32, times: Times) -> u32 {
    let next = if passed < times.rebind {
        times.rebind
    } else {
        times.lease
    };
    let half = (next.saturating_sub(passed) / 2).max(RENEW_AGAIN);
    passed.saturating_add(half).min(next)
}

fn resolver(lease: &Reply) -> String {
    let mut text = String::new();
    if let Some(domain) = &lease.domain {
        text.push_str(&format!("search {domain}\n"));
    }
    for server in &lease.name_servers {
        text.push_str(&format!("nameserver {server}\n"));
    }
    text
}

fn hardware(text: &str) -> Option<[u8; 6]> {
    let bytes: Vec<u8> = text
        .split(':')
        .map(|part| u8::from_str_radix(part, 16).ok())
        .collect::<Option<_>>()?;
    bytes.try_into().ok()
}

fn random() -> io::Result<u32> {
    let mut bytes = [0; 4];
    fs::File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(u32::from_ne_bytes(bytes))
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

// A timer on the clock people read, which also ends when someone sets it.
struct Alarm(OwnedFd);

impl Alarm {
    fn new() -> io::Result<Alarm> {
        // SAFETY: the descriptor is new and this structure's own.
        unsafe {
            let descriptor = libc::timerfd_create(libc::CLOCK_REALTIME, libc::TFD_CLOEXEC);
            check(descriptor)?;
            Ok(Alarm(OwnedFd::from_raw_fd(descriptor)))
        }
    }

    fn wait(&self, at: u64) -> io::Result<()> {
        let time = libc::itimerspec {
            it_interval: libc::timespec {
                tv_sec: 0,
                tv_nsec: 0,
            },
            it_value: libc::timespec {
                tv_sec: at as _,
                tv_nsec: 0,
            },
        };
        let flags = libc::TFD_TIMER_ABSTIME | libc::TFD_TIMER_CANCEL_ON_SET;
        // SAFETY: the time outlives the call, and the old one isn't asked for.
        check(unsafe {
            libc::timerfd_settime(self.0.as_raw_fd(), flags, &time, std::ptr::null_mut())
        })?;
        let mut count = 0u64;
        // SAFETY: the buffer is eight bytes, as a timer's read takes.
        let read = unsafe {
            libc::read(
                self.0.as_raw_fd(),
                std::ptr::from_mut(&mut count).cast(),
                size_of::<u64>(),
            )
        };
        if read == -1 {
            let error = io::Error::last_os_error();
            return match error.raw_os_error() {
                Some(libc::ECANCELED | libc::EINTR) => Ok(()),
                _ => Err(error),
            };
        }
        Ok(())
    }
}

fn request(name: &str) -> libc::ifreq {
    // SAFETY: zeros are a valid request, whose name stays terminated since a card's has fewer than 16 bytes.
    let mut request: libc::ifreq = unsafe { std::mem::zeroed() };
    for (to, from) in request.ifr_name.iter_mut().take(15).zip(name.bytes()) {
        *to = from as libc::c_char;
    }
    request
}

fn control(number: libc::Ioctl, argument: *const libc::c_void) -> io::Result<()> {
    let socket = UdpSocket::bind(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 0))?;
    // SAFETY: each caller's argument is the structure its number takes, and outlives the call.
    check(unsafe { libc::ioctl(socket.as_raw_fd(), number, argument) })
}

fn up(name: &str) -> io::Result<()> {
    let mut request = request(name);
    control(
        libc::SIOCGIFFLAGS as _,
        std::ptr::from_mut(&mut request).cast(),
    )?;
    // SAFETY: the call above filled in the flags.
    unsafe { request.ifr_ifru.ifru_flags |= libc::IFF_UP as libc::c_short };
    control(libc::SIOCSIFFLAGS as _, std::ptr::from_ref(&request).cast())
}

fn set(name: &str, number: libc::Ioctl, address: Ipv4Addr) -> io::Result<()> {
    let mut request = request(name);
    request.ifr_ifru.ifru_addr = socket_address(address);
    control(number, std::ptr::from_ref(&request).cast())
}

// Its routes go with it.
fn clear(name: &str) -> io::Result<()> {
    set(name, libc::SIOCSIFADDR as _, Ipv4Addr::UNSPECIFIED)
}

fn socket_address(address: Ipv4Addr) -> libc::sockaddr {
    let internet = libc::sockaddr_in {
        sin_family: libc::AF_INET as libc::sa_family_t,
        sin_port: 0,
        sin_addr: libc::in_addr {
            s_addr: u32::from_ne_bytes(address.octets()),
        },
        sin_zero: [0; 8],
    };
    // SAFETY: both are 16 bytes, and the family says which one it holds (ip(7)).
    unsafe { std::mem::transmute(internet) }
}

// linux/route.h's rtentry, which libc has for glibc only.
#[repr(C)]
struct RouteEntry {
    pad1: libc::c_ulong,
    destination: libc::sockaddr,
    gateway: libc::sockaddr,
    mask: libc::sockaddr,
    flags: libc::c_ushort,
    pad2: libc::c_short,
    pad3: libc::c_ulong,
    pad4: *mut libc::c_void,
    metric: libc::c_short,
    device: *const libc::c_char,
    mtu: libc::c_ulong,
    window: libc::c_ulong,
    initial_round_trip: libc::c_ushort,
}

fn default_route(name: &str, router: Ipv4Addr) -> io::Result<()> {
    let name = std::ffi::CString::new(name)?;
    let any = socket_address(Ipv4Addr::UNSPECIFIED);
    let entry = RouteEntry {
        pad1: 0,
        destination: any,
        gateway: socket_address(router),
        mask: any,
        flags: libc::RTF_UP | libc::RTF_GATEWAY,
        pad2: 0,
        pad3: 0,
        pad4: std::ptr::null_mut(),
        metric: 0,
        device: name.as_ptr(),
        mtu: 0,
        window: 0,
        initial_round_trip: 0,
    };
    match control(libc::SIOCADDRT as _, std::ptr::from_ref(&entry).cast()) {
        // A renewal found it there.
        Err(error) if error.raw_os_error() == Some(libc::EEXIST) => Ok(()),
        result => result,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TIMES: Times = Times {
        renew: 1800,
        rebind: 3150,
        lease: 3600,
    };

    #[test]
    fn a_renewal_without_an_answer_is_tried_again_until_the_end() {
        assert_eq!(again(1800, TIMES), 2475);
        assert_eq!(again(3140, TIMES), 3150);
        assert_eq!(again(3150, TIMES), 3375);
        assert_eq!(again(3590, TIMES), 3600);
    }

    #[test]
    fn a_card_is_one_with_a_device() {
        let folder = std::env::temp_dir().join(format!("osmates-cards-{}", std::process::id()));
        fs::create_dir_all(folder.join("lo")).unwrap();
        fs::create_dir_all(folder.join("eth0/device")).unwrap();
        fs::write(folder.join("eth0/address"), "52:54:00:0a:0b:0c\n").unwrap();
        let card = Card::find(&folder).unwrap().unwrap();
        fs::remove_dir_all(&folder).unwrap();
        assert_eq!(card.name, "eth0");
        assert_eq!(card.hardware, [0x52, 0x54, 0, 0x0a, 0x0b, 0x0c]);
    }

    #[test]
    fn the_resolver_file_holds_the_leases_servers() {
        let lease = Reply {
            kind: Kind::Ack,
            address: Ipv4Addr::new(192, 168, 64, 7),
            server: None,
            mask: None,
            router: None,
            name_servers: vec![Ipv4Addr::new(192, 168, 64, 1)],
            domain: Some("lan".into()),
            lease: None,
            renew: None,
            rebind: None,
        };
        assert_eq!(resolver(&lease), "search lan\nnameserver 192.168.64.1\n");
    }
}
