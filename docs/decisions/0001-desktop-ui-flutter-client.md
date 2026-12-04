# ADR 0001: Desktop UI is a Flutter client of a Rust daemon

Status: accepted (2026-12-04). Revisit after Experiment 3 if Flutter on Linux has input or rendering problems.

## Context

The spec asks us to compare Tauri (web frontend) with Flutter Desktop (Rust backend), and prefers sharing the
annotation canvas between desktop and Android if it does not complicate the architecture. The Android app is
Flutter either way.

## Options

| | Tauri + web canvas | Flutter Desktop + Rust (FFI, e.g. flutter_rust_bridge) | **Flutter Desktop as a client of a Rust daemon** |
|---|---|---|---|
| Canvas code shared with Android | No: a second canvas in TypeScript, kept pixel-compatible by hand. | Yes | Yes |
| Sync paths to test | Two (web client, Dart client) | Two (in-process desktop, remote tablet) | **One**: every editor uses the same protocol |
| Rust ↔ UI glue | Tauri commands/events | Generated FFI bindings, build complexity on every target | The existing WebSocket protocol over `127.0.0.1` |
| Works with no window open (tablet edits, clipboard, CLI capture) | Needs a hidden window or tray | Needs a hidden window or tray | Yes, the daemon is headless |
| Linux packaging | WebKitGTK dependency, small binary | GTK + Flutter engine, plus native lib | GTK + Flutter engine, plus a separate static Rust binary |
| Stylus/pointer input on desktop | Pointer Events, good | Flutter pointer events, same code as tablet | Same as previous |
| Bundle size | ~10 MB | ~40 MB | ~40 MB + ~8 MB |
| Risk | Two renderers to keep identical to the export | FFI bridge maintenance | Local socket hop adds well under 1 ms |

## Decision

Build one Flutter app (`apps/client`) for Android and Linux. On Linux it connects to the daemon over
`127.0.0.1` with a local token, exactly as the tablet connects over Tailscale. The Rust daemon
(`apps/daemon`) owns all state and OS integration and stays usable from the CLI and DE shortcuts without the
window open.

## Consequences

- One canvas, one sync client, one set of client tests.
- The exported PNG is rendered in Rust, so stroke geometry is specified in the protocol and implemented
  twice (Dart and Rust) with a shared fixture.
- Two processes on the desktop. The CLI and the desktop UI start the daemon if it is not running; an XDG
  autostart entry starts it at login.
- Desktop-only features that need native APIs (clipboard read, capture) go through daemon HTTP endpoints,
  not Flutter plugins.
