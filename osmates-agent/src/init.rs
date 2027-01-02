// `/init` of a container machine (ADR-0303): an image has files and no system, so this is the guest's first process. It
// mounts the image's disk and the kernel's file systems, enters the disk, keeps the agent running from a tmpfs, holds
// the machine's address, reaps what its programs leave behind and turns the machine off. The image's own files stay as
// they were pulled, apart from resolv.conf, hosts and hostname, as container runtimes write them. With
// `osmates.layers=<tag>` on the kernel's command line it writes that share's layers to an empty disk and turns the
// machine off, which makes the image's template.

mod network;

use std::ffi::{CStr, CString};
use std::os::unix::fs::{PermissionsExt, symlink};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, ExitCode, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};
use std::{fs, io, thread};

// Its folder says to the agent that SIGUSR2 to process 1 turns the machine off, as BusyBox's init has it.
pub const MARKER: &str = "/run/osmates/init";
const ROOT: &str = "/root";
const LAYERS: &str = "/layers";
const AGENT: &str = "/run/osmates/osmates-agent";
const DEFAULT_DISK: &str = "/dev/vda";
const PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
// Docker's stop, which programs in images are written for.
const STOP_WAIT: Duration = Duration::from_secs(10);
const RESTART_AFTER: Duration = Duration::from_secs(1);
// A program in a container finds its network there, so the agent takes none before the address. DHCP's first two asks fit.
const ADDRESS_WAIT: Duration = Duration::from_secs(2);
// systemd's limits: select(2) fails on descriptors past 1024, and a program that wants more raises its own.
const OPEN_FILES: libc::rlimit = libc::rlimit {
    rlim_cur: 1024,
    rlim_max: 524_288,
};

pub fn run() -> ExitCode {
    if std::process::id() != 1 {
        eprintln!("osmates-agent init runs only as the first process of a container machine");
        return ExitCode::from(64);
    }
    let Err(error) = start();
    // osmatesd reads the console for it.
    eprintln!(
        "OSMATES-TEMPLATE failed {}",
        printable(&format!("{}: {}", error.step, error.cause))
    );
    end(libc::RB_POWER_OFF)
}

// A name in an image may hold a line feed, and what follows it would read as another line of OSMates' own.
fn printable(text: &str) -> String {
    text.chars()
        .map(|character| match character {
            ' '..='~' => character,
            _ => '?',
        })
        .collect()
}

#[derive(Debug)]
struct Failure {
    step: String,
    cause: io::Error,
}

trait Step<T> {
    fn step(self, step: impl Into<String>) -> Result<T, Failure>;
}

impl<T> Step<T> for io::Result<T> {
    fn step(self, step: impl Into<String>) -> Result<T, Failure> {
        self.map_err(|cause| Failure {
            step: step.into(),
            cause,
        })
    }
}

fn start() -> Result<std::convert::Infallible, Failure> {
    let signals = Signals::block().step("signals")?;
    mount("devtmpfs", "/dev", "devtmpfs", libc::MS_NOSUID, "mode=755").step("mount /dev")?;
    mount("proc", "/proc", "proc", CLOSED, "").step("mount /proc")?;
    let settings =
        Settings::read(&fs::read_to_string("/proc/cmdline").step("read the command line")?);
    mount(&settings.disk, ROOT, "ext4", 0, "").step(format!("mount {}", settings.disk))?;
    if let Some(tag) = &settings.layers {
        return fill(tag);
    }
    for file_system in FILE_SYSTEMS {
        file_system.mount_in(Path::new(ROOT))?;
    }
    links(Path::new("/dev")).step("link /dev")?;
    let folder = format!("{ROOT}/run/osmates");
    fs::create_dir_all(format!("{folder}/init")).step("make /run/osmates")?;
    fs::copy("/init", format!("{ROOT}{AGENT}")).step("copy the agent")?;
    fs::set_permissions(format!("{ROOT}{AGENT}"), fs::Permissions::from_mode(0o755))
        .step("copy the agent")?;
    fs::remove_file("/init").step("free the first copy of the agent")?;
    enter(ROOT).step("enter the disk")?;
    name(&settings.host_name).step("name the machine")?;
    // SAFETY: the limit is a whole structure, and the call takes no other pointer.
    check(unsafe { libc::setrlimit(libc::RLIMIT_NOFILE, &OPEN_FILES) }).step("limits")?;
    let (addressed, address) = mpsc::channel();
    thread::Builder::new()
        .name("network".into())
        .spawn(move || network::hold(&addressed))
        .step("start the network")?;
    let _ = address.recv_timeout(ADDRESS_WAIT);
    println!("OSMATES-INIT ready");
    keep(&signals)
}

