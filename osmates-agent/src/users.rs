use std::ffi::{CStr, CString};
use std::io;

#[derive(Debug, Clone, PartialEq)]
pub struct Account {
    pub name: String,
    pub uid: libc::uid_t,
    pub gid: libc::gid_t,
    pub home: String,
    pub shell: String,
    // Whether it has the groups the group file lists it in, which an account given a group of its own does not.
    pub listed_groups: bool,
}

impl Account {
    // The account a request names: in Linux as a container image names one.
    pub fn requested(user: &str) -> io::Result<Option<Account>> {
        #[cfg(target_os = "linux")]
        return Account::of_image(user);
        #[cfg(not(target_os = "linux"))]
        Account::named(user)
    }

    // A container image's user: `name`, `uid`, `name:group` or `uid:gid`, where a number needs no entry in the image's
    // files and a name comes before a number, as the container runtimes read it (ADR-0303).
    #[cfg(any(target_os = "linux", test))]
    pub fn of_image(user: &str) -> io::Result<Option<Account>> {
        let (user, group) = match user.split_once(':') {
            Some((user, group)) => (user, Some(group)),
            None => (user, None),
        };
        let account = match (Account::named(user)?, user.parse::<libc::uid_t>()) {
            (Some(account), _) => account,
            (None, Ok(uid)) => Account::with_uid(uid)?.unwrap_or_else(|| Account::unlisted(uid)),
            (None, Err(_)) => return Ok(None),
        };
        let Some(group) = group else {
            return Ok(Some(account));
        };
        let gid = match (group_named(group)?, group.parse::<libc::gid_t>()) {
            (Some(gid), _) | (None, Ok(gid)) => gid,
            (None, Err(_)) => return Ok(None),
        };
        Ok(Some(Account {
            gid,
            listed_groups: false,
            ..account
        }))
    }

    // A user the image has no entry for.
    #[cfg(any(target_os = "linux", test))]
    fn unlisted(uid: libc::uid_t) -> Account {
        let root = uid == 0;
        Account {
            name: if root { "root".into() } else { uid.to_string() },
            uid,
            gid: 0,
            home: if root { "/root".into() } else { "/".into() },
            shell: "/bin/sh".into(),
            listed_groups: false,
        }
    }

    pub fn named(name: &str) -> io::Result<Option<Account>> {
        let name = CString::new(name).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
        lookup(|entry, buffer, result| unsafe {
            // SAFETY: pointers are valid for the call; `lookup` copies the strings out of `buffer`.
            libc::getpwnam_r(
                name.as_ptr(),
                entry,
                buffer.as_mut_ptr(),
                buffer.len(),
                result,
            )
        })
    }

    pub fn with_uid(uid: libc::uid_t) -> io::Result<Option<Account>> {
        lookup(|entry, buffer, result| unsafe {
            // SAFETY: as in `named`.
            libc::getpwuid_r(uid, entry, buffer.as_mut_ptr(), buffer.len(), result)
        })
    }

    pub fn current() -> io::Result<Account> {
        // SAFETY: `geteuid` cannot fail.
        let uid = unsafe { libc::geteuid() };
        let account = Account::with_uid(uid)?;
        // An image may have no account file at all.
        #[cfg(target_os = "linux")]
        let account = account.or_else(|| (uid == 0).then(|| Account::unlisted(0)));
        account.ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::NotFound,
                format!("user {uid} has no account"),
            )
        })
    }

    pub fn groups(&self) -> io::Result<Vec<libc::gid_t>> {
        if !self.listed_groups {
            return Ok(vec![self.gid]);
        }
        let name = CString::new(self.name.as_str())
            .map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
        let mut capacity: libc::c_int = 32;
        loop {
            let mut groups = vec![0 as libc::gid_t; capacity as usize];
            let mut count = capacity;
            // SAFETY: `groups` holds `count` elements.
            let result = unsafe { group_list(&name, self.gid, groups.as_mut_ptr(), &mut count) };
            if result >= 0 {
                groups.truncate(count as usize);
                return Ok(groups);
            }
            if count <= capacity {
                capacity *= 2;
            } else {
                capacity = count;
            }
            if capacity > 65_536 {
                return Err(io::Error::other("the account is in too many groups"));
            }
        }
    }
}

#[cfg(target_os = "linux")]
unsafe fn group_list(
    name: &CStr,
    gid: libc::gid_t,
    groups: *mut libc::gid_t,
    count: &mut libc::c_int,
) -> libc::c_int {
    // SAFETY: the caller passes a buffer of `count` elements.
    unsafe { libc::getgrouplist(name.as_ptr(), gid, groups, count) }
}

