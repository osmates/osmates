// The CLIPBOARD selection of an X server (ICCCM 2.0, XFIXES): Xfce's own, or Xwayland's, whose clipboard GNOME's
// compositor joins to its own both ways. One connection owns the selection and answers for it on a thread of its own;
// another reads what others own.

use std::collections::HashMap;
use std::os::fd::AsRawFd;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use x11rb::connection::{Connection as _, RequestConnection as _};
use x11rb::protocol::Event;
use x11rb::protocol::xfixes::{ConnectionExt as _, SelectionEventMask};
use x11rb::protocol::xproto::{
    Atom, AtomEnum, ChangeWindowAttributesAux, ConnectionExt as _, CreateWindowAux, EventMask,
    PropMode, Property, SELECTION_NOTIFY_EVENT, SelectionNotifyEvent, SelectionRequestEvent,
    Window, WindowClass,
};
use x11rb::rust_connection::{DefaultStream, RustConnection};
use x11rb::wrapper::ConnectionExt as _;
use x11rb::{CURRENT_TIME, NONE};

use super::{CONCEALED, MAX_TYPES, Offer, Received, Selection, TEXTS, wait_for_input};
use crate::protocol::RpcError;

type Connection = RustConnection<DefaultStream>;

const ANSWER: Duration = Duration::from_secs(2);
// How long the compositor may take to learn the types of an offer it passes to Wayland's programs.
const BRIDGE: Duration = Duration::from_secs(1);
// Larger contents go in parts of this size (INCR).
const PART: usize = 256 * 1024;
const MAX_TRANSFERS: usize = 32;
const TRANSFER: Duration = Duration::from_secs(60);

x11rb::atom_manager! {
    Atoms: AtomCookies {
        CLIPBOARD,
        TARGETS,
        MULTIPLE,
        TIMESTAMP,
        ATOM_PAIR,
        INCR,
        UTF8_STRING,
        OSMATES_CLIPBOARD,
        OSMATES_TIME,
    }
}

fn failed(error: impl std::fmt::Display) -> RpcError {
    RpcError::failed(format!("the X server's clipboard: {error}"))
}

#[cfg(target_os = "linux")]
pub fn connect(bridged: bool) -> Result<Arc<dyn Selection>, RpcError> {
    let open = || x11rb::connect(None).map_err(|error| failed(format!("cannot connect: {error}")));
    on([open()?, open()?], bridged)
}

// Two connections to one server, each with its screen.
pub fn on(
    [(owner, screen), (reader, other)]: [(Connection, usize); 2],
    bridged: bool,
) -> Result<Arc<dyn Selection>, RpcError> {
    let atoms = Atoms::new(&owner)
        .map_err(failed)?
        .reply()
        .map_err(failed)?;
    let window = make_window(&owner, screen)?;
    owner
        .xfixes_query_version(5, 0)
        .map_err(failed)?
        .reply()
        .map_err(failed)?;
    owner
        .xfixes_select_selection_input(
            window,
            atoms.CLIPBOARD,
            SelectionEventMask::SET_SELECTION_OWNER
                | SelectionEventMask::SELECTION_WINDOW_DESTROY
                | SelectionEventMask::SELECTION_CLIENT_CLOSE,
        )
        .map_err(failed)?
        .check()
        .map_err(failed)?;
    let shared = Arc::new(Shared {
        current: Mutex::new(Current::default()),
        changed: Condvar::new(),
    });
    let owner = Arc::new(owner);
    let part = PART.min(owner.maximum_request_bytes() / 2);
    let mut answers = Answers {
        connection: Arc::clone(&owner),
        window,
        atoms,
        part,
        shared: Arc::clone(&shared),
        transfers: HashMap::new(),
    };
    thread::Builder::new()
        .name("selection owner".into())
        .spawn(move || answers.serve())
        .map_err(failed)?;
    Ok(Arc::new(Client {
        reader: Mutex::new(Reader {
            window: make_window(&reader, other)?,
            connection: reader,
            screen: other,
            atoms,
        }),
        owner,
        window,
        atoms,
        bridged,
        shared,
    }))
}

