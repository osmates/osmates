// The clipboard's session helper in Linux (ADR-0290): one thread keeps the clipboard's Service and serves the calls in
// the order they came.

use std::io::Read;
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::{Duration, Instant};
use std::{fs, io};

use osmates_agent::helper_wire::{Answer, Call, Calls, Inbox};
use osmates_agent::selection::{self, Copied, Given, Mark, Selection};
use serde_json::{Value, json};

use crate::clipboard::service::{Contents, Pasteboard, Picture, Put, Service, Text, is_other};
use crate::clipboard::{Origin, ReadParams, SetParams, WatchParams};
use crate::protocol::RpcError;

type Outcome = Result<(Value, Vec<u8>), RpcError>;

const POLL: Duration = Duration::from_millis(100);
// A program that clears the clipboard and then sets it is heard of once.
const SETTLE: Duration = Duration::from_millis(300);
const MAX_PARKED: usize = 64;
const READ_WAIT: Duration = Duration::from_secs(10);
const KEEP_WAIT: Duration = Duration::from_millis(1500);
// A desktop hears a little later than the agent that a program has ended.
const GONE: Duration = Duration::from_millis(800);
// GNOME takes a copy over once its program has ended. An offer in that moment leaves its Wayland side with neither.
const UNKEPT: Duration = Duration::from_millis(250);
// The helper ends after this long without a call, unless it owns the clipboard.
#[cfg(target_os = "linux")]
const IDLE: Duration = Duration::from_secs(600);
// One that found no clipboard ends after this, so that the next looks again.
const RETRY: Duration = Duration::from_secs(30);

// `session clipboard x11|wayland`, with the agent's socket as standard input and output.
#[cfg(target_os = "linux")]
pub fn serve_session(wayland: bool) -> u8 {
    use std::os::fd::{FromRawFd, OwnedFd};
    // SAFETY: the agent gave this process one end of a socket pair as its standard input, which nothing else owns.
    let stream = UnixStream::from(unsafe { OwnedFd::from_raw_fd(0) });
    let open = move || {
        let folder = staging_folder(
            std::env::var_os("XDG_CACHE_HOME").map(PathBuf::from),
            std::env::var_os("HOME").map(PathBuf::from),
        )
        .map_err(|error| RpcError::system("cannot make the clipboard's staging folder", &error))?;
        Ok((selection::open(wayland)?, folder))
    };
    match serve(stream, open, IDLE) {
        Ok(()) => 0,
        Err(error) => {
            eprintln!("The clipboard helper stopped: {error}");
            1
        }
    }
}

// In the user's cache, which is on the disk, and which only that user may open.
fn staging_folder(cache: Option<PathBuf>, home: Option<PathBuf>) -> io::Result<PathBuf> {
    let cache = cache
        .filter(|cache| cache.is_absolute())
        .or_else(|| Some(home.filter(|home| home.is_absolute())?.join(".cache")))
        .ok_or_else(|| io::Error::other("the session names no home folder"))?;
    let folder = cache.join("OSMates Clipboard");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&folder)?;
    Ok(folder)
}

struct Request {
    call: Call,
    data: Vec<u8>,
}

struct Parked {
    id: u64,
    after: Option<u64>,
    until: Instant,
}

// Until the socket closes, the desktop goes away, or nobody has called for `idle`.
pub fn serve(
    stream: UnixStream,
    open: impl FnOnce() -> Result<(Arc<dyn Selection>, PathBuf), RpcError> + Send + 'static,
    idle: Duration,
) -> io::Result<()> {
    let writer = Mutex::new(stream.try_clone()?);
    let (requests, received) = mpsc::channel();
    let (ended, end) = mpsc::channel();
    let done = ended.clone();
    thread::Builder::new().name("calls".into()).spawn(move || {
        read_calls(stream, &requests);
        let _ = done.send(());
    })?;
    thread::Builder::new()
        .name("clipboard".into())
        .spawn(move || {
            let answer = |id: u64, outcome: Outcome| {
                let (result, data) = match outcome {
                    Ok((result, data)) => (Ok(result), data),
                    Err(error) => (Err(error), Vec::new()),
                };
                let json = serde_json::to_vec(&Answer::new(id, &result))
                    .expect("an answer always serialises");
                let mut writer = writer.lock().expect("the writer lock is never poisoned");
                let _ = crate::helper::write_frame(&mut writer, &json, &data);
            };
            match open() {
                Ok((selection, folder)) => {
                    Board::new(selection, folder).run(&received, answer, idle)
                }
                Err(error) => {
                    let until = Instant::now() + RETRY;
                    while let Ok(request) =
                        received.recv_timeout(until.saturating_duration_since(Instant::now()))
                    {
                        answer(request.call.id, Err(error.clone()));
                    }
                }
            }
            let _ = ended.send(());
        })?;
    let _ = end.recv();
    Ok(())
}