// osmatesd reads the same words from a template's seal (ADR-0162), and the bytes read so far for its progress.
fn fill(tag: &str) -> Result<std::convert::Infallible, Failure> {
    mount(tag, LAYERS, "virtiofs", libc::MS_RDONLY, "").step("mount the layers")?;
    let image = crate::layers::open(Path::new(LAYERS)).step("open the layers")?;
    let total: u64 = image.layers.iter().map(|opened| opened.size).sum();
    std::env::set_current_dir(ROOT).step("enter the disk")?;
    std::os::unix::fs::chroot(".").step("enter the disk")?;
    // mke2fs makes it, and no image has it.
    let _ = fs::remove_dir("/lost+found");
    // SAFETY: it only sets this process's mask, so that modes are the image's own.
    unsafe { libc::umask(0) };
    let mut said = Instant::now();
    crate::layers::unpack(Path::new("/"), image, |read| {
        if said.elapsed() >= Duration::from_millis(200) {
            said = Instant::now();
            println!("OSMATES-LAYERS {read} {total}");
        }
    })
    .step("unpack")?;
    crate::layers::flush(Path::new("/")).step("write the disk")?;
    println!("OSMATES-TEMPLATE sealed");
    end(libc::RB_POWER_OFF)
}

// The agent runs until the machine stops. One that ends, as after an update of its file, starts again.
fn keep(signals: &Signals) -> Result<std::convert::Infallible, Failure> {
    let mut agent = spawn().step("start the agent")?;
    let mut restart: Option<Instant> = None;
    loop {
        let wait = restart.map(|at| at.saturating_duration_since(Instant::now()));
        match signals.next(wait) {
            Some(libc::SIGUSR1 | libc::SIGUSR2) => end(libc::RB_POWER_OFF),
            Some(libc::SIGTERM) => end(libc::RB_AUTOBOOT),
            _ => {}
        }
        while let Some(ended) = reap() {
            if ended == agent {
                restart = Some(Instant::now() + RESTART_AFTER);
            }
        }
        if restart.is_some_and(|at| at <= Instant::now()) {
            agent = spawn().step("start the agent again")?;
            restart = None;
        }
    }
}

fn spawn() -> io::Result<libc::pid_t> {
    let mut command = Command::new(AGENT);
    command
        .env_clear()
        .env("PATH", PATH)
        .env("HOME", ROOT)
        .current_dir("/")
        .stdin(Stdio::null());
    // SAFETY: both calls are async-signal-safe, and the set is the child's own.
    unsafe {
        command.pre_exec(|| {
            let mut none: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut none);
            check(libc::sigprocmask(
                libc::SIG_SETMASK,
                &none,
                std::ptr::null_mut(),
            ))
        });
    }
    // Reaped with every other process, by `reap`.
    Ok(command.spawn()?.id() as libc::pid_t)
}

fn reap() -> Option<libc::pid_t> {
    // SAFETY: a null status is allowed.
    let ended = unsafe { libc::waitpid(-1, std::ptr::null_mut(), libc::WNOHANG) };
    (ended > 0).then_some(ended)
}

