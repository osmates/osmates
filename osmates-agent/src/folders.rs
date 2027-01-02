// Any folder of the guest, as root or SYSTEM sees it: what the host lists, makes, moves and removes for a program that
// works in the machine.
use std::fs::Metadata;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::files::{Kind, check, milliseconds};
use crate::protocol::{MAX_MESSAGE, RpcError};

const MAX_DEPTH: usize = 8;
const MAX_ITEMS: usize = 1000;
// What an entry takes in the answer beside its path.
const ENTRY_COST: usize = 256;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ListParams {
    pub path: String,
    // 1 is the folder alone.
    pub depth: usize,
    pub limit: usize,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MakeParams {
    pub path: String,
    // The folder's own; the parents it needs get the system's.
    pub mode: Option<u32>,
    // Of every folder made.
    pub owner: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RemoveParams {
    pub path: String,
    pub recursive: bool,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MoveParams {
    pub from: String,
    pub to: String,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Entry {
    // From the folder listed, with `/` between names in every guest; empty for the path described.
    pub path: String,
    pub kind: Kind,
    pub size: u64,
    // The permission bits. Windows has neither these nor the ids.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mode: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub owner: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub group: Option<u32>,
    // Milliseconds since 1970.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub modified: Option<i64>,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct List {
    pub items: Vec<Entry>,
    pub more: bool,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Done {}

// Why nothing was done, in a word the host knows.
#[derive(Debug, Clone, Copy, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum Refusal {
    NoSuchFile,
    Denied,
    NotAFolder,
    IsAFolder,
    NotEmpty,
    NoSpace,
    BadName,
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(untagged)]
pub enum Outcome<T> {
    Refused { refused: Refusal },
    Done(T),
}

enum Failure {
    Refused(Refusal),
    System(std::io::Error),
    Error(RpcError),
}

impl From<Refusal> for Failure {
    fn from(refusal: Refusal) -> Self {
        Failure::Refused(refusal)
    }
}

impl From<std::io::Error> for Failure {
    fn from(error: std::io::Error) -> Self {
        Failure::Refused(match error.kind() {
            ErrorKind::NotFound => Refusal::NoSuchFile,
            ErrorKind::PermissionDenied | ErrorKind::ReadOnlyFilesystem => Refusal::Denied,
            ErrorKind::NotADirectory => Refusal::NotAFolder,
            ErrorKind::IsADirectory => Refusal::IsAFolder,
            ErrorKind::DirectoryNotEmpty => Refusal::NotEmpty,
            ErrorKind::StorageFull | ErrorKind::QuotaExceeded => Refusal::NoSpace,
            ErrorKind::InvalidFilename => Refusal::BadName,
            _ => return Failure::System(error),
        })
    }
}

fn outcome<T>(
    result: Result<T, Failure>,
    action: &str,
    path: &str,
) -> Result<Outcome<T>, RpcError> {
    match result {
        Ok(value) => Ok(Outcome::Done(value)),
        Err(Failure::Refused(refused)) => Ok(Outcome::Refused { refused }),
        Err(Failure::System(error)) => {
            Err(RpcError::system(&format!("cannot {action} {path}"), &error))
        }
        Err(Failure::Error(error)) => Err(error),
    }
}

pub fn list(params: ListParams) -> Result<Outcome<List>, RpcError> {
    check(&params.path)?;
    if !(1..=MAX_DEPTH).contains(&params.depth) || !(1..=MAX_ITEMS).contains(&params.limit) {
        return Err(RpcError::invalid_params(format!(
            "depth must be 1 to {MAX_DEPTH} and limit 1 to {MAX_ITEMS}"
        )));
    }
    let mut listing = Listing {
        list: List {
            items: Vec::new(),
            more: false,
        },
        limit: params.limit,
        room: MAX_MESSAGE * 3 / 4,
    };
    let listed = listing.add(Path::new(&params.path), "", params.depth);
    outcome(listed.map(|()| listing.list), "list", &params.path)
}

struct Listing {
    list: List,
    limit: usize,
    // Bytes of the answer left.
    room: usize,
}

impl Listing {
    // By name, each folder's entries after it. A link is an entry, never a way into another folder.
    fn add(&mut self, folder: &Path, above: &str, depth: usize) -> Result<(), Failure> {
        let mut names = Vec::new();
        for item in std::fs::read_dir(folder)? {
            // One that isn't Unicode has no path the host can name.
            if let Ok(name) = item?.file_name().into_string() {
                names.push(name);
            }
        }
        names.sort_unstable();
        for name in names {
            let path = folder.join(&name);
            // Gone since the folder was read.
            let Ok(metadata) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            let below = format!("{above}{name}");
            // At most six bytes for each of the path's, as JSON writes a control character.
            let cost =
                ENTRY_COST + serde_json::to_string(&below).map_or(below.len() * 6, |t| t.len());
            if self.list.items.len() == self.limit || cost > self.room {
                self.list.more = true;
                return Ok(());
            }
            self.room -= cost;
            self.list.items.push(entry(below.clone(), &metadata));
            if depth > 1 && metadata.is_dir() {
                // One gone or closed since leaves the rest of the list.
                let _ = self.add(&path, &format!("{below}/"), depth - 1);
                if self.list.more {
                    return Ok(());
                }
            }
        }
        Ok(())
    }
}

fn entry(path: String, metadata: &Metadata) -> Entry {
    #[cfg(unix)]
    let (mode, owner, group) = {
        use std::os::unix::fs::MetadataExt;
        (
            Some(metadata.mode() & 0o7777),
            Some(metadata.uid()),
            Some(metadata.gid()),
        )
    };
    #[cfg(windows)]
    let (mode, owner, group) = (None, None, None);
    Entry {
        path,
        kind: Kind::of(metadata),
        size: metadata.len(),
        mode,
        owner,
        group,
        modified: milliseconds(metadata),
    }
}

// Follows symbolic links, as `file/stat` does, so only one that leads nowhere is described as a link.
pub fn describe(params: crate::files::PathParams) -> Result<Outcome<Entry>, RpcError> {
    check(&params.path)?;
    let path = Path::new(&params.path);
    let metadata = std::fs::metadata(path).or_else(|error| {
        std::fs::symlink_metadata(path)
            .ok()
            .filter(Metadata::is_symlink)
            .ok_or(error)
    });
    outcome(
        metadata
            .map(|metadata| entry(String::new(), &metadata))
            .map_err(Failure::from),
        "read",
        &params.path,
    )
}

pub fn make(params: MakeParams) -> Result<Outcome<Done>, RpcError> {
    check(&params.path)?;
    if params.mode.is_some_and(|mode| mode > 0o7777) {
        return Err(RpcError::invalid_params("mode must be at most 0o7777"));
    }
    outcome(made(&params).map(|()| Done {}), "make", &params.path)
}

fn made(params: &MakeParams) -> Result<(), Failure> {
    let path = Path::new(&params.path);
    let owner = owner(params.owner.as_deref())?;
    let mut missing = Vec::new();
    for folder in path.ancestors() {
        match std::fs::metadata(folder) {
            Ok(metadata) if metadata.is_dir() => break,
            Ok(_) => return Err(Refusal::NotAFolder.into()),
            Err(error) if error.kind() == ErrorKind::NotFound => missing.push(folder),
            Err(error) => return Err(error.into()),
        }
    }
    for folder in missing.into_iter().rev() {
        match std::fs::create_dir(folder) {
            Ok(()) => settle(folder, params.mode.filter(|_| folder == path), owner)?,
            // Made meanwhile, or a link that leads nowhere.
            Err(error) if error.kind() == ErrorKind::AlreadyExists => {
                if !folder.is_dir() {
                    return Err(Refusal::NotAFolder.into());
                }
            }
            Err(error) => return Err(error.into()),
        }
    }
    Ok(())
}

#[cfg(unix)]
type Owner = (libc::uid_t, libc::gid_t);
#[cfg(windows)]
type Owner = ();

#[cfg(unix)]
fn owner(name: Option<&str>) -> Result<Option<Owner>, Failure> {
    let Some(name) = name else { return Ok(None) };
    let account = crate::files::owner(name).map_err(Failure::Error)?;
    Ok(Some((account.uid, account.gid)))
}

#[cfg(windows)]
fn owner(name: Option<&str>) -> Result<Option<Owner>, Failure> {
    if name.is_some() {
        return Err(Failure::Error(RpcError::invalid_params(
            "folders in Windows guests have no POSIX owner",
        )));
    }
    Ok(None)
}

// The folder just made, not what someone who may write beside it put in its place.
#[cfg(unix)]
fn settle(folder: &Path, mode: Option<u32>, owner: Option<Owner>) -> Result<(), Failure> {
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt, fchown};
    if mode.is_none() && owner.is_none() {
        return Ok(());
    }
    let folder = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(folder)?;
    if let Some((uid, gid)) = owner {
        fchown(&folder, Some(uid), Some(gid))?;
    }
    if let Some(mode) = mode {
        folder.set_permissions(std::fs::Permissions::from_mode(mode))?;
    }
    Ok(())
}

#[cfg(windows)]
fn settle(_: &Path, _: Option<u32>, _: Option<Owner>) -> Result<(), Failure> {
    Ok(())
}

pub fn remove(params: RemoveParams) -> Result<Outcome<Done>, RpcError> {
    check(&params.path)?;
    let removed = itself(&params.path)
        .ok_or(Failure::from(Refusal::Denied))
        .and_then(|path| removed(&path, params.recursive));
    outcome(removed.map(|()| Done {}), "remove", &params.path)
}

// The path without what follows its last name, since a separator there would follow a link. None for the root and for
// a path that ends in `..`.
fn itself(path: &str) -> Option<PathBuf> {
    let path = Path::new(path);
    Some(path.parent()?.join(path.file_name()?))
}

// The standard library opens each folder below without following a link, so one put there meanwhile goes itself.
fn removed(path: &Path, recursive: bool) -> Result<(), Failure> {
    let metadata = std::fs::symlink_metadata(path)?;
    if metadata.is_dir() && recursive {
        std::fs::remove_dir_all(path)?;
    } else if metadata.is_dir() || is_folder_link(&metadata) {
        std::fs::remove_dir(path)?;
    } else {
        std::fs::remove_file(path)?;
    }
    Ok(())
}

// Windows removes a link to a folder as a folder.
#[cfg(windows)]
fn is_folder_link(metadata: &Metadata) -> bool {
    use std::os::windows::fs::FileTypeExt;
    metadata.file_type().is_symlink_dir()
}

#[cfg(unix)]
fn is_folder_link(_: &Metadata) -> bool {
    false
}

// A file there is replaced in one step.
pub fn rename(params: MoveParams) -> Result<Outcome<Done>, RpcError> {
    check(&params.from)?;
    check(&params.to)?;
    let moved = std::fs::rename(&params.from, &params.to).map_err(|error| {
        // Windows has no error of its own for a file moved onto a folder.
        if error.kind() == ErrorKind::PermissionDenied
            && Path::new(&params.to).is_dir()
            && !Path::new(&params.from).is_dir()
        {
            return Refusal::IsAFolder.into();
        }
        Failure::from(error)
    });
    outcome(moved.map(|()| Done {}), "move", &params.from)
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Scratch(PathBuf);

    impl Scratch {
        fn new(name: &str) -> Scratch {
            let root = std::env::temp_dir().join(format!(
                "osmates-agent-folders-{}-{name}",
                std::process::id()
            ));
            let _ = std::fs::remove_dir_all(&root);
            std::fs::create_dir_all(&root).unwrap();
            Scratch(root)
        }

        fn path(&self, below: &str) -> String {
            self.0.join(below).to_str().unwrap().to_string()
        }

        fn file(&self, below: &str, text: &str) -> String {
            let path = self.path(below);
            std::fs::write(&path, text).unwrap();
            path
        }

        fn folder(&self, below: &str) -> String {
            let path = self.path(below);
            std::fs::create_dir_all(&path).unwrap();
            path
        }

        fn list(&self, depth: usize, limit: usize) -> (Vec<String>, bool) {
            let outcome = list(ListParams {
                path: self.path(""),
                depth,
                limit,
            });
            let Outcome::Done(list) = outcome.unwrap() else {
                panic!("refused")
            };
            let paths = list.items.into_iter().map(|item| item.path).collect();
            (paths, list.more)
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn refused<T: std::fmt::Debug>(outcome: Result<Outcome<T>, RpcError>) -> Refusal {
        match outcome.unwrap() {
            Outcome::Refused { refused } => refused,
            Outcome::Done(value) => panic!("{value:?}"),
        }
    }

    fn remove_at(path: &str, recursive: bool) -> Result<Outcome<Done>, RpcError> {
        remove(RemoveParams {
            path: path.into(),
            recursive,
        })
    }

    fn make_at(path: &str, mode: Option<u32>) -> Result<Outcome<Done>, RpcError> {
        make(MakeParams {
            path: path.into(),
            mode,
            owner: None,
        })
    }

    fn rename_to(from: &str, to: &str) -> Result<Outcome<Done>, RpcError> {
        rename(MoveParams {
            from: from.into(),
            to: to.into(),
        })
    }

    const DONE: Outcome<Done> = Outcome::Done(Done {});

    #[test]
    fn a_list_goes_as_deep_and_as_far_as_asked() {
        let scratch = Scratch::new("list");
        scratch.folder("b/c");
        scratch.file("a", "one");
        scratch.file("b/c/d", "two");
        scratch.file("z", "");
        assert_eq!(
            scratch.list(1, 10),
            (vec!["a".into(), "b".into(), "z".into()], false)
        );
        let all = ["a", "b", "b/c", "b/c/d", "z"].map(String::from);
        assert_eq!(scratch.list(3, 5), (all.to_vec(), false));
        assert_eq!(scratch.list(3, 4), (all[..4].to_vec(), true));
        assert_eq!(scratch.list(2, 10).0, ["a", "b", "b/c", "z"]);
    }

    #[test]
    fn a_list_fits_its_answer() {
        let scratch = Scratch::new("fits");
        for number in 0..MAX_ITEMS {
            scratch.file(&format!("{}{number:04}", "\u{1}".repeat(200)), "");
        }
        let outcome = list(ListParams {
            path: scratch.path(""),
            depth: 1,
            limit: MAX_ITEMS,
        })
        .unwrap();
        assert!(serde_json::to_vec(&outcome).unwrap().len() < MAX_MESSAGE);
        let Outcome::Done(list) = outcome else {
            panic!("refused")
        };
        assert!(list.more && !list.items.is_empty());
    }

    #[test]
    fn limits_and_relative_paths_are_invalid() {
        let scratch = Scratch::new("invalid");
        for (depth, limit) in [(0, 1), (9, 1), (1, 0), (1, 1001)] {
            let path = scratch.path("");
            let error = list(ListParams { path, depth, limit }).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS);
        }
        for error in [
            remove_at("a", true).unwrap_err(),
            make_at("a", None).unwrap_err(),
            rename_to(&scratch.path("a"), "a").unwrap_err(),
            make_at(&scratch.path("a"), Some(0o10000)).unwrap_err(),
        ] {
            assert_eq!(error.code, RpcError::INVALID_PARAMS);
        }
    }

    #[test]
    fn a_folder_is_made_with_its_parents() {
        let scratch = Scratch::new("make");
        let path = scratch.path("a/b/c");
        assert_eq!(make_at(&path, None).unwrap(), DONE);
        assert_eq!(make_at(&path, None).unwrap(), DONE);
        assert!(Path::new(&path).is_dir());
        let file = scratch.file("file", "");
        assert_eq!(refused(make_at(&file, None)), Refusal::NotAFolder);
        assert_eq!(
            refused(make_at(&scratch.path("file/below"), None)),
            Refusal::NotAFolder
        );
    }

    #[test]
    fn a_folder_with_something_in_it_goes_only_when_told() {
        let scratch = Scratch::new("remove");
        let folder = scratch.folder("a/b");
        let file = scratch.file("a/b/c", "");
        assert_eq!(refused(remove_at(&folder, false)), Refusal::NotEmpty);
        assert_eq!(remove_at(&file, false).unwrap(), DONE);
        assert_eq!(remove_at(&folder, false).unwrap(), DONE);
        scratch.folder("a/b");
        assert_eq!(remove_at(&scratch.path("a"), true).unwrap(), DONE);
        assert_eq!(refused(remove_at(&folder, true)), Refusal::NoSuchFile);
        assert_eq!(scratch.list(1, 10).0, Vec::<String>::new());
    }

    #[test]
    fn a_file_is_replaced_and_a_folder_is_not() {
        let scratch = Scratch::new("move");
        let (from, to) = (scratch.file("from", "new"), scratch.file("to", "old"));
        assert_eq!(rename_to(&from, &to).unwrap(), DONE);
        assert_eq!(std::fs::read(&to).unwrap(), b"new");
        assert_eq!(refused(rename_to(&from, &to)), Refusal::NoSuchFile);
        let folder = scratch.folder("folder");
        assert_eq!(refused(rename_to(&to, &folder)), Refusal::IsAFolder);
        assert!(Path::new(&to).is_file());
    }

    #[cfg(unix)]
    #[test]
    fn the_root_stays() {
        for path in ["/", "//", "/.", "/tmp/.."] {
            assert_eq!(itself(path), None, "{path}");
        }
        assert_eq!(refused(remove_at("/", true)), Refusal::Denied);
    }

    #[cfg(unix)]
    #[test]
    fn a_link_goes_itself_and_leads_no_list_away() {
        use std::os::unix::fs::symlink;
        let scratch = Scratch::new("links");
        let kept = scratch.file("kept", "here");
        scratch.folder("elsewhere");
        scratch.file("elsewhere/inside", "");
        scratch.folder("tree");
        let link = scratch.path("tree/link");
        symlink(scratch.path("elsewhere"), &link).unwrap();
        assert_eq!(
            scratch.list(3, 10).0,
            ["elsewhere", "elsewhere/inside", "kept", "tree", "tree/link"]
        );
        let described = describe(crate::files::PathParams { path: link.clone() }).unwrap();
        assert!(matches!(
            described,
            Outcome::Done(Entry {
                kind: Kind::Directory,
                ..
            })
        ));
        assert_eq!(remove_at(&format!("{link}/"), true).unwrap(), DONE);
        symlink(scratch.path("elsewhere"), &link).unwrap();
        assert_eq!(remove_at(&scratch.path("tree"), true).unwrap(), DONE);
        assert!(Path::new(&scratch.path("elsewhere/inside")).exists());
        symlink(scratch.path("gone"), scratch.path("dangling")).unwrap();
        let path = scratch.path("dangling");
        assert!(matches!(
            describe(crate::files::PathParams { path }).unwrap(),
            Outcome::Done(Entry {
                kind: Kind::Symlink,
                ..
            })
        ));
        assert_eq!(std::fs::read(kept).unwrap(), b"here");
    }

    #[cfg(unix)]
    #[test]
    fn a_mode_is_the_folders_own() {
        let scratch = Scratch::new("mode");
        let path = scratch.path("open/shut");
        make_at(&path, Some(0o700)).unwrap();
        let mode = |path: &str| {
            let path = path.to_string();
            match describe(crate::files::PathParams { path }).unwrap() {
                Outcome::Done(entry) => entry.mode.unwrap(),
                Outcome::Refused { refused } => panic!("{refused:?}"),
            }
        };
        assert_eq!(mode(&path), 0o700);
        assert_ne!(mode(&scratch.path("open")), 0o700);
    }

    #[cfg(unix)]
    #[test]
    fn an_owner_nobody_has_makes_nothing() {
        let scratch = Scratch::new("owner");
        let path = scratch.path("a");
        let error = make(MakeParams {
            path: path.clone(),
            mode: None,
            owner: Some("nobody has this name".into()),
        })
        .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        assert!(!Path::new(&path).exists());
    }
}
