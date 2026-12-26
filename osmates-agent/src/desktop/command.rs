use std::collections::BTreeMap;
use std::io::Read;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use crate::process::deadline::{Kill, stop};
use crate::protocol::RpcError;
use crate::users::Account;

const MAX_OUTPUT: usize = 1 << 20;

pub fn text(
    account: &Account,
    environment: &BTreeMap<String, String>,
    argv: &[&str],
    deadline: Instant,
) -> Result<String, RpcError> {
    let program = argv[0];
    let mut command = Command::new(program);
    command
        .args(&argv[1..])
        .env_clear()
        .envs(environment)
        .current_dir(if Path::new(&account.home).is_dir() {
            &account.home
        } else {
            "/"
        })
        .process_group(0)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    crate::process::unix::drop_to(&mut command, account)?;
    let mut child = command.spawn().map_err(|error| {
        if error.kind() == std::io::ErrorKind::NotFound {
            RpcError::unavailable(format!(
                "the desktop needs {program}; install it in the guest"
            ))
        } else {
            RpcError::system(&format!("cannot run {program}"), &error)
        }
    })?;
    let result = output(&mut child, program, deadline);
    if result.is_err() {
        // The group, with any processes still holding its pipe.
        stop(&mut child, Kill::Group);
        let _ = child.wait();
    }
    result
}

fn output(child: &mut Child, program: &str, deadline: Instant) -> Result<String, RpcError> {
    let timeout = || RpcError::failed(format!("{program} did not answer in time"));
    let mut stdout = child.stdout.take().expect("the output is piped");
    let (send, receive) = mpsc::channel();
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let result = (&mut stdout)
            .take(MAX_OUTPUT as u64 + 1)
            .read_to_end(&mut bytes);
        let _ = send.send(result.map(|_| bytes));
    });
    let bytes = receive
        .recv_timeout(deadline.saturating_duration_since(Instant::now()))
        .map_err(|_| timeout())?
        .map_err(|error| RpcError::system(program, &error))?;
    if bytes.len() > MAX_OUTPUT {
        return Err(RpcError::failed(format!(
            "{program} returned too much output"
        )));
    }
    let status = loop {
        if let Some(status) = child
            .try_wait()
            .map_err(|error| RpcError::system(program, &error))?
        {
            break status;
        }
        if Instant::now() >= deadline {
            return Err(timeout());
        }
        thread::sleep(Duration::from_millis(5));
    };
    if !status.success() {
        return Err(RpcError::failed(format!("{program} failed: {status}")));
    }
    String::from_utf8(bytes)
        .map_err(|_| RpcError::failed(format!("{program} returned invalid UTF-8")))
}
