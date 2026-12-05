//! Run only on a disposable X server:
//! xvfb-run -a env -u WAYLAND_DISPLAY cargo test --test clipboard -- --ignored
use image::ImageEncoder;
use scribbleshot::os::clipboard_write_png;
use std::time::{Duration, Instant};
use x11rb::{
    CURRENT_TIME, NONE,
    connection::Connection,
    protocol::{Event, xproto::*},
    rust_connection::RustConnection,
    wrapper::ConnectionExt as _,
};

struct Reader {
    conn: RustConnection,
    window: Window,
    property: Atom,
    clipboard: Atom,
}
impl Reader {
    fn new() -> Self {
        let (conn, screen) = x11rb::connect(None).unwrap();
        let window = conn.generate_id().unwrap();
        conn.create_window(
            0,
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
        )
        .unwrap()
        .check()
        .unwrap();
        let atom = |name: &[u8]| conn.intern_atom(false, name).unwrap().reply().unwrap().atom;
        let property = atom(b"SCRIBBLESHOT_TEST");
        let clipboard = atom(b"CLIPBOARD");
        Self {
            conn,
            window,
            property,
            clipboard,
        }
    }
    fn atom(&self, name: &str) -> Atom {
        self.conn
            .intern_atom(false, name.as_bytes())
            .unwrap()
            .reply()
            .unwrap()
            .atom
    }
    fn wait(&self, matches: impl Fn(&Event) -> bool) -> Event {
        let deadline = Instant::now() + Duration::from_secs(3);
        loop {
            assert!(Instant::now() < deadline, "clipboard response timed out");
            if let Some(event) = self.conn.poll_for_event().unwrap() {
                if matches(&event) {
                    return event;
                }
            } else {
                std::thread::sleep(Duration::from_millis(1));
            }
        }
    }
    fn request(&self, target: &str) -> Atom {
        self.conn
            .delete_property(self.window, self.property)
            .unwrap()
            .check()
            .unwrap();
        self.convert(self.atom(target), self.property)
    }
    fn convert(&self, target: Atom, property: Atom) -> Atom {
        self.conn
            .convert_selection(self.window, self.clipboard, target, property, CURRENT_TIME)
            .unwrap();
        self.conn.flush().unwrap();
        let Event::SelectionNotify(event) = self.wait(|e| matches!(e, Event::SelectionNotify(_)))
        else {
            unreachable!()
        };
        assert_eq!(event.target, target);
        event.property
    }
    fn property(&self, property: Atom, delete: bool) -> GetPropertyReply {
        self.conn
            .get_property(delete, self.window, property, AtomEnum::ANY, 0, u32::MAX)
            .unwrap()
            .reply()
            .unwrap()
    }
    fn data(&self, property: Atom) -> Vec<u8> {
        assert_ne!(property, NONE, "selection was refused");
        let reply = self.property(property, true);
        if reply.type_ != self.atom("INCR") {
            return reply.value;
        }
        let mut bytes = Vec::new();
        loop {
            self.wait(|e| matches!(e, Event::PropertyNotify(p) if p.atom == property && p.state == Property::NEW_VALUE));
            let chunk = self.property(property, true);
            assert_eq!(chunk.type_, self.atom("image/png"));
            if chunk.value.is_empty() {
                break;
            }
            bytes.extend(chunk.value);
        }
        bytes
    }
    fn png(&self) -> Vec<u8> {
        self.data(self.request("image/png"))
    }

    fn multiple(&self, pairs: &[u32]) -> Vec<u32> {
        self.conn
            .change_property32(
                PropMode::REPLACE,
                self.window,
                self.property,
                self.atom("ATOM_PAIR"),
                pairs,
            )
            .unwrap()
            .check()
            .unwrap();
        assert_eq!(
            self.convert(self.atom("MULTIPLE"), self.property),
            self.property
        );
        self.property(self.property, true)
            .value32()
            .unwrap()
            .collect()
    }

