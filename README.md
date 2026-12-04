# ScribbleShot

**Capture here. Scribble there.**

A Linux desktop and Android tablet annotation workspace, connected directly over Tailscale.
The desktop hosts document state; both devices edit structured strokes with shared undo/redo.

## Current status: recovery snapshot, not an installable release

An orb migration lost the original local checkout before it was pushed. This snapshot preserves the
files restored so far from the development thread. Restoration and verification are still in progress.

- Restored: product specification, architecture decisions, protocol documentation, design references,
  and Rust document model, geometry, export, storage, OS integration, and server source.
- Not yet restored: CLI entry point, protocol fixtures, integration tests, Dart package, and Flutter UI.
- Not yet built: Android APK or Linux desktop installer.
- Physical Android background delivery, stylus behavior, Tailscale networking, and desktop capture
  compatibility have **not** been validated on the user's devices.

Earlier test results refer to the lost checkout, not this recovery snapshot. Do not use this commit
as a working application or assume that it builds.

## Documentation

- [Product specification](docs/product-spec.md)
- [Architecture and risks](docs/architecture.md)
- [Protocol v1](packages/protocol/protocol.md)
- [Desktop framework decision](docs/decisions/0001-desktop-ui-flutter-client.md)
- [UI design references](docs/design/README.md)

Architectural documents describe intended behavior and may be ahead of the restored implementation.
