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
- **Clipboard**: `wl-copy --type image/png` on Wayland, `xclip -selection clipboard -t image/png` on X11.
  Both fork a background process that keeps serving the image after we exit, which works on GNOME (which
  lacks the wlr data-control protocol that in-process Wayland clipboard crates rely on).
- **Open With / CLI**: `scribbleshot open FILE…`, registered by a `.desktop` file for image MIME types.
- **After a capture from a shortcut**, the CLI opens the desktop editor on the new session if it is not
  already connected; if it is, the editor switches to the session and raises its window.

## Consequences

Runtime dependencies are optional system packages; `scribbleshot doctor` reports which ones were found.
