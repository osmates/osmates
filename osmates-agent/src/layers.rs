// A container image's layers, written in order to the disk of the machine that becomes its template (ADR-0303), by the
// image specification's rules for changesets: https://github.com/opencontainers/image-spec/blob/main/layer.md. It runs
// as root in a machine without a network, whose disk is the only thing it can write. Each layer's uncompressed bytes
// are checked against the image's config.

mod frames;
mod records;

use std::collections::HashSet;
use std::ffi::{CString, OsStr, OsString};
use std::fs::{self, File};
use std::io::{self, BufReader, Read};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, symlink};
use std::path::{Component, Path, PathBuf};

use serde::Deserialize;
use sha2::{Digest, Sha256};
use tar::EntryType;

use records::{Record, Records};

pub const LIST: &str = "layers.json";
const WHITEOUT: &[u8] = b".wh.";
const OPAQUE: &[u8] = b".wh..wh..opq";

// What osmatesd writes beside the layers.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct List {
    // Lowest first.
    layers: Vec<Layer>,
    // Where the image's programs start, which the image need not have.
    folder: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Layer {
    pub file: String,
    pub diff_id: String,
}

pub struct Opened {
    pub layer: Layer,
    pub file: File,
    pub size: u64,
}

pub struct Image {
    pub layers: Vec<Opened>,
    pub folder: Option<String>,
}

// Opened before the disk becomes the root, which hides the share.
pub fn open(share: &Path) -> io::Result<Image> {
    let list: List = serde_json::from_slice(&fs::read(share.join(LIST))?)?;
    let layers = list
        .layers
        .into_iter()
        .map(|layer| {
            if Path::new(&layer.file).components().count() != 1 {
                return Err(invalid(format!("{:?} is no layer's name", layer.file)));
            }
            let file = File::open(share.join(&layer.file))?;
            let size = file.metadata()?.len();
            Ok(Opened { layer, file, size })
        })
        .collect::<io::Result<_>>()?;
    Ok(Image {
        layers,
        folder: list.folder,
    })
}

// `progress` hears how many of the layers' stored bytes have been read.
pub fn unpack(root: &Path, image: Image, mut progress: impl FnMut(u64)) -> io::Result<()> {
    let mut folders = FolderTimes::default();
    let mut before = 0;
    for opened in image.layers {
        let (size, start) = (opened.size, before);
        let stored = Counted {
            inner: opened.file,
            read: 0,
            heard: |read| progress(start + read),
        };
        let mut content = Hashed {
            inner: decoder(BufReader::with_capacity(1 << 20, stored))?,
            digest: Sha256::new(),
        };
        apply(root, &mut content, &mut folders)
            .map_err(|error| about(&opened.layer.file, error))?;
        // The digest is of the whole stream, and a tar ends before its padding does.
        io::copy(&mut content, &mut io::sink())?;
        let digest = format!("sha256:{}", hex(&content.digest.finalize()));
        if digest != opened.layer.diff_id {
            return Err(invalid(format!(
                "layer {} holds {digest}, and the image names {}",
                opened.layer.file, opened.layer.diff_id
            )));
        }
        before += size;
    }
    folders.set()?;
    // As runc makes it at a container's start.
    if let Some(folder) = image.folder {
        let folder = inside(folder.as_bytes())?;
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o755)
            .create(root.join(&folder))
            .map_err(|error| about(&folder.display(), error))?;
    }
    Ok(())
}

fn decoder<'a>(mut stored: BufReader<impl Read + 'a>) -> io::Result<Box<dyn Read + 'a>> {
    use std::io::BufRead;
    let start = stored.fill_buf()?;
    if start.starts_with(&[0x1f, 0x8b]) {
        return Ok(Box::new(flate2::bufread::MultiGzDecoder::new(stored)));
    }
    if frames::starts(start) {
        return Ok(Box::new(frames::Frames::new(stored)));
    }
    Ok(Box::new(stored))
}