fn make_window(connection: &Connection, screen: usize) -> Result<Window, RpcError> {
    let window = connection.generate_id().map_err(failed)?;
    connection
        .create_window(
            0,
            window,
            connection.setup().roots[screen].root,
            0,
            0,
            1,
            1,
            0,
            WindowClass::INPUT_ONLY,
            0,
            &CreateWindowAux::new().event_mask(EventMask::PROPERTY_CHANGE),
        )
        .map_err(failed)?
        .check()
        .map_err(failed)?;
    Ok(window)
}

#[derive(Default)]
struct Current {
    changes: u64,
    owns: bool,
    // What a set asks for: Some(None) clears.
    wanted: Option<Option<Offer>>,
    held: Held,
    // The changes when the last set took the clipboard.
    taken: Option<u64>,
    // Whether another client asked for the types since.
    described: bool,
    ended: Option<String>,
}

// What the selection answers with, by the atom of each type.
#[derive(Default, Clone)]
struct Held {
    types: Vec<(Atom, Arc<[u8]>)>,
    time: u32,
}

struct Shared {
    current: Mutex<Current>,
    changed: Condvar,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, Current> {
        self.current
            .lock()
            .expect("the selection lock is never poisoned")
    }

    fn wait<'a>(
        &self,
        current: MutexGuard<'a, Current>,
        wait: Duration,
        until: impl Fn(&Current) -> bool,
    ) -> MutexGuard<'a, Current> {
        self.changed
            .wait_timeout_while(current, wait, |current| {
                !until(current) && current.ended.is_none()
            })
            .expect("the selection lock is never poisoned")
            .0
    }
}

impl Current {
    fn check(&self) -> Result<(), RpcError> {
        self.ended
            .as_ref()
            .map_or(Ok(()), |reason| Err(failed(reason)))
    }
}

struct Client {
    owner: Arc<Connection>,
    window: Window,
    atoms: Atoms,
    bridged: bool,
    shared: Arc<Shared>,
    reader: Mutex<Reader>,
}

impl Client {
    fn reader(&self) -> MutexGuard<'_, Reader> {
        self.reader
            .lock()
            .expect("the reader lock is never poisoned")
    }
}

impl Selection for Client {
    fn changes(&self) -> Result<u64, RpcError> {
        let current = self.shared.lock();
        current.check()?;
        Ok(current.changes)
    }

    fn owns(&self) -> bool {
        self.shared.lock().owns
    }

    fn types(&self, deadline: Instant) -> Result<Option<Vec<String>>, RpcError> {
        self.shared.lock().check()?;
        self.reader().types(deadline)
    }

    fn receive(
        &self,
        kind: &str,
        limit: usize,
        deadline: Instant,
    ) -> Result<Option<Received>, RpcError> {
        self.shared.lock().check()?;
        self.reader().receive(kind, limit, deadline)
    }

    // The server takes an owner only with its own time, which a change of a property of the window's gives.
    fn offer(&self, offer: Option<Offer>) -> Result<u64, RpcError> {
        let clears = offer.is_none();
        let mut current = self.shared.lock();
        current.check()?;
        current.wanted = Some(offer);
        current.taken = None;
        current.described = false;
        self.owner
            .change_property8(
                PropMode::REPLACE,
                self.window,
                self.atoms.OSMATES_TIME,
                AtomEnum::STRING,
                b"",
            )
            .map_err(failed)?;
        self.owner.flush().map_err(failed)?;
        let mut current = self
            .shared
            .wait(current, ANSWER, |current| current.taken.is_some());
        current.check()?;
        let Some(taken) = current.taken else {
            current.wanted = None;
            return Err(failed("another program kept it"));
        };
        if self.bridged && !clears {
            current = self
                .shared
                .wait(current, BRIDGE, |current| current.described);
            current.check()?;
        }
        Ok(taken)
    }
}

// MARK: The owner's side

struct Transfer {
    bytes: Arc<[u8]>,
    sent: usize,
    kind: Atom,
    started: Instant,
}

struct Answers {
    connection: Arc<Connection>,
    window: Window,
    atoms: Atoms,
    part: usize,
    shared: Arc<Shared>,
    transfers: HashMap<(Window, Atom), Transfer>,
}

type Sent = Result<(), Box<dyn std::error::Error>>;

