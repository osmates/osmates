// ports/listening (ADR-0285): the TCP sockets that listen in the guest, read when the host asks. A bound UDP socket does
// not say whether it serves, so none is listed.
use std::net::IpAddr;

use serde::Serialize;

use crate::protocol::RpcError;

pub const MAX_LISTENERS: usize = 256;
const MAX_PROGRAM: usize = 64;

#[derive(Debug, Serialize, PartialEq)]
pub struct Listening {
    pub listeners: Vec<Listener>,
    // More listened than an answer holds.
    pub truncated: bool,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Listener {
    pub address: IpAddr,
    pub port: u16,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub program: Option<String>,
    // Part of the operating system, as far as the system says; Linux does not.
    pub system: bool,
}

pub fn listening() -> Result<Listening, RpcError> {
    platform::listeners().map(bounded)
}

// The system's own go last, so that a cut takes those first. Sockets that share an address and port are one listener.
fn bounded(mut listeners: Vec<Listener>) -> Listening {
    for listener in &mut listeners {
        listener.address = listener.address.to_canonical();
        if let Some(program) = &mut listener.program
            && let Some((end, _)) = program.char_indices().nth(MAX_PROGRAM)
        {
            program.truncate(end);
        }
    }
    listeners.sort_by_key(|listener| (listener.system, listener.port, listener.address));
    listeners.dedup_by_key(|listener| (listener.port, listener.address));
    let truncated = listeners.len() > MAX_LISTENERS;
    listeners.truncate(MAX_LISTENERS);
    Listening {
        listeners,
        truncated,
    }
}

#[cfg(target_os = "linux")]
use self::linux as platform;
#[cfg(target_os = "macos")]
use self::macos as platform;
#[cfg(windows)]
use self::windows as platform;

#[cfg(any(target_os = "linux", all(test, unix)))]
mod linux {
    use std::collections::{HashMap, HashSet};
    use std::fs;
    use std::io::{self, BufRead, BufReader};
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
    use std::path::Path;
    use std::time::{Duration, Instant};

    use super::Listener;
    use crate::protocol::RpcError;

    // proc_pid_net(5): the state of a listening socket, TCP_LISTEN.
    const LISTEN: &str = "0A";
    // Finding the programs reads every process's descriptors; past this the rest go without a name.
    const NAMING: Duration = Duration::from_secs(1);
    const INIT: u32 = 1;

    #[derive(Debug, PartialEq)]
    pub struct Socket {
        pub address: IpAddr,
        pub port: u16,
        pub inode: u64,
    }

    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn listeners() -> Result<Vec<Listener>, RpcError> {
        let mut found = sockets(Path::new("/proc/self/net/tcp"))
            .map_err(|error| RpcError::system("cannot read the TCP sockets", &error))?;
        // Absent where the kernel has no IPv6.
        found.extend(sockets(Path::new("/proc/self/net/tcp6")).unwrap_or_default());
        let inodes = found.iter().map(|socket| socket.inode).collect();
        let owners = owners(Path::new("/proc"), &inodes, Instant::now() + NAMING);
        let mut names = HashMap::new();
        Ok(found
            .into_iter()
            .map(|socket| Listener {
                address: socket.address,
                port: socket.port,
                program: owners.get(&socket.inode).and_then(|pid| {
                    names
                        .entry(*pid)
                        .or_insert_with(|| {
                            crate::program::path(*pid)
                                .map(|path| crate::program::file_name(&path).to_string())
                        })
                        .clone()
                }),
                system: false,
            })
            .collect())
    }

    pub fn sockets(table: &Path) -> io::Result<Vec<Socket>> {
        let mut sockets = Vec::new();
        for line in BufReader::new(fs::File::open(table)?).lines().skip(1) {
            sockets.extend(socket(&line?));
        }
        Ok(sockets)
    }

    // `sl local_address rem_address st tx:rx tr:when retrnsmt uid timeout inode ...`; other states and rows out of
    // shape are none.
    fn socket(line: &str) -> Option<Socket> {
        let mut fields = line.split_ascii_whitespace().skip(1);
        let (address, port) = fields.next()?.split_once(':')?;
        if fields.nth(1)? != LISTEN {
            return None;
        }
        let port = u16::from_str_radix(port, 16)
            .ok()
            .filter(|port| *port > 0)?;
        Some(Socket {
            address: parse(address)?,
            port,
            inode: fields.nth(5)?.parse().ok()?,
        })
    }

