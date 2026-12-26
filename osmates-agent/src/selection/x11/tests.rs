// The client against an X server of the test's own, with only the requests a selection takes, as the X protocol, ICCCM
// and XFIXES say the server answers them.

use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::sync::Arc;

use x11rb::protocol::Request;
use x11rb::protocol::xfixes;
use x11rb::protocol::xproto::*;
use x11rb::x11_utils::{ExtInfoProvider, ExtensionInformation, Serialize};

use super::*;
use crate::selection::{Given, Mark, PNG, Text, URI_LIST, offer, read};

const ROOT: Window = 1;
const XFIXES: u8 = 140;
const XFIXES_EVENT: u8 = 90;
const FIRST_ATOM: Atom = 1000;

struct Extensions;

impl ExtInfoProvider for Extensions {
    fn get_from_major_opcode(&self, major_opcode: u8) -> Option<(&str, ExtensionInformation)> {
        (major_opcode == XFIXES).then_some((
            "XFIXES",
            ExtensionInformation {
                major_opcode,
                first_event: XFIXES_EVENT,
                first_error: 0,
            },
        ))
    }

    fn get_from_event_code(&self, _: u8) -> Option<(&str, ExtensionInformation)> {
        None
    }

    fn get_from_error_code(&self, _: u8) -> Option<(&str, ExtensionInformation)> {
        None
    }
}

#[derive(Default)]
struct Server {
    clients: Vec<UnixStream>,
    sequences: Vec<u16>,
    atoms: Vec<Vec<u8>>,
    // Each window's client.
    windows: HashMap<Window, usize>,
    // Who hears of a window's properties.
    watched: Vec<(Window, usize)>,
    properties: HashMap<(Window, Atom), (Atom, u8, Vec<u8>)>,
    selections: HashMap<Atom, Window>,
    followers: Vec<(usize, Window)>,
    time: u32,
    largest: usize,
}

impl Server {
    fn send(&mut self, client: usize, bytes: &[u8]) {
        let mut bytes = bytes.to_vec();
        bytes.resize(bytes.len().max(32).next_multiple_of(4), 0);
        bytes[2..4].copy_from_slice(&self.sequences[client].to_ne_bytes());
        let _ = self.clients[client].write_all(&bytes);
    }

    fn tell_property(&mut self, window: Window, atom: Atom, state: Property) {
        let time = self.time;
        for (watched, client) in self.watched.clone() {
            if watched == window {
                let event = PropertyNotifyEvent {
                    response_type: PROPERTY_NOTIFY_EVENT,
                    sequence: 0,
                    window,
                    atom,
                    time,
                    state,
                };
                self.send(client, &event.serialize());
            }
        }
    }

    fn select(&mut self, selection: Atom, owner: Window) {
        self.selections.insert(selection, owner);
        for (client, window) in self.followers.clone() {
            let event = xfixes::SelectionNotifyEvent {
                response_type: XFIXES_EVENT,
                subtype: xfixes::SelectionEvent::SET_SELECTION_OWNER,
                sequence: 0,
                window,
                owner,
                selection,
                timestamp: self.time,
                selection_timestamp: self.time,
            };
            self.send(client, &event.serialize());
        }
    }