impl Answers {
    fn serve(&mut self) {
        let error = loop {
            let event = match self.connection.wait_for_event() {
                Ok(event) => event,
                Err(error) => break error.to_string(),
            };
            let handled = match event {
                Event::PropertyNotify(event)
                    if event.window == self.window && event.atom == self.atoms.OSMATES_TIME =>
                {
                    self.take(event.time)
                }
                Event::PropertyNotify(event) if event.state == Property::DELETE => {
                    self.send_part((event.window, event.atom))
                }
                Event::XfixesSelectionNotify(event) => {
                    self.note_owner(event.owner);
                    Ok(())
                }
                Event::SelectionRequest(event) => self.answer(&event),
                // A requestor's window that went away among them.
                _ => Ok(()),
            };
            if let Err(error) = handled {
                break error.to_string();
            }
        };
        self.shared.lock().ended = Some(error);
        self.shared.changed.notify_all();
    }

    fn take(&mut self, time: u32) -> Sent {
        let Some(wanted) = self.shared.lock().wanted.clone() else {
            return Ok(());
        };
        let owner = match &wanted {
            Some(offer) => {
                let held = self.held(offer, time)?;
                self.shared.lock().held = held;
                self.window
            }
            None => NONE,
        };
        self.connection
            .set_selection_owner(owner, self.atoms.CLIPBOARD, time)?;
        self.connection.flush()?;
        Ok(())
    }

    fn held(&self, offer: &Offer, time: u32) -> Result<Held, Box<dyn std::error::Error>> {
        let cookies = offer
            .types
            .iter()
            .map(|(kind, _)| self.connection.intern_atom(false, kind.as_bytes()))
            .collect::<Result<Vec<_>, _>>()?;
        let mut types = Vec::new();
        for (cookie, (_, bytes)) in cookies.into_iter().zip(&offer.types) {
            types.push((cookie.reply()?.atom, Arc::clone(bytes)));
        }
        Ok(Held { types, time })
    }

    fn note_owner(&mut self, owner: Window) {
        let mut current = self.shared.lock();
        let owns = owner == self.window;
        if !owns {
            current.changes += 1;
        }
        current.owns = owns;
        let answers = current
            .wanted
            .as_ref()
            .is_some_and(|wanted| wanted.is_some() == owns && (owns || owner == NONE));
        if answers {
            current.wanted = None;
            current.taken = Some(current.changes);
        }
        if !owns {
            current.held = Held::default();
        }
        drop(current);
        self.shared.changed.notify_all();
    }

    fn answer(&mut self, request: &SelectionRequestEvent) -> Sent {
        let held = self.shared.lock().held.clone();
        // An obsolete client names no property, and means the target's own name (ICCCM 2.2).
        let property = if request.property == NONE {
            request.target
        } else {
            request.property
        };
        let given = request.owner == self.window
            && request.selection == self.atoms.CLIPBOARD
            && !held.types.is_empty()
            && if request.target == self.atoms.MULTIPLE {
                self.answer_multiple(&held, request.requestor, property)?
            } else {
                self.give(&held, request.requestor, request.target, property)?
            };
        self.connection.send_event(
            false,
            request.requestor,
            EventMask::NO_EVENT,
            SelectionNotifyEvent {
                response_type: SELECTION_NOTIFY_EVENT,
                sequence: 0,
                time: request.time,
                requestor: request.requestor,
                selection: request.selection,
                target: request.target,
                property: if given { property } else { NONE },
            },
        )?;
        self.connection.flush()?;
        if given && request.target == self.atoms.TARGETS {
            self.shared.lock().described = true;
            self.shared.changed.notify_all();
        }
        Ok(())
    }

    // Pairs of a target and a property; a target that is refused goes back as none.
    fn answer_multiple(
        &mut self,
        held: &Held,
        requestor: Window,
        property: Atom,
    ) -> Result<bool, Box<dyn std::error::Error>> {
        let Ok(reply) = self
            .connection
            .get_property(false, requestor, property, AtomEnum::ANY, 0, 512)?
            .reply()
        else {
            return Ok(false);
        };
        let Some(pairs) = reply.value32() else {
            return Ok(false);
        };
        let mut pairs: Vec<Atom> = pairs.collect();
        for pair in pairs.as_chunks_mut::<2>().0 {
            if pair[0] == self.atoms.MULTIPLE || !self.give(held, requestor, pair[0], pair[1])? {
                pair[0] = NONE;
            }
        }
        self.connection.change_property32(
            PropMode::REPLACE,
            requestor,
            property,
            self.atoms.ATOM_PAIR,
            &pairs,
        )?;
        Ok(true)
    }