fn apply(root: &Path, content: &mut dyn Read, folders: &mut FolderTimes) -> io::Result<()> {
    let mut records = Records::new(content);
    // A whiteout hides what lower layers have, never what its own layer wrote, in whatever order they come.
    let mut written = HashSet::new();
    while let Some(record) = records.next()? {
        let name = inside(&record.name)?;
        let Some(base) = name.file_name().map(OsStr::to_owned) else {
            // The root's own entry carries its owner and mode.
            attributes(&record, root, folders)?;
            continue;
        };
        let parent = name.parent().unwrap_or(Path::new(""));
        if base.as_bytes() == OPAQUE {
            clear(root, parent, &written)?;
            continue;
        }
        if let Some(hidden) = base.as_bytes().strip_prefix(WHITEOUT) {
            let hidden = parent.join(inside(hidden)?);
            if !written.contains(&hidden) {
                if hidden != parent {
                    remove(&root.join(hidden))?;
                }
            } else if fs::symlink_metadata(root.join(&hidden)).is_ok_and(|found| found.is_dir()) {
                clear(root, &hidden, &written)?;
            }
            continue;
        }
        fs::create_dir_all(root.join(parent)).map_err(|error| about(&parent.display(), error))?;
        write(root, &name, &record, &mut records, folders)
            .map_err(|error| about(&name.display(), error))?;
        for ancestor in name.ancestors().take_while(|path| *path != Path::new("")) {
            written.insert(ancestor.to_path_buf());
        }
    }
    Ok(())
}

fn write(
    root: &Path,
    name: &Path,
    record: &Record,
    content: &mut impl Read,
    folders: &mut FolderTimes,
) -> io::Result<()> {
    let path = root.join(name);
    let kind = record.kind;
    let target = || {
        record
            .link
            .as_deref()
            .ok_or_else(|| invalid("a link without a target".into()))
    };
    let found = fs::symlink_metadata(&path).ok();
    if kind == EntryType::Directory && found.as_ref().is_some_and(|found| found.is_dir()) {
        return attributes(record, &path, folders);
    }
    if found.is_some() {
        remove(&path)?;
    }
    match kind {
        EntryType::Directory => fs::DirBuilder::new().mode(0o700).create(&path)?,
        EntryType::Regular | EntryType::Continuous => {
            let mut file = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path)?;
            io::copy(content, &mut file)?;
        }
        EntryType::Symlink => {
            symlink(OsStr::from_bytes(target()?), &path)?;
        }
        EntryType::Link => {
            // It shares its target's owner, mode and attributes.
            return fs::hard_link(root.join(inside(target()?)?), &path);
        }
        EntryType::Fifo => node(&path, libc::S_IFIFO, 0)?,
        EntryType::Char | EntryType::Block => {
            let (major, minor) = record.device;
            let format = if kind == EntryType::Char {
                libc::S_IFCHR
            } else {
                libc::S_IFBLK
            };
            node(&path, format, libc::makedev(major as _, minor as _))?;
        }
        _ => return Err(invalid(format!("an entry of type {kind:?}"))),
    }
    attributes(record, &path, folders)
}

// The owner first: a change of owner drops set-user-ID and file capabilities.
fn attributes(record: &Record, path: &Path, folders: &mut FolderTimes) -> io::Result<()> {
    let (owner, group) = (number(record.owner)?, number(record.group)?);
    let name = c_string(path)?;
    // SAFETY: the name is a string that outlives the calls.
    check(unsafe { libc::lchown(name.as_ptr(), owner, group) })?;
    if record.kind != EntryType::Symlink {
        // SAFETY: as above.
        check(unsafe { libc::chmod(name.as_ptr(), (record.mode & 0o7777) as libc::mode_t) })?;
    }
    for (key, value) in &record.extended {
        match set_attribute(&name, key, value) {
            // One for another system, such as `com.apple.provenance`.
            Err(error) if error.raw_os_error() == Some(libc::EOPNOTSUPP) => {}
            result => result?,
        }
    }
    if record.kind == EntryType::Directory {
        folders.0.push((path.to_path_buf(), record.modified));
        return Ok(());
    }
    set_modified(&name, record.modified)
}

// Set once every layer is written: each file written into a folder changes the folder's time.
#[derive(Default)]
struct FolderTimes(Vec<(PathBuf, (i64, i64))>);

impl FolderTimes {
    fn set(self) -> io::Result<()> {
        for (path, modified) in self.0 {
            // A later layer may have removed it, or put something else there.
            if fs::symlink_metadata(&path).is_ok_and(|found| found.is_dir()) {
                set_modified(&c_string(&path)?, modified)?;
            }
        }
        Ok(())
    }
}

fn clear(root: &Path, folder: &Path, written: &HashSet<PathBuf>) -> io::Result<()> {
    let children = match fs::read_dir(root.join(folder)) {
        Ok(children) => children,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error),
    };
    for child in children {
        let name = folder.join(child?.file_name());
        if !written.contains(&name) {
            remove(&root.join(name))?;
        } else if fs::symlink_metadata(root.join(&name))?.is_dir() {
            clear(root, &name, written)?;
        }
    }
    Ok(())
}

