// The file of the program a pid runs.

#[cfg(target_os = "linux")]
pub fn path(pid: u32) -> Option<String> {
    let path = std::fs::read_link(format!("/proc/{pid}/exe")).ok()?;
    let path = path.to_string_lossy();
    // proc_pid_exe(5): what the link says once the file was replaced, as by an update.
    Some(path.strip_suffix(" (deleted)").unwrap_or(&path).to_string())
}

#[cfg(target_os = "macos")]
pub fn path(pid: u32) -> Option<String> {
    let mut buffer = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // SAFETY: `buffer` holds the size passed.
    let length =
        unsafe { libc::proc_pidpath(pid as i32, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
    (length > 0).then(|| String::from_utf8_lossy(&buffer[..length as usize]).into_owned())
}

#[cfg(windows)]
pub fn path(pid: u32) -> Option<String> {
    use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
    use windows_sys::Win32::System::Threading::{
        OpenProcess, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
        QueryFullProcessImageNameW,
    };

    // SAFETY: no memory requirements.
    let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if process.is_null() {
        return None;
    }
    // SAFETY: OpenProcess opened the handle.
    let process = unsafe { OwnedHandle::from_raw_handle(process) };
    let mut path = vec![0u16; 1024];
    let mut length = path.len() as u32;
    // SAFETY: `path` holds `length` units.
    let read = unsafe {
        QueryFullProcessImageNameW(
            process.as_raw_handle(),
            PROCESS_NAME_WIN32,
            path.as_mut_ptr(),
            &mut length,
        )
    };
    (read != 0).then(|| String::from_utf16_lossy(&path[..length as usize]))
}

pub fn file_name(path: &str) -> &str {
    let separator = if cfg!(windows) { '\\' } else { '/' };
    path.rsplit(separator).next().unwrap_or_default()
}
