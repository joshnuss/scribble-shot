# Implementation checkpoints and experiments

The backend is runnable and tested; the desktop and Android editors are not yet restored.
These results describe the current checkout, not the implementation lost during the earlier orb migration.

## Backend recovery — 2026-12-04

The initial `cargo test --workspace` failed to compile because `messages.json` and `geometry.json`
were missing. The protocol fixture now covers every message variant in both directions. Geometry
fixtures use independently derived circles and tangent coordinates, including zero pressure, tapered
width, diagonal marker strokes, constant-width highlighter strokes, contained discs, and repeated points.

Added the executable entry point and CLI. It binds loopback plus Tailscale by default, reads its local
token from the private config directory, and sends HTTP commands without putting credentials in URLs or
arguments. Explicit listen addresses override defaults. A store lock prevents two daemon processes from
writing the same documents. There is no editor auto-launch until the Flutter client is restored.

### Executed checks

- `cargo build --workspace --locked`: passes.
- `cargo test --workspace --locked`: 17 unit tests and 3 integration tests pass.
- `cargo clippy --workspace --all-targets --locked -- -D warnings`: passes.
- New Rust files pass `rustfmt --check --edition 2024 --config max_width=120,use_small_heuristics=Max`.
  Repository-wide `cargo fmt --check` still reports formatting differences in recovered source;
  unrelated existing files were not reformatted in this checkpoint.
- `scribbleshot --help` and `scribbleshot doctor`: executable runs. This orb shell has no graphical
  session or Tailscale, so capture and clipboard integration are not treated as device-tested.

The integration suite uses disposable directories and actual loopback HTTP/WebSocket connections:

1. CLI image import announces the same new document to two clients; importing another image creates an
   independent session. A transient preview reaches the other client without changing committed state.
   A tablet-labelled client commits a stroke, a desktop-labelled client undoes it, and the tablet redoes it.
   Both receive identical deltas. Duplicate operation IDs do not create another stroke.
2. CLI PNG export preserves 64×32 resolution, places a red stroke at independently checked pixels, and
   leaves both the original image and editable sessions intact. After reconstructing server state from
   disk, snapshots retain strokes and history, undo still works, and replayed operations are deduplicated.
   This is a normal restart-state test, not a power-loss or filesystem fault-injection test.
3. Missing/wrong tokens are refused over HTTP and WebSocket. Pairing codes are single-use and invalidated
   after five failures; paired clients cannot trigger local capture, clipboard import, or pairing-code
   issuance. Their authorization survives a server-state reload.
4. A separate daemon process starts, answers health requests, refuses a second authority for the same
   store on another port, and exits successfully on SIGINT.

The new GitHub Backend workflow runs the test suite and strict Clippy on pushes and pull requests.
These are correctness checks, not measurements of the product's latency or battery targets.

## Remaining implementation and device experiments

- [x] Restore and validate the Rust daemon, CLI, and shared fixture baseline.
- [ ] Restore the pure Dart protocol, sync client, and durable pending-operation queue; run the same
  protocol and geometry fixtures against both languages.
- [ ] Restore the shared Flutter canvas and desktop/tablet editors using the reviewed design.
- [ ] Restore Android notifications and the foreground-service experiment. On a real tablet, test screen
  off, Doze, Tailscale availability, reconnect, notification permission, and tap-to-document navigation.
- [ ] Test stylus pressure, hover, palm rejection, and local rendering responsiveness on physical hardware.
- [ ] Test Linux capture modes, clipboard paste/copy, global shortcuts, Open With, and editor activation
  on the user's Wayland or X11 desktop.
- [ ] Build a sideloadable APK and Linux desktop bundle with installation instructions.
- [ ] Exercise screenshot → tablet notification → annotation → desktop clipboard on real devices;
  measure delivery, sync, and export latency plus background battery consumption.

No Android background-delivery, stylus, physical-device, or full end-to-end workflow success is claimed.
