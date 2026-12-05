//! X11 PNG owner. Unsupported targets are refused, never answered with PNG bytes.
//! Each INCR transfer has its own requestor/property and idle deadline, so an
//! abandoned paste cannot block other applications (unlike xclip 0.13).

use std::{
    collections::HashMap,
    time::{Duration, Instant},
};

use rustix::event::{PollFd, PollFlags, Timespec, poll};
use x11rb::{
    COPY_DEPTH_FROM_PARENT, CURRENT_TIME, NONE,
    connection::Connection,
    protocol::{Event, xproto::*},
    rust_connection::RustConnection,
    wrapper::ConnectionExt as _,
};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error + Send + Sync>>;
const IDLE_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_TRANSFERS: usize = 64;

x11rb::atom_manager! {
    Atoms: AtomsCookie {
        CLIPBOARD, TARGETS, TIMESTAMP, MULTIPLE, ATOM_PAIR, INCR,
        PNG: b"image/png",
    }
}

struct Transfer {
    offset: usize,
    finished: bool,
    deadline: Instant,
}

struct Owner {
    conn: RustConnection,
    atoms: Atoms,
    window: Window,
    timestamp: Timestamp,
    png: Vec<u8>,
    chunk: usize,
    transfers: HashMap<(Window, Atom), Transfer>,
    owns_selection: bool,
}

/// Returns only after the X server confirms ownership. The daemon retains the
/// bytes until ownership is replaced and existing transfers finish or expire.
pub fn write_png(png: &[u8]) -> std::result::Result<(), String> {
    let owner = Owner::new(png).map_err(|e| format!("X11 clipboard: {e}"))?;
    std::thread::Builder::new()
        .name("clipboard".into())
        .spawn(move || {
            if let Err(error) = owner.serve() {
                tracing::warn!(%error, "X11 clipboard owner stopped");
            }
        })
        .map_err(|e| format!("start clipboard owner: {e}"))?;
    Ok(())
}

impl Owner {
    fn new(png: &[u8]) -> Result<Self> {
        let (conn, screen) = x11rb::connect(None)?;
        let atoms = Atoms::new(&conn)?.reply()?;
        let window = conn.generate_id()?;
        conn.create_window(
            COPY_DEPTH_FROM_PARENT,
            window,
            conn.setup().roots[screen].root,
            0,
            0,
            1,
            1,
            0,
            WindowClass::INPUT_OUTPUT,
            0,
            &CreateWindowAux::new().event_mask(EventMask::PROPERTY_CHANGE),
        )?
        .check()?;
        // Obtain a real server timestamp for TIMESTAMP and selection ownership.
        conn.change_property8(
            PropMode::APPEND,
            window,
            atoms.TIMESTAMP,
            AtomEnum::INTEGER,
            &[],
        )?
        .check()?;
        let timestamp = loop {
            if let Event::PropertyNotify(event) = conn.wait_for_event()?
                && event.window == window
                && event.atom == atoms.TIMESTAMP
            {
                break event.time;
            }
        };
        conn.set_selection_owner(window, atoms.CLIPBOARD, timestamp)?
            .check()?;
        if conn.get_selection_owner(atoms.CLIPBOARD)?.reply()?.owner != window {
            return Err("could not acquire CLIPBOARD ownership".into());
        }
        // Stay within the base protocol request size, even without BIG-REQUESTS.
        let chunk = (usize::from(conn.setup().maximum_request_length) * 4 - 24).min(64 * 1024);
        Ok(Self {
            conn,
            atoms,
            window,
            timestamp,
            png: png.to_vec(),
            chunk,
            transfers: HashMap::new(),
            owns_selection: true,
        })
    }

    fn serve(mut self) -> Result<()> {
        loop {
            self.expire();
            self.conn.flush()?;
            if !self.owns_selection && self.transfers.is_empty() {
                break;
            }
            if let Some(event) = self.conn.poll_for_event()? {
                match event {
                    Event::SelectionRequest(request) => self.request(request)?,
                    Event::SelectionClear(event) if event.selection == self.atoms.CLIPBOARD => {
                        self.owns_selection = false;
                    }
                    Event::PropertyNotify(event) if event.state == Property::DELETE => {
                        self.advance(event.window, event.atom);
                    }
                    Event::DestroyNotify(event) => {
                        self.transfers
                            .retain(|(window, _), _| *window != event.window);
                    }
                    _ => {}
                }
                self.conn.flush()?;
            } else {
                // Wake on X events; periodically discard only stalled transfers.
                let timeout = (!self.transfers.is_empty()).then_some(Timespec {
                    tv_sec: 1,
                    tv_nsec: 0,
                });
                let mut fds = [PollFd::new(self.conn.stream(), PollFlags::IN)];
                if let Err(error) = poll(&mut fds, timeout.as_ref())
                    && error != rustix::io::Errno::INTR
                {
                    return Err(error.into());
                }
            }
        }
        Ok(())
    }

    fn request(&mut self, request: SelectionRequestEvent) -> Result<()> {
        let property = if request.property == NONE {
            request.target
        } else {
            request.property
        };
        let valid = self.owns_selection
            && request.owner == self.window
            && request.selection == self.atoms.CLIPBOARD
            && (request.time == CURRENT_TIME
                || request.time.wrapping_sub(self.timestamp) as i32 >= 0);
        let converted = valid
            && if request.target == self.atoms.MULTIPLE {
                request.property != NONE && self.multiple(request.requestor, property).is_ok()
            } else {
                self.convert(request.requestor, request.target, property)
                    .is_ok()
            };
        let reply = SelectionNotifyEvent {
            response_type: SELECTION_NOTIFY_EVENT,
            sequence: 0,
            time: request.time,
            requestor: request.requestor,
            selection: request.selection,
            target: request.target,
            property: if converted { property } else { NONE },
        };
        // A requestor may disappear at any point. Its failure must not kill the owner.
        self.conn
            .send_event(false, request.requestor, EventMask::NO_EVENT, reply)?
            .ignore_error();
        Ok(())
    }

