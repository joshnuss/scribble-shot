# Early test build — 0.1.0

This checkpoint is for testing, not a production release. Use disposable screenshots first.
Linux Mint/Cinnamon capture and a Samsung SM-X520 tablet have been paired over Tailscale;
tablet drawing and Copy to Desktop reached the desktop. Screen-off delivery and physical
pressure/palm-contact behavior still need testing.

## Linux desktop

The supplied `scribbleshot-linux-x64-test.tar.gz` contains a daemon/CLI in `bin/` and the Flutter
editor in `ui/`. Extract the whole archive; do not move the editor away from its `lib/` and `data/`.
The bundle was built on Debian 13, requires x86-64 Linux and **glibc 2.39 or newer**, and is not a
universal installer. Older distributions need a source build. GTK 3 and libsecret runtime libraries
must be installed; the archive does not install system libraries or services.

From the extracted `scribbleshot/` directory, in a terminal on your graphical desktop:

```sh
./bin/scribbleshot doctor
./bin/scribbleshot serve
```

Keep that terminal running. In a second terminal in the same directory:

```sh
./ui/scribbleshot
```

Launching again focuses the compact capture dialog without discarding open sessions. Its menu
offers **Back to editor**. Desktop keyboard shortcuts can run these commands with an absolute path:

```sh
./ui/scribbleshot screenshot screen
./ui/scribbleshot screenshot window
./ui/scribbleshot screenshot selection
```

These commands reuse the app, hide it during capture, and show the editor afterward. The daemon
must be running. Busy captures ignore additional launch requests. Shortcut bindings are configured
in your desktop's keyboard settings; the app does not register global keys itself. A launcher must
invoke the UI executable, not just start an already-running systemd service. The desktop icon is
provided at `ui/data/scribbleshot.png`.

`doctor` reports capture and clipboard helpers. X11 capture uses tools such as `scrot`; clipboard
writes are served by the daemon, while clipboard import still needs `xclip`. Keep the daemon running
after copying (the editor window may be closed). Wayland needs
appropriate tools for its compositor (for example Spectacle, or grim/slurp and wl-clipboard); it is
not verified by the X11 tests. Run both programs as your normal desktop user, not with sudo.

Connect Tailscale before starting the daemon so it can bind the Tailscale address. Allow TCP 7717
between these two devices through your tailnet ACL and host firewall; do not expose it to the internet.
The daemon also listens on loopback. Existing configuration and documents use the locations documented
in the repository README. No token or sample document is included in the bundle.

## Android tablet

The `scribbleshot-android-arm64-test.apk` targets **ARM64 tablets, Android 7.0/API 24 or newer**.
It is a release-mode build signed with a temporary Android debug key. It is not a Play Store release;
future builds signed with another key may require uninstalling this one, which removes cached edits
and pairing. Export and sync work before uninstalling. Do not rely on it as your only copy.

1. Download the APK on the tablet, open it in Files/My Files, and allow that app to install unknown apps
   when Android asks. Developer mode and USB debugging are not required for this installation method.
2. On Samsung, Auto Blocker may prevent sideloading. Only if you choose to install this test build,
   temporarily turn it off under Settings → Security and privacy → Auto Blocker. Restore it and revoke
   the install permission afterward. If the device is managed, follow its administrator's policy.
3. Install/sign in to Tailscale on both devices and connect them to the same tailnet.
4. Open ScribbleShot on the desktop and choose **Pair tablet** from the capture dialog's ☰ menu
   or the editor's three-dot menu.
   On the tablet enter `http://YOUR-DESKTOP-TAILSCALE-IP:7717` and the six-digit, five-minute code.
   Keep the address/code private. No public server is needed.
5. In the tablet's three-dot menu choose **Enable background connection** and grant notification
   permission. A persistent service notification confirms the connection was requested, not that
   screen-off delivery is guaranteed. Its Stop action disables the background service.

Android's process management and Tailscale determine background availability. After force-stop or
process death, reopen ScribbleShot and enable the background connection again. Screenshots created
while disconnected appear as sessions on reconnect but do not generate catch-up notifications yet.