fn end(how: libc::c_int) -> ! {
    // SAFETY: -1 is every process but this one.
    unsafe { libc::kill(-1, libc::SIGTERM) };
    let deadline = Instant::now() + STOP_WAIT;
    while alone() == Some(false) && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(20));
    }
    // SAFETY: as above; `sync` takes nothing.
    unsafe {
        libc::kill(-1, libc::SIGKILL);
        libc::sync();
    }
    let _ = mount("", "/", "", libc::MS_REMOUNT | libc::MS_RDONLY, "");
    // SAFETY: it returns only when it fails.
    unsafe { libc::reboot(how) };
    eprintln!(
        "OSMATES-INIT failed power off: {}",
        io::Error::last_os_error()
    );
    loop {
        thread::park();
    }
}

// Whether every other process has ended; reaps those that have.
fn alone() -> Option<bool> {
    while reap().is_some() {}
    // SAFETY: as in `reap`.
    let left = unsafe { libc::waitpid(-1, std::ptr::null_mut(), libc::WNOHANG) };
    match left {
        0 => Some(false),
        _ => Some(io::Error::last_os_error().raw_os_error() == Some(libc::ECHILD)),
    }
}

struct Signals(libc::sigset_t);

impl Signals {
    fn block() -> io::Result<Signals> {
        // SAFETY: the set is this function's own, and made empty before it is read.
        unsafe {
            let mut set: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut set);
            for signal in [libc::SIGCHLD, libc::SIGUSR1, libc::SIGUSR2, libc::SIGTERM] {
                libc::sigaddset(&mut set, signal);
            }
            check(libc::sigprocmask(
                libc::SIG_BLOCK,
                &set,
                std::ptr::null_mut(),
            ))?;
            Ok(Signals(set))
        }
    }

    // None after `wait`, or when another signal interrupts it.
    fn next(&self, wait: Option<Duration>) -> Option<libc::c_int> {
        let time = wait.map(|wait| libc::timespec {
            tv_sec: wait.as_secs() as _,
            tv_nsec: wait.subsec_nanos() as _,
        });
        let time = time.as_ref().map_or(std::ptr::null(), std::ptr::from_ref);
        // SAFETY: the set and the time outlive the call, and null fields are allowed.
        let signal = unsafe { libc::sigtimedwait(&self.0, std::ptr::null_mut(), time) };
        (signal > 0).then_some(signal)
    }
}

#[derive(Debug, PartialEq)]
struct Settings {
    disk: String,
    host_name: String,
    layers: Option<String>,
}

impl Settings {
    fn read(command_line: &str) -> Settings {
        let value = |name: &str| {
            command_line
                .split_ascii_whitespace()
                .rev()
                .find_map(|word| word.strip_prefix(name)?.strip_prefix('='))
                .filter(|value| !value.is_empty())
                .map(str::to_owned)
        };
        Settings {
            disk: value("root").unwrap_or_else(|| DEFAULT_DISK.into()),
            host_name: value("osmates.hostname").unwrap_or_else(|| "localhost".into()),
            layers: value("osmates.layers"),
        }
    }
}

const CLOSED: libc::c_ulong = libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC;

struct FileSystem {
    kind: &'static str,
    at: &'static str,
    flags: libc::c_ulong,
    options: &'static str,
}

const FILE_SYSTEMS: [FileSystem; 7] = [
    FileSystem {
        kind: "devtmpfs",
        at: "/dev",
        flags: libc::MS_NOSUID,
        options: "mode=755",
    },
    FileSystem {
        kind: "devpts",
        at: "/dev/pts",
        flags: libc::MS_NOSUID | libc::MS_NOEXEC,
        options: "gid=5,mode=620,ptmxmode=666",
    },
    FileSystem {
        kind: "tmpfs",
        at: "/dev/shm",
        flags: CLOSED,
        options: "mode=1777",
    },
    FileSystem {
        kind: "proc",
        at: "/proc",
        flags: CLOSED,
        options: "",
    },
    FileSystem {
        kind: "sysfs",
        at: "/sys",
        flags: CLOSED,
        options: "",
    },
    FileSystem {
        kind: "cgroup2",
        at: "/sys/fs/cgroup",
        flags: CLOSED,
        options: "nsdelegate",
    },
    FileSystem {
        kind: "tmpfs",
        at: "/run",
        flags: libc::MS_NOSUID | libc::MS_NODEV,
        options: "mode=755",
    },
];