fn remove(path: &Path) -> io::Result<()> {
    let found = match fs::symlink_metadata(path) {
        Ok(found) => found,
        Err(error)
            if matches!(
                error.kind(),
                io::ErrorKind::NotFound | io::ErrorKind::NotADirectory
            ) =>
        {
            return Ok(());
        }
        Err(error) => return Err(error),
    };
    if found.is_dir() {
        fs::remove_dir_all(path)
    } else {
        fs::remove_file(path)
    }
}

// A name below the root, without `.` or a leading slash.
fn inside(name: &[u8]) -> io::Result<PathBuf> {
    let mut path = PathBuf::new();
    for component in Path::new(OsStr::from_bytes(name)).components() {
        match component {
            Component::Normal(part) => path.push(part),
            Component::CurDir | Component::RootDir => {}
            Component::ParentDir | Component::Prefix(_) => {
                let name = OsString::from_vec(name.to_vec());
                return Err(invalid(format!("the name {name:?} leaves the image")));
            }
        }
    }
    Ok(path)
}

// Seconds and nanoseconds of a pax time such as `1700000000.25`.
fn time(text: &str) -> Option<(i64, i64)> {
    let (seconds, fraction) = text.split_once('.').unwrap_or((text, ""));
    let digits: String = fraction
        .chars()
        .chain("000000000".chars())
        .take(9)
        .collect();
    Some((seconds.parse().ok()?, digits.parse().ok()?))
}

fn number(value: u64) -> io::Result<u32> {
    u32::try_from(value).map_err(|_| invalid(format!("the account number {value}")))
}

fn node(path: &Path, format: libc::mode_t, device: libc::dev_t) -> io::Result<()> {
    let name = c_string(path)?;
    // SAFETY: the name is a string that outlives the call.
    check(unsafe { libc::mknod(name.as_ptr(), format | 0o600, device) })
}

fn set_modified(name: &CString, (seconds, nanoseconds): (i64, i64)) -> io::Result<()> {
    let time = libc::timespec {
        tv_sec: seconds as _,
        tv_nsec: nanoseconds as _,
    };
    // SAFETY: the name and the two times outlive the call.
    check(unsafe {
        libc::utimensat(
            libc::AT_FDCWD,
            name.as_ptr(),
            [time, time].as_ptr(),
            libc::AT_SYMLINK_NOFOLLOW,
        )
    })
}

#[cfg(target_os = "linux")]
fn set_attribute(path: &CString, key: &[u8], value: &[u8]) -> io::Result<()> {
    let key = CString::new(key)?;
    // SAFETY: both strings and the value outlive the call.
    check(unsafe {
        libc::lsetxattr(
            path.as_ptr(),
            key.as_ptr(),
            value.as_ptr().cast(),
            value.len(),
            0,
        )
    })
}

#[cfg(not(target_os = "linux"))]
fn set_attribute(_path: &CString, _key: &[u8], _value: &[u8]) -> io::Result<()> {
    Ok(())
}

// An error in writing back is the image's, and a power off would hide it.
#[cfg(target_os = "linux")]
pub fn flush(root: &Path) -> io::Result<()> {
    use std::os::fd::AsRawFd;
    let folder = File::open(root)?;
    // SAFETY: the descriptor is open until the call returns.
    check(unsafe { libc::syncfs(folder.as_raw_fd()) })
}

struct Counted<R, F> {
    inner: R,
    read: u64,
    heard: F,
}

impl<R: Read, F: FnMut(u64)> Read for Counted<R, F> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let count = self.inner.read(buffer)?;
        self.read += count as u64;
        (self.heard)(self.read);
        Ok(count)
    }
}

struct Hashed<R> {
    inner: R,
    digest: Sha256,
}

