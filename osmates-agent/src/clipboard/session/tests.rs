use std::sync::atomic::{AtomicU64, Ordering};

use osmates_agent::helper_wire::call_frames;
use osmates_agent::selection::{Offer, Received};

use super::*;
use crate::clipboard::MAX_CHUNK;

// A desktop's clipboard in memory: what another program copied, or what the helper offers.
#[derive(Default)]
struct Desktop {
    changes: AtomicU64,
    copied: Mutex<Option<Offer>>,
    owns: Mutex<bool>,
}

impl Desktop {
    fn copy(&self, given: &Given<'_>) {
        *self.copied.lock().unwrap() = selection::offer(given).unwrap();
        *self.owns.lock().unwrap() = false;
        self.changes.fetch_add(1, Ordering::SeqCst);
    }

    fn copy_text(&self, text: &str) {
        self.copy(&Given {
            text: Some(text.as_bytes()),
            ..nothing()
        });
    }

    fn kinds(&self) -> Vec<String> {
        let copied = self.copied.lock().unwrap();
        copied
            .iter()
            .flat_map(|offer| offer.types.iter().map(|(kind, _)| kind.clone()))
            .collect()
    }
}

impl Selection for Desktop {
    fn changes(&self) -> Result<u64, RpcError> {
        Ok(self.changes.load(Ordering::SeqCst))
    }

    fn owns(&self) -> bool {
        *self.owns.lock().unwrap()
    }

    fn types(&self, _: Instant) -> Result<Option<Vec<String>>, RpcError> {
        let holds = self.copied.lock().unwrap().is_some();
        Ok(holds.then(|| self.kinds()))
    }

    fn receive(&self, kind: &str, limit: usize, _: Instant) -> Result<Option<Received>, RpcError> {
        let copied = self.copied.lock().unwrap();
        let bytes = copied
            .iter()
            .flat_map(|offer| &offer.types)
            .find(|(offered, _)| offered == kind)
            .map(|(_, bytes)| bytes.to_vec());
        Ok(bytes.map(|bytes| {
            assert!(bytes.len() <= limit);
            Received::Bytes(bytes)
        }))
    }

    fn offer(&self, offer: Option<Offer>) -> Result<u64, RpcError> {
        if offer.is_none() {
            self.changes.fetch_add(1, Ordering::SeqCst);
        }
        *self.owns.lock().unwrap() = offer.is_some();
        *self.copied.lock().unwrap() = offer;
        self.changes()
    }
}

fn nothing() -> Given<'static> {
    Given {
        mark: None,
        concealed: false,
        text: None,
        png: None,
        pixels: None,
        files: None,
    }
}

fn scratch(name: &str) -> PathBuf {
    let folder =
        std::env::temp_dir().join(format!("osmates-clipboard-{}-{name}", std::process::id()));
    let _ = fs::remove_dir_all(&folder);
    fs::create_dir_all(&folder).unwrap();
    folder
}

struct Agent {
    stream: UnixStream,
    inbox: Inbox,
    next: u64,
}

impl Agent {
    fn send(&mut self, method: &str, params: Value, data: &[u8]) -> u64 {
        self.next += 1;
        for (json, data) in call_frames(self.next, method, params, data) {
            crate::helper::write_frame(&mut self.stream, &json, data).unwrap();
        }
        self.next
    }

    fn answer(&mut self, id: u64) -> Outcome {
        let mut buffer = vec![0u8; 64 * 1024];
        loop {
            while let Some((json, data)) = self.inbox.next().unwrap() {
                let answer: Answer = serde_json::from_slice(&json).unwrap();
                if answer.id == id {
                    return answer.outcome().map(|result| (result, data));
                }
            }
            let read = self.stream.read(&mut buffer).unwrap();
            assert!(read > 0, "the helper ended");
            self.inbox.push(&buffer[..read]);
        }
    }

    fn call(&mut self, method: &str, params: Value, data: &[u8]) -> Outcome {
        let id = self.send(method, params, data);
        self.answer(id)
    }

    fn watch(&mut self) -> Value {
        self.call("watch", json!({}), &[]).unwrap().0
    }

    fn part(&mut self, part: &str, sequence: &Value) -> Vec<u8> {
        let mut bytes = Vec::new();
        loop {
            let (range, data) = self
                .call(
                    "read",
                    json!({ "part": part, "sequence": sequence, "offset": bytes.len(), "length": MAX_CHUNK }),
                    &[],
                )
                .unwrap();
            bytes.extend(data);
            if bytes.len() as u64 >= range["total"].as_u64().unwrap() {
                return bytes;
            }
        }
    }
}

fn helper(name: &str, idle: Duration) -> (Agent, Arc<Desktop>, PathBuf, thread::JoinHandle<()>) {
    let desktop = Arc::new(Desktop::default());
    let folder = scratch(name);
    let (stream, theirs) = UnixStream::pair().unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(20)))
        .unwrap();
    let (shared, staging): (Arc<dyn Selection>, _) = (desktop.clone(), folder.clone());
    let served = thread::spawn(move || {
        serve(theirs, move || Ok((shared, staging)), idle).unwrap();
    });
    let agent = Agent {
        stream,
        inbox: Inbox::default(),
        next: 0,
    };
    (agent, desktop, folder, served)
}