fn read_calls(mut stream: UnixStream, requests: &mpsc::Sender<Request>) {
    let mut inbox = Inbox::default();
    let mut calls = Calls::default();
    let mut buffer = vec![0u8; 64 * 1024];
    loop {
        loop {
            let (json, data) = match inbox.next() {
                Ok(Some(frame)) => frame,
                Ok(None) => break,
                Err(_) => return,
            };
            match calls.take(&json, data) {
                Ok(Some((call, data))) => {
                    if requests.send(Request { call, data }).is_err() {
                        return;
                    }
                }
                Ok(None) => {}
                Err(_) => return,
            }
        }
        match stream.read(&mut buffer) {
            Ok(0) | Err(_) => return,
            Ok(read) => inbox.push(&buffer[..read]),
        }
    }
}

struct Board {
    selection: Arc<dyn Selection>,
    service: Service,
    kept: Option<(u64, Copied)>,
}

impl Board {
    fn new(selection: Arc<dyn Selection>, folder: PathBuf) -> Board {
        let shared = Shared {
            selection: Arc::clone(&selection),
            put: None,
        };
        Board {
            selection,
            service: Service::new(Box::new(shared), folder),
            kept: None,
        }
    }

    // The clipboard's thread. The changes are looked at while a watch waits, as macOS' helper polls its count.
    fn run(
        mut self,
        requests: &mpsc::Receiver<Request>,
        answer: impl Fn(u64, Outcome),
        idle: Duration,
    ) {
        let mut parked: Vec<Parked> = Vec::new();
        let mut settled = Instant::now();
        let mut last = Instant::now();
        while self.selection.changes().is_ok() {
            let wait = if parked.is_empty() { RETRY } else { POLL };
            let request = match requests.recv_timeout(wait.min(idle)) {
                Ok(request) => {
                    last = Instant::now();
                    Some(request)
                }
                Err(mpsc::RecvTimeoutError::Timeout) => None,
                Err(mpsc::RecvTimeoutError::Disconnected) => return,
            };
            if self.service.notice() {
                settled = Instant::now() + SETTLE;
            }
            if let Some(Request { call, data }) = request {
                let id = call.id;
                if call.method == "watch" {
                    match serde_json::from_value::<WatchParams>(call.params) {
                        Ok(params) if self.waits(&params, settled) && parked.len() < MAX_PARKED => {
                            parked.push(Parked {
                                id,
                                after: params.after,
                                until: Instant::now() + Duration::from_millis(params.wait_ms),
                            });
                        }
                        Ok(_) => answer(id, self.service.describe().map(|state| (state, vec![]))),
                        Err(error) => answer(id, Err(error.into())),
                    }
                } else {
                    answer(id, self.serve(call, &data));
                }
            }
            let now = Instant::now();
            let still = now >= settled;
            let generation = self.service.generation();
            let due = |parked: &Parked| {
                (still && parked.after != Some(generation))
                    || (now >= parked.until && (still || now >= parked.until + SETTLE))
            };
            if parked.iter().any(due) {
                let state = self.service.describe();
                let (answered, waiting): (Vec<Parked>, Vec<Parked>) =
                    parked.into_iter().partition(due);
                parked = waiting;
                for watch in answered {
                    answer(watch.id, state.clone().map(|state| (state, vec![])));
                }
            }
            if parked.is_empty() && last.elapsed() >= idle && !self.selection.owns() {
                return;
            }
        }
    }

    fn waits(&self, params: &WatchParams, settled: Instant) -> bool {
        params.wait_ms > 0
            && (params.after == Some(self.service.generation()) || Instant::now() < settled)
    }

    fn serve(&mut self, call: Call, data: &[u8]) -> Outcome {
        match call.method.as_str() {
            "read" => self
                .service
                .read(&serde_json::from_value::<ReadParams>(call.params)?),
            "set" => {
                self.kept = None;
                let params: SetParams = serde_json::from_value(call.params)?;
                Ok((self.service.set(&params, data)?, Vec::new()))
            }
            "keep" => Ok((json!({ "kept": self.keep()? }), Vec::new())),
            "restore" => {
                self.restore()?;
                Ok((json!({}), Vec::new()))
            }
            method => Err(RpcError::new(
                RpcError::METHOD_NOT_FOUND,
                format!("the clipboard helper has no method {method}"),
            )),
        }
    }

    fn keep(&mut self) -> Result<bool, RpcError> {
        self.kept = None;
        if self.selection.owns() {
            return Ok(false);
        }
        let changes = self.selection.changes()?;
        let copied = selection::read(&*self.selection, Instant::now() + KEEP_WAIT)?;
        let holds = copied.text.is_some() || copied.picture.is_some() || copied.files.is_some();
        if copied.concealed || !holds {
            return Ok(false);
        }
        self.kept = Some((changes, copied));
        Ok(true)
    }

