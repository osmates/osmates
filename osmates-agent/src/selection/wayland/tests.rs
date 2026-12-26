// The client against a compositor of the test's own, with either protocol, as sway and KWin implement them: every
// device hears of every selection, its own included.

use std::os::unix::net::UnixStream;
use std::sync::atomic::AtomicBool;

use wayland_server::backend::{ClientData, ClientId, DisconnectReason};
use wayland_server::protocol::wl_seat;
use wayland_server::{Dispatch, Display, DisplayHandle, GlobalDispatch, New, Resource};

use super::*;
use crate::selection::{Mark, Text, read};

fn soon() -> Instant {
    Instant::now() + Duration::from_secs(5)
}

fn wait_for(what: impl Fn() -> bool) {
    let until = soon();
    while !what() {
        assert!(Instant::now() < until, "it did not happen in time");
        thread::sleep(Duration::from_millis(5));
    }
}

struct Nobody;

impl ClientData for Nobody {
    fn initialized(&self, _: ClientId) {}
    fn disconnected(&self, _: ClientId, _: DisconnectReason) {}
}

macro_rules! compositor {
    ($module:ident, $($path:ident)::+, $manager:ident :: $Manager:ident, $device:ident :: $Device:ident,
     $offer:ident :: $DataOffer:ident, $source:ident :: $Source:ident) => {
        mod $module {
            use $($path)::+::{
                $device::{self as device, $Device},
                $manager::{self as manager, $Manager},
                $offer::{self as offer, $DataOffer},
                $source::{self as source, $Source},
            };

            use super::*;

            #[derive(Default)]
            struct Compositor {
                devices: Vec<$Device>,
                selected: Option<$Source>,
            }

            type Types = Arc<Mutex<Vec<String>>>;

            impl Compositor {
                fn tell(&self, device: &$Device, display: &DisplayHandle) {
                    let Some(source) = &self.selected else {
                        return device.selection(None);
                    };
                    let client = device.client().unwrap();
                    let offered = client
                        .create_resource::<$DataOffer, $Source, Compositor>(
                            display,
                            device.version(),
                            source.clone(),
                        )
                        .unwrap();
                    device.data_offer(&offered);
                    for kind in source.data::<Types>().unwrap().lock().unwrap().iter() {
                        offered.offer(kind.clone());
                    }
                    device.selection(Some(&offered));
                }

                fn select(&mut self, source: Option<$Source>, display: &DisplayHandle) {
                    if let Some(old) = std::mem::replace(&mut self.selected, source) {
                        old.cancelled();
                    }
                    self.devices.retain(Resource::is_alive);
                    for device in &self.devices {
                        self.tell(device, display);
                    }
                }
            }

            impl GlobalDispatch<$Manager, ()> for Compositor {
                fn bind(
                    _: &mut Self,
                    _: &DisplayHandle,
                    _: &wayland_server::Client,
                    resource: New<$Manager>,
                    _: &(),
                    init: &mut wayland_server::DataInit<'_, Self>,
                ) {
                    init.init(resource, ());
                }
            }

            impl GlobalDispatch<wl_seat::WlSeat, ()> for Compositor {
                fn bind(
                    _: &mut Self,
                    _: &DisplayHandle,
                    _: &wayland_server::Client,
                    resource: New<wl_seat::WlSeat>,
                    _: &(),
                    init: &mut wayland_server::DataInit<'_, Self>,
                ) {
                    init.init(resource, ());
                }
            }

            impl Dispatch<wl_seat::WlSeat, ()> for Compositor {
                fn request(
                    _: &mut Self,
                    _: &wayland_server::Client,
                    _: &wl_seat::WlSeat,
                    _: wl_seat::Request,
                    _: &(),
                    _: &DisplayHandle,
                    _: &mut wayland_server::DataInit<'_, Self>,
                ) {
                }
            }

            impl Dispatch<$Manager, ()> for Compositor {
                fn request(
                    state: &mut Self,
                    _: &wayland_server::Client,
                    _: &$Manager,
                    request: manager::Request,
                    _: &(),
                    display: &DisplayHandle,
                    init: &mut wayland_server::DataInit<'_, Self>,
                ) {
                    match request {
                        manager::Request::CreateDataSource { id } => {
                            init.init(id, Types::default());
                        }
                        manager::Request::GetDataDevice { id, .. } => {
                            let device = init.init(id, ());
                            state.tell(&device, display);
                            state.devices.push(device);
                        }
                        _ => {}
                    }
                }
            }

            impl Dispatch<$Device, ()> for Compositor {
                fn request(
                    state: &mut Self,
                    _: &wayland_server::Client,
                    _: &$Device,
                    request: device::Request,
                    _: &(),
                    display: &DisplayHandle,
                    _: &mut wayland_server::DataInit<'_, Self>,
                ) {
                    if let device::Request::SetSelection { source } = request {
                        state.select(source, display);
                    }
                }
            }

            impl Dispatch<$DataOffer, $Source> for Compositor {
                fn request(
                    _: &mut Self,
                    _: &wayland_server::Client,
                    _: &$DataOffer,
                    request: offer::Request,
                    source: &$Source,
                    _: &DisplayHandle,
                    _: &mut wayland_server::DataInit<'_, Self>,
                ) {
                    if let offer::Request::Receive { mime_type, fd } = request
                        && source.is_alive()
                    {
                        source.send(mime_type, fd.as_fd());
                    }
                }
            }

            impl Dispatch<$Source, Types> for Compositor {
                fn request(
                    _: &mut Self,
                    _: &wayland_server::Client,
                    _: &$Source,
                    request: source::Request,
                    types: &Types,
                    _: &DisplayHandle,
                    _: &mut wayland_server::DataInit<'_, Self>,
                ) {
                    if let source::Request::Offer { mime_type } = request {
                        types.lock().unwrap().push(mime_type);
                    }
                }

                fn destroyed(
                    state: &mut Self,
                    _: ClientId,
                    source: &$Source,
                    _: &Types,
                ) {
                    if state.selected.as_ref() == Some(source) {
                        state.selected = None;
                        for device in &state.devices {
                            if device.is_alive() {
                                device.selection(None);
                            }
                        }
                    }
                }
            }

            // One connection for each program; the compositor runs until the guard drops.
            pub fn start(programs: usize) -> (Vec<Connection>, Running) {
                let mut display = Display::<Compositor>::new().unwrap();
                let mut handle = display.handle();
                handle.create_global::<Compositor, $Manager, ()>(1, ());
                handle.create_global::<Compositor, wl_seat::WlSeat, ()>(1, ());
                let mut connections = Vec::new();
                for _ in 0..programs {
                    let (theirs, ours) = UnixStream::pair().unwrap();
                    handle.insert_client(ours, Arc::new(Nobody)).unwrap();
                    connections.push(Connection::from_socket(theirs).unwrap());
                }
                let stop = Arc::new(AtomicBool::new(false));
                let stopped = Arc::clone(&stop);
                let thread = thread::spawn(move || {
                    let mut compositor = Compositor::default();
                    while !stopped.load(Ordering::SeqCst) {
                        display.dispatch_clients(&mut compositor).unwrap();
                        display.flush_clients().unwrap();
                        thread::sleep(Duration::from_millis(1));
                    }
                });
                (connections, Running(stop, Some(thread)))
            }
        }
    };
}

