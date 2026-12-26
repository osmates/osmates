// The clipboard of a Linux desktop as its programs share it (ADR-0290): the types a copy offers, what of them crosses,
// and the Wayland and X11 clients that read and own it in the session helper. Off Linux the tests and the fuzz targets
// build it.

pub mod files;
pub mod picture;
#[cfg(any(target_os = "linux", all(test, unix)))]
mod wayland;
#[cfg(any(target_os = "linux", all(test, unix)))]
mod x11;

#[cfg(any(target_os = "linux", all(test, unix)))]
use std::io;
use std::sync::Arc;
use std::time::Instant;

use crate::clipboard_limits::{MAX_PNG, MAX_TEXT, fits};
use crate::protocol::RpcError;
use picture::Picture;

pub const URI_LIST: &str = "text/uri-list";
// GNOME's and Xfce's file managers paste only what offers it.
pub const COPIED_FILES: &str = "x-special/gnome-copied-files";
pub const PNG: &str = "image/png";
pub const TEXTS: [&str; 3] = ["text/plain;charset=utf-8", "UTF8_STRING", "text/plain"];
// KDE's mark, which password managers such as KeePassXC offer beside a password.
pub const CONCEALED: &str = "x-kde-passwordManagerHint";
pub const FROM_HOST: &str = "application/vnd.osmates.clipboard.from-host";
pub const FROM_MAC: &str = "application/vnd.osmates.clipboard.from-mac";
// Of a list of files, whose paths the host reads in one part.
const MAX_LIST: u64 = MAX_TEXT;
const MAX_TYPES: usize = 256;

#[derive(Debug, Clone, PartialEq)]
pub enum Received {
    Bytes(Vec<u8>),
    // Past the limit: at least this many bytes, and the first of them.
    TooLarge(u64, Vec<u8>),
}

// What the helper owns the clipboard with, until another program copies.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Offer {
    pub types: Vec<(String, Arc<[u8]>)>,
}

#[cfg(any(target_os = "linux", all(test, unix)))]
impl Offer {
    fn bytes(&self, kind: &str) -> Option<Arc<[u8]>> {
        self.types
            .iter()
            .find(|(offered, _)| offered == kind)
            .map(|(_, bytes)| Arc::clone(bytes))
    }
}

pub trait Selection: Send + Sync {
    // Counts what others copy or clear; the helper's own offers leave it.
    fn changes(&self) -> Result<u64, RpcError>;
    fn owns(&self) -> bool;
    // None when nobody has the clipboard.
    fn types(&self, deadline: Instant) -> Result<Option<Vec<String>>, RpcError>;
    fn receive(
        &self,
        kind: &str,
        limit: usize,
        deadline: Instant,
    ) -> Result<Option<Received>, RpcError>;
    // Returns the changes as they were when the offer took the clipboard.
    fn offer(&self, offer: Option<Offer>) -> Result<u64, RpcError>;
}

// Wayland's data control where the compositor has it, else an X server: the desktop's own, or the one whose clipboard
// GNOME's compositor joins to its own.
#[cfg(target_os = "linux")]
pub fn open(wayland: bool) -> Result<Arc<dyn Selection>, RpcError> {
    if wayland {
        match wayland::connect() {
            Ok(Some(selection)) => return Ok(selection),
            Ok(None) => {}
            Err(error) => eprintln!("The compositor's clipboard: {}", error.message),
        }
    }
    x11::connect(wayland).map_err(|error| {
        RpcError::unavailable(format!(
            "the desktop lets no program without a window share its clipboard: {}",
            error.message
        ))
    })
}

