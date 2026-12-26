// The clipboard of a compositor with data control, which a program without a window may read and own:
// ext-data-control-v1 (wayland-protocols), and wlr-data-control-unstable-v1 for the compositors from before it.

use std::io::{self, Read, Write};
use std::os::fd::{AsFd, AsRawFd, OwnedFd};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use wayland_client::Connection;

use super::{MAX_TYPES, Offer, Received, Selection, wait_for_input};
use crate::protocol::RpcError;

// The compositor's answer to a request, as it takes no program for one.
const ANSWER: Duration = Duration::from_secs(2);
const MAX_WRITERS: usize = 32;

#[cfg(target_os = "linux")]
pub fn connect() -> Result<Option<Arc<dyn Selection>>, RpcError> {
    let connection = Connection::connect_to_env()
        .map_err(|error| RpcError::failed(format!("cannot connect to it: {error}")))?;
    on(connection)
}

// None when the compositor has neither protocol.
pub fn on(connection: Connection) -> Result<Option<Arc<dyn Selection>>, RpcError> {
    if let Some(selection) = ext::open(&connection)? {
        return Ok(Some(selection));
    }
    wlr::open(&connection)
}

fn failed(error: impl std::fmt::Display) -> RpcError {
    RpcError::failed(format!("the compositor's clipboard: {error}"))
}

// What the event thread keeps for the clipboard's; `D` and `S` are the protocol's offer and source.
struct Current<D, S> {
    changes: u64,
    offered: Option<(D, Vec<String>)>,
    source: Option<S>,
    owns: bool,
    // The type that names the helper's newest offer until the compositor has answered it: a clipboard manager that
    // takes the copy over may offer it too. Then the changes when the offer took the clipboard.
    name: Option<String>,
    taken: u64,
    answered: u64,
    ended: Option<String>,
}

struct Shared<D, S> {
    current: Mutex<Current<D, S>>,
    changed: Condvar,
}

impl<D, S> Shared<D, S> {
    fn lock(&self) -> MutexGuard<'_, Current<D, S>> {
        self.current
            .lock()
            .expect("the selection lock is never poisoned")
    }
}

impl<D, S> Current<D, S> {
    fn check(&self) -> Result<(), RpcError> {
        self.ended
            .as_ref()
            .map_or(Ok(()), |reason| Err(failed(reason)))
    }
}

fn read_pipe(mut pipe: io::PipeReader, limit: usize, deadline: Instant) -> io::Result<Received> {
    let mut bytes = Vec::new();
    let mut buffer = vec![0; 256 * 1024];
    loop {
        wait_for_input(pipe.as_raw_fd(), deadline)?;
        let read = pipe.read(&mut buffer)?;
        if read == 0 {
            return Ok(Received::Bytes(bytes));
        }
        bytes.extend_from_slice(&buffer[..read]);
        if bytes.len() > limit {
            let count = bytes.len() as u64;
            bytes.truncate(4096);
            return Ok(Received::TooLarge(count, bytes));
        }
    }
}

// Off the event thread: a program that asks and does not read would hold up every other.
fn write_out(writers: &Arc<AtomicUsize>, bytes: Arc<[u8]>, pipe: OwnedFd) {
    if writers.fetch_add(1, Ordering::SeqCst) >= MAX_WRITERS {
        writers.fetch_sub(1, Ordering::SeqCst);
        return;
    }
    let done = Arc::clone(writers);
    let started = thread::Builder::new()
        .name("clipboard writer".into())
        .spawn(move || {
            // SAFETY: changes the flags of a descriptor this thread owns.
            unsafe {
                let flags = libc::fcntl(pipe.as_raw_fd(), libc::F_GETFL);
                libc::fcntl(pipe.as_raw_fd(), libc::F_SETFL, flags & !libc::O_NONBLOCK);
            }
            let _ = std::fs::File::from(pipe).write_all(&bytes);
            done.fetch_sub(1, Ordering::SeqCst);
        });
    if started.is_err() {
        writers.fetch_sub(1, Ordering::SeqCst);
    }
}

