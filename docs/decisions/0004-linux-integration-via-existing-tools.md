# ADR 0004: Linux capture, shortcuts, and clipboard through existing tools

Status: accepted for Experiment 2 (2026-12-04).

## Decision

- **Global shortcuts**: the user binds keys in their desktop environment to `scribbleshot capture region`,
  `scribbleshot capture window`, and `scribbleshot capture screen`. Wayland has no portable way for an app to
  grab global keys (the GlobalShortcuts portal is not available on every compositor), and every DE already
  has a custom-shortcut UI. `scripts/install-desktop.sh` prints the commands to bind.
- **Capture**: the daemon runs the first available tool for the session type:
  - Wayland: `grim` (+ `slurp` for regions; wlroots compositors), `spectacle` (KDE), `gnome-screenshot` (GNOME).
  - X11: `spectacle`, `gnome-screenshot` (Cinnamon and GNOME), `maim` (+ `slop`), `scrot`, `import` (ImageMagick).
  The XDG Screenshot portal is the next step if these prove unreliable; it needs D-Bus plumbing (`ashpd`).
- **Clipboard**: `wl-copy --type image/png` on Wayland. It forks a background process that keeps
  serving the image, including on GNOME (which lacks the wlr data-control protocol).
  X11 writes use an in-process `x11rb` selection owner; clipboard import still uses `xclip`.
- **Open With / CLI**: `scribbleshot open FILE…`, registered by a `.desktop` file for image MIME types.
- **After a capture from a shortcut**, the CLI opens the desktop editor on the new session if it is not
  already connected; if it is, the editor switches to the session and raises its window.

## Consequences

Runtime dependencies are optional system packages; `scribbleshot doctor` reports which ones were found.

## X11 clipboard amendment (2026-12-05)

The original X11 writer used xclip 0.13. An isolated reproduction of Codex's arboard 3.6.1
file-list-before-image sequence showed xclip answering unsupported `text/uri-list` requests with
PNG data. For large PNGs this starts an INCR transfer that arboard abandons, leaving xclip ignoring
all later clipboard requests. Changing MIME labels or helper flags does not repair this protocol bug.

The daemon now owns X11 clipboard data directly, rejects unsupported targets, and serves independent
INCR transfers keyed by requestor window and property. Transfers expire after ten seconds without
an acknowledgement; destroying a requestor removes its transfers. Losing ownership preserves ongoing
transfers until completion or expiry. The daemon must remain running to serve the image; closing the
editor is safe. Wayland behavior is unchanged. Tests run against an isolated X server in CI, including
PNG payloads larger than the server's single-request limit.
