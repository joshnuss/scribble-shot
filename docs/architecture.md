# ScribbleShot architecture

Status: draft for the MVP. Decisions that matter are recorded in [decisions/](decisions/).

## Components

```
            Linux desktop                                   Android tablet
┌───────────────────────────────────────┐          ┌──────────────────────────────┐
│ scribbleshot (Rust daemon + CLI)      │          │ ScribbleShot (Flutter)       │
│  ├─ document store (authoritative)    │  WS/HTTP │  ├─ annotation canvas        │
│  ├─ HTTP + WebSocket server  ◀────────┼──────────┼──┤  sync client (Dart)        │
│  ├─ PNG export (tiny-skia)            │ Tailscale│  └─ pending-op queue         │
│  ├─ clipboard (wl-copy / X11 owner)   │          │  local notifications         │
│  └─ capture (grim/slurp, spectacle,…) │          │  (Kotlin, no networking)     │
│                ▲ ws://127.0.0.1       │          │ keep-alive foreground service│
│ ScribbleShot desktop UI (Flutter)     │          └──────────────────────────────┘
│  same Dart canvas + sync client       │
└───────────────────────────────────────┘
```

- **`apps/daemon`** (Rust): the only stateful component. It owns every document, assigns revisions, applies
  undo/redo, persists to disk, renders exports, and does all OS integration (capture, clipboard). It also
  serves as the CLI (`scribbleshot open|capture|paste|pair|export|serve`).
- **`apps/client`** (Flutter): one app built for Android and for Linux desktop. On both platforms it is just a
  client of the daemon. The desktop UI connects over `127.0.0.1` using the local token file; the tablet
  connects over Tailscale using a paired device token.
- **`apps/client/android/.../KeepAliveService.kt`** (Kotlin): a minimal foreground service with no networking
  of its own. It only keeps the app process (and the Flutter engine) from being frozen while the UI is
  in the background, so the app's single Dart connection stays open and the Dart code posts a local
  notification when a new document arrives ([ADR 0003](decisions/0003-android-background-keepalive.md)).
- **`packages/annotation`** (pure Dart): document state, protocol messages, stroke geometry, smoothing,
  eraser hit testing, and the sync client with its pending queue. It has no Flutter dependency, so it is
  tested with `dart test`.
- **`packages/protocol`**: the protocol specification ([protocol.md](../packages/protocol/protocol.md)) and
  JSON fixtures. Both the Rust and Dart test suites parse every fixture, which keeps the two implementations
  of the schema in step without a code generator.

## Why the desktop UI is a client of a separate daemon

See [ADR 0001](decisions/0001-desktop-ui-flutter-client.md). In short, every editor (desktop or tablet)
speaks exactly the same protocol to the same authority, so there is one sync path to test, the canvas code
is shared, and the daemon can keep receiving tablet edits, serving the clipboard, and accepting
screenshots even when no desktop window is open.

## Document model

- A document is an **original image** (stored once, as PNG, never modified) plus an **annotation layer**.
- The annotation layer is a set of **strokes**. Each stroke has a stable `id`, a server-assigned `seq`
  (z-order), a tool, a color, a base width, and points `[x, y, pressure]` in **original image pixels**.
- The daemon keeps a linear **history** of undoable entries (`add_stroke`, `erase`), an undo cursor, the
  current **revision** (incremented on every visible change), and the set of applied **op IDs** for
  de-duplication.
- Interface state (zoom, pan, active tab, tool, color, width) lives only on each client.

## Synchronization

Details and message formats are in [protocol.md](../packages/protocol/protocol.md).

1. The image travels once, over HTTP (`GET /v1/docs/{id}/image`), and clients cache it by SHA-256.
2. While a pen is down, the drawing client renders locally and streams **transient previews**
   (batched about every 16 ms) that the daemon relays to other clients without storing them.
3. On pen up, the client sends one **`add_stroke` op** with the full, smoothed stroke and a client-generated
   `opId`. The client keeps drawing it as pending until the daemon broadcasts the applied op.
4. The daemon applies ops in arrival order, bumps the revision, and broadcasts the resulting delta
   (`add` strokes / `remove` stroke IDs) to every client, including the sender.
5. Undo/redo are requests to the daemon, applied to the shared history, and broadcast the same way.
6. On (re)connect, the client sends `hello`, gets a full snapshot of every open document, then re-sends its
   pending ops. The daemon recognises op IDs it has already applied and acknowledges them without applying
   them again.

There are no conflicts to merge: strokes are independent objects, erasing a stroke that is already gone is
a no-op, and the daemon decides the order. A CRDT would add complexity without solving a problem this
single-user, single-authority design has ([ADR 0002](decisions/0002-authoritative-daemon-no-crdt.md)).

### Undo/redo semantics

- History is shared by all devices. Undo reverts the most recent undoable entry, whoever made it.
- A stroke still being drawn is not in history, so undo during someone else's stroke affects the last
  completed entry; the in-progress stroke becomes the newest entry when it is committed.