    fn convert(&mut self, window: Window, target: Atom, property: Atom) -> Result<()> {
        if property == NONE || self.transfers.contains_key(&(window, property)) {
            return Err("invalid or busy transfer property".into());
        }
        if target == self.atoms.TARGETS {
            self.conn
                .change_property32(
                    PropMode::REPLACE,
                    window,
                    property,
                    AtomEnum::ATOM,
                    &[
                        self.atoms.TARGETS,
                        self.atoms.TIMESTAMP,
                        self.atoms.MULTIPLE,
                        self.atoms.PNG,
                    ],
                )?
                .check()?;
        } else if target == self.atoms.TIMESTAMP {
            self.conn
                .change_property32(
                    PropMode::REPLACE,
                    window,
                    property,
                    AtomEnum::INTEGER,
                    &[self.timestamp],
                )?
                .check()?;
        } else if target == self.atoms.PNG {
            if self.png.len() <= self.chunk {
                self.conn
                    .change_property8(
                        PropMode::REPLACE,
                        window,
                        property,
                        self.atoms.PNG,
                        &self.png,
                    )?
                    .check()?;
            } else {
                if self.transfers.len() >= MAX_TRANSFERS {
                    return Err("too many clipboard transfers".into());
                }
                let length = u32::try_from(self.png.len())?;
                self.conn
                    .change_window_attributes(
                        window,
                        &ChangeWindowAttributesAux::new()
                            .event_mask(EventMask::PROPERTY_CHANGE | EventMask::STRUCTURE_NOTIFY),
                    )?
                    .check()?;
                let header: Result<()> = self
                    .conn
                    .change_property32(
                        PropMode::REPLACE,
                        window,
                        property,
                        self.atoms.INCR,
                        &[length],
                    )
                    .map_err(Into::into)
                    .and_then(|cookie| cookie.check().map_err(Into::into));
                if let Err(error) = header {
                    // No transfer was registered, so expiry cannot clean this up.
                    // Keep the subscription if a sibling transfer still needs it.
                    self.unwatch(window);
                    return Err(error);
                }
                self.transfers.insert(
                    (window, property),
                    Transfer {
                        offset: 0,
                        finished: false,
                        deadline: Instant::now() + IDLE_TIMEOUT,
                    },
                );
            }
        } else {
            return Err("unsupported clipboard target".into());
        }
        Ok(())
    }

    fn multiple(&mut self, window: Window, property: Atom) -> Result<()> {
        let reply = self
            .conn
            .get_property(
                false,
                window,
                property,
                self.atoms.ATOM_PAIR,
                0,
                (MAX_TRANSFERS * 2) as u32,
            )?
            .reply()?;
        if reply.type_ != self.atoms.ATOM_PAIR || reply.bytes_after != 0 {
            return Err("invalid MULTIPLE property".into());
        }
        let mut pairs: Vec<u32> = reply.value32().ok_or("invalid atom pairs")?.collect();
        if !pairs.len().is_multiple_of(2) {
            return Err("invalid atom pairs".into());
        }
        for pair in pairs.as_chunks_mut::<2>().0 {
            if pair[0] == self.atoms.MULTIPLE
                || pair[1] == property
                || self.convert(window, pair[0], pair[1]).is_err()
            {
                pair[1] = NONE;
            }
        }
        self.conn
            .change_property32(
                PropMode::REPLACE,
                window,
                property,
                self.atoms.ATOM_PAIR,
                &pairs,
            )?
            .check()?;
        Ok(())
    }

    fn advance(&mut self, window: Window, property: Atom) {
        let key = (window, property);
        let Some(transfer) = self.transfers.get_mut(&key) else {
            return;
        };
        if transfer.finished {
            self.transfers.remove(&key);
            self.unwatch(window);
            return;
        }
        let end = (transfer.offset + self.chunk).min(self.png.len());
        let result = self
            .conn
            .change_property8(
                PropMode::APPEND,
                window,
                property,
                self.atoms.PNG,
                &self.png[transfer.offset..end],
            )
            .map_err(|e| e.to_string())
            .and_then(|cookie| cookie.check().map_err(|e| e.to_string()));
        if result.is_err() {
            self.transfers.remove(&key);
            self.unwatch(window);
        } else {
            transfer.finished = transfer.offset == self.png.len();
            transfer.offset = end;
            transfer.deadline = Instant::now() + IDLE_TIMEOUT;
        }
    }

    fn unwatch(&self, window: Window) {
        if !self.transfers.keys().any(|(w, _)| *w == window)
            && let Ok(cookie) = self.conn.change_window_attributes(
                window,
                &ChangeWindowAttributesAux::new().event_mask(EventMask::NO_EVENT),
            )
        {
            cookie.ignore_error();
        }
    }

    fn expire(&mut self) {
        let now = Instant::now();
        let expired: Vec<_> = self
            .transfers
            .iter()
            .filter(|(_, t)| t.deadline <= now)
            .map(|(key, _)| *key)
            .collect();
        for (window, property) in expired {
            self.transfers.remove(&(window, property));
            self.unwatch(window);
        }
    }
}