    fn give(
        &mut self,
        held: &Held,
        requestor: Window,
        target: Atom,
        property: Atom,
    ) -> Result<bool, Box<dyn std::error::Error>> {
        if target == self.atoms.TARGETS {
            let own = [
                self.atoms.TARGETS,
                self.atoms.MULTIPLE,
                self.atoms.TIMESTAMP,
            ];
            let types: Vec<Atom> = own
                .into_iter()
                .chain(held.types.iter().map(|(kind, _)| *kind))
                .collect();
            self.connection.change_property32(
                PropMode::REPLACE,
                requestor,
                property,
                AtomEnum::ATOM,
                &types,
            )?;
            return Ok(true);
        }
        if target == self.atoms.TIMESTAMP {
            self.connection.change_property32(
                PropMode::REPLACE,
                requestor,
                property,
                AtomEnum::INTEGER,
                &[held.time],
            )?;
            return Ok(true);
        }
        let Some((_, bytes)) = held.types.iter().find(|(kind, _)| *kind == target) else {
            return Ok(false);
        };
        if bytes.len() <= self.part {
            self.connection.change_property8(
                PropMode::REPLACE,
                requestor,
                property,
                target,
                bytes,
            )?;
            return Ok(true);
        }
        self.transfers
            .retain(|_, transfer| transfer.started.elapsed() < TRANSFER);
        if self.transfers.len() >= MAX_TRANSFERS {
            return Ok(false);
        }
        self.connection.change_window_attributes(
            requestor,
            &ChangeWindowAttributesAux::new().event_mask(EventMask::PROPERTY_CHANGE),
        )?;
        self.transfers.insert(
            (requestor, property),
            Transfer {
                bytes: Arc::clone(bytes),
                sent: 0,
                kind: target,
                started: Instant::now(),
            },
        );
        self.connection.change_property32(
            PropMode::REPLACE,
            requestor,
            property,
            self.atoms.INCR,
            &[bytes.len() as u32],
        )?;
        Ok(true)
    }

    // The requestor deletes the property to ask for the next part; one with no bytes ends the transfer.
    fn send_part(&mut self, place: (Window, Atom)) -> Sent {
        let Some(transfer) = self.transfers.get_mut(&place) else {
            return Ok(());
        };
        let end = (transfer.sent + self.part).min(transfer.bytes.len());
        self.connection.change_property8(
            PropMode::REPLACE,
            place.0,
            place.1,
            transfer.kind,
            &transfer.bytes[transfer.sent..end],
        )?;
        self.connection.flush()?;
        if transfer.sent == end {
            self.transfers.remove(&place);
        } else {
            transfer.sent = end;
        }
        Ok(())
    }
}

// MARK: The reader's side

struct Reader {
    connection: Connection,
    screen: usize,
    window: Window,
    atoms: Atoms,
}

impl Reader {
    fn types(&mut self, deadline: Instant) -> Result<Option<Vec<String>>, RpcError> {
        let owner = self
            .connection
            .get_selection_owner(self.atoms.CLIPBOARD)
            .map_err(failed)?
            .reply()
            .map_err(failed)?
            .owner;
        if owner == NONE {
            return Ok(None);
        }
        let targets = self.atoms.TARGETS;
        let bytes = match self.convert(targets, MAX_TYPES * 4, deadline)? {
            Some(Received::Bytes(bytes) | Received::TooLarge(_, bytes)) => bytes,
            // An owner that names no types has text at best, and may be a password manager.
            None => return Ok(Some(vec![TEXTS[1].into(), CONCEALED.into()])),
        };
        let cookies = bytes
            .as_chunks::<4>()
            .0
            .iter()
            .take(MAX_TYPES)
            .map(|atom| self.connection.get_atom_name(u32::from_ne_bytes(*atom)))
            .collect::<Result<Vec<_>, _>>()
            .map_err(failed)?;
        let names = cookies
            .into_iter()
            .filter_map(|cookie| String::from_utf8(cookie.reply().ok()?.name).ok())
            .collect();
        Ok(Some(names))
    }