    // Words of 32 bits in the machine's byte order, each printed as a number.
    fn parse(hex: &str) -> Option<IpAddr> {
        if !hex.is_ascii() {
            return None;
        }
        let mut bytes = Vec::with_capacity(16);
        for word in hex.as_bytes().chunks(8) {
            let word = std::str::from_utf8(word).ok()?;
            bytes.extend(u32::from_str_radix(word, 16).ok()?.to_ne_bytes());
        }
        match hex.len() {
            8 => Some(Ipv4Addr::from(<[u8; 4]>::try_from(bytes).ok()?).into()),
            32 => Some(Ipv6Addr::from(<[u8; 16]>::try_from(bytes).ok()?).into()),
            _ => None,
        }
    }

    // proc_pid_fd(5): a socket's descriptor links to `socket:[inode]`. systemd holds the sockets it starts services
    // for, so another holder names the listener rather than pid 1.
    pub fn owners(proc: &Path, inodes: &HashSet<u64>, deadline: Instant) -> HashMap<u64, u32> {
        let mut owners = HashMap::new();
        let mut wanted = inodes.clone();
        let Ok(processes) = fs::read_dir(proc) else {
            return owners;
        };
        for process in processes.flatten() {
            if wanted.is_empty() || Instant::now() >= deadline {
                break;
            }
            let Some(pid) = process
                .file_name()
                .to_str()
                .and_then(|name| name.parse::<u32>().ok())
            else {
                continue;
            };
            let Ok(descriptors) = fs::read_dir(process.path().join("fd")) else {
                continue;
            };
            for descriptor in descriptors.flatten() {
                let Some(inode) = fs::read_link(descriptor.path())
                    .ok()
                    .and_then(|link| inode(link.to_str()?))
                else {
                    continue;
                };
                if wanted.contains(&inode) {
                    owners.insert(inode, pid);
                    if pid != INIT {
                        wanted.remove(&inode);
                    }
                }
            }
        }
        owners
    }

    fn inode(link: &str) -> Option<u64> {
        link.strip_prefix("socket:[")?
            .strip_suffix(']')?
            .parse()
            .ok()
    }
}

// lsof(8) with its output for other programs; libproc.h calls its own socket calls private.
#[cfg(target_os = "macos")]
mod macos {
    use std::collections::HashMap;
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
    use std::time::Duration;

    use super::Listener;
    use crate::protocol::RpcError;

    const LSOF: &str = "/usr/sbin/lsof";
    const LIMIT: Duration = Duration::from_secs(10);
    // The sealed system volume's folders; /usr/local is the person's.
    const SYSTEM: [&str; 6] = [
        "/System/",
        "/usr/bin/",
        "/usr/libexec/",
        "/usr/sbin/",
        "/bin/",
        "/sbin/",
    ];

    pub fn listeners() -> Result<Vec<Listener>, RpcError> {
        let arguments = ["-nP", "-w", "-iTCP", "-sTCP:LISTEN", "-Fptn"];
        let ran = crate::locale::macos::run(LSOF, &arguments, None, LIMIT)?;
        // It exits 1 when nothing listens as well.
        if ran.output.is_empty() && !ran.errors.is_empty() {
            return Err(RpcError::new(
                RpcError::SYSTEM_ERROR,
                format!(
                    "{LSOF} failed: {}",
                    String::from_utf8_lossy(&ran.errors).trim()
                ),
            ));
        }
        let mut paths = HashMap::new();
        Ok(parse(&String::from_utf8_lossy(&ran.output))
            .into_iter()
            .map(|(pid, address, port)| {
                let path = paths
                    .entry(pid)
                    .or_insert_with(|| crate::program::path(pid))
                    .as_deref();
                Listener {
                    address,
                    port,
                    program: path.map(|path| crate::program::file_name(path).to_string()),
                    system: path.is_some_and(is_system),
                }
            })
            .collect())
    }

    pub fn is_system(path: &str) -> bool {
        SYSTEM.iter().any(|folder| path.starts_with(folder))
    }