impl<R: Read> Read for Hashed<R> {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let count = self.inner.read(buffer)?;
        self.digest.update(&buffer[..count]);
        Ok(count)
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn c_string(path: &Path) -> io::Result<CString> {
    Ok(CString::new(path.as_os_str().as_bytes())?)
}

fn check(result: libc::c_int) -> io::Result<()> {
    if result == -1 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

fn invalid(message: String) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn about(name: &impl std::fmt::Display, error: io::Error) -> io::Error {
    io::Error::new(error.kind(), format!("{name}: {error}"))
}

#[cfg(test)]
mod tests {
    use std::io::Write;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    use std::sync::atomic::{AtomicU32, Ordering};

    use flate2::write::GzEncoder;
    use tar::{Builder, Header};

    use super::*;

    struct Folder(PathBuf);

    impl Folder {
        fn new() -> Folder {
            static NEXT: AtomicU32 = AtomicU32::new(0);
            let name = format!(
                "osmates-layers-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            );
            let path = std::env::temp_dir().join(name);
            fs::create_dir_all(path.join("root")).unwrap();
            Folder(path)
        }

        fn root(&self) -> PathBuf {
            self.0.join("root")
        }

        // Writes the tars as a pull does, gzipped, and unpacks them.
        fn unpack(&self, tars: &[Vec<u8>]) -> io::Result<u64> {
            let mut list = Vec::new();
            for (index, tar) in tars.iter().enumerate() {
                let file = format!("layer{index}");
                let mut output =
                    GzEncoder::new(File::create(self.0.join(&file))?, Default::default());
                output.write_all(tar)?;
                output.finish()?;
                let digest = hex(&Sha256::digest(tar));
                list.push(serde_json::json!({"file": file, "diffId": format!("sha256:{digest}")}));
            }
            let list = serde_json::json!({"layers": list, "folder": "/srv/app"});
            fs::write(self.0.join(LIST), serde_json::to_vec(&list)?)?;
            let mut heard = 0;
            unpack(&self.root(), open(&self.0)?, |read| heard = read)?;
            Ok(heard)
        }

        fn names(&self, folder: &str) -> Vec<String> {
            let mut names: Vec<String> = fs::read_dir(self.root().join(folder))
                .unwrap()
                .map(|entry| entry.unwrap().file_name().into_string().unwrap())
                .collect();
            names.sort();
            names
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn header(kind: EntryType, mode: u32, size: u64) -> Header {
        let mut header = Header::new_gnu();
        header.set_entry_type(kind);
        header.set_mode(mode);
        header.set_size(size);
        header.set_mtime(1_700_000_000);
        // SAFETY: neither call can fail.
        let (owner, group) = unsafe { (libc::geteuid(), libc::getegid()) };
        header.set_uid(owner.into());
        header.set_gid(group.into());
        header
    }

    // A name that ends in a slash is a folder, and `a -> b` and `a => b` are a symbolic and a hard link.
    fn layer(entries: &[(&str, &str)]) -> Vec<u8> {
        let mut builder = Builder::new(Vec::new());
        for (name, text) in entries {
            if let Some((name, target)) = name.split_once(" -> ") {
                let mut header = header(EntryType::Symlink, 0o777, 0);
                builder.append_link(&mut header, name, target).unwrap();
            } else if let Some((name, target)) = name.split_once(" => ") {
                let mut header = header(EntryType::Link, 0o644, 0);
                builder.append_link(&mut header, name, target).unwrap();
            } else if name.ends_with('/') {
                let mut header = header(EntryType::Directory, 0o750, 0);
                builder.append_data(&mut header, name, io::empty()).unwrap();
            } else {
                let mut header = header(EntryType::Regular, 0o640, text.len() as u64);
                builder
                    .append_data(&mut header, name, text.as_bytes())
                    .unwrap();
            }
        }
        builder.into_inner().unwrap()
    }

    #[test]
    fn a_layer_keeps_modes_times_and_links() {
        let folder = Folder::new();
        let tar = layer(&[
            ("bin/", ""),
            ("bin/tool", "run"),
            ("bin/alias -> tool", ""),
            ("bin/same => bin/tool", ""),
        ]);
        let heard = folder.unpack(&[tar]).unwrap();
        assert_eq!(heard, fs::metadata(folder.0.join("layer0")).unwrap().len());
        let tool = fs::metadata(folder.root().join("bin/tool")).unwrap();
        assert_eq!(tool.permissions().mode() & 0o7777, 0o640);
        assert_eq!(tool.mtime(), 1_700_000_000);
        assert_eq!(tool.nlink(), 2);
        let bin = fs::metadata(folder.root().join("bin")).unwrap();
        assert_eq!(bin.permissions().mode() & 0o7777, 0o750);
        assert_eq!(bin.mtime(), 1_700_000_000);
        assert_eq!(
            fs::read_link(folder.root().join("bin/alias")).unwrap(),
            Path::new("tool")
        );
    }

    #[test]
    fn a_whiteout_removes_what_lower_layers_have() {
        let folder = Folder::new();
        let lower = layer(&[("etc/", ""), ("etc/old", "1"), ("etc/kept", "1")]);
        let upper = layer(&[("etc/.wh.old", ""), ("etc/.wh.never", "")]);
        folder.unpack(&[lower, upper]).unwrap();
        assert_eq!(folder.names("etc"), ["kept"]);
    }

    #[test]
    fn a_whiteout_hides_a_folder_its_own_layer_writes_to() {
        for upper in [["a/new", "a/b/new", ".wh.a"], [".wh.a", "a/new", "a/b/new"]] {
            let folder = Folder::new();
            let lower = layer(&[("a/", ""), ("a/old", "1"), ("a/b/", ""), ("a/b/old", "1")]);
            folder
                .unpack(&[lower, layer(&upper.map(|name| (name, "")))])
                .unwrap();
            assert_eq!(folder.names("a"), ["b", "new"]);
            assert_eq!(folder.names("a/b"), ["new"]);
        }
    }

    #[test]
    fn a_whiteout_never_names_the_folder_above() {
        let folder = Folder::new();
        let lower = layer(&[("a/", ""), ("a/kept", "1")]);
        let error = folder.unpack(&[lower, layer(&[("a/.wh...", "")])]);
        assert!(error.is_err());
        assert_eq!(folder.names("a"), ["kept"]);
    }

    #[test]
    fn the_folder_programs_start_in_is_made() {
        let folder = Folder::new();
        folder.unpack(&[layer(&[("srv/", "")])]).unwrap();
        let made = fs::metadata(folder.root().join("srv/app")).unwrap();
        assert!(made.is_dir());
    }

    #[test]
    fn an_opaque_folder_keeps_its_own_layers_files() {
        let folder = Folder::new();
        let lower = layer(&[("a/", ""), ("a/old", "1"), ("a/b/", ""), ("a/b/old", "1")]);
        let upper = layer(&[
            ("a/", ""),
            ("a/new", "2"),
            ("a/b/new", "2"),
            ("a/.wh..wh..opq", ""),
        ]);
        folder.unpack(&[lower, upper]).unwrap();
        assert_eq!(folder.names("a"), ["b", "new"]);
        assert_eq!(folder.names("a/b"), ["new"]);
    }

    #[test]
    fn a_later_layer_changes_what_a_name_is() {
        let folder = Folder::new();
        let lower = layer(&[("x/", ""), ("x/inside", "1"), ("y", "1"), ("z -> y", "")]);
        let upper = layer(&[("x", "file"), ("y/", ""), ("y/inside", "2"), ("z", "own")]);
        folder.unpack(&[lower, upper]).unwrap();
        assert_eq!(fs::read(folder.root().join("x")).unwrap(), b"file");
        assert_eq!(folder.names("y"), ["inside"]);
        assert_eq!(fs::read(folder.root().join("z")).unwrap(), b"own");
    }

    #[test]
    fn a_folder_kept_by_a_link_stays_a_link() {
        let folder = Folder::new();
        let lower = layer(&[("usr/lib/", ""), ("lib -> usr/lib", "")]);
        let upper = layer(&[("lib/one", "1")]);
        folder.unpack(&[lower, upper]).unwrap();
        assert_eq!(folder.names("usr/lib"), ["one"]);
        assert!(folder.root().join("lib").is_symlink());
    }

    #[test]
    fn a_layer_that_is_not_the_images_is_refused() {
        let folder = Folder::new();
        folder.unpack(&[layer(&[("a", "1")])]).unwrap();
        let list = format!(
            r#"{{"layers":[{{"file":"layer0","diffId":"sha256:{}"}}]}}"#,
            "0".repeat(64)
        );
        fs::write(folder.0.join(LIST), list).unwrap();
        let error = unpack(&folder.root(), open(&folder.0).unwrap(), |_| {}).unwrap_err();
        assert!(error.to_string().contains("the image names"), "{error}");
    }

    #[test]
    fn a_name_never_leaves_the_image() {
        assert_eq!(inside(b"./usr//bin/").unwrap(), Path::new("usr/bin"));
        assert_eq!(inside(b"/etc").unwrap(), Path::new("etc"));
        assert!(inside(b"usr/../../etc").is_err());
    }

    #[test]
    fn a_pax_time_has_nine_digits() {
        assert_eq!(time("12.25"), Some((12, 250_000_000)));
        assert_eq!(time("12"), Some((12, 0)));
        assert_eq!(time("12.0000000019"), Some((12, 1)));
        assert_eq!(time("soon"), None);
    }
}