// Darwin's getgrouplist takes signed group ids; only the tests run there.
#[cfg(not(target_os = "linux"))]
unsafe fn group_list(
    name: &CStr,
    gid: libc::gid_t,
    groups: *mut libc::gid_t,
    count: &mut libc::c_int,
) -> libc::c_int {
    // SAFETY: the buffer holds `count` elements, and `gid_t` and `c_int` have the same size.
    unsafe { libc::getgrouplist(name.as_ptr(), gid as libc::c_int, groups.cast(), count) }
}

#[cfg(any(target_os = "linux", test))]
fn group_named(name: &str) -> io::Result<Option<libc::gid_t>> {
    let name = CString::new(name).map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?;
    let mut buffer = vec![0 as libc::c_char; 1024];
    loop {
        // SAFETY: `group` is plain data, which the function fills in.
        let mut entry: libc::group = unsafe { std::mem::zeroed() };
        let mut result: *mut libc::group = std::ptr::null_mut();
        // SAFETY: every pointer is valid for the call, and only the id is read from the entry.
        let status = unsafe {
            libc::getgrnam_r(
                name.as_ptr(),
                &mut entry,
                buffer.as_mut_ptr(),
                buffer.len(),
                &mut result,
            )
        };
        if status == libc::ERANGE && buffer.len() < 1 << 20 {
            buffer.resize(buffer.len() * 2, 0);
            continue;
        }
        if lists_nobody(status) {
            return Ok(None);
        }
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status));
        }
        return Ok((!result.is_null()).then_some(entry.gr_gid));
    }
}

// musl's answer where the file itself is missing, as in an image made from scratch.
fn lists_nobody(status: libc::c_int) -> bool {
    matches!(status, libc::ENOENT | libc::ENOTDIR)
}

fn lookup(
    function: impl Fn(*mut libc::passwd, &mut Vec<libc::c_char>, *mut *mut libc::passwd) -> libc::c_int,
) -> io::Result<Option<Account>> {
    let mut buffer = vec![0 as libc::c_char; 1024];
    loop {
        // SAFETY: `passwd` is plain data, which the function fills in.
        let mut entry: libc::passwd = unsafe { std::mem::zeroed() };
        let mut result: *mut libc::passwd = std::ptr::null_mut();
        let status = function(&mut entry, &mut buffer, &mut result);
        if status == libc::ERANGE && buffer.len() < 1 << 20 {
            buffer.resize(buffer.len() * 2, 0);
            continue;
        }
        if lists_nobody(status) {
            return Ok(None);
        }
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status));
        }
        if result.is_null() {
            return Ok(None);
        }
        // SAFETY: on success the entry's strings point into `buffer`, which is still alive.
        let text = |pointer: *const libc::c_char| unsafe {
            if pointer.is_null() {
                String::new()
            } else {
                CStr::from_ptr(pointer).to_string_lossy().into_owned()
            }
        };
        return Ok(Some(Account {
            name: text(entry.pw_name),
            uid: entry.pw_uid,
            gid: entry.pw_gid,
            home: text(entry.pw_dir),
            shell: text(entry.pw_shell),
            listed_groups: true,
        }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_current_account_by_name_and_uid() {
        let current = Account::current().unwrap();
        assert_eq!(
            Account::named(&current.name).unwrap(),
            Some(current.clone())
        );
        assert_eq!(
            Account::with_uid(current.uid).unwrap(),
            Some(current.clone())
        );
        assert!(current.groups().unwrap().contains(&current.gid));
    }

    #[test]
    fn an_unknown_name_has_no_account() {
        assert_eq!(Account::named("osmates-no-such-user").unwrap(), None);
        assert!(Account::named("nul\0name").is_err());
        assert_eq!(Account::with_uid(3_999_999_999).unwrap(), None);
    }

    #[test]
    fn a_missing_account_file_lists_nobody() {
        let found = lookup(|_, _, _| libc::ENOENT).unwrap();
        assert_eq!(found, None);
        assert!(lookup(|_, _, _| libc::EIO).is_err());
    }

    #[test]
    fn an_images_user_is_a_name_or_a_number_with_a_group_or_without() {
        let current = Account::current().unwrap();
        let of = |user: &str| Account::of_image(user).unwrap();
        assert_eq!(of(&current.name), Some(current.clone()));
        assert_eq!(of(&current.uid.to_string()), Some(current.clone()));
        let unlisted = of("3999999999").unwrap();
        assert_eq!((unlisted.uid, unlisted.gid), (3_999_999_999, 0));
        assert_eq!(unlisted.groups().unwrap(), [0]);
        let grouped = of(&format!("{}:4321", current.name)).unwrap();
        assert_eq!((grouped.uid, grouped.gid), (current.uid, 4321));
        assert_eq!(grouped.groups().unwrap(), [4321]);
        assert_eq!(of("3999999999:daemon").unwrap().gid, 1);
        assert_eq!(of("osmates-no-such-user"), None);
        assert_eq!(of("0:osmates-no-such-group"), None);
    }
}