    // A `p` line for each process, then `f`, `t` and `n` lines for each of its sockets. A last line without its end
    // was cut.
    pub fn parse(output: &str) -> Vec<(u32, IpAddr, u16)> {
        let whole = output.rsplit_once('\n').map_or("", |(whole, _)| whole);
        let mut listeners = Vec::new();
        let mut process = None;
        let mut is_ipv6 = false;
        for line in whole.lines() {
            let Some(kind) = line.chars().next() else {
                continue;
            };
            let value = &line[kind.len_utf8()..];
            match kind {
                'p' => process = value.parse().ok(),
                't' => is_ipv6 = value == "IPv6",
                'n' => {
                    if let (Some(pid), Some((address, port))) = (process, endpoint(value, is_ipv6))
                    {
                        listeners.push((pid, address, port));
                    }
                }
                _ => {}
            }
        }
        listeners
    }

    // `*:3000`, `127.0.0.1:3000`, `[::1]:3000` or `[fe80::1%en0]:3000`.
    fn endpoint(name: &str, is_ipv6: bool) -> Option<(IpAddr, u16)> {
        let (host, port) = name.rsplit_once(':')?;
        let host = host.trim_start_matches('[').trim_end_matches(']');
        let address = match host.split('%').next()? {
            "*" if is_ipv6 => Ipv6Addr::UNSPECIFIED.into(),
            "*" => Ipv4Addr::UNSPECIFIED.into(),
            host => host.parse().ok()?,
        };
        Some((address, port.parse().ok().filter(|port| *port > 0)?))
    }
}

#[cfg(windows)]
mod windows {
    use std::collections::HashMap;
    use std::io;
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
    use std::ptr;

    use windows_sys::Win32::Foundation::{ERROR_INSUFFICIENT_BUFFER, NO_ERROR};
    use windows_sys::Win32::NetworkManagement::IpHelper::{
        GetExtendedTcpTable, MIB_TCP6ROW_OWNER_PID, MIB_TCPROW_OWNER_PID,
        TCP_TABLE_OWNER_PID_LISTENER,
    };
    use windows_sys::Win32::Networking::WinSock::{AF_INET, AF_INET6};
    use windows_sys::Win32::System::SystemInformation::GetSystemWindowsDirectoryW;

    use super::Listener;
    use crate::protocol::RpcError;

    // The kernel's process, which serves file sharing, and through http.sys Windows' own services and IIS.
    const KERNEL: u32 = 4;
    // NetBIOS, SMB, WSD and WinRM, which Windows' own services have the kernel listen on.
    const KERNEL_PORTS: [u16; 7] = [139, 445, 5357, 5358, 5985, 5986, 47001];

    pub fn listeners() -> Result<Vec<Listener>, RpcError> {
        let failed = |error| RpcError::system("cannot list the TCP listeners", &error);
        let mut found = Vec::new();
        for row in rows::<MIB_TCPROW_OWNER_PID>(AF_INET).map_err(failed)? {
            let address = Ipv4Addr::from(row.dwLocalAddr.to_ne_bytes());
            found.push((row.dwOwningPid, address.into(), port(row.dwLocalPort)));
        }
        for row in rows::<MIB_TCP6ROW_OWNER_PID>(AF_INET6).map_err(failed)? {
            let address = Ipv6Addr::from(row.ucLocalAddr);
            found.push((row.dwOwningPid, address.into(), port(row.dwLocalPort)));
        }
        let windows = windows_folder();
        let mut paths = HashMap::new();
        Ok(found
            .into_iter()
            .filter(|(_, _, port): &(u32, IpAddr, u16)| *port > 0)
            .map(|(pid, address, port)| {
                if pid == KERNEL {
                    return Listener {
                        address,
                        port,
                        program: Some("System".into()),
                        system: KERNEL_PORTS.contains(&port),
                    };
                }
                let path = paths
                    .entry(pid)
                    .or_insert_with(|| crate::program::path(pid))
                    .as_deref();
                Listener {
                    address,
                    port,
                    program: path.map(|path| crate::program::file_name(path).to_string()),
                    system: path
                        .zip(windows.as_deref())
                        .is_some_and(|(path, windows)| is_in(path, windows)),
                }
            })
            .collect())
    }

    // Network byte order in the low 16 bits; the others may hold anything.
    fn port(value: u32) -> u16 {
        u16::from_be(value as u16)
    }

    pub fn is_in(path: &str, folder: &str) -> bool {
        let folder = folder.trim_end_matches('\\');
        path.get(..folder.len())
            .is_some_and(|start| start.eq_ignore_ascii_case(folder))
            && path[folder.len()..].starts_with('\\')
    }