#[derive(Debug, Clone, PartialEq)]
pub enum Text {
    Bytes(Vec<u8>),
    TooLarge(u64),
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Copied {
    pub mark: Option<Mark>,
    pub concealed: bool,
    pub text: Option<Text>,
    pub picture: Option<Picture>,
    // Absolute paths as bytes, which Linux does not hold to UTF-8.
    pub files: Option<Vec<Vec<u8>>>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Mark {
    Host,
    Mac,
}

// With files, their text and picture are not read. A copy that changed while it was read is concealed, as its marks may
// be another's, and the caller reads it again.
pub fn read(selection: &dyn Selection, deadline: Instant) -> Result<Copied, RpcError> {
    let before = selection.changes()?;
    let mut copied = Copied::default();
    let Some(types) = selection.types(deadline)? else {
        return Ok(copied);
    };
    let has = |kind: &str| types.iter().take(MAX_TYPES).any(|offered| offered == kind);
    copied.concealed = has(CONCEALED);
    copied.mark = if has(FROM_MAC) {
        Some(Mark::Mac)
    } else {
        has(FROM_HOST).then_some(Mark::Host)
    };
    for (kind, parse) in [
        (URI_LIST, files::of_uri_list as fn(&[u8]) -> _),
        (COPIED_FILES, files::of_copied_files),
    ] {
        if copied.files.is_none()
            && has(kind)
            && let Some(Received::Bytes(list)) =
                selection.receive(kind, MAX_LIST as usize, deadline)?
        {
            copied.files = parse(&list);
        }
    }
    if copied.files.is_none() {
        if let Some(kind) = TEXTS.into_iter().find(|kind| has(kind)) {
            copied.text = selection
                .receive(kind, MAX_TEXT as usize, deadline)?
                .and_then(|received| match received {
                    Received::Bytes(bytes) => std::str::from_utf8(&bytes)
                        .is_ok()
                        .then_some(Text::Bytes(bytes)),
                    Received::TooLarge(bytes, _) => Some(Text::TooLarge(bytes)),
                });
        }
        if has(PNG) {
            copied.picture = selection
                .receive(PNG, MAX_PNG as usize, deadline)?
                .and_then(|received| match received {
                    Received::Bytes(png) => picture::decode(&png),
                    Received::TooLarge(_, start) => picture::size(&start)
                        .map(|(width, height)| Picture::TooLarge { width, height }),
                });
        }
    }
    if selection.changes()? != before {
        copied.concealed = true;
    }
    Ok(copied)
}

// What a set offers. The files' own names are the caller's to check.
pub struct Given<'a> {
    pub mark: Option<Mark>,
    pub concealed: bool,
    pub text: Option<&'a [u8]>,
    pub png: Option<&'a [u8]>,
    // Width, height and premultiplied BGRA, for a picture whose PNG was too large to send.
    pub pixels: Option<(u32, u32, &'a [u8])>,
    pub files: Option<&'a [&'a [u8]]>,
}

// None clears the clipboard. A file manager takes a picture or a text before the files, so files go alone.
pub fn offer(given: &Given<'_>) -> Result<Option<Offer>, RpcError> {
    let mut types: Vec<(String, Arc<[u8]>)> = Vec::new();
    if let Some(paths) = given.files.filter(|paths| !paths.is_empty()) {
        types.push((URI_LIST.into(), files::uri_list(paths).into()));
        types.push((COPIED_FILES.into(), files::copied_files(paths).into()));
    } else {
        if let Some((width, height, bgra)) = given
            .pixels
            .filter(|(width, height, _)| fits(*width, *height))
        {
            let png = match given.png {
                Some(png) => png.to_vec(),
                None => picture::encode(width, height, bgra)?,
            };
            types.push((PNG.into(), png.into()));
        }
        if let Some(text) = given.text {
            let bytes: Arc<[u8]> = text.into();
            types.extend(TEXTS.map(|kind| (kind.into(), Arc::clone(&bytes))));
        }
    }
    if types.is_empty() {
        return Ok(None);
    }
    if given.concealed {
        types.push((CONCEALED.into(), b"secret"[..].into()));
    }
    if let Some(mark) = given.mark {
        let kind = match mark {
            Mark::Host => FROM_HOST,
            Mark::Mac => FROM_MAC,
        };
        types.push((kind.into(), [][..].into()));
    }
    Ok(Some(Offer { types }))
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn wait_for_input(descriptor: i32, deadline: Instant) -> io::Result<()> {
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "the program that copied did not answer in time",
            ));
        }
        let mut waited = libc::pollfd {
            fd: descriptor,
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: one pollfd, which lives through the call.
        let ready = unsafe { libc::poll(&mut waited, 1, left.as_millis().clamp(1, 60_000) as _) };
        if ready > 0 {
            return Ok(());
        }
        if ready < 0 {
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::Interrupted {
                return Err(error);
            }
        }
    }
}

#[cfg(test)]
mod tests;