    fn handle(&mut self, client: usize, request: Request<'_>) {
        self.sequences[client] = self.sequences[client].wrapping_add(1);
        self.time += 1;
        let sequence = self.sequences[client];
        match request {
            Request::QueryExtension(request) => {
                let present = *request.name == *b"XFIXES";
                let reply = QueryExtensionReply {
                    sequence,
                    length: 0,
                    present,
                    major_opcode: if present { XFIXES } else { 0 },
                    first_event: if present { XFIXES_EVENT } else { 0 },
                    first_error: 0,
                };
                self.send(client, &reply.serialize());
            }
            Request::XfixesQueryVersion(_) => {
                let reply = xfixes::QueryVersionReply {
                    sequence,
                    length: 0,
                    major_version: 5,
                    minor_version: 0,
                };
                self.send(client, &reply.serialize());
            }
            Request::XfixesSelectSelectionInput(request) => {
                self.followers.push((client, request.window));
            }
            Request::GetInputFocus(_) => {
                let reply = GetInputFocusReply {
                    revert_to: InputFocus::NONE,
                    sequence,
                    length: 0,
                    focus: ROOT,
                };
                self.send(client, &reply.serialize());
            }
            Request::CreateWindow(request) => {
                self.windows.insert(request.wid, client);
                self.watched.push((request.wid, client));
            }
            // A client hears of a window once, however often it asks.
            Request::ChangeWindowAttributes(request) => {
                if !self.watched.contains(&(request.window, client)) {
                    self.watched.push((request.window, client));
                }
            }
            Request::DestroyWindow(request) => {
                self.windows.remove(&request.window);
                self.watched.retain(|(window, _)| *window != request.window);
                self.properties
                    .retain(|(window, _), _| *window != request.window);
            }
            Request::InternAtom(request) => {
                let known = self.atoms.iter().position(|name| *name == *request.name);
                let at = known.unwrap_or_else(|| {
                    self.atoms.push(request.name.to_vec());
                    self.atoms.len() - 1
                });
                let reply = InternAtomReply {
                    sequence,
                    length: 0,
                    atom: FIRST_ATOM + at as u32,
                };
                self.send(client, &reply.serialize());
            }
            Request::GetAtomName(request) => {
                let name = self.atoms[(request.atom - FIRST_ATOM) as usize].clone();
                let reply = GetAtomNameReply {
                    sequence,
                    length: name.len().div_ceil(4) as u32,
                    name,
                };
                self.send(client, &reply.serialize());
            }
            Request::ChangeProperty(request) => {
                if self.windows.contains_key(&request.window) {
                    self.largest = self.largest.max(request.data.len());
                    self.properties.insert(
                        (request.window, request.property),
                        (request.type_, request.format, request.data.to_vec()),
                    );
                    self.tell_property(request.window, request.property, Property::NEW_VALUE);
                }
            }
            Request::DeleteProperty(request) => {
                if self
                    .properties
                    .remove(&(request.window, request.property))
                    .is_some()
                {
                    self.tell_property(request.window, request.property, Property::DELETE);
                }
            }
            Request::GetProperty(request) => self.get_property(client, sequence, &request),
            Request::GetSelectionOwner(request) => {
                let reply = GetSelectionOwnerReply {
                    sequence,
                    length: 0,
                    owner: self
                        .selections
                        .get(&request.selection)
                        .copied()
                        .unwrap_or(NONE),
                };
                self.send(client, &reply.serialize());
            }
            Request::SetSelectionOwner(request) => {
                assert!(request.time != CURRENT_TIME, "ICCCM 2.1 asks for a time");
                self.select(request.selection, request.owner);
            }
            Request::ConvertSelection(request) => {
                let owner = self
                    .selections
                    .get(&request.selection)
                    .copied()
                    .unwrap_or(NONE);
                let Some(&other) = self.windows.get(&owner) else {
                    let none = SelectionNotifyEvent {
                        response_type: SELECTION_NOTIFY_EVENT,
                        sequence: 0,
                        time: request.time,
                        requestor: request.requestor,
                        selection: request.selection,
                        target: request.target,
                        property: NONE,
                    };
                    return self.send(client, &none.serialize());
                };
                let event = SelectionRequestEvent {
                    response_type: SELECTION_REQUEST_EVENT,
                    sequence: 0,
                    time: request.time,
                    owner,
                    requestor: request.requestor,
                    selection: request.selection,
                    target: request.target,
                    property: request.property,
                };
                self.send(other, &event.serialize());
            }
            Request::SendEvent(request) => {
                if let Some(&to) = self.windows.get(&request.destination) {
                    let mut event = request.event.to_vec();
                    event[0] |= 0x80;
                    self.send(to, &event);
                }
            }
            _ => panic!("a request the server does not know"),
        }
    }

    fn get_property(&mut self, client: usize, sequence: u16, request: &GetPropertyRequest) {
        let place = (request.window, request.property);
        let (type_, format, whole) =
            self.properties
                .get(&place)
                .cloned()
                .unwrap_or((NONE, 0, Vec::new()));
        let start = (request.long_offset as usize * 4).min(whole.len());
        let end = (start + request.long_length as usize * 4).min(whole.len());
        let value = whole[start..end].to_vec();
        let bytes_after = (whole.len() - end) as u32;
        let reply = GetPropertyReply {
            format,
            sequence,
            length: value.len().div_ceil(4) as u32,
            type_,
            bytes_after,
            value_len: (value.len() / usize::from(format / 8).max(1)) as u32,
            value,
        };
        self.send(client, &reply.serialize());
        if request.delete && bytes_after == 0 && self.properties.remove(&place).is_some() {
            self.tell_property(place.0, place.1, Property::DELETE);
        }
    }
}