    fn windows_folder() -> Option<String> {
        let mut folder = [0u16; 260];
        // SAFETY: `folder` holds its length in characters.
        let length =
            unsafe { GetSystemWindowsDirectoryW(folder.as_mut_ptr(), folder.len() as u32) };
        let length = length as usize;
        (length > 0 && length < folder.len()).then(|| String::from_utf16_lossy(&folder[..length]))
    }

    // A table is the count of its rows, then the rows, and can grow between the call that sizes it and the next.
    fn rows<Row: Copy>(family: u16) -> io::Result<Vec<Row>> {
        let mut size = 16 * 1024u32;
        for _ in 0..8 {
            let mut buffer = vec![0u32; (size as usize).div_ceil(4)];
            let mut held = (buffer.len() * 4) as u32;
            // SAFETY: `buffer` holds `held` bytes.
            let status = unsafe {
                GetExtendedTcpTable(
                    buffer.as_mut_ptr().cast(),
                    &mut held,
                    0,
                    u32::from(family),
                    TCP_TABLE_OWNER_PID_LISTENER,
                    0,
                )
            };
            match status {
                NO_ERROR => {
                    let capacity = (buffer.len() * 4 - 4) / size_of::<Row>();
                    let count = (buffer[0] as usize).min(capacity);
                    // SAFETY: the rows follow the count, and `count` of them lie in the buffer.
                    return Ok((0..count)
                        .map(|index| unsafe {
                            ptr::read_unaligned(buffer.as_ptr().add(1).cast::<Row>().add(index))
                        })
                        .collect());
                }
                ERROR_INSUFFICIENT_BUFFER => size = held.saturating_add(4 * 1024),
                error => return Err(io::Error::from_raw_os_error(error as i32)),
            }
        }
        Err(io::Error::other("the table kept growing"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn listener(address: &str, port: u16, program: &str, system: bool) -> Listener {
        Listener {
            address: address.parse().unwrap(),
            port,
            program: Some(program.into()),
            system,
        }
    }

    #[test]
    fn the_systems_own_go_last_and_first_when_cut() {
        let own =
            (0..MAX_LISTENERS as u16).map(|port| listener("0.0.0.0", 8000 + port, "web", false));
        let listeners = std::iter::once(listener("0.0.0.0", 135, "svchost.exe", true))
            .chain(own)
            .collect();
        let bounded = bounded(listeners);
        assert!(bounded.truncated);
        assert_eq!(bounded.listeners.len(), MAX_LISTENERS);
        assert!(bounded.listeners.iter().all(|listener| !listener.system));
    }

    #[test]
    fn workers_that_share_a_socket_are_one_listener() {
        let bounded = bounded(vec![
            listener("0.0.0.0", 80, "nginx", false),
            listener("::ffff:127.0.0.1", 8080, "java", false),
            listener("0.0.0.0", 80, "nginx", false),
            listener("::", 80, "nginx", false),
        ]);
        assert!(!bounded.truncated);
        assert_eq!(
            bounded.listeners,
            [
                listener("0.0.0.0", 80, "nginx", false),
                listener("::", 80, "nginx", false),
                listener("127.0.0.1", 8080, "java", false),
            ]
        );
    }

    #[test]
    fn a_long_name_is_cut_between_characters() {
        let bounded = bounded(vec![listener("::1", 80, &"é".repeat(100), false)]);
        assert_eq!(bounded.listeners[0].program, Some("é".repeat(MAX_PROGRAM)));
    }

    // The test's own listeners, through the system's real interface.
    #[test]
    fn finds_this_process() {
        let v4 = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let v6 = std::net::TcpListener::bind("[::1]:0").unwrap();
        let found = listening().unwrap();
        let program = std::env::current_exe().unwrap();
        let program = program.file_name().unwrap().to_string_lossy();
        for socket in [&v4, &v6] {
            let address = socket.local_addr().unwrap();
            let listener = found
                .listeners
                .iter()
                .find(|listener| {
                    (listener.address, listener.port) == (address.ip(), address.port())
                })
                .unwrap_or_else(|| panic!("{address} is not in {found:?}"));
            let cut: String = program.chars().take(MAX_PROGRAM).collect();
            assert_eq!(listener.program.as_deref(), Some(cut.as_str()));
            assert!(!listener.system);
        }
    }

    #[cfg(unix)]
    mod linux {
        use std::collections::{HashMap, HashSet};
        use std::fs;
        use std::path::PathBuf;
        use std::time::{Duration, Instant};

        use super::super::linux::{Socket, owners, sockets};

        fn folder(name: &str) -> PathBuf {
            let folder =
                std::env::temp_dir().join(format!("osmates-ports-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&folder);
            fs::create_dir_all(&folder).unwrap();
            folder
        }

        // From a Debian guest, whose words are little endian as this Mac's: sshd, a server on 127.0.0.1, a connection,
        // and rows out of shape.
        #[test]
        fn reads_the_listening_rows() {
            let folder = folder("table");
            let table = folder.join("tcp");
            let rest = "00000000:00000000 00:00000000 00000000";
            fs::write(
                &table,
                format!(
                    "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n\
                     \x20  0: 00000000:0016 00000000:0000 0A {rest}     0        0 5123 1 0000 100 0 0 10 0\n\
                     \x20  1: 0100007F:0BB8 00000000:0000 0A {rest}  1000        0 9001 1 0000 100 0 0 10 0\n\
                     \x20  2: 0100007F:0BB8 0100007F:D431 01 {rest}  1000        0 9002 1 0000 20 4 30 10 -1\n\
                     \x20  3: 0100007F:0000 00000000:0000 0A {rest}     0        0 9003\n\
                     \x20  4: 01007F:0BB8 00000000:0000 0A {rest}     0        0 9004\n\
                     \x20  5: 00000000:0BB8\n"
                ),
            )
            .unwrap();
            let six = folder.join("tcp6");
            fs::write(
                &six,
                format!(
                    "  sl  local_address remote_address st\n\
                     \x20  0: 00000000000000000000000001000000:1F90 00000000000000000000000000000000:0000 0A {rest} 0 0 77 1\n"
                ),
            )
            .unwrap();
            let (four, six) = (sockets(&table), sockets(&six));
            fs::remove_dir_all(&folder).unwrap();
            let socket = |address: &str, port, inode| Socket {
                address: address.parse().unwrap(),
                port,
                inode,
            };
            assert_eq!(
                four.unwrap(),
                [socket("0.0.0.0", 22, 5123), socket("127.0.0.1", 3000, 9001)]
            );
            assert_eq!(six.unwrap(), [socket("::1", 8080, 77)]);
        }

        #[test]
        fn a_service_names_its_socket_before_systemd() {
            let proc = folder("proc");
            for (pid, inode) in [("1", 5123), ("1", 7), ("812", 5123), ("self", 9)] {
                let descriptors = proc.join(pid).join("fd");
                fs::create_dir_all(&descriptors).unwrap();
                let link = descriptors.join(inode.to_string());
                std::os::unix::fs::symlink(format!("socket:[{inode}]"), link).unwrap();
            }
            let wanted = HashSet::from([5123, 7, 9]);
            let found = owners(&proc, &wanted, Instant::now() + Duration::from_secs(30));
            let late = owners(&proc, &wanted, Instant::now());
            fs::remove_dir_all(&proc).unwrap();
            assert_eq!(found, HashMap::from([(5123, 812), (7, 1)]));
            assert!(late.is_empty());
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn reads_lsofs_fields() {
        let output = "p982\nf11\ntIPv4\nn*:7000\nf12\ntIPv6\nn*:7000\np1344\nf12\ntIPv4\nn127.0.0.1:6379\nf13\ntIPv6\n\
                      n[::1]:6379\nf14\ntIPv6\nn[fe80::1%en0]:9000\nf15\ntIPv4\nnnonsense\nf16\ntIPv4\nn*:63";
        let expected = [
            (982, "0.0.0.0", 7000),
            (982, "::", 7000),
            (1344, "127.0.0.1", 6379),
            (1344, "::1", 6379),
            (1344, "fe80::1", 9000),
        ]
        .map(|(pid, address, port)| (pid, address.parse().unwrap(), port));
        assert_eq!(macos::parse(output), expected);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn a_program_of_the_system_volume_is_macos_own() {
        assert!(macos::is_system("/usr/libexec/rapportd"));
        assert!(!macos::is_system("/usr/local/bin/node"));
        assert!(!macos::is_system("/opt/homebrew/bin/redis-server"));
    }

    #[cfg(windows)]
    #[test]
    fn a_program_in_the_windows_folder_is_windows_own() {
        assert!(windows::is_in(
            "C:\\Windows\\System32\\svchost.exe",
            "C:\\WINDOWS"
        ));
        assert!(!windows::is_in("C:\\WindowsApps\\node.exe", "C:\\Windows"));
    }
}