    fn receive(
        &mut self,
        kind: &str,
        limit: usize,
        deadline: Instant,
    ) -> Result<Option<Received>, RpcError> {
        let target = self
            .connection
            .intern_atom(false, kind.as_bytes())
            .map_err(failed)?
            .reply()
            .map_err(failed)?
            .atom;
        self.convert(target, limit, deadline)
    }

    // A transfer left in the middle ends with its window, so that neither side waits for the other.
    fn convert(
        &mut self,
        target: Atom,
        limit: usize,
        deadline: Instant,
    ) -> Result<Option<Received>, RpcError> {
        let outcome = self.converted(target, limit, deadline);
        if !matches!(outcome, Ok(None | Some(Received::Bytes(_)))) {
            let _ = self.connection.destroy_window(self.window);
            self.window = make_window(&self.connection, self.screen)?;
        }
        outcome
    }

    fn converted(
        &self,
        target: Atom,
        limit: usize,
        deadline: Instant,
    ) -> Result<Option<Received>, RpcError> {
        let (window, place) = (self.window, self.atoms.OSMATES_CLIPBOARD);
        self.connection
            .delete_property(window, place)
            .map_err(failed)?;
        self.connection
            .convert_selection(window, self.atoms.CLIPBOARD, target, place, CURRENT_TIME)
            .map_err(failed)?;
        let property = self.wait(deadline, |event| match event {
            Event::SelectionNotify(event)
                if event.requestor == window && event.target == target =>
            {
                Some(event.property)
            }
            _ => None,
        })?;
        if property == NONE {
            return Ok(None);
        }
        let (kind, bytes) = self.property(limit)?;
        if kind != self.atoms.INCR {
            return Ok(Some(bytes));
        }
        let mut whole = Vec::new();
        loop {
            self.wait(deadline, |event| match event {
                Event::PropertyNotify(event)
                    if event.window == window
                        && event.atom == place
                        && event.state == Property::NEW_VALUE =>
                {
                    Some(())
                }
                _ => None,
            })?;
            let part = match self.property(limit)?.1 {
                Received::Bytes(part) => part,
                large => return Ok(Some(large)),
            };
            if part.is_empty() {
                return Ok(Some(Received::Bytes(whole)));
            }
            whole.extend_from_slice(&part);
            if whole.len() > limit {
                let count = whole.len() as u64;
                whole.truncate(4096);
                return Ok(Some(Received::TooLarge(count, whole)));
            }
        }
    }

    // Reading the last of a property deletes it, which asks an INCR owner for the next part.
    fn property(&self, limit: usize) -> Result<(Atom, Received), RpcError> {
        let mut bytes = Vec::new();
        loop {
            let reply = self
                .connection
                .get_property(
                    true,
                    self.window,
                    self.atoms.OSMATES_CLIPBOARD,
                    AtomEnum::ANY,
                    (bytes.len() / 4) as u32,
                    (PART / 4) as u32,
                )
                .map_err(failed)?
                .reply()
                .map_err(failed)?;
            bytes.extend_from_slice(&reply.value);
            let whole = bytes.len() as u64 + u64::from(reply.bytes_after);
            if whole > limit as u64 {
                bytes.truncate(4096);
                return Ok((reply.type_, Received::TooLarge(whole, bytes)));
            }
            if reply.bytes_after == 0 {
                return Ok((reply.type_, Received::Bytes(bytes)));
            }
        }
    }

    fn wait<T>(
        &self,
        deadline: Instant,
        mut take: impl FnMut(&Event) -> Option<T>,
    ) -> Result<T, RpcError> {
        self.connection.flush().map_err(failed)?;
        loop {
            while let Some(event) = self.connection.poll_for_event().map_err(failed)? {
                if let Some(taken) = take(&event) {
                    return Ok(taken);
                }
            }
            wait_for_input(self.connection.stream().as_raw_fd(), deadline).map_err(failed)?;
        }
    }
}

#[cfg(test)]
mod tests;