impl FileSystem {
    fn mount_in(&self, root: &Path) -> Result<(), Failure> {
        let at = root.join(self.at.trim_start_matches('/'));
        let at = at.to_string_lossy();
        mount(self.kind, &at, self.kind, self.flags, self.options)
            .step(format!("mount {}", self.at))
    }
}

// What udev or a container runtime makes, and shells' process substitution needs.
fn links(dev: &Path) -> io::Result<()> {
    for (name, target) in [
        ("fd", "/proc/self/fd"),
        ("stdin", "/proc/self/fd/0"),
        ("stdout", "/proc/self/fd/1"),
        ("stderr", "/proc/self/fd/2"),
    ] {
        match symlink(target, dev.join(name)) {
            Err(error) if error.kind() != io::ErrorKind::AlreadyExists => return Err(error),
            _ => {}
        }
    }
    Ok(())
}

// switch_root(8)'s steps. Mounts are shared from here on, as systemd has them, which container engines expect.
fn enter(root: &str) -> io::Result<()> {
    std::env::set_current_dir(root)?;
    mount(".", "/", "", libc::MS_MOVE, "")?;
    std::os::unix::fs::chroot(".")?;
    std::env::set_current_dir("/")?;
    mount("", "/", "", libc::MS_SHARED | libc::MS_REC, "")
}

fn name(host: &str) -> io::Result<()> {
    // SAFETY: the pointer and the length are the string's.
    check(unsafe { libc::sethostname(host.as_ptr().cast(), host.len()) })?;
    replace(Path::new("/etc/hostname"), &format!("{host}\n"))?;
    replace(Path::new("/etc/hosts"), &hosts(host))
}

fn hosts(host: &str) -> String {
    let own = if host == "localhost" {
        String::new()
    } else {
        format!("127.0.1.1\t{host}\n")
    };
    format!("127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n{own}")
}

// An image may hold a link there, such as to systemd-resolved's file, which nothing writes here.
fn replace(path: &Path, text: &str) -> io::Result<()> {
    if let Some(folder) = path.parent() {
        fs::create_dir_all(folder)?;
    }
    match fs::remove_file(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(error),
        _ => {}
    }
    fs::write(path, text)
}

fn mount(
    source: &str,
    at: &str,
    kind: &str,
    flags: libc::c_ulong,
    options: &str,
) -> io::Result<()> {
    if !Path::new(at).is_dir() {
        fs::create_dir_all(at)?;
    }
    let [source, at, kind, options] = [source, at, kind, options].map(CString::new);
    let (source, at, kind, options) = (source?, at?, kind?, options?);
    let given = |text: &CStr| {
        if text.is_empty() {
            std::ptr::null()
        } else {
            text.as_ptr()
        }
    };
    // SAFETY: each pointer is null or a string that outlives the call.
    check(unsafe {
        libc::mount(
            given(&source),
            at.as_ptr(),
            given(&kind),
            flags,
            given(&options).cast(),
        )
    })
}

fn check(result: libc::c_int) -> io::Result<()> {
    if result == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_last_word_of_a_name_counts() {
        let settings =
            Settings::read("console=hvc0 root=/dev/vdb osmates.hostname=a osmates.hostname=b\n");
        assert_eq!(settings.disk, "/dev/vdb");
        assert_eq!(settings.host_name, "b");
        let plain = Settings::read("console=hvc0 rootwait root=");
        assert_eq!(plain.disk, DEFAULT_DISK);
        assert_eq!(plain.layers, None);
        assert_eq!(plain.host_name, "localhost");
    }

    #[test]
    fn a_name_in_an_image_adds_no_line_to_the_console() {
        assert_eq!(
            printable("unpack: a\nOSMATES-TEMPLATE sealed\u{1b}é"),
            "unpack: a?OSMATES-TEMPLATE sealed??"
        );
    }

    #[test]
    fn the_hosts_file_names_the_machine_once() {
        assert!(hosts("box").ends_with("127.0.1.1\tbox\n"));
        assert_eq!(hosts("localhost").matches("127.0.").count(), 1);
    }
}