const LONG: Duration = Duration::from_secs(60);

#[test]
fn text_images_and_files_cross_both_ways() {
    let (mut agent, desktop, folder, _served) = helper("cross", LONG);
    let empty = agent.watch();
    assert_eq!(empty["origin"], "guest");
    assert_eq!(empty["folder"], folder.to_string_lossy().as_ref());
    assert!(empty.get("text").is_none());

    let long = "Xin chào ".repeat(MAX_CHUNK / 8);
    let pixels: Vec<u8> = (0..64)
        .map(|at| if at % 4 == 3 { 255 } else { at })
        .collect();
    desktop.copy(&Given {
        text: Some(long.as_bytes()),
        pixels: Some((4, 4, &pixels)),
        ..nothing()
    });
    let state = agent.watch();
    assert_ne!(state["sequence"], empty["sequence"]);
    assert_eq!(state["text"]["bytes"], long.len());
    assert_eq!(
        (&state["image"]["width"], &state["image"]["height"]),
        (&json!(4), &json!(4))
    );
    assert_eq!(agent.part("text", &state["sequence"]), long.as_bytes());
    assert_eq!(agent.part("image", &state["sequence"]), pixels);

    let file = folder.join("Ghi chú.txt");
    fs::write(&file, "chào").unwrap();
    desktop.copy(&Given {
        files: Some(&[file.as_os_str().as_encoded_bytes()]),
        ..nothing()
    });
    let state = agent.watch();
    assert_eq!(
        (&state["files"]["count"], &state["files"]["bytes"]),
        (&json!(1), &json!(5))
    );
    assert_eq!(
        agent.part("files", &state["sequence"]),
        file.as_os_str().as_encoded_bytes()
    );

    let (set, _) = agent
        .call(
            "set",
            json!({
                "text": { "offset": 0, "length": 4 },
                "image": { "offset": 4, "length": 64, "width": 4, "height": 4 },
                "origin": "mac",
                "concealed": true
            }),
            &[b"chao", &pixels[..]].concat(),
        )
        .unwrap();
    assert!(desktop.owns());
    let state = agent.watch();
    assert_eq!(state["sequence"], set["sequence"]);
    assert_eq!(
        (&state["origin"], &state["concealed"]),
        (&json!("mac"), &json!(true))
    );
    assert_eq!(agent.part("image", &state["sequence"]), pixels);

    agent
        .call("set", json!({ "files": [file], "origin": "mac" }), &[])
        .unwrap();
    assert_eq!(
        desktop.kinds(),
        [
            selection::URI_LIST,
            selection::COPIED_FILES,
            selection::FROM_MAC
        ]
    );
    let missing = agent
        .call(
            "set",
            json!({ "files": [folder.join("gone")], "origin": "mac" }),
            &[],
        )
        .unwrap_err();
    assert!(missing.message.contains("gone"), "{}", missing.message);
    fs::remove_dir_all(folder).unwrap();
}

#[test]
fn a_watch_waits_for_the_next_copy() {
    let (mut agent, desktop, folder, _served) = helper("watch", LONG);
    let state = agent.watch();
    let waiting = agent.send(
        "watch",
        json!({ "after": state["sequence"], "waitMs": 10_000 }),
        &[],
    );
    // Another call is answered meanwhile.
    agent
        .call(
            "read",
            json!({ "part": "text", "sequence": 1, "offset": 0, "length": 1 }),
            &[],
        )
        .unwrap_err();
    desktop.copy_text("a");
    let (next, _) = agent.answer(waiting).unwrap();
    assert_ne!(next["sequence"], state["sequence"]);
    assert_eq!(next["text"]["bytes"], 1);

    let started = Instant::now();
    let (same, _) = agent
        .call(
            "watch",
            json!({ "after": next["sequence"], "waitMs": 200 }),
            &[],
        )
        .unwrap();
    assert_eq!(same["sequence"], next["sequence"]);
    assert!(started.elapsed() >= Duration::from_millis(200));

    // A copy made while no watch waited is told once the clipboard is still, not at the next watch's end.
    desktop.copy_text("bc");
    let started = Instant::now();
    let (missed, _) = agent
        .call(
            "watch",
            json!({ "after": next["sequence"], "waitMs": 10_000 }),
            &[],
        )
        .unwrap();
    assert_eq!(missed["text"]["bytes"], 2);
    assert!(started.elapsed() < Duration::from_secs(5));
    fs::remove_dir_all(folder).unwrap();
}

