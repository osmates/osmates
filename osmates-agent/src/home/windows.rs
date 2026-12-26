use std::fs::{File, OpenOptions};
use std::io;
use std::os::windows::ffi::OsStringExt;
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::os::windows::io::{AsRawHandle, OwnedHandle};
use std::path::{Path, PathBuf};
use std::ptr;

use windows_sys::Win32::Foundation::{
    ERROR_ALREADY_EXISTS, ERROR_CANT_RESOLVE_FILENAME, ERROR_FILE_EXISTS,
};
use windows_sys::Win32::Security::{ImpersonateLoggedOnUser, RevertToSelf};
use windows_sys::Win32::Storage::FileSystem::{
    FILE_ATTRIBUTE_HIDDEN, FILE_ATTRIBUTE_NORMAL, FILE_ATTRIBUTE_SYSTEM, GetDiskFreeSpaceExW,
    MoveFileExW, REPLACEFILE_IGNORE_MERGE_ERRORS, ReplaceFileW, SetFileAttributesW,
};
use windows_sys::Win32::System::Com::CoTaskMemFree;
use windows_sys::Win32::UI::Shell::{
    FOLDERID_Desktop, FOLDERID_Documents, FOLDERID_Downloads, FOLDERID_Profile,
    KF_FLAG_DONT_VERIFY, SHGetKnownFolderPath,
};

use super::{Entry, Failure, Folder as Named, Kind, Opened, Read, Refusal};
use crate::protocol::RpcError;

// The thread acts as the account until this goes, so Windows itself decides what the account may do.
struct Impersonation;

impl Impersonation {
    fn of(token: &OwnedHandle) -> io::Result<Impersonation> {
        // SAFETY: the token is open.
        if unsafe { ImpersonateLoggedOnUser(token.as_raw_handle()) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Impersonation)
    }
}

impl Drop for Impersonation {
    fn drop(&mut self) {
        // SAFETY: no memory requirements.
        if unsafe { RevertToSelf() } == 0 {
            // The thread would go on as the wrong account.
            std::process::abort();
        }
    }
}

pub struct Home {
    root: PathBuf,
    token: OwnedHandle,
    _account: Impersonation,
}

pub struct Folder<'home> {
    _home: &'home Home,
    path: PathBuf,
}

pub fn is_loop(error: &io::Error) -> bool {
    error.raw_os_error() == Some(ERROR_CANT_RESOLVE_FILENAME as i32)
}

// A name can't bring a drive, another separator or a stream of a file with it.
pub fn is_component(name: &str) -> bool {
    !name.contains(['\\', ':'])
}

const DEVICES: [&str; 22] = [
    "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8",
    "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
];

pub fn is_name(name: &str) -> bool {
    let stem = name.split('.').next().unwrap_or(name).trim_end();
    !name.contains(['<', '>', ':', '"', '\\', '|', '?', '*'])
        && !name.chars().any(|character| character < ' ')
        && !name.ends_with([' ', '.'])
        && !DEVICES
            .iter()
            .any(|device| stem.eq_ignore_ascii_case(device))
}

fn known(folder: Named, token: &OwnedHandle) -> io::Result<PathBuf> {
    let id = match folder {
        Named::Downloads => &FOLDERID_Downloads,
        Named::Desktop => &FOLDERID_Desktop,
        Named::Documents => &FOLDERID_Documents,
        Named::Home => &FOLDERID_Profile,
    };
    let mut text = ptr::null_mut();
    // SAFETY: the ID is a constant, the token is open, and the path is released below.
    let result = unsafe {
        SHGetKnownFolderPath(
            id,
            KF_FLAG_DONT_VERIFY as u32,
            token.as_raw_handle(),
            &mut text,
        )
    };
    let path = (result >= 0 && !text.is_null()).then(|| {
        let mut length = 0;
        // SAFETY: the path is NUL-terminated.
        while unsafe { *text.add(length) } != 0 {
            length += 1;
        }
        // SAFETY: the path has `length` units.
        PathBuf::from(std::ffi::OsString::from_wide(unsafe {
            std::slice::from_raw_parts(text, length)
        }))
    });
    // SAFETY: the shell allocated it, and null is allowed.
    unsafe { CoTaskMemFree(text.cast()) };
    path.ok_or_else(|| io::ErrorKind::NotFound.into())
}