struct Running(Arc<AtomicBool>, Option<thread::JoinHandle<()>>);

impl Drop for Running {
    fn drop(&mut self) {
        self.0.store(true, Ordering::SeqCst);
        let _ = self.1.take().map(thread::JoinHandle::join);
    }
}

compositor!(
    ext_server,
    wayland_protocols::ext::data_control::v1::server,
    ext_data_control_manager_v1::ExtDataControlManagerV1,
    ext_data_control_device_v1::ExtDataControlDeviceV1,
    ext_data_control_offer_v1::ExtDataControlOfferV1,
    ext_data_control_source_v1::ExtDataControlSourceV1
);
compositor!(
    wlr_server,
    wayland_protocols_wlr::data_control::v1::server,
    zwlr_data_control_manager_v1::ZwlrDataControlManagerV1,
    zwlr_data_control_device_v1::ZwlrDataControlDeviceV1,
    zwlr_data_control_offer_v1::ZwlrDataControlOfferV1,
    zwlr_data_control_source_v1::ZwlrDataControlSourceV1
);

fn text(bytes: &[u8]) -> Option<Offer> {
    Some(Offer {
        types: vec![("text/plain".into(), bytes.into())],
    })
}

type Start = fn(usize) -> (Vec<Connection>, Running);

#[test]
fn two_programs_copy_from_each_other_under_either_protocol() {
    for start in [ext_server::start as Start, wlr_server::start] {
        let (connections, _running) = start(2);
        let [helper, program] = &connections[..] else {
            unreachable!()
        };
        let helper = on(helper.clone()).unwrap().unwrap();
        let program = on(program.clone()).unwrap().unwrap();
        assert_eq!(helper.types(soon()).unwrap(), None);
        let before = helper.changes().unwrap();

        // More than a pipe holds.
        let long: Vec<u8> = (0..3_000_000u32).map(|at| b'a' + (at % 26) as u8).collect();
        program.offer(text(&long)).unwrap();
        wait_for(|| helper.changes().unwrap() == before + 1);
        let copied = read(&*helper, soon()).unwrap();
        assert_eq!(copied.text, Some(Text::Bytes(long.clone())));
        assert_eq!((copied.mark, copied.concealed), (None, false));
        assert!(program.owns() && !helper.owns());
        assert!(matches!(
            helper.receive("text/plain", 1000, soon()).unwrap(),
            Some(Received::TooLarge(bytes, _)) if bytes > 1000
        ));

        let seen = program.changes().unwrap();
        let taken = helper
            .offer(
                crate::selection::offer(&crate::selection::Given {
                    mark: Some(Mark::Mac),
                    concealed: true,
                    text: Some(b"from the Mac"),
                    png: None,
                    pixels: None,
                    files: None,
                })
                .unwrap(),
            )
            .unwrap();
        assert_eq!(taken, before + 1, "the helper's own offer is no change");
        assert_eq!(helper.changes().unwrap(), taken);
        assert!(helper.owns());
        // The old source is cancelled before the new selection is told.
        wait_for(|| program.changes().unwrap() == seen + 1);
        assert!(!program.owns());
        let copied = read(&*program, soon()).unwrap();
        assert_eq!(copied.text, Some(Text::Bytes(b"from the Mac".to_vec())));
        assert_eq!((copied.mark, copied.concealed), (Some(Mark::Mac), true));

        program.offer(text(b"again")).unwrap();
        wait_for(|| !helper.owns() && helper.changes().unwrap() == taken + 1);
        let cleared = helper.offer(None).unwrap();
        assert_eq!(cleared, taken + 2);
        assert_eq!(helper.types(soon()).unwrap(), None);
        assert!(!helper.owns());
    }
}

#[test]
fn a_program_that_does_not_answer_is_left_at_the_deadline() {
    let (reader, _writer) = io::pipe().unwrap();
    let error = read_pipe(reader, 10, Instant::now() + Duration::from_millis(50)).unwrap_err();
    assert_eq!(error.kind(), io::ErrorKind::TimedOut);
}

#[test]
fn a_compositor_that_went_away_fails_every_call() {
    let (connections, running) = ext_server::start(1);
    let helper = on(connections[0].clone()).unwrap().unwrap();
    drop(running);
    wait_for(|| helper.changes().is_err());
    assert!(helper.types(soon()).is_err());
    assert!(helper.offer(text(b"a")).is_err());
}
