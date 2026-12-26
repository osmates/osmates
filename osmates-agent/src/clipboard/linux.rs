// The clipboard of the user at a Linux screen (ADR-0290). The root agent asks a helper of its own in the session,
// `session clipboard x11|wayland`, which keeps what it puts there for as long as it owns it.

use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use super::{ReadParams, SetParams, WatchParams};
use crate::desktop::{self, Screen};
use crate::helper::linux::{Helpers, Outcome, Purpose, Session};
use crate::protocol::RpcError;

const LOOK: Duration = Duration::from_secs(2);
// What the helper takes to describe or read the clipboard, past a watch's own wait, and to set it.
const EXCHANGE: Duration = Duration::from_secs(15);
const SET_WAIT: Duration = Duration::from_secs(50);
// The chunks of one read look at the screen once.
const SEEN: Duration = Duration::from_secs(1);

fn helpers() -> &'static Helpers<Session> {
    static HELPERS: OnceLock<Helpers<Session>> = OnceLock::new();
    HELPERS.get_or_init(|| Helpers::new(Session(Purpose::Clipboard)))
}

fn screen() -> Result<Screen, RpcError> {
    let at_screen = desktop::screen(Instant::now() + LOOK)?;
    desktop::expect(&at_screen, None).cloned()
}

fn ask(screen: &Screen, method: &str, params: Value, data: &[u8], wait: Duration) -> Outcome {
    helpers().ask_with(screen, method, params, data, wait)
}

pub(super) fn watch(params: WatchParams) -> Result<Value, RpcError> {
    let screen = screen()?;
    let wait = Duration::from_millis(params.wait_ms);
    let (mut state, _) = ask(
        &screen,
        "watch",
        serde_json::to_value(&params)?,
        &[],
        wait + EXCHANGE,
    )?;
    // The screen may have locked while the helper waited.
    if params.wait_ms > 0 {
        let now = self::screen()?;
        if now.locked {
            return Err(RpcError::screen_locked(&now.user));
        }
    }
    let Some(fields) = state.as_object_mut() else {
        return Err(RpcError::new(
            RpcError::INTERNAL_ERROR,
            "the session helper sent no state",
        ));
    };
    fields.insert("user".into(), Value::from(screen.user));
    Ok(state)
}

pub(super) fn read(params: ReadParams) -> Outcome {
    static LAST: Mutex<Option<(Instant, Screen)>> = Mutex::new(None);
    let seen = LAST
        .lock()
        .expect("the screen lock is never poisoned")
        .clone()
        .filter(|(at, screen)| at.elapsed() < SEEN && !screen.locked);
    let screen = match seen {
        Some((_, screen)) => screen,
        None => {
            let screen = screen()?;
            *LAST.lock().expect("the screen lock is never poisoned") =
                Some((Instant::now(), screen.clone()));
            screen
        }
    };
    ask(
        &screen,
        "read",
        serde_json::to_value(&params)?,
        &[],
        EXCHANGE,
    )
}

pub(super) fn set(params: &SetParams, data: &[u8]) -> Result<Value, RpcError> {
    let (sequence, _) = ask(
        &screen()?,
        "set",
        serde_json::to_value(params)?,
        data,
        SET_WAIT,
    )?;
    Ok(sequence)
}

// X11 and Wayland keep a copy only while the program that made it runs, and a desktop program's group ends with its
// request (ADR-0032 point 3): what it copied would go with it. The helper reads the copy before the agent ends a group
// that still runs, and owns it once the group is gone if nobody else does, as a clipboard manager keeps a copy. A
// concealed copy goes with its owner.
pub struct Kept(Screen);

impl Kept {
    pub fn take() -> Option<Kept> {
        let screen = screen().ok()?;
        let (kept, _) = ask(&screen, "keep", json!({}), &[], LOOK).ok()?;
        (kept["kept"] == Value::Bool(true)).then_some(Kept(screen))
    }

    // Once the group has ended.
    pub fn restore(self) {
        let _ = ask(&self.0, "restore", json!({}), &[], LOOK);
    }
}
