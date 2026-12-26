// The files of the account signed in at the screen, as a paired phone or tablet browses, reads and writes them
// (ADR-0276), and as the Mac opens its files with Windows' apps (ADR-0283). Nothing here reaches past the account's
// home folder, or does what the account itself may not.
use std::fs::File;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::files::MAX_CHUNK;
use crate::protocol::RpcError;

#[cfg(unix)]
#[path = "home/unix.rs"]
mod system;
#[cfg(windows)]
#[path = "home/windows.rs"]
mod system;

use system::Home;

pub const MAX_ITEMS: usize = 200;
const MAX_NAME: usize = 255;
const MAX_PATH: usize = 4096;
// "name 2.txt" to "name 1000.txt".
const MAX_NUMBER: usize = 1000;
// A part whose upload ended without a word, as when the guest or the Mac was turned off.
const PART: &str = ".osmates-upload-";
const PART_AGE: std::time::Duration = std::time::Duration::from_secs(24 * 60 * 60);

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum Folder {
    Downloads,
    Desktop,
    Documents,
    Home,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Place {
    // The account the host found at the screen.
    pub user: String,
    pub folder: Folder,
    // From the folder, with `/` between names in every guest.
    pub path: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ListParams {
    pub place: Place,
    pub limit: usize,
    // The last item of the page before.
    pub after: Option<After>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct After {
    pub folder: bool,
    pub name: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ReadParams {
    pub place: Place,
    pub offset: u64,
    pub length: usize,
    // The version the first chunk came from.
    pub version: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WriteParams {
    // The folder the file goes into.
    pub place: Place,
    pub upload: String,
    pub offset: u64,
    // The upload's first chunk makes the part.
    pub begins: bool,
    // The bytes still to come, where the client said so.
    pub size: Option<u64>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FinishParams {
    pub place: Place,
    pub upload: String,
    pub name: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct DiscardParams {
    pub place: Place,
    pub upload: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FolderParams {
    pub place: Place,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RemoveParams {
    pub place: Place,
    // The only content it removes.
    pub version: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ReplaceParams {
    // The file, whose folder has the upload's part.
    pub place: Place,
    pub upload: String,
    // The only content it replaces.
    pub version: String,
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Folder,
    File,
    // One that leads out of the home folder or nowhere. Any other is what it leads to.
    Link,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    pub name: String,
    pub kind: Kind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub size: Option<u64>,
    // Milliseconds since 1970.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modified: Option<i64>,
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct List {
    pub items: Vec<Entry>,
    pub more: bool,
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Read {
    pub size: u64,
    // Changes with the file, and stands for its content in the host's ETag.
    pub version: String,
}

// Why nothing was done, in a word the host has a problem code for.
#[derive(Debug, Clone, Copy, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum Refusal {
    NotSignedIn,
    NoSuchFile,
    OutsideHome,
    NoSpace,
    Denied,
    BadName,
    // The file isn't the one the read began with.
    Changed,
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(untagged)]
pub enum Outcome<T> {
    Refused { refused: Refusal },
    Done(T),
}

#[derive(Debug)]
enum Failure {
    Refused(Refusal),
    Error(RpcError),
}

impl From<Refusal> for Failure {
    fn from(refusal: Refusal) -> Self {
        Failure::Refused(refusal)
    }
}

// The error names no file: it can reach the host's log.
impl From<std::io::Error> for Failure {
    fn from(error: std::io::Error) -> Self {
        use std::io::ErrorKind;
        match error.kind() {
            ErrorKind::NotFound | ErrorKind::NotADirectory | ErrorKind::IsADirectory => {
                Refusal::NoSuchFile.into()
            }
            ErrorKind::PermissionDenied | ErrorKind::ReadOnlyFilesystem => Refusal::Denied.into(),
            ErrorKind::StorageFull | ErrorKind::QuotaExceeded | ErrorKind::FileTooLarge => {
                Refusal::NoSpace.into()
            }
            ErrorKind::InvalidFilename => Refusal::BadName.into(),
            _ if system::is_loop(&error) => Refusal::OutsideHome.into(),
            _ => Failure::Error(RpcError::system("cannot use the home folder", &error)),
        }
    }
}

fn outcome<T>(result: Result<T, Failure>) -> Result<Outcome<T>, RpcError> {
    match result {
        Ok(value) => Ok(Outcome::Done(value)),
        Err(Failure::Refused(refused)) => Ok(Outcome::Refused { refused }),
        Err(Failure::Error(error)) => Err(error),
    }
}

pub fn list(params: ListParams) -> Result<Outcome<List>, RpcError> {
    if !(1..=MAX_ITEMS).contains(&params.limit) {
        return Err(RpcError::invalid_params(format!(
            "limit must be 1 to {MAX_ITEMS}"
        )));
    }
    outcome(listed(&params))
}

fn listed(params: &ListParams) -> Result<List, Failure> {
    let home = Home::open(&params.place.user)?;
    let folder = resolve(&home, &params.place)?;
    Ok(page(
        home.list(&folder)?,
        params.after.as_ref(),
        params.limit,
    ))
}

// The chunk's bytes go with the answer.
pub fn read(params: ReadParams) -> Result<(Outcome<Read>, Vec<u8>), RpcError> {
    if params.length > MAX_CHUNK {
        return Err(RpcError::invalid_params(format!(
            "length must be at most {MAX_CHUNK}"
        )));
    }
    match chunk(&params) {
        Ok((read, data)) => Ok((Outcome::Done(read), data)),
        Err(failure) => Ok((outcome(Err(failure))?, Vec::new())),
    }
}

fn chunk(params: &ReadParams) -> Result<(Read, Vec<u8>), Failure> {
    let home = Home::open(&params.place.user)?;
    let (file, read) = home.file(&resolve(&home, &params.place)?)?;
    if params
        .version
        .as_ref()
        .is_some_and(|known| *known != read.version)
    {
        return Err(Refusal::Changed.into());
    }
    let left = read.size.saturating_sub(params.offset);
    let mut data = vec![
        0u8;
        params
            .length
            .min(usize::try_from(left).unwrap_or(usize::MAX))
    ];
    let mut filled = 0;
    while filled < data.len() {
        match crate::files::read_at_again(&file, &mut data[filled..], params.offset + filled as u64)
        {
            Ok(0) => break,
            Ok(count) => filled += count,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error.into()),
        }
    }
    // Cut shorter by its program meanwhile.
    if filled < data.len() {
        return Err(Refusal::Changed.into());
    }
    Ok((read, data))
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Written {}

pub fn write(params: WriteParams, data: &[u8]) -> Result<Outcome<Written>, RpcError> {
    if data.len() > MAX_CHUNK {
        return Err(RpcError::invalid_params(format!(
            "data must be at most {MAX_CHUNK} bytes"
        )));
    }
    let part = part_name(&params.upload)?;
    outcome(written(&params, &part, data).map(|()| Written {}))
}

fn written(params: &WriteParams, part: &str, data: &[u8]) -> Result<(), Failure> {
    let home = Home::open(&params.place.user)?;
    let folder = home.folder(&resolve(&home, &params.place)?)?;
    let file = if params.begins {
        folder.sweep(PART, PART_AGE);
        if params.size.is_some_and(|size| size > folder.available()) {
            return Err(Refusal::NoSpace.into());
        }
        folder.create(part)?
    } else {
        folder.open(part)?
    };
    Ok(crate::files::write_all_at(&file, data, params.offset)?)
}

pub fn finish(params: FinishParams) -> Result<Outcome<Entry>, RpcError> {
    let part = part_name(&params.upload)?;
    outcome(finished(&params, &part))
}

fn finished(params: &FinishParams, part: &str) -> Result<Entry, Failure> {
    if !is_name(&params.name) || !system::is_name(&params.name) {
        return Err(Refusal::BadName.into());
    }
    let home = Home::open(&params.place.user)?;
    let folder = home.folder(&resolve(&home, &params.place)?)?;
    let (size, modified) = folder.settle(part)?;
    for number in 1..=MAX_NUMBER {
        let name = numbered(&params.name, number);
        if folder.publish(part, &name)? {
            return Ok(Entry {
                name,
                kind: Kind::File,
                size: Some(size),
                modified: Some(modified),
            });
        }
    }
    Err(Refusal::Denied.into())
}

pub fn discard(params: DiscardParams) -> Result<Outcome<Written>, RpcError> {
    let part = part_name(&params.upload)?;
    let removed = Home::open(&params.place.user).and_then(|home| {
        let folder = home.folder(&resolve(&home, &params.place)?)?;
        folder.remove(&part)
    });
    outcome(match removed {
        Err(Failure::Refused(Refusal::NoSuchFile)) => Ok(Written {}),
        other => other.map(|()| Written {}),
    })
}

#[cfg(not(windows))]
fn windows_only() -> RpcError {
    RpcError::unavailable("only a Windows guest keeps files the Mac opened in its apps")
}

// The folder, made in one that is there; one that is there already stays as it is.
pub fn folder(params: FolderParams) -> Result<Outcome<Written>, RpcError> {
    #[cfg(windows)]
    {
        outcome(made(&params.place).map(|()| Written {}))
    }
    #[cfg(not(windows))]
    {
        let _ = params.place;
        Err(windows_only())
    }
}

#[cfg(windows)]
fn made(place: &Place) -> Result<(), Failure> {
    let (parent, name) = parent(place);
    if !is_name(&name) || !system::is_name(&name) {
        return Err(Refusal::BadName.into());
    }
    let home = Home::open(&place.user)?;
    let path = resolve(&home, &parent)?.join(name);
    match std::fs::create_dir(&path) {
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
            // A link there leads where `resolve` says.
            home.folder(&resolve(&home, place)?).map(|_| ())
        }
        made => Ok(made?),
    }
}

// The folder a place is in, and its name there.
#[cfg(any(windows, test))]
fn parent(place: &Place) -> (Place, String) {
    let path = place.path.trim_end_matches('/');
    let (folder, name) = path.rsplit_once('/').unwrap_or(("", path));
    let parent = Place {
        path: folder.to_string(),
        ..place.clone()
    };
    (parent, name.to_string())
}

pub fn remove(params: RemoveParams) -> Result<Outcome<Written>, RpcError> {
    #[cfg(windows)]
    {
        outcome(removed(&params).map(|()| Written {}))
    }
    #[cfg(not(windows))]
    {
        let _ = (params.place, params.version);
        Err(windows_only())
    }
}

#[cfg(windows)]
fn removed(params: &RemoveParams) -> Result<(), Failure> {
    let home = Home::open(&params.place.user)?;
    let path = resolve(&home, &params.place)?;
    let (file, read) = home.file(&path)?;
    if read.version != params.version {
        return Err(Refusal::Changed.into());
    }
    drop(file);
    Ok(std::fs::remove_file(path)?)
}

// The upload's part takes the file's place, and the answer is the file's new version.
pub fn replace(params: ReplaceParams) -> Result<Outcome<Read>, RpcError> {
    let part = part_name(&params.upload)?;
    #[cfg(windows)]
    {
        outcome(replaced(&params, &part))
    }
    #[cfg(not(windows))]
    {
        let _ = (params.place, params.version, part);
        Err(windows_only())
    }
}

#[cfg(windows)]
fn replaced(params: &ReplaceParams, part: &str) -> Result<Read, Failure> {
    let home = Home::open(&params.place.user)?;
    let path = resolve(&home, &params.place)?;
    let (above, _) = parent(&params.place);
    let folder = home.folder(&resolve(&home, &above)?)?;
    folder.settle(part)?;
    let (file, read) = home.file(&path)?;
    if read.version != params.version {
        return Err(Refusal::Changed.into());
    }
    drop(file);
    folder.replace(part, &path)?;
    Ok(home.file(&path)?.1)
}

// The path Windows' shell takes for a file of the home folder, which `resolve` found inside it.
#[cfg(windows)]
pub fn shell_path(place: &Place) -> Result<String, RpcError> {
    let path = || {
        let home = Home::open(&place.user)?;
        home.file(&resolve(&home, place)?)?;
        let mut path = home.base(place.folder)?;
        path.extend(place.path.split('/').filter(|name| !name.is_empty()));
        Ok(path.to_string_lossy().into_owned())
    };
    path().map_err(|failure| match failure {
        Failure::Refused(refusal) => {
            RpcError::failed(format!("the file cannot be opened: {refusal:?}"))
        }
        Failure::Error(error) => error,
    })
}

fn part_name(upload: &str) -> Result<String, RpcError> {
    if upload.len() != 32 || !upload.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(RpcError::invalid_params("upload must be 32 hex digits"));
    }
    Ok(format!("{PART}{upload}"))
}

fn is_name(name: &str) -> bool {
    (1..=MAX_NAME).contains(&name.len())
        && name != "."
        && name != ".."
        && !name.contains(['/', '\0'])
}

// Where the place leads once every link is followed, which has to be in the home folder.
fn resolve(home: &Home, place: &Place) -> Result<PathBuf, Failure> {
    if place.path.len() > MAX_PATH {
        return Err(Refusal::NoSuchFile.into());
    }
    let mut path = home.base(place.folder)?;
    for name in place.path.split('/').filter(|name| !name.is_empty()) {
        if name.contains('\0') || !system::is_component(name) {
            return Err(Refusal::NoSuchFile.into());
        }
        path.push(name);
    }
    let path = std::fs::canonicalize(path)?;
    if !path.starts_with(home.root()) {
        return Err(Refusal::OutsideHome.into());
    }
    Ok(path)
}

// What a link leads to, for the list. The size and the date are the target's.
fn target(root: &Path, link: &Path) -> Option<(Kind, std::fs::Metadata)> {
    let path = std::fs::canonicalize(link)
        .ok()
        .filter(|path| path.starts_with(root))?;
    let metadata = std::fs::metadata(path).ok()?;
    let kind = if metadata.is_dir() {
        Kind::Folder
    } else if metadata.is_file() {
        Kind::File
    } else {
        return None;
    };
    Some((kind, metadata))
}

fn milliseconds(metadata: &std::fs::Metadata) -> Option<i64> {
    let modified = metadata.modified().ok()?;
    Some(match modified.duration_since(std::time::UNIX_EPOCH) {
        Ok(since) => since.as_millis() as i64,
        Err(before) => -(before.duration().as_millis() as i64),
    })
}

// Folders first, then by name whatever its case. The name itself settles what is left, so a page always knows where to
// go on.
fn key(is_folder: bool, name: &str) -> (bool, String, &str) {
    (!is_folder, name.to_lowercase(), name)
}

fn page(mut entries: Vec<Entry>, after: Option<&After>, limit: usize) -> List {
    if let Some(after) = after {
        let last = key(after.folder, &after.name);
        entries.retain(|entry| key(entry.kind == Kind::Folder, &entry.name) > last);
    }
    entries.sort_by_cached_key(|entry| {
        let (kind, lower, name) = key(entry.kind == Kind::Folder, &entry.name);
        (kind, lower, name.to_string())
    });
    let more = entries.len() > limit;
    entries.truncate(limit);
    List {
        items: entries,
        more,
    }
}

// The number goes before the extension, and the name stays within what a file system takes.
fn numbered(name: &str, number: usize) -> String {
    if number == 1 {
        return name.to_string();
    }
    let (stem, extension) = match name.rfind('.') {
        Some(index) if index > 0 && index + 1 < name.len() => name.split_at(index),
        _ => (name, ""),
    };
    let suffix = format!(" {number}{extension}");
    let mut end = stem.len().min(MAX_NAME.saturating_sub(suffix.len()));
    while !stem.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}{suffix}", &stem[..end])
}

// A regular file and what the host has to know of it.
type Opened = (File, Read);

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(name: &str, kind: Kind) -> Entry {
        Entry {
            name: name.to_string(),
            kind,
            size: None,
            modified: None,
        }
    }

    #[test]
    fn pages_go_on_after_the_last_item() {
        let all = || {
            vec![
                entry("b.txt", Kind::File),
                entry("Zoo", Kind::Folder),
                entry("B.txt", Kind::File),
                entry("away", Kind::Link),
                entry("attic", Kind::Folder),
            ]
        };
        let mut names = Vec::new();
        let mut after = None;
        loop {
            let list = page(all(), after.as_ref(), 2);
            let last = list.items.last().unwrap();
            after = Some(After {
                folder: last.kind == Kind::Folder,
                name: last.name.clone(),
            });
            names.extend(list.items.into_iter().map(|item| item.name));
            if !list.more {
                break;
            }
        }
        assert_eq!(names, ["attic", "Zoo", "away", "B.txt", "b.txt"]);
    }

    #[test]
    fn a_number_goes_before_the_extension() {
        assert_eq!(numbered("report.pdf", 1), "report.pdf");
        assert_eq!(numbered("report.pdf", 2), "report 2.pdf");
        assert_eq!(numbered("Makefile", 3), "Makefile 3");
        assert_eq!(numbered(".profile", 2), ".profile 2");
        let long = format!("{}.txt", "é".repeat(125));
        let name = numbered(&long, 1000);
        assert!(name.len() <= MAX_NAME && name.ends_with(" 1000.txt"));
    }

    #[test]
    fn a_place_is_in_the_folder_above_it() {
        let place = |path: &str| Place {
            user: "me".into(),
            folder: Folder::Home,
            path: path.into(),
        };
        let above = |path: &str| {
            let (parent, name) = parent(&place(path));
            (parent.path, name)
        };
        assert_eq!(above("a/b/c.txt"), ("a/b".into(), "c.txt".into()));
        assert_eq!(above("Opened/"), (String::new(), "Opened".into()));
        assert_eq!(above(""), (String::new(), String::new()));
        assert!(!is_name(&above("").1) && !is_name(&above("a/..").1));
    }

    #[cfg(not(windows))]
    #[test]
    fn only_windows_keeps_files_the_mac_opened() {
        let place = Place {
            user: "me".into(),
            folder: Folder::Home,
            path: "a".into(),
        };
        let upload = "0123456789abcdef0123456789abcdef".to_string();
        let version = "1".to_string();
        let codes = [
            folder(FolderParams {
                place: place.clone(),
            })
            .unwrap_err()
            .code,
            remove(RemoveParams {
                place: place.clone(),
                version: version.clone(),
            })
            .unwrap_err()
            .code,
            replace(ReplaceParams {
                place,
                upload,
                version,
            })
            .unwrap_err()
            .code,
        ];
        assert_eq!(codes, [RpcError::UNAVAILABLE; 3]);
    }

    #[test]
    fn an_upload_is_named_by_hex_digits_alone() {
        assert!(part_name("0123456789abcdef0123456789abcdef").is_ok());
        assert!(part_name("../../../../../../../etc/passwd1").is_err());
        assert!(part_name("").is_err());
    }
}
