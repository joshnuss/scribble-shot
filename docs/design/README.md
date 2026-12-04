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
  sends the new session to the tablet (a notification if the app is in the background). The editor's header
  bar keeps that dialog's actions: **Close** on the left, **Copy to Clipboard** as a text button, and a green
  **Save** button on the right. Saving does not close the session.
- **Look**: dark gray surfaces (#2B2B2B window, #353535 cards, #3C3C3C raised controls), thin #444 borders,
  small corner radii (4–6 px), the purple accent (#8C6EC6) for selection and focus, green (#6DB33F) only for
  the primary action, and a light sans-serif (Ubuntu where installed).

## Editor layout

Header bar (actions) → tab strip (one tab per session, with a close button) → canvas (the image and its
annotations, zoom and pan) → a floating tool palette (pen, marker, highlighter, eraser, colors, width,
undo, redo). Connection status sits in the header bar.

The tablet uses the same editor without the capture launcher; its green action is **Copy to Desktop**.