impl Home {
    pub fn open(user: &str) -> Result<Home, Failure> {
        let (token, _) = crate::session::screen(Some(user)).map_err(|error| {
            if [RpcError::NOT_SIGNED_IN, RpcError::INVALID_PARAMS].contains(&error.code) {
                Failure::Refused(Refusal::NotSignedIn)
            } else {
                Failure::Error(error)
            }
        })?;
        let account = Impersonation::of(&token)?;
        let root = std::fs::canonicalize(known(Named::Home, &token)?)?;
        Ok(Home {
            root,
            token,
            _account: account,
        })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn base(&self, folder: Named) -> Result<PathBuf, Failure> {
        Ok(known(folder, &self.token)?)
    }

    pub fn list(&self, path: &Path) -> Result<Vec<Entry>, Failure> {
        let mut entries = Vec::new();
        for item in std::fs::read_dir(path)? {
            let item = item?;
            // What Explorer hides is left out.
            let (Ok(name), Ok(metadata)) = (item.file_name().into_string(), item.metadata()) else {
                continue;
            };
            if metadata.file_attributes() & (FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM) != 0 {
                continue;
            }
            let (kind, metadata) = if metadata.is_symlink() {
                super::target(&self.root, &item.path()).unwrap_or((Kind::Link, metadata))
            } else if metadata.is_dir() {
                (Kind::Folder, metadata)
            } else {
                (Kind::File, metadata)
            };
            entries.push(Entry {
                name,
                kind,
                size: (kind == Kind::File).then_some(metadata.len()),
                modified: super::milliseconds(&metadata),
            });
        }
        Ok(entries)
    }

    pub fn file(&self, path: &Path) -> Result<Opened, Failure> {
        // Opening a folder is denied, which would read as another reason.
        if std::fs::metadata(path)?.is_dir() {
            return Err(Refusal::NoSuchFile.into());
        }
        let file = File::open(path)?;
        let metadata = file.metadata()?;
        let read = Read {
            size: metadata.len(),
            version: format!(
                "{:x}-{:x}-{:x}",
                metadata.creation_time(),
                metadata.len(),
                metadata.last_write_time()
            ),
        };
        Ok((file, read))
    }

    pub fn folder(&self, path: &Path) -> Result<Folder<'_>, Failure> {
        if !std::fs::metadata(path)?.is_dir() {
            return Err(Refusal::NoSuchFile.into());
        }
        Ok(Folder {
            _home: self,
            path: path.to_path_buf(),
        })
    }
}

fn wide(path: &Path) -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    path.as_os_str().encode_wide().chain([0]).collect()
}

impl Folder<'_> {
    pub fn available(&self) -> u64 {
        let mut available = 0;
        // SAFETY: the path is NUL-terminated and `available` is valid for the call.
        let read = unsafe {
            GetDiskFreeSpaceExW(
                wide(&self.path).as_ptr(),
                &mut available,
                ptr::null_mut(),
                ptr::null_mut(),
            )
        };
        if read == 0 { u64::MAX } else { available }
    }

    pub fn create(&self, part: &str) -> Result<File, Failure> {
        Ok(OpenOptions::new()
            .write(true)
            .create_new(true)
            .attributes(FILE_ATTRIBUTE_HIDDEN)
            .open(self.path.join(part))?)
    }

    pub fn open(&self, part: &str) -> Result<File, Failure> {
        let path = self.path.join(part);
        if !std::fs::symlink_metadata(&path)?.is_file() {
            return Err(Refusal::Denied.into());
        }
        Ok(OpenOptions::new().write(true).open(path)?)
    }

    // The part as a file Explorer shows. Its size and date.
    pub fn settle(&self, part: &str) -> Result<(u64, i64), Failure> {
        let file = self.open(part)?;
        file.sync_all()?;
        let metadata = file.metadata()?;
        // SAFETY: the path is NUL-terminated.
        if unsafe {
            SetFileAttributesW(wide(&self.path.join(part)).as_ptr(), FILE_ATTRIBUTE_NORMAL)
        } == 0
        {
            return Err(io::Error::last_os_error().into());
        }
        Ok((
            metadata.len(),
            super::milliseconds(&metadata).unwrap_or_default(),
        ))
    }

    // False when the name is taken.
    pub fn publish(&self, part: &str, name: &str) -> Result<bool, Failure> {
        let (from, to) = (wide(&self.path.join(part)), wide(&self.path.join(name)));
        // SAFETY: both paths are NUL-terminated. Without a flag nothing is replaced.
        if unsafe { MoveFileExW(from.as_ptr(), to.as_ptr(), 0) } != 0 {
            return Ok(true);
        }
        let error = io::Error::last_os_error();
        match error.raw_os_error().map(|code| code as u32) {
            Some(ERROR_ALREADY_EXISTS | ERROR_FILE_EXISTS) => Ok(false),
            _ => Err(error.into()),
        }
    }

    // The part's content under the file's name, attributes, streams and permissions.
    pub fn replace(&self, part: &str, file: &Path) -> Result<(), Failure> {
        let (from, to) = (wide(&self.path.join(part)), wide(file));
        // SAFETY: both paths are NUL-terminated, and no backup is asked for.
        if unsafe {
            ReplaceFileW(
                to.as_ptr(),
                from.as_ptr(),
                ptr::null(),
                REPLACEFILE_IGNORE_MERGE_ERRORS,
                ptr::null(),
                ptr::null(),
            )
        } == 0
        {
            return Err(io::Error::last_os_error().into());
        }
        Ok(())
    }

    pub fn remove(&self, part: &str) -> Result<(), Failure> {
        Ok(std::fs::remove_file(self.path.join(part))?)
    }

    pub fn sweep(&self, prefix: &str, age: std::time::Duration) {
        let Ok(items) = std::fs::read_dir(&self.path) else {
            return;
        };
        for item in items.flatten() {
            let is_old = item
                .metadata()
                .and_then(|metadata| metadata.modified())
                .is_ok_and(|modified| modified.elapsed().is_ok_and(|elapsed| elapsed > age));
            if is_old && item.file_name().to_string_lossy().starts_with(prefix) {
                let _ = std::fs::remove_file(item.path());
            }
        }
    }
}
