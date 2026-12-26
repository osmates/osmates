// Lists of files as desktops share them: text/uri-list (RFC 2483), and GNOME's, whose first line says copy or cut.

// One more than a copy may hold, so that a longer list still counts as too many.
pub const MAX_LISTED: usize = 1001;
const MAX_PATH: usize = 4096;

// None unless every entry names a file of this machine: a list with a web address among them is not files.
pub fn of_uri_list(list: &[u8]) -> Option<Vec<Vec<u8>>> {
    paths(
        list.split(|&byte| byte == b'\n')
            .map(<[u8]>::trim_ascii)
            .filter(|line| !line.starts_with(b"#")),
    )
}

// A cut is taken as a copy, and the originals stay.
pub fn of_copied_files(list: &[u8]) -> Option<Vec<Vec<u8>>> {
    // Some programs end the list with a NUL.
    let list = list.strip_suffix(b"\0").unwrap_or(list);
    let mut lines = list.split(|&byte| byte == b'\n').map(<[u8]>::trim_ascii);
    if !matches!(lines.next(), Some(b"copy" | b"cut")) {
        return None;
    }
    paths(lines)
}

fn paths<'a>(lines: impl Iterator<Item = &'a [u8]>) -> Option<Vec<Vec<u8>>> {
    let paths = lines
        .filter(|line| !line.is_empty())
        .take(MAX_LISTED)
        .map(path)
        .collect::<Option<Vec<_>>>()?;
    (!paths.is_empty()).then_some(paths)
}

fn path(uri: &[u8]) -> Option<Vec<u8>> {
    let scheme = uri.get(..5)?;
    if !scheme.eq_ignore_ascii_case(b"file:") {
        return None;
    }
    let mut rest = &uri[5..];
    if let Some(after) = rest.strip_prefix(b"//") {
        let slash = after.iter().position(|&byte| byte == b'/')?;
        let host = &after[..slash];
        if !host.is_empty() && !host.eq_ignore_ascii_case(b"localhost") {
            return None;
        }
        rest = &after[slash..];
    }
    let mut path = Vec::with_capacity(rest.len());
    let mut bytes = rest.iter();
    while let Some(&byte) = bytes.next() {
        path.push(match byte {
            b'%' => {
                let (high, low) = (bytes.next()?, bytes.next()?);
                (digit(*high)? << 4) | digit(*low)?
            }
            byte => byte,
        });
    }
    while path.len() > 1 && path.last() == Some(&b'/') {
        path.pop();
    }
    (path.starts_with(b"/") && path.len() <= MAX_PATH && !path.contains(&0)).then_some(path)
}

fn digit(byte: u8) -> Option<u8> {
    char::from(byte).to_digit(16).map(|digit| digit as u8)
}

pub fn uri_list(paths: &[&[u8]]) -> Vec<u8> {
    let mut list = String::new();
    for path in paths {
        list.push_str(&uri(path));
        list.push_str("\r\n");
    }
    list.into_bytes()
}

pub fn copied_files(paths: &[&[u8]]) -> Vec<u8> {
    let mut list = String::from("copy");
    for path in paths {
        list.push('\n');
        list.push_str(&uri(path));
    }
    list.into_bytes()
}

fn uri(path: &[u8]) -> String {
    let mut uri = String::from("file://");
    for &byte in path {
        if byte.is_ascii_alphanumeric() || b"/-._~".contains(&byte) {
            uri.push(char::from(byte));
        } else {
            uri.push_str(&format!("%{byte:02X}"));
        }
    }
    uri
}
