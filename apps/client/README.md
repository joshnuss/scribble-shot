# ScribbleShot client

Shared Flutter Linux/Android editor. This is an **early test build**, not a finished release.
See [installation and device testing](../../docs/testing.md).

## Build and check

Tested with Flutter 3.50.1 / Dart 3.14.0, Java 21, and Android SDK 36. On Linux, install
Clang, CMake, Ninja, pkg-config, GTK 3 development files, and libsecret development files.
On Debian/Ubuntu those packages are `clang cmake ninja-build pkg-config libgtk-3-dev libsecret-1-dev`.

First run `cargo build --workspace --locked` at the repository root: the workspace integration test
launches that real daemon. Then, from this directory:

```sh
flutter pub get --enforce-lockfile
dart format --output=none --set-exit-if-changed lib test
flutter analyze --fatal-infos
flutter test
flutter build linux --release
flutter build apk --release --target-platform android-arm64
```

The Linux bundle is `build/linux/x64/release/bundle/`; keep the executable, `lib/`, and `data/`
together. The APK is `build/app/outputs/flutter-apk/app-release.apk`. It is optimized but currently
**debug-key signed**, suitable only for local testing. No production signing key is stored here.

After a Flutter Android build, run the native lifecycle/notification tests from `android/`:

```sh
./gradlew :app:testDebugUnitTest :app:lintDebug --no-daemon --max-workers=2
```

## Runtime behavior and limits

- Start the daemon before the Linux app. Both use the same `SCRIBBLESHOT_HOME` or XDG defaults.
  The app reads the configured port; a daemon-only `--port` override is not automatically discovered.
- Repeated Linux launches focus the capture dialog in the existing process and preserve sessions.
  `scribbleshot screenshot screen|window|selection` on the **UI executable** captures and opens the
  editor; use its absolute path in desktop keyboard shortcuts. Capture hides the window temporarily.
  Helpers depend on the desktop environment. Automatic global-key registration, Open With/drop,
  and editor auto-launch from the separate daemon CLI remain unfinished. MCP deliberately stays
  desktop-editor-free; only an interactive region/window picker may appear.
- Pen, marker, highlighter, whole-stroke eraser, pan/zoom, fit, shared undo/redo, transient previews,
  and PNG export use the shared annotation package. Each brush tap selects it and opens a slim
  anchored thickness slider with live preview. Changes apply immediately; it hides after two seconds
  idle, never during a drag. Trackpad pan/pinch and Ctrl-scroll zoom work with drawing tools selected.
  Both finger and pen draw automatically, with
  pen priority and a 500 ms touch suppression interval. Physical palm rejection remains unverified.
- Quick colors rank by local stroke usage; the full picker emphasizes a color wheel with presets
  and recents. Selection is immediate; numeric HSV and hex live under Advanced. Preferences persist
  locally. Tablet controls collapse together with an obvious restore button.
- Android pairing persists its credential in secure storage. HTTP is intended only over the encrypted
  Tailscale network or a disposable local test connection, never a public unencrypted network.
- Android background connection is explicitly enabled from the session menu. One application-owned
  Flutter engine owns the connection; the native foreground service does not add another socket.
  Notifications are posted only when the app is backgrounded. Tapping selects the document without
  ordinary incoming documents interrupting the current tab. Live MCP arrivals select the newest image;
  only foreground rendering sends the paired-device delivery acknowledgement. Resume replaces stale
  sockets automatically, preserves queued edits, and reports transient loss without repeated snackbars.
- A new image received while the tablet is foregrounded plays a brief notification cue after its
  original bytes arrive. It respects notification permission/channel sound, volume, mute, and DND.
  Background arrivals use the notification's sound only; restored tabs, reconnects, and duplicate
  arrivals do not replay the foreground cue. Physical audio behavior still needs device validation.
- The service has a persistent Stop notification and uses `START_NOT_STICKY`: after process death or
  force-stop, reopen the app and enable it again. This is not FCM push and does not guarantee delivery
  during screen-off, Doze, or Tailscale disconnection. There is no reconnect notification catch-up yet.
- Offline strokes/erasures persist and replay after reconnect; copy, export, undo/redo, and closing
  sessions require the authoritative daemon. Closing a session affects both devices and asks first.