macro_rules! data_control {
    ($module:ident, $versions:expr, $manager:path as $Manager:ident, $device:path as $Device:ident,
     $offer:path as $DataOffer:ident, $source:path as $Source:ident) => {
        mod $module {
            use std::collections::HashMap;
            use std::hash::{BuildHasher, Hasher, RandomState};

            use wayland_client::backend::ObjectId;
            use wayland_client::globals::{BindError, GlobalListContents, registry_queue_init};
            use wayland_client::protocol::{wl_callback, wl_registry, wl_seat};
            use wayland_client::{Dispatch, Proxy, QueueHandle, event_created_child};

            use $device::{self as device, $Device};
            use $manager::{self as manager, $Manager};
            use $offer::{self as offer, $DataOffer};
            use $source::{self as source, $Source};

            use super::*;

            struct Client {
                shared: Arc<Shared<$DataOffer, $Source>>,
                connection: Connection,
                queue: QueueHandle<Events>,
                manager: $Manager,
                device: $Device,
            }

            struct Events {
                shared: Arc<Shared<$DataOffer, $Source>>,
                // The types of offers the compositor described and has not given a place yet.
                described: HashMap<ObjectId, Vec<String>>,
                writers: Arc<AtomicUsize>,
            }

            pub fn open(connection: &Connection) -> Result<Option<Arc<dyn Selection>>, RpcError> {
                let (globals, mut queue) =
                    registry_queue_init::<Events>(connection).map_err(failed)?;
                let handle = queue.handle();
                let manager: $Manager = match globals.bind(&handle, $versions, ()) {
                    Ok(manager) => manager,
                    Err(BindError::NotPresent | BindError::UnsupportedVersion) => return Ok(None),
                };
                let seat: wl_seat::WlSeat = globals.bind(&handle, 1..=1, ()).map_err(failed)?;
                let device = manager.get_data_device(&seat, &handle, ());
                let shared = Arc::new(Shared {
                    current: Mutex::new(Current {
                        changes: 0,
                        offered: None,
                        source: None,
                        owns: false,
                        name: None,
                        taken: 0,
                        answered: 0,
                        ended: None,
                    }),
                    changed: Condvar::new(),
                });
                let mut events = Events {
                    shared: Arc::clone(&shared),
                    described: HashMap::new(),
                    writers: Arc::new(AtomicUsize::new(0)),
                };
                // What the clipboard holds now comes with the device.
                queue.roundtrip(&mut events).map_err(failed)?;
                let ends = Arc::clone(&shared);
                thread::Builder::new()
                    .name("compositor".into())
                    .spawn(move || {
                        let error = loop {
                            if let Err(error) = queue.blocking_dispatch(&mut events) {
                                break error;
                            }
                        };
                        ends.lock()
                            .ended
                            .get_or_insert_with(|| error.to_string());
                        ends.changed.notify_all();
                    })
                    .map_err(failed)?;
                Ok(Some(Arc::new(Client {
                    shared,
                    connection: connection.clone(),
                    queue: handle,
                    manager,
                    device,
                })))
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

                fn types(&self, _: Instant) -> Result<Option<Vec<String>>, RpcError> {
                    let current = self.shared.lock();
                    current.check()?;
                    Ok(current.offered.as_ref().map(|(_, types)| types.clone()))
                }

                fn receive(
                    &self,
                    kind: &str,
                    limit: usize,
                    deadline: Instant,
                ) -> Result<Option<Received>, RpcError> {
                    let (reader, writer) = io::pipe().map_err(failed)?;
                    {
                        let current = self.shared.lock();
                        current.check()?;
                        let Some((offered, _)) = &current.offered else {
                            return Ok(None);
                        };
                        offered.receive(kind.to_string(), writer.as_fd());
                        self.connection.flush().map_err(failed)?;
                    }
                    drop(writer);
                    read_pipe(reader, limit, deadline).map(Some).map_err(failed)
                }

                fn offer(&self, offer: Option<Offer>) -> Result<u64, RpcError> {
                    let mut current = self.shared.lock();
                    current.check()?;
                    let source = offer.map(|offer| {
                        let name = format!(
                            "application/vnd.osmates.clipboard.{:016x}",
                            RandomState::new().build_hasher().finish()
                        );
                        let source =
                            self.manager
                                .create_data_source(&self.queue, offer.clone());
                        for (kind, _) in &offer.types {
                            source.offer(kind.clone());
                        }
                        source.offer(name.clone());
                        current.name = Some(name);
                        source
                    });
                    self.device.set_selection(source.as_ref());
                    current.owns = source.is_some();
                    current.source = source;
                    current.taken = current.changes;
                    let asked = current.answered + 1;
                    self.connection.display().sync(&self.queue, asked);
                    self.connection.flush().map_err(failed)?;
                    let (current, _) = self
                        .shared
                        .changed
                        .wait_timeout_while(current, ANSWER, |current| {
                            current.answered < asked && current.ended.is_none()
                        })
                        .expect("the selection lock is never poisoned");
                    current.check()?;
                    if current.answered < asked {
                        return Err(failed("it did not answer in time"));
                    }
                    Ok(if current.source.is_some() {
                        current.taken
                    } else {
                        current.changes
                    })
                }
            }

            impl Events {
                fn show(&mut self, offered: Option<$DataOffer>) {
                    let types = offered
                        .as_ref()
                        .and_then(|offered| self.described.remove(&offered.id()));
                    let mut current = self.shared.lock();
                    let own = types.as_ref().is_some_and(|types| {
                        current
                            .name
                            .as_ref()
                            .is_some_and(|name| types.contains(name))
                    });
                    if own {
                        current.taken = current.changes;
                    } else {
                        current.changes += 1;
                    }
                    current.owns = own;
                    if let Some((old, _)) = current.offered.take() {
                        old.destroy();
                    }
                    current.offered = offered.map(|offered| (offered, types.unwrap_or_default()));
                    self.shared.changed.notify_all();
                }
            }

            impl Dispatch<$Device, ()> for Events {
                fn event(
                    state: &mut Self,
                    _: &$Device,
                    event: device::Event,
                    _: &(),
                    _: &Connection,
                    _: &QueueHandle<Self>,
                ) {
                    match event {
                        device::Event::DataOffer { id } => {
                            state.described.insert(id.id(), Vec::new());
                        }
                        device::Event::Selection { id } => state.show(id),
                        device::Event::PrimarySelection { id: Some(id) } => {
                            state.described.remove(&id.id());
                            id.destroy();
                        }
                        device::Event::Finished => {
                            state.shared.lock().ended = Some("its seat is gone".into());
                            state.shared.changed.notify_all();
                        }
                        _ => {}
                    }
                }

                event_created_child!(Events, $Device, [
                    device::EVT_DATA_OFFER_OPCODE => ($DataOffer, ()),
                ]);
            }

            impl Dispatch<$DataOffer, ()> for Events {
                fn event(
                    state: &mut Self,
                    offer: &$DataOffer,
                    event: offer::Event,
                    _: &(),
                    _: &Connection,
                    _: &QueueHandle<Self>,
                ) {
                    if let offer::Event::Offer { mime_type } = event
                        && let Some(types) = state.described.get_mut(&offer.id())
                        && types.len() < MAX_TYPES
                    {
                        types.push(mime_type);
                    }
                }
            }

            impl Dispatch<$Source, Offer> for Events {
                fn event(
                    state: &mut Self,
                    source: &$Source,
                    event: source::Event,
                    offer: &Offer,
                    _: &Connection,
                    _: &QueueHandle<Self>,
                ) {
                    match event {
                        source::Event::Send { mime_type, fd } => {
                            if let Some(bytes) = offer.bytes(&mime_type) {
                                write_out(&state.writers, bytes, fd);
                            }
                        }
                        source::Event::Cancelled => {
                            source.destroy();
                            let mut current = state.shared.lock();
                            if current.source.as_ref() == Some(source) {
                                current.source = None;
                                current.owns = false;
                            }
                        }
                        _ => {}
                    }
                }
            }

            impl Dispatch<wl_callback::WlCallback, u64> for Events {
                fn event(
                    state: &mut Self,
                    _: &wl_callback::WlCallback,
                    _: wl_callback::Event,
                    asked: &u64,
                    _: &Connection,
                    _: &QueueHandle<Self>,
                ) {
                    let mut current = state.shared.lock();
                    current.answered = *asked;
                    current.name = None;
                    drop(current);
                    state.shared.changed.notify_all();
                }
            }

            impl Dispatch<wl_registry::WlRegistry, GlobalListContents> for Events {
                fn event(
                    _: &mut Self,
                    _: &wl_registry::WlRegistry,
                    _: wl_registry::Event,
                    _: &GlobalListContents,
                    _: &Connection,
                    _: &QueueHandle<Self>,
                ) {
                }
            }

            impl Dispatch<$Manager, ()> for Events {
                fn event(
                    _: &mut Self,
                    _: &$Manager,
                    _: manager::Event,
                    _: &(),
                    _: &Connection,
                    _: &QueueHandle<Self>,
                ) {
                }
            }

            impl Dispatch<wl_seat::WlSeat, ()> for Events {
                fn event(
                    _: &mut Self,
                    _: &wl_seat::WlSeat,
                    _: wl_seat::Event,
                    _: &(),
                    _: &Connection,
                    _: &QueueHandle<Self>,
                ) {
                }
            }
        }
    };
}

data_control!(
    ext,
    1..=1,
    wayland_protocols::ext::data_control::v1::client::ext_data_control_manager_v1
        as ExtDataControlManagerV1,
    wayland_protocols::ext::data_control::v1::client::ext_data_control_device_v1
        as ExtDataControlDeviceV1,
    wayland_protocols::ext::data_control::v1::client::ext_data_control_offer_v1
        as ExtDataControlOfferV1,
    wayland_protocols::ext::data_control::v1::client::ext_data_control_source_v1
        as ExtDataControlSourceV1
);
data_control!(
    wlr,
    1..=2,
    wayland_protocols_wlr::data_control::v1::client::zwlr_data_control_manager_v1
        as ZwlrDataControlManagerV1,
    wayland_protocols_wlr::data_control::v1::client::zwlr_data_control_device_v1
        as ZwlrDataControlDeviceV1,
    wayland_protocols_wlr::data_control::v1::client::zwlr_data_control_offer_v1
        as ZwlrDataControlOfferV1,
    wayland_protocols_wlr::data_control::v1::client::zwlr_data_control_source_v1
        as ZwlrDataControlSourceV1
);

#[cfg(test)]
mod tests;