## First device test

1. Keep both editors open. Capture a small window on Linux. Confirm it appears as a new tab on the
   tablet without interrupting another active tab. Desktop capture should expand into the editor.
2. Draw with the stylus; confirm desktop updates. Undo on desktop and redo on tablet. Finger and pen
   drawing are both enabled. Pen events cancel an unfinished touch stroke and suppress new touch
   drawing for 500 ms after the last pen event. This heuristic is **not proven palm rejection**:
   a palm stroke completed before any pen event cannot be recognized afterward. Test physical
   pressure and palm contact before relying on this mode.
3. Choose **Copy to Desktop** on the tablet and paste into a desktop image application. Verify both
   original pixels and annotations. Export PNG from the desktop menu and confirm the session remains.
4. Disconnect the tablet, draw a stroke, then reconnect. Confirm the pending indicator clears and the
   stroke appears once on desktop. Do not uninstall or close the session while edits are pending.
5. Enable background connection and leave the tablet app. Capture another image on desktop; tap its
   notification and confirm the correct tab opens. Repeat with the screen locked, then after a longer
   idle period. Report missing delivery rather than assuming a foreground-service notification proves it.

For failures, record device/OS, X11 or Wayland, step, expected/actual result, and whether both Tailscale
and ScribbleShot reported connected. Do not share pairing tokens, private screenshots, or full config.

## Editor controls

- Each tap on Pen, Marker, or Highlighter selects it and opens its slim anchored thickness slider
  and live preview. Changes apply immediately, with no Apply step. It hides after two seconds idle
  and stays open while dragging. Each brush remembers its own thickness.
  The eraser removes whole strokes; it has no thickness setting.
- Five quick colors rank by completed local stroke count, with stable ties. Undo does not subtract
  usage. **More colors** offers an immediate color wheel and 42 presets; HSV sliders and hex input
  are under Advanced. Its separate Recent colors
  section lists the last ten distinct selected/used colors, newest first. Preferences persist on
  this device and do not change the other device's palette.
- Desktop trackpad pan/pinch works while drawing tools are selected; Ctrl-scroll zooms around the
  pointer. Finger and stylus drawing remain unchanged.
- Tablet **Hide controls** collapses tabs, toolbar, and status together. The visible lower-left
  **Show controls** button restores them.
- A foreground tablet plays one short cue after receiving a new image's original bytes. Android
  notification permission, the New documents channel sound, volume, mute, and DND can suppress it.
  Background notifications supply their own sound; reopening tabs or reconnecting does not replay cues.
  Physical audio and mute/DND behavior still need validation on the tablet.
- Copy shows **Copying…** while awaiting the desktop, then a checkmark and **Copied** for two seconds
  after the matching acknowledgement. Failures/disconnection or 30 seconds without confirmation
  show **Retry copy** with error details in its tooltip. No clipboard snackbar covers the canvas.
- Images whose originating host adapter has bound a destination show **Return to assistant**. It freezes the
  current synced revision and copies the same PNG to the desktop. **Return pending** means saved, not
  delivered; **Returned** requires the originating host adapter's acknowledgement. Later edits do not
  replace that completed return. The menu retains **Copy image to Desktop** for further copies.
  Without a bound destination, the button is **Save reply**, then **Reply saved**, with a visible notice
  to ask the originating assistant to retrieve it using `scribbleshot_get_return`. Plain MCP does not wake
  the assistant. Binding a destination updates these controls live without recreating the image.
- Existing documents and pairing need no migration. Back up the daemon data before downgrading:
  older daemons can discard new return metadata when saving a document.

## Known unfinished integration

Automatic global-key registration, Open With, drag-and-drop, daemon CLI editor auto-launch,
distribution installers, production signing, and broader device compatibility remain unfinished. The TypeScript MCP tools
create sessions through the running daemon without opening the desktop editor. Keep the daemon running
and the tablet connected to try acknowledged delivery.