#[test]
fn links_and_special_files_are_left_out_beside_files() {
    let (mut agent, desktop, folder, _served) = helper("links", LONG);
    let (file, link) = (folder.join("a"), folder.join("link"));
    fs::write(&file, "a").unwrap();
    std::os::unix::fs::symlink("/etc/hosts", &link).unwrap();
    let copy = |paths: &[&PathBuf]| {
        let paths: Vec<&[u8]> = paths
            .iter()
            .map(|path| path.as_os_str().as_encoded_bytes())
            .collect();
        desktop.copy(&Given {
            files: Some(&paths),
            ..nothing()
        });
    };
    copy(&[&link, &file]);
    let state = agent.watch();
    assert_eq!(state["files"]["count"], 1);
    assert_eq!(
        agent.part("files", &state["sequence"]),
        file.as_os_str().as_encoded_bytes()
    );
    copy(&[&link]);
    let state = agent.watch();
    assert_eq!(state["files"]["digest"], Value::Null);
    fs::remove_dir_all(folder).unwrap();
}

// A clipboard manager that takes the Mac's text over drops the marks that say whose it is and that it is a secret.
#[test]
fn text_a_manager_took_over_keeps_its_marks() {
    let (mut agent, desktop, folder, _served) = helper("manager", LONG);
    agent
        .call(
            "set",
            json!({ "text": { "offset": 0, "length": 6 }, "origin": "mac", "concealed": true }),
            b"secret",
        )
        .unwrap();
    desktop.copy_text("secret");
    let state = agent.watch();
    assert_eq!(
        (&state["origin"], &state["concealed"]),
        (&json!("mac"), &json!(true))
    );
    desktop.copy_text("another");
    let state = agent.watch();
    assert_eq!(
        (&state["origin"], &state["concealed"]),
        (&json!("guest"), &json!(false))
    );
    fs::remove_dir_all(folder).unwrap();
}

#[test]
fn a_copy_outlives_the_program_that_made_it() {
    let (mut agent, desktop, folder, _served) = helper("keep", LONG);
    let kept = |agent: &mut Agent| agent.call("keep", json!({}), &[]).unwrap().0["kept"] == true;
    let restore = |agent: &mut Agent| {
        agent.call("restore", json!({}), &[]).unwrap();
    };
    assert!(!kept(&mut agent), "an empty clipboard");

    desktop.copy_text("result");
    assert!(kept(&mut agent));
    Selection::offer(&*desktop, None).unwrap();
    restore(&mut agent);
    assert!(desktop.owns());
    let state = agent.watch();
    assert_eq!(
        (&state["origin"], &state["text"]["bytes"]),
        (&json!("guest"), &json!(6))
    );
    assert!(!kept(&mut agent), "the helper's own offer stays without it");

    desktop.copy_text("first");
    assert!(kept(&mut agent));
    desktop.copy_text("second");
    restore(&mut agent);
    assert!(!desktop.owns(), "another program's later copy stays");

    desktop.copy(&Given {
        text: Some(b"password"),
        concealed: true,
        ..nothing()
    });
    assert!(!kept(&mut agent), "a password goes with its owner");
    fs::remove_dir_all(folder).unwrap();
}

#[test]
fn an_idle_helper_ends_unless_it_owns_the_clipboard() {
    let short = Duration::from_millis(200);
    let (mut agent, _desktop, folder, served) = helper("idle", short);
    agent.watch();
    let until = Instant::now() + Duration::from_secs(10);
    while !served.is_finished() {
        assert!(Instant::now() < until, "it did not end");
        thread::sleep(Duration::from_millis(10));
    }
    fs::remove_dir_all(folder).unwrap();

    let (mut agent, desktop, folder, served) = helper("owner", short);
    agent
        .call(
            "set",
            json!({ "text": { "offset": 0, "length": 1 }, "origin": "host" }),
            b"a",
        )
        .unwrap();
    thread::sleep(Duration::from_millis(800));
    assert!(!served.is_finished());
    assert!(desktop.owns());
    drop(agent);
    served.join().unwrap();
    fs::remove_dir_all(folder).unwrap();
}

#[test]
fn a_desktop_without_a_clipboard_answers_each_call() {
    let (stream, theirs) = UnixStream::pair().unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(20)))
        .unwrap();
    thread::spawn(move || {
        let none = || Err(RpcError::unavailable("no clipboard"));
        serve(theirs, none, LONG).unwrap();
    });
    let mut agent = Agent {
        stream,
        inbox: Inbox::default(),
        next: 0,
    };
    for _ in 0..2 {
        let error = agent.call("watch", json!({}), &[]).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
    }
}

#[test]
fn the_staging_folder_is_the_users_alone() {
    use std::os::unix::fs::PermissionsExt;
    let home = scratch("home");
    let made = staging_folder(Some("relative".into()), Some(home.clone())).unwrap();
    assert_eq!(made, home.join(".cache/OSMates Clipboard"));
    assert_eq!(
        fs::metadata(&made).unwrap().permissions().mode() & 0o777,
        0o700
    );
    let cache = home.join("elsewhere");
    assert_eq!(
        staging_folder(Some(cache.clone()), None).unwrap(),
        cache.join("OSMates Clipboard")
    );
    assert!(staging_folder(None, None).is_err());
    fs::remove_dir_all(home).unwrap();
}