fn setup(client: usize) -> Vec<u8> {
    let mut setup = Setup {
        status: 1,
        protocol_major_version: 11,
        protocol_minor_version: 0,
        length: 0,
        release_number: 1,
        resource_id_base: (client as u32 + 1) << 21,
        resource_id_mask: (1 << 21) - 1,
        motion_buffer_size: 0,
        maximum_request_length: u16::MAX,
        image_byte_order: ImageOrder::LSB_FIRST,
        bitmap_format_bit_order: ImageOrder::LSB_FIRST,
        bitmap_format_scanline_unit: 32,
        bitmap_format_scanline_pad: 32,
        min_keycode: 8,
        max_keycode: 255,
        vendor: Vec::new(),
        pixmap_formats: Vec::new(),
        roots: vec![Screen {
            root: ROOT,
            ..Screen::default()
        }],
    };
    setup.length = (setup.serialize().len() / 4 - 2) as u16;
    setup.serialize()
}

fn read_exactly(stream: &mut UnixStream, count: usize) -> Option<Vec<u8>> {
    let mut bytes = vec![0; count];
    stream.read_exact(&mut bytes).ok()?;
    Some(bytes)
}

// Requests until the client goes away, when what it owned has no owner.
fn serve(server: &Mutex<Server>, client: usize, mut stream: UnixStream) {
    while let Some(head) = read_exactly(&mut stream, 4) {
        let length = usize::from(u16::from_ne_bytes([head[2], head[3]]));
        let Some(body) = read_exactly(&mut stream, (length - 1) * 4) else {
            break;
        };
        let header = x11rb::x11_utils::RequestHeader {
            major_opcode: head[0],
            minor_opcode: head[1],
            remaining_length: length as u32 - 1,
        };
        let request = Request::parse(header, &body, &mut Vec::new(), &Extensions).unwrap();
        server.lock().unwrap().handle(client, request);
    }
    let mut server = server.lock().unwrap();
    server.windows.retain(|_, owner| *owner != client);
    server.watched.retain(|(_, watcher)| *watcher != client);
    server.followers.retain(|(follower, _)| *follower != client);
    let gone: Vec<Atom> = server
        .selections
        .iter()
        .filter(|(_, owner)| **owner != NONE && !server.windows.contains_key(owner))
        .map(|(selection, _)| *selection)
        .collect();
    for selection in gone {
        server.select(selection, NONE);
    }
}

fn join(server: &Arc<Mutex<Server>>) -> (Connection, usize) {
    let (theirs, mut ours) = UnixStream::pair().unwrap();
    let client = {
        let mut server = server.lock().unwrap();
        server.clients.push(ours.try_clone().unwrap());
        server.sequences.push(0);
        server.clients.len() - 1
    };
    let server = Arc::clone(server);
    thread::spawn(move || {
        let asked = read_exactly(&mut ours, 12).unwrap();
        assert_eq!((asked[6], asked[8]), (0, 0), "no authority is asked for");
        ours.write_all(&setup(client)).unwrap();
        serve(&server, client, ours);
    });
    let stream = DefaultStream::from_unix_stream(theirs).unwrap().0;
    (RustConnection::connect_to_stream(stream, 0).unwrap(), 0)
}

fn program(server: &Arc<Mutex<Server>>, bridged: bool) -> Arc<dyn Selection> {
    on([join(server), join(server)], bridged).unwrap()
}

fn soon() -> Instant {
    Instant::now() + Duration::from_secs(10)
}

fn wait_for(what: impl Fn() -> bool) {
    let until = soon();
    while !what() {
        assert!(Instant::now() < until, "it did not happen in time");
        thread::sleep(Duration::from_millis(5));
    }
}

fn given<'a>() -> Given<'a> {
    Given {
        mark: None,
        concealed: false,
        text: None,
        png: None,
        pixels: None,
        files: None,
    }
}