    fn restore(&mut self) -> Result<(), RpcError> {
        let Some((changes, copied)) = self.kept.take() else {
            return Ok(());
        };
        let until = Instant::now() + GONE;
        let mut empty: Option<Instant> = None;
        while Instant::now() < until {
            match self.selection.types(until) {
                Ok(None) if empty.is_some_and(|since| since.elapsed() >= UNKEPT) => {
                    self.selection.offer(offer_of(&copied)?)?;
                    return Ok(());
                }
                Ok(None) => {
                    empty.get_or_insert_with(Instant::now);
                }
                // Another program copied since, or the desktop kept the copy itself.
                Ok(Some(_)) if self.selection.changes()? != changes => return Ok(()),
                _ => empty = None,
            }
            thread::sleep(Duration::from_millis(10));
        }
        Ok(())
    }
}

fn offer_of(copied: &Copied) -> Result<Option<selection::Offer>, RpcError> {
    let files: Option<Vec<&[u8]>> = copied
        .files
        .as_ref()
        .map(|files| files.iter().map(Vec::as_slice).collect());
    selection::offer(&Given {
        mark: copied.mark,
        concealed: false,
        text: match &copied.text {
            Some(selection::Text::Bytes(text)) => Some(text),
            _ => None,
        },
        png: None,
        pixels: match &copied.picture {
            Some(selection::picture::Picture::Pixels {
                width,
                height,
                bgra,
            }) => Some((*width, *height, bgra)),
            _ => None,
        },
        files: files.as_deref(),
    })
}

// The desktop's clipboard as the Service reads and sets it.
struct Shared {
    selection: Arc<dyn Selection>,
    // The text of the last set and its marks: a clipboard manager that takes the text over may drop them.
    put: Option<(Vec<u8>, Origin, bool)>,
}

impl Pasteboard for Shared {
    fn change_count(&mut self) -> Result<i64, RpcError> {
        self.selection.changes().map(|changes| changes as i64)
    }

    fn contents(&mut self) -> Result<Contents, RpcError> {
        let copied = selection::read(&*self.selection, Instant::now() + READ_WAIT)?;
        let mut contents = Contents {
            origin: match copied.mark {
                None => Origin::Guest,
                Some(Mark::Host) => Origin::Host,
                Some(Mark::Mac) => Origin::Mac,
            },
            concealed: copied.concealed,
            text: copied.text.map(|text| match text {
                selection::Text::Bytes(bytes) => Text::Bytes(bytes),
                selection::Text::TooLarge(bytes) => Text::TooLarge(bytes),
            }),
            image: copied.picture.map(|picture| match picture {
                selection::picture::Picture::Pixels {
                    width,
                    height,
                    bgra,
                } => Picture::Pixels {
                    width,
                    height,
                    bgra,
                },
                selection::picture::Picture::TooLarge { width, height } => {
                    Picture::TooLarge { width, height }
                }
            }),
            files: copied.files.map(|files| {
                carried(
                    files
                        .into_iter()
                        .map(|path| PathBuf::from(std::ffi::OsString::from_vec(path)))
                        .collect(),
                )
            }),
        };
        if let (Some((text, origin, concealed)), Some(Text::Bytes(read))) =
            (&self.put, &contents.text)
            && text == read
        {
            contents.origin = *origin;
            contents.concealed |= concealed;
        }
        Ok(contents)
    }

    fn put(&mut self, put: &Put<'_>) -> Result<i64, RpcError> {
        self.put = None;
        let files: Option<Vec<&[u8]>> = put
            .files
            .map(|files| files.iter().map(|path| path.as_bytes()).collect());
        for path in put.files.into_iter().flatten() {
            fs::symlink_metadata(path).map_err(|error| {
                RpcError::system(&format!("{path:?} is not in the guest"), &error)
            })?;
        }
        let taken = self.selection.offer(selection::offer(&Given {
            mark: match put.origin {
                Origin::Guest => None,
                Origin::Host => Some(Mark::Host),
                Origin::Mac => Some(Mark::Mac),
            },
            concealed: put.concealed,
            text: put.text,
            png: put.png,
            pixels: put
                .image
                .map(|image| (image.width, image.height, image.bgra)),
            files: files.as_deref(),
        })?)?;
        self.put = put
            .text
            .map(|text| (text.to_vec(), put.origin, put.concealed));
        Ok(taken as i64)
    }
}

// Files and folders. A link or a special file is left out beside them, and alone it stays, for the walk to refuse.
fn carried(paths: Vec<PathBuf>) -> Vec<PathBuf> {
    let (carried, other): (Vec<PathBuf>, Vec<PathBuf>) =
        paths.into_iter().partition(|path| !is_other(path));
    if carried.is_empty() { other } else { carried }
}

#[cfg(test)]
mod tests;
