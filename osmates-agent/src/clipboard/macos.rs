// The user's pasteboard, which only the session helper reaches (ADR-0045, ADR-0081). AppKit and ImageIO load on the
// helper's pasteboard thread, never in the LaunchDaemon.

pub mod appkit;

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

// The macOS integration base pins helper/macos.rs, which imports these from here.
pub use super::service::{Pasteboard, Service};

// The user's temporary folder, as the session's programs have it in TMPDIR.
pub fn user_temporary_folder() -> Option<String> {
    let mut buffer = vec![0u8; libc::PATH_MAX as usize];
    // SAFETY: the buffer holds its length.
    let length = unsafe {
        libc::confstr(
            libc::_CS_DARWIN_USER_TEMP_DIR,
            buffer.as_mut_ptr().cast(),
            buffer.len(),
        )
    };
    if length == 0 || length > buffer.len() {
        return None;
    }
    buffer.truncate(length - 1);
    String::from_utf8(buffer).ok()
}

// The `OSMates Clipboard` folder in it, where the files the host copies in are unpacked.
pub fn staging_folder() -> io::Result<PathBuf> {
    let temporary = user_temporary_folder()
        .ok_or_else(|| io::Error::other("macOS gave no temporary folder for the user"))?;
    let folder = Path::new(&temporary).join("OSMates Clipboard");
    fs::create_dir_all(&folder)?;
    Ok(folder)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_staging_folder_is_in_the_users_temporary_folder() {
        let folder = staging_folder().unwrap();
        assert!(folder.ends_with("OSMates Clipboard"));
        assert!(folder.is_dir());
        assert!(folder.starts_with(user_temporary_folder().unwrap()));
    }
}