#[test]
fn two_programs_copy_from_each_other() {
    let server = Arc::new(Mutex::new(Server::default()));
    let helper = program(&server, false);
    let other = program(&server, false);
    assert_eq!(helper.types(soon()).unwrap(), None);
    let before = helper.changes().unwrap();

    other
        .offer(
            offer(&Given {
                files: Some(&[b"/home/me/a b"]),
                ..given()
            })
            .unwrap(),
        )
        .unwrap();
    wait_for(|| helper.changes().unwrap() == before + 1);
    let copied = read(&*helper, soon()).unwrap();
    assert_eq!(copied.files, Some(vec![b"/home/me/a b".to_vec()]));
    assert_eq!((copied.mark, copied.concealed), (None, false));

    let taken = helper
        .offer(
            offer(&Given {
                mark: Some(Mark::Mac),
                concealed: true,
                text: Some("Xin chào".as_bytes()),
                pixels: Some((1, 1, &[1, 2, 3, 255])),
                ..given()
            })
            .unwrap(),
        )
        .unwrap();
    assert_eq!(taken, before + 1, "the helper's own offer is no change");
    assert!(helper.owns());
    wait_for(|| !other.owns());
    let copied = read(&*other, soon()).unwrap();
    assert_eq!(
        copied.text,
        Some(Text::Bytes("Xin chào".as_bytes().to_vec()))
    );
    assert_eq!((copied.mark, copied.concealed), (Some(Mark::Mac), true));
    assert!(copied.picture.is_some());

    assert_eq!(helper.offer(None).unwrap(), taken + 1);
    assert!(!helper.owns());
    assert_eq!(other.types(soon()).unwrap(), None);
}

#[test]
fn a_large_copy_goes_in_parts() {
    let server = Arc::new(Mutex::new(Server::default()));
    let helper = program(&server, false);
    let other = program(&server, false);
    let long: Vec<u8> = (0..3_000_001u32).map(|at| b'a' + (at % 26) as u8).collect();
    helper
        .offer(
            offer(&Given {
                text: Some(&long),
                ..given()
            })
            .unwrap(),
        )
        .unwrap();
    assert_eq!(
        read(&*other, soon()).unwrap().text,
        Some(Text::Bytes(long.clone()))
    );
    assert!(server.lock().unwrap().largest <= PART);
    assert!(matches!(
        other.receive("text/plain", 1_000_000, soon()).unwrap(),
        Some(Received::TooLarge(bytes, start)) if bytes > 1_000_000 && start[..] == long[..4096]
    ));
    assert_eq!(
        other.receive("text/plain", long.len(), soon()).unwrap(),
        Some(Received::Bytes(long)),
        "a transfer that was left does not disturb the next"
    );
    assert_eq!(other.receive(PNG, 10, soon()).unwrap(), None);
}

#[test]
fn an_owner_that_goes_away_leaves_an_empty_clipboard() {
    let server = Arc::new(Mutex::new(Server::default()));
    let helper = program(&server, false);
    let (connection, screen) = join(&server);
    let window = make_window(&connection, screen).unwrap();
    let clipboard = connection
        .intern_atom(false, b"CLIPBOARD")
        .unwrap()
        .reply()
        .unwrap()
        .atom;
    connection
        .set_selection_owner(window, clipboard, 1u32)
        .unwrap()
        .check()
        .unwrap();
    wait_for(|| helper.changes().unwrap() == 1);
    let started = Instant::now();
    let error = helper
        .types(Instant::now() + Duration::from_millis(100))
        .unwrap_err();
    assert!(error.message.contains("in time"), "{}", error.message);
    assert!(started.elapsed() < Duration::from_secs(5));
    drop(connection);
    wait_for(|| helper.changes().unwrap() == 2);
    assert_eq!(helper.types(soon()).unwrap(), None);
}

// Xwayland's compositor reads the types before Wayland's programs hear of the copy, so the paste shortcut must wait.
#[test]
fn a_bridged_offer_waits_for_the_compositor_to_read_its_types() {
    let server = Arc::new(Mutex::new(Server::default()));
    let helper = program(&server, true);
    let compositor = program(&server, false);
    let read_types = thread::spawn(move || {
        wait_for(|| compositor.changes().unwrap() == 1);
        thread::sleep(Duration::from_millis(100));
        compositor.types(soon()).unwrap().unwrap()
    });
    let started = Instant::now();
    helper
        .offer(
            offer(&Given {
                files: Some(&[b"/a"]),
                ..given()
            })
            .unwrap(),
        )
        .unwrap();
    assert!(started.elapsed() >= Duration::from_millis(100));
    assert!(read_types.join().unwrap().contains(&URI_LIST.to_string()));
}

#[test]
fn a_server_that_went_away_fails_every_call() {
    let server = Arc::new(Mutex::new(Server::default()));
    let helper = program(&server, false);
    for client in &server.lock().unwrap().clients {
        client.shutdown(std::net::Shutdown::Both).unwrap();
    }
    wait_for(|| helper.changes().is_err());
    assert!(helper.types(soon()).is_err());
}
