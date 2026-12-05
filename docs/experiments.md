# Implementation checkpoints and experiments

The backend and Flutter editors are runnable; Linux and Android test builds compile.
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

## Shared Dart client recovery — 2026-12-04

`packages/annotation` now supplies immutable document/stroke models, shared polygon geometry, whole-stroke
hit testing, and the native HTTP/WebSocket sync client without a Flutter dependency. It saves completed
strokes and erases before sending, retains their operation IDs across restart, and replays them in order
after the welcome snapshot. Undo, redo, close, and clipboard requests require a live connection and are
not queued offline. A changed server identity stops replay and preserves pending work for the host to
resolve. Tokens are never written into the document cache.

Executed `dart analyze --fatal-infos`, `dart format --output=none --set-exit-if-changed lib test`, and
`dart test` using Dart 3.14.0. The 15 Dart tests cover shared geometry/message fixtures, tapered eraser
boundaries, saved-but-unacknowledged edits, revision-gap reconciliation, failed disk writes, identity
mismatch, and preview/cursor expiry. Two integration cases launch the actual Rust executable and use
two Dart clients to verify shared undo/redo, ordered offline replay after client restart, cached images
while the server is down, and automatic reconnect after killing/restarting the daemon process.

To run from the repository root, first `cargo build --workspace --locked`; then in
`packages/annotation` run `dart pub get --enforce-lockfile`, `dart analyze --fatal-infos`, and `dart test`.
The Backend CI workflow now runs these cross-language tests as well. This verifies protocol behavior on
loopback, not Flutter rendering, touch input, Tailscale latency, or Android background execution.

## TypeScript MCP companion — 2026-12-05

`apps/mcp` implements local stdio tools for screenshot capture and existing-image import through the
same daemon HTTP endpoints. Image input is either an absolute desktop path (50 MiB limit) or base64
bytes (6 MiB limit to fit the MCP transport). The companion reads the local daemon token, bypasses HTTP
proxies, refuses redirects, and never retries session creation. A successful result explicitly reports
tablet delivery as unconfirmed.

Executed `npm --prefix apps/mcp test`: strict TypeScript compilation and all 8 integration tests pass.
They use the official MCP client over a spawned stdio process and an actual disposable Rust daemon.
Checks include persisted image hashes, input boundaries, configuration/authentication errors without
credential leakage, capture argument/error routing, and a lost response after document creation that
does not trigger a duplicate request. `npm audit --omit=dev` reported zero vulnerabilities.
Graphical capture success, an assistant host setup, and physical tablet notifications remain untested.

## Flutter editors and Android bridge — 2026-12-05

Both editors now use the shared Dart sync client and renderer. Linux capture starts in a 520×460
dialog and expands to a 1080×720 editor. Android has no desktop title/footer bars. Incoming sessions
do not interrupt the active tab; notification taps select their document. Touch drawing is opt-in.

Executed checks:

- Flutter 3.50.1 / Dart 3.14.0: `flutter analyze --fatal-infos` clean; all 9 Flutter tests pass.
  Canvas tests cover image-space coordinates, touch rejection, cancellation, erasure, and highlighter
  pixels. The workspace test runs a real Rust daemon plus a second Dart client and exercises tablet
  tab selection, simulated stylus edits, shared undo/redo, and background notification bridge calls.
- Native Android: 17 Robolectric tests pass; lint has zero errors (9 warnings). These cover notification
  permission/service/tap behavior, not a physical device's process scheduler or Flutter engine reattachment.
- `flutter build linux --release` and `flutter build apk --release --target-platform android-arm64`
  succeed. APK signature verification succeeds; its certificate is Android Debug, not production signing.
- In Xvfb/Openbox, the actual Linux release app captured a 960×540 fixture window through scrot,
  expanded from dialog to editor, drew a seven-point check mark, undid and redid it, and copied PNG.
  Clipboard bytes exactly matched CLI PNG export (SHA-256
  `41d30d62275f5a44f261cae4f40cc7dd9de97e4b66edc5d40fb735f47b2baf6b`).
- Stopped the disposable daemon, drew in the native editor while offline, restarted the daemon, and
  verified that the previously empty session contained exactly one stroke at revision 1.
- Inspected captures of the release capture dialog, editor, and offline state, and a recording of
  pointer movement, drawing, undo/redo, session menu, and copy. Tablet imagery is a Flutter test render,
  not a device screenshot. Physical stylus and screen-off notification delivery remain unverified.

The Android service is explicit opt-in, keeps the application's single Flutter engine alive, and has
a persistent Stop action. It deliberately does not auto-restart after process death. Reopen and enable
it again. This experiment uses direct Tailscale connectivity, not cloud push. There is no reconnect
notification catch-up. See [test installation and remaining limits](testing.md).

## Remaining implementation and device experiments

- [x] Restore and validate the Rust daemon, CLI, and shared fixture baseline.
- [x] Restore the pure Dart protocol, sync client, and durable pending-operation queue; run the same
  protocol and geometry fixtures against both languages.
- [x] Restore the shared Flutter canvas and desktop/tablet editors using the reviewed design.
- [ ] Restore Android notifications and the foreground-service experiment. On a real tablet, test screen
  off, Doze, Tailscale availability, reconnect, notification permission, and tap-to-document navigation.
- [ ] Test stylus pressure, hover, palm rejection, and local rendering responsiveness on physical hardware.
- [ ] Test Linux capture modes, clipboard paste/copy, global shortcuts, Open With, and editor activation
  on the user's Wayland or X11 desktop.
- [x] Add the local TypeScript MCP companion with screenshot-capture and send-existing-image tools,
  routed through the daemon into the same tablet annotation/notification workflow.
- [x] Build a sideloadable APK and Linux desktop bundle with installation instructions.
- [ ] Exercise screenshot → tablet notification → annotation → desktop clipboard on real devices;
  measure delivery, sync, and export latency plus background battery consumption.

No Android background-delivery, stylus, physical-device, or full end-to-end workflow success is claimed.
