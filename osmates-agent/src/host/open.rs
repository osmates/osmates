// `osmates-agent open <file>`, which Explorer's Open on Mac runs as the account at the screen: it asks OSMates to open
// the file on the Mac and shows a refusal, as nobody reads its output (ADR-0283).

use super::OpenParams;

// The verb's key below HKEY_LOCAL_MACHINE\Software\Classes, for every file.
#[cfg(windows)]
pub const VERB_KEY: &str = r"Software\Classes\*\shell\OSMates.OpenOnMac";
#[cfg(windows)]
pub const VERB: &str = "Open on Mac";

// The agent's program is in Program Files, whose name has a space.
pub fn verb_command(program: &str) -> String {
    format!("\"{program}\" open \"%1\"")
}

// Both paths as the file system resolves them, for a folder redirected or named in another case.
pub fn params(file: &str, resolved: &str, home: &str) -> OpenParams {
    let home = home.trim_end_matches('\\');
    let below = resolved
        .get(..home.len())
        .filter(|start| start.to_lowercase() == home.to_lowercase())
        .and_then(|_| resolved[home.len()..].strip_prefix('\\'))
        .filter(|below| !below.is_empty());
    match below {
        Some(below) => OpenParams::Home(below.replace('\\', "/")),
        None => OpenParams::Path(file.to_string()),
    }
}

#[cfg(windows)]
pub fn run(file: &str) -> std::process::ExitCode {
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        MB_ICONINFORMATION, MB_OK, MB_SETFOREGROUND, MessageBoxW,
    };

    use super::{Action, OK, REFUSED, Reply};
    use crate::service::wide;

    let reply = match ask(file) {
        Ok(params) => super::listen_windows::ask(&Action::Open(params)),
        Err(error) => Reply::new(REFUSED, format!("Windows cannot read the file: {error}")),
    };
    if reply.code != OK {
        let (text, title) = (wide(&reply.message), wide("OSMates"));
        // SAFETY: both strings are NUL-terminated and outlive the call.
        unsafe {
            MessageBoxW(
                std::ptr::null_mut(),
                text.as_ptr(),
                title.as_ptr(),
                MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND,
            )
        };
    }
    std::process::ExitCode::from(reply.code)
}

#[cfg(windows)]
fn ask(file: &str) -> std::io::Result<OpenParams> {
    let home =
        crate::apps::windows::known_folder_path(&windows_sys::Win32::UI::Shell::FOLDERID_Profile)
            .ok_or(std::io::ErrorKind::NotFound)?;
    let file = std::path::absolute(file)?;
    let resolved = std::fs::canonicalize(&file)?;
    let home = std::fs::canonicalize(home)?;
    Ok(params(
        &file.to_string_lossy(),
        &resolved.to_string_lossy(),
        &home.to_string_lossy(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_file_below_the_home_folder_goes_by_its_place() {
        let home = r"\\?\C:\Users\me";
        let asked = |file: &str, resolved: &str| params(file, resolved, home);
        assert_eq!(
            asked(
                r"C:\Users\me\Documents\a b.txt",
                r"\\?\c:\users\ME\Documents\a b.txt"
            ),
            OpenParams::Home("Documents/a b.txt".into())
        );
        for (file, resolved) in [
            (r"Z:\work\a.txt", r"\\?\UNC\share\work\a.txt"),
            (r"C:\Users\mel\a.txt", r"\\?\C:\Users\mel\a.txt"),
            (r"C:\Users\me", r"\\?\C:\Users\me"),
            (r"C:\é", r"\\?\C:\é"),
        ] {
            assert_eq!(asked(file, resolved), OpenParams::Path(file.into()));
        }
    }

    #[test]
    fn the_verb_quotes_the_program_and_the_file() {
        assert_eq!(
            verb_command(r"C:\Program Files\OSMates\osmates-agent.exe"),
            r#""C:\Program Files\OSMates\osmates-agent.exe" open "%1""#
        );
    }
}
