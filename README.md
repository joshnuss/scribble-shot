# ScribbleShot

**Capture here. Scribble there.**

A Linux desktop and Android tablet annotation workspace, connected directly over Tailscale.
The desktop hosts document state; both devices edit structured strokes with shared undo/redo.

## Current status: early desktop and Android test builds

The Rust daemon, CLI, shared Dart sync package, Flutter editors, and TypeScript MCP companion build
and pass automated checks. Linux and Android release-mode test builds are available; this is
**not a finished application**. See [installation and device testing](docs/testing.md).

- Working backend: authenticated image import, shared document state, stroke previews, undo/redo,
  operation deduplication, persistence, pairing, and PNG export. The CLI exposes these HTTP commands.
- Verified locally: two test clients edit through real WebSockets; history and deduplication survive a
  daemon-state reload; original image pixels remain unchanged after export; pairing restricts tablet
  access to desktop-only endpoints. See [experiment results and remaining work](docs/experiments.md).
- Working shared client: matching stroke geometry, durable offline edits, optimistic document state,
  reconnect/reconciliation, live previews/cursors, and hash-verified offline image caching.
- Working [TypeScript MCP companion](apps/mcp/README.md): local stdio tools for desktop capture and
  importing an existing image from a desktop path or base64. Real MCP-to-daemon integration tests pass;
  session creation does not confirm tablet notification delivery.
- Working Flutter editor: compact Linux capture dialog expands into an editor; both platforms share
  annotation tools, tabs, history, offline edits, and desktop clipboard requests. Linux release-mode
  X11 capture, drawing, undo/redo, clipboard/export, and offline reconnect were exercised locally.
- Android notification bridge and opt-in foreground service build and pass lifecycle/permission tests.
  The ARM64 APK is debug-key signed for testing; the Linux bundle is not a universal installer.
- Linux UI launches reuse the capture dialog; screenshot commands can be bound to desktop shortcuts.
  Both editors have a full color picker, usage-ranked quick colors, and per-brush thickness previews.
- Still unfinished: automatic shortcut registration, Open With/drop, daemon CLI/MCP editor auto-launch,
  production packaging. The MCP companion is built/tested separately, not bundled with the Linux UI.
- Linux Mint/Cinnamon and Samsung SM-X520 pairing, tablet edits, and Copy to Desktop were exercised
  over Tailscale. Physical pressure/palm behavior and Android screen-off delivery remain unverified.

An earlier orb migration lost the original unpushed checkout. Results above are from this restored
checkout, not the lost implementation. The design wireframes are separate from runnable app UI.

## Run the backend on Linux

Rust 1.100.1 is the tested toolchain. From the repository root:

```sh
cargo build --workspace --locked
cargo test --workspace --locked
cargo clippy --workspace --all-targets --locked -- -D warnings
./target/debug/scribbleshot doctor
./target/debug/scribbleshot serve
```

The daemon binds to loopback and the Tailscale IPv4 address when available. Without Tailscale it serves
only local clients. `serve --listen 127.0.0.1` explicitly restricts it to local development; repeat
`--listen IP` for additional addresses. `--port PORT` overrides the configured port (default 7717).
Do not bind it to public interfaces. A file lock prevents two daemon processes using the same store.

While the daemon is running, another terminal can use:

```sh
./target/debug/scribbleshot open /path/to/image.png
./target/debug/scribbleshot list
./target/debug/scribbleshot export DOCUMENT_ID /path/to/annotated.png
./target/debug/scribbleshot pair
```

`open` prints the new document ID. Export leaves the session open. `pair` prints a single-use code
that expires after five minutes. `capture region|window|screen` and `paste` invoke the daemon's Linux
integration helpers; they need a graphical session and the tools reported by `doctor`. They do not yet
launch an editor window. Run `--help` for all commands, including capture delay and pointer options.

Configuration and the local token use `$XDG_CONFIG_HOME/scribbleshot` (default
`~/.config/scribbleshot`); documents use `$XDG_DATA_HOME/scribbleshot` (default
`~/.local/share/scribbleshot`). `SCRIBBLESHOT_HOME=/path` instead uses `/path/config` and `/path/data`,
which is useful for disposable development data. Never commit tokens, paired-device files, or captures.

## Documentation

- [Product specification](docs/product-spec.md)
- [Architecture and risks](docs/architecture.md)
- [Protocol v1](packages/protocol/protocol.md)
- [Desktop framework decision](docs/decisions/0001-desktop-ui-flutter-client.md)
- [UI design references](docs/design/README.md)
- [Client build and runtime notes](apps/client/README.md)
- [Early test installation and device checklist](docs/testing.md)

Architectural documents describe intended behavior and may be ahead of the restored implementation.
