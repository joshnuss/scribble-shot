# Desktop UI design direction

Reference: the user's GNOME Screenshot dialogs, in a dark theme with a purple accent
([capture dialog](reference-capture-dialog.png), [after capture](reference-after-capture.png)).

## What we copy

- **Capture launcher** (the first screen when no session is open, and a "New capture" action later):
  - A green primary **Take Screenshot** button at the top left of the header bar.
  - A **Capture Area** segmented control with three large tiles: **Screen**, **Window**, **Selection**.
    The selected tile is filled with the purple accent.
  - A grouped settings card below it, with rows for **Show Pointer** (switch) and **Delay in Seconds**
    (a field with − and + buttons).
- **After capture**: GNOME shows a small save dialog. We open the **full editor** instead, and the daemon
  sends the new session to the tablet (a notification if the app is in the background). The editor's tab
  bar has **New capture**, **Copy to Clipboard** as a text button, and a green **Save PNG** button on the
  right. The title bar has minimize, maximize, and close controls. Saving does not close the session.
- **Look**: dark gray surfaces (#2B2B2B window, #353535 cards, #3C3C3C raised controls), thin #444 borders,
  small corner radii (4–6 px), the purple accent (#8C6EC6) for selection and focus, green (#6DB33F) only for
  the primary action, and a light sans-serif (Ubuntu where installed).

## Editor layout

The desktop starts with a compact capture dialog. After capture it opens a regular, resizable app window,
not a save dialog. The editor has a header bar, session tabs, a top annotation toolbar, and the image canvas.
Connection status sits in the header bar. Image actions sit beside the tabs; labels stay single-line,
and Copy and Save keep the session open. The desktop wireframe uses a 16:10 window.

The Android tablet has a canvas-first editor with larger controls in a bottom toolbar and **Copy to Desktop**
beside the session tabs. The 16:9 screen shows the editor fullscreen, without an app title bar,
system status bar, or bottom sync/status strip. The gesture indicator remains. A notification opens the
corresponding session; an image received while editing appears as a new tab without changing the current tab.
Both tablet wireframes use a device bezel and front camera. Device and window chrome are illustrative,
not functional.

## Interactive wireframes

[Open the wireframes](wireframes.html) for the capture dialog, desktop editor, Android notification,
and tablet editor. They also illustrate disconnected and copied states. All image content and actions
are examples; the HTML does not take screenshots, send notifications, or write the clipboard.

Each screen has space around the window or device for sharing. Capture `#mock` alone for a clean image
without the prototype navigation or explanatory notes. Desktop and tablet previews scale uniformly to fit
the available space rather than changing device proportions on a narrow page.

The wireframes are also attached to the development thread as
[ScribbleShot wireframes](https://ampcode.com/artifacts/visuals/scribbleshot-wireframes-f4706711-5f06-4c21-bd30-a999c6631e4d).

## Share graphic

[Cross-device annotation](cross-device-annotation.svg) combines the capture dialog in a 40% left column
with the desktop and tablet editors stacked on the right. Labeled arrows show the editing paths and
realtime sync; a white stylus indicates writing on the tablet. The self-contained SVG embeds the current
wireframe captures and stylus artwork, with editable vector labels and connectors.