    fn assert_owner_watching(&self, expected: bool) {
        // The owner processes preceding deletion events before this request,
        // making the mask assertion independent of worker scheduling.
        let barrier = self.atom("TEST_WATCH_BARRIER");
        assert_eq!(self.convert(self.atom("TIMESTAMP"), barrier), barrier);
        self.property(barrier, true);
        let attributes = self
            .conn
            .get_window_attributes(self.window)
            .unwrap()
            .reply()
            .unwrap();
        // The reader itself selects only PROPERTY_CHANGE; STRUCTURE_NOTIFY
        // therefore tells us whether the owner still watches this window.
        assert_eq!(
            attributes
                .all_event_masks
                .contains(EventMask::STRUCTURE_NOTIFY),
            expected
        );
    }
}

fn noise_png(size: u32) -> Vec<u8> {
    let mut seed = 0x1a2b3c4du32;
    let rgb: Vec<u8> = (0..size * size * 3)
        .map(|_| {
            seed ^= seed << 13;
            seed ^= seed >> 17;
            seed ^= seed << 5;
            seed as u8
        })
        .collect();
    let mut png = Vec::new();
    image::codecs::png::PngEncoder::new(&mut png)
        .write_image(&rgb, size, size, image::ExtendedColorType::Rgb8)
        .unwrap();
    png
}