- Any new `add_stroke` or effective `erase` clears the redo stack.
- Undo with nothing to undo (or redo with nothing to redo) is acknowledged without changing the revision.
- Undo/redo are only available while connected. They are not queued offline, because replaying "undo" later
  could revert something the user never saw. Strokes and erases *are* queued offline.

### Durability

A new document's image and `doc.json` are written before it is announced. The restored server writes
each committed operation before acknowledging or broadcasting it. A failed save rejects the operation
without changing the in-memory document. Transient previews are not persisted. This favors restart
consistency over batched-write throughput; synchronization latency still needs measurement on hardware.
The CLI daemon holds a file lock so another daemon cannot open the same store, even on a different port.
Clients are intended to persist and resend pending operations; that Dart implementation is not yet restored.

## Rendering contract

The daemon (tiny-skia) and the clients (Flutter `Canvas`) must draw identical strokes, so both turn a stroke
into the same polygons ([geometry section of protocol.md](../packages/protocol/protocol.md#stroke-geometry)):
each point becomes a disc (a 24-gon) and each consecutive pair a quad tangent to both discs; all polygons are
wound the same way and filled non-zero into an offscreen layer, which is composited once with the stroke's
opacity. Smoothing happens on the client before commit, so renderers never smooth. A shared fixture of
outline vertices, generated by an independent Python implementation, is checked by both test suites.

## Security

- The daemon listens on `127.0.0.1` and on the machine's Tailscale IPv4 address (from `tailscale ip -4`),
  never on `0.0.0.0` unless `--listen` says so.
- Every request needs a bearer token. The desktop UI and CLI read a local token from
  `~/.config/scribbleshot/local-token` (mode 0600). A tablet gets a device token by pairing: `scribbleshot pair`
  prints a 6-digit code that expires after 5 minutes, is single use, and is invalidated after 5 wrong guesses.
- Uploaded images are size-limited (50 MB), decoded with dimension limits (16384 px per side, 100 MP), and
  re-encoded as PNG. WebSocket messages are limited to 1 MB; strokes to 10,000 points; coordinates must be
  finite. Malformed messages are rejected with an error and logged; they never crash the connection loop.
- Nothing leaves the tailnet; there is no cloud component.

## Risks and open questions

| # | Risk | Impact | How we find out |
|---|------|--------|-----------------|
| R1 | Android Doze suspends network for apps not on the battery-optimization allowlist, even with a foreground service, and Tailscale itself may sleep. | No notification when the tablet is idle. | Experiment 1 on real hardware; fall back to asking for the battery exemption, then to a push wake-up only if still unreliable. |
| R2 | Wayland gives apps no portable global shortcut or screenshot API; compositors differ (GNOME, KDE, wlroots). | Capture shortcut may not work everywhere. | Experiment 2: bind DE shortcuts to `scribbleshot capture …`, try tools in order, then the XDG portal. |
| R3 | Clipboard ownership on Linux: the owning process must stay alive, and GNOME lacks the wlr data-control protocol. | Paste fails after copy. | Wayland uses `wl-copy`; the daemon owns X11 selections with independent, expiring INCR transfers. Isolated protocol tests run in CI; real browser/chat-app compatibility still needs testing. |
| R4 | Stylus pressure, hover and palm rejection depend on the tablet and Flutter's pointer data. | Strokes feel wrong. | Experiment 3 on the user's tablet. |
| R5 | Flutter and tiny-skia render slightly differently (antialiasing). | Exported image differs subtly from the screen. | Shared polygon geometry; accept antialiasing-level differences. |
| R6 | Tailscale relay (DERP) latency can exceed 100 ms. | Remote strokes lag. | Measure in Experiment 4; local drawing never waits on the network. |
| R7 | Foreground service types: Android 14+ needs a declared type; `dataSync` is time-limited on Android 15. | Service killed. | Use `connectedDevice` with `CHANGE_NETWORK_STATE`; verify on device. |
| R8 | Samsung Auto Blocker blocks sideloaded APKs and `adb`. | Cannot install or debug. | Turn it off in Security and privacy while developing. |

## Simplest reversible decisions (documented, easy to change)

- JSON text frames for all messages; images over plain HTTP. No protobuf or code generation yet.
- Port 7717. Data in `~/.local/share/scribbleshot`, config in `~/.config/scribbleshot/config.json`.
- Eraser removes whole strokes (one undoable `erase` op per eraser gesture), not pixels.
- Tilt is not recorded in the MVP; points are `[x, y, pressure]`.
- Global shortcuts are configured in the desktop environment to run `scribbleshot capture region|window|screen`.
- Closed documents are deleted after `retention_days` (default 7). Open documents are kept until closed.
- The pen's width setting is in screen pixels and converted to image pixels at the current zoom when a
  stroke starts, so lines look the same thickness regardless of the image's resolution.
