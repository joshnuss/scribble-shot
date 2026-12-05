# Early test build — 0.1.0

This checkpoint is for testing, not a production release. Use disposable screenshots first.
No physical Android device, screen-off delivery, or real Tailscale path has been tested yet.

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

`doctor` reports capture and clipboard helpers. X11 testing used `scrot` and `xclip`. Wayland needs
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
2. Draw with the stylus; confirm desktop updates. Undo on desktop and redo on tablet. Finger drawing
   starts disabled; use the finger tool only if wanted. Test pressure and accidental palm contact.
3. Choose **Copy to Desktop** on the tablet and paste into a desktop image application. Verify both
   original pixels and annotations. Export PNG from the desktop menu and confirm the session remains.
4. Disconnect the tablet, draw a stroke, then reconnect. Confirm the pending indicator clears and the
   stroke appears once on desktop. Do not uninstall or close the session while edits are pending.
5. Enable background connection and leave the tablet app. Capture another image on desktop; tap its
   notification and confirm the correct tab opens. Repeat with the screen locked, then after a longer
   idle period. Report missing delivery rather than assuming a foreground-service notification proves it.

For failures, record device/OS, X11 or Wayland, step, expected/actual result, and whether both Tailscale
and ScribbleShot reported connected. Do not share pairing tokens, private screenshots, or full config.

## Known unfinished integration

Global shortcuts, Open With, drag-and-drop, CLI/MCP editor auto-launch, distribution installers,
production signing, and physical-device compatibility remain unfinished. The TypeScript MCP tools
already create sessions through the running daemon; keep both apps running to try that workflow.