#[test]
#[ignore = "mutates CLIPBOARD; run under isolated xvfb-run as in CI"]
fn unsupported_targets_and_abandoned_pastes_do_not_block_images() {
    assert!(std::env::var_os("WAYLAND_DISPLAY").is_none());
    let small = noise_png(32);
    let large = noise_png(1024);
    assert!(large.len() > 1024 * 1024);
    let reader = Reader::new();
    for bytes in [&small, &large] {
        clipboard_write_png(bytes).unwrap();
        // Codex/arboard asks for a file list before trying image/png.
        for unsupported in ["text/uri-list", "UTF8_STRING", "text/plain"] {
            assert_eq!(reader.request(unsupported), NONE);
        }
        assert_eq!(reader.png(), *bytes);
        assert_eq!(reader.png(), *bytes, "normal pastes are not single-use");
        let targets = reader.property(reader.request("TARGETS"), true);
        let targets: Vec<_> = targets.value32().unwrap().collect();
        assert!(targets.contains(&reader.atom("image/png")));
        assert!(!targets.contains(&reader.atom("text/uri-list")));
        let timestamp = reader.property(reader.request("TIMESTAMP"), true);
        assert_ne!(timestamp.value32().unwrap().next().unwrap(), CURRENT_TIME);
    }

    // Atom values inside an ATOM_PAIR property are not validated by the server.
    // An invalid destination makes the INCR header fail after event subscription.
    let invalid_property = u32::MAX;
    assert!(
        reader
            .conn
            .get_atom_name(invalid_property)
            .unwrap()
            .reply()
            .is_err()
    );
    let png_target = reader.atom("image/png");
    reader.assert_owner_watching(false);
    assert_eq!(
        reader.multiple(&[png_target, invalid_property]),
        [png_target, NONE]
    );
    reader.assert_owner_watching(false);

    // Independent transfers on one window must share its event subscription.
    let first = reader.atom("TEST_PNG_FIRST");
    let second = reader.atom("TEST_PNG_SECOND");
    assert_eq!(reader.convert(png_target, first), first);
    assert_eq!(reader.property(first, false).type_, reader.atom("INCR"));
    assert_eq!(reader.convert(png_target, second), second);
    reader.assert_owner_watching(true);
    assert_eq!(reader.data(second), large);
    reader.assert_owner_watching(true);
    // Failed setup must preserve the watch needed by the held sibling.
    assert_eq!(
        reader.multiple(&[png_target, invalid_property]),
        [png_target, NONE]
    );
    reader.assert_owner_watching(true);
    assert_eq!(reader.data(first), large);
    reader.assert_owner_watching(false);

    // Exercise the same sharing through MULTIPLE, including a header failure
    // between valid pairs and an unsupported conversion.
    let uri_target = reader.atom("text/uri-list");
    let uri_property = reader.atom("TEST_URI");
    let pairs = [
        png_target,
        first,
        png_target,
        invalid_property,
        png_target,
        second,
        uri_target,
        uri_property,
    ];
    assert_eq!(
        reader.multiple(&pairs),
        [
            png_target, first, png_target, NONE, png_target, second, uri_target, NONE
        ]
    );
    assert_eq!(reader.property(first, false).type_, reader.atom("INCR"));
    assert_eq!(reader.property(second, false).type_, reader.atom("INCR"));
    reader.assert_owner_watching(true);
    assert_eq!(reader.data(first), large);
    reader.assert_owner_watching(true);
    assert_eq!(reader.data(second), large);
    reader.assert_owner_watching(false);

    let held = Reader::new();
    let property = held.request("image/png");
    assert_eq!(held.property(property, false).type_, held.atom("INCR"));
    assert_eq!(
        reader.png(),
        large,
        "a held INCR header must not block other windows using the same property atom"
    );
    // Replacing ownership must finish an already-started transfer of the OLD bytes.
    clipboard_write_png(&small).unwrap();
    assert_eq!(held.data(property), large);
    assert_eq!(reader.png(), small);

    clipboard_write_png(&large).unwrap();
    let abandoned = Reader::new();
    let property = abandoned.request("image/png");
    abandoned.property(property, true); // Acknowledge header, but not the first chunk.
    abandoned.wait(|e| matches!(e, Event::PropertyNotify(p) if p.atom == property && p.state == Property::NEW_VALUE));
    assert_eq!(reader.png(), large);
    abandoned
        .conn
        .destroy_window(abandoned.window)
        .unwrap()
        .check()
        .unwrap();
    drop(abandoned);
    for _ in 0..3 {
        assert_eq!(Reader::new().png(), large);
    }

    // MULTIPLE rejects the unsupported pair without losing valid conversions.
    let targets_property = reader.atom("TEST_TARGETS");
    let uri_property = reader.atom("TEST_URI");
    let pairs = [
        reader.atom("TARGETS"),
        targets_property,
        reader.atom("text/uri-list"),
        uri_property,
    ];
    let converted = reader.multiple(&pairs);
    assert_eq!(converted, [pairs[0], targets_property, pairs[2], NONE]);
    assert_eq!(
        reader.property(targets_property, true).type_,
        u32::from(AtomEnum::ATOM)
    );
    assert_eq!(reader.png(), large);

    // Larger than the server's usual 16MiB BIG-REQUESTS limit: always use chunks.
    let huge = noise_png(2560);
    assert!(huge.len() > 16 * 1024 * 1024);
    clipboard_write_png(&huge).unwrap();
    assert_eq!(reader.request("text/uri-list"), NONE);
    assert_eq!(reader.png(), huge);

    // An alive requestor that never acknowledges must eventually be reusable.
    let stale = Reader::new();
    stale.request("image/png");
    std::thread::sleep(Duration::from_secs(12));
    assert_eq!(stale.png(), huge);
    assert_eq!(reader.png(), huge);
}

#[test]
#[ignore = "requires a disposable X server"]
fn reader_wait_times_out_with_continuous_events() {
    let reader = Reader::new();
    let enqueue = || {
        reader
            .conn
            .change_property8(
                PropMode::REPLACE,
                reader.window,
                reader.property,
                AtomEnum::STRING,
                b"event",
            )
            .unwrap()
            .check()
            .unwrap();
    };
    enqueue();
    let panic = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        reader.wait(|_| {
            // Keep another event queued so the empty-queue branch is never needed.
            enqueue();
            false
        });
    }))
    .expect_err("an endless stream of unmatched events must still time out");
    assert_eq!(
        panic.downcast_ref::<&str>(),
        Some(&"clipboard response timed out")
    );
}
