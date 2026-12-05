# ScribbleShot — Product Specification and Implementation

### Overview

Build an application called ScribbleShot, a real-time, cross-device screenshot and image annotation tool.

The primary use case is working with an AI assistant, CAD software, or other graphical applications on a desktop computer while using an Android tablet and stylus to annotate images.

The tablet should effectively become an extension of the desktop. Both devices should share a synchronized annotation workspace, similar to a multiplayer editing application.

Tagline: Capture here. Scribble there.

## 1. Core user workflow

1. The user captures a screenshot or selects an existing image on their Linux desktop.
2. The image is immediately transferred to their Android tablet.
3. If the tablet application is in the background, an Android notification appears.
4. Tapping the notification opens the relevant annotation session.
5. The user annotates the image using their stylus.
6. Annotations appear on the desktop in real time.
7. The user can copy the annotated image to the desktop clipboard from either device.
8. The user pastes the annotated image into an AI assistant or another application.

The goal is to minimize friction and manual steps throughout this workflow.

## 2. Target platforms

Initially support:

- Desktop: Linux.
- Tablet: Android.
- Networking: Tailscale.

Other desktop operating systems and iOS may be supported later, but are explicitly outside the initial scope.

## 3. Technology stack

Preferred technologies:

- Flutter for the Android application.
- Kotlin for native Android functionality, including background services and notifications.
- Rust for the desktop backend, networking, and operating system integration.
- WebSockets for bidirectional real-time communication.
- Tailscale for secure device-to-device networking.

Evaluate two approaches for the desktop UI:

- Tauri with a web-based frontend.
- Flutter Desktop with a Rust backend.

Prefer sharing the annotation canvas and rendering logic between desktop and Android if doing so does not substantially complicate the architecture.

Document the trade-offs before committing to a desktop UI framework.

## 4. Monorepo

Maintain all application code, protocol definitions, documentation, and tests within a single Git repository.

Suggested structure:

```
scribbleshot/
├── apps/
│   ├── desktop/
│   └── mobile/
├── packages/
│   ├── protocol/
│   ├── annotation/
│   └── test-fixtures/
├── docs/
│   ├── product-spec.md
│   ├── architecture.md
│   ├── experiments.md
│   └── decisions/
├── scripts/
└── README.md
```

Adjust this structure based on the selected implementation approach.

Avoid introducing unnecessary monorepo management frameworks.

## 5. Desktop image acquisition

Support multiple ways of opening images in ScribbleShot.

### Screenshot capture

Provide configurable global keyboard shortcuts for:

- Capturing a selected region.
- Capturing a window.
- Capturing an entire screen.

Investigate using existing Linux screenshot utilities or desktop portals rather than implementing screenshot capture from scratch.

Account for differences between Wayland and X11.

### Existing images

Support:

- Opening images from a file explorer through the standard Linux Open With functionality.
- Opening images through command-line arguments.
- Pasting images from the clipboard.
- Dragging and dropping images into the application.

Opening an image should create a new annotation session and synchronize it with the tablet.

### MCP assistant integration

Provide a local MCP companion so a chat assistant can respond to requests such as “send it to my tablet.”
It should expose tools to take a desktop screenshot and to send an existing screenshot or image into
ScribbleShot. Both actions create a normal annotation session through the desktop daemon; existing
tablet delivery, background notification, and tap-to-annotate behavior apply. Do not create a second
document store or add a cloud relay for this integration.

Implement the MCP companion in TypeScript, as requested by the user. It runs on the desktop,
where it can access screenshot files and authenticate to the local daemon. A remote
chat client must connect to that local MCP integration; it cannot reference its own private filesystem
as if those files were on the desktop.

## 6. Annotation interface

Both desktop and tablet should support editing annotations.

The tablet and stylus are the primary input method, but mouse input on the desktop should also work.

Initial annotation tools:

- Pen.
- Marker.
- Highlighter.
- Eraser.
- Color selection.
- Adjustable stroke thickness.
- Undo and redo.
- Zoom and pan.

Consider supporting pressure-sensitive strokes and palm rejection where supported by the hardware.

Future tools may include arrows, geometric shapes, text annotations, and numbered callouts.

Prioritize responsiveness and a clean, minimal interface.

## 7. Multiple annotation sessions

Each image should have its own independent annotation session.

Support multiple simultaneous sessions through a tabbed interface.

Requirements:

- Each session has a unique document ID.
- Each session retains its original image.
- Each session has independent annotations and undo/redo history.
- Opening a new image must not interrupt an existing editing session.
- Both devices should be aware of available sessions.
- The active tab can differ between devices.
- Sessions remain open after an image is copied or exported.
- Unfinished sessions should survive application restarts.

Do not automatically close or discard a session after copying its annotated image.

## 8. Real-time synchronization

Treat ScribbleShot as a single-user multiplayer editing application.

The desktop should host the authoritative document state, while both the desktop and tablet can submit editing operations.

The desktop should run a lightweight server accessible over Tailscale. The Android application connects directly to it.

Avoid requiring a separate cloud server for normal operation.

### Synchronization model

Transfer the original image when creating or loading a document.

Do not continuously transmit rasterized images while the user is drawing. Instead, synchronize structured annotation operations.

Stroke information may include:

- Document ID.
- Stroke ID.
- Operation ID.
- Coordinates in original image space.
- Pressure.
- Tilt, if relevant.
- Color.
- Opacity.
- Brush type.
- Stroke thickness.
- Stroke lifecycle events.

Batch intermediate stroke points where appropriate to balance latency and network efficiency.

Render strokes locally without waiting for network acknowledgments.

Both devices should converge on the same authoritative annotation state.

### Shared history

Undo and redo should operate on a shared document history.

For example:

- Draw a stroke on the tablet.
- Undo it on the desktop.
- Observe the stroke disappear on both devices.
- Redo it on either device.

A completed stroke should normally represent one undoable operation.

Define clear semantics for undoing, redoing, and editing while another operation is in progress.

### Connection resilience

Handle:

- Temporary network interruptions.
- Duplicate operations.
- Incomplete strokes.
- Application restarts.
- Reconnection and state reconciliation.
- Pending local operations.
- Document revision tracking.

Avoid introducing CRDTs or other complex distributed editing systems unless a concrete requirement demonstrates their necessity.

## 9. Document model

Keep the original image separate from the annotation layer.

Use a non-destructive document model containing:

- Document ID.
- Original image and dimensions.
- Annotation objects.
- Operation history.
- Current revision.
- Creation and modification timestamps.

Annotations should use image-space coordinates, independent of the viewport resolution.

Synchronize document state, but keep interface state independent between devices.

Independent interface state includes:

- Zoom level.
- Pan position.
- Active tab.
- Selected brush.
- Selected color.
- Toolbar configuration.

Do not implement viewport following in the MVP.

## 10. Live stylus cursor

Display an indicator on the desktop showing the current stylus position on the tablet when position information is available.

Cursor events should be transient and should not affect document history.

Hide the cursor when it is no longer active.

Support stylus hover where available.

## 11. Android background operation

The tablet may be sitting beside the desktop with its screen off.

The Android application should be capable of receiving new annotation sessions while in the background.

Investigate:

- Native Kotlin foreground services.
- Persistent WebSocket connections.
- Android Doze mode.
- Battery optimization exemptions.
- Notification permissions.
- Tailscale availability while the device is asleep.
- Automatic reconnection.

When an image arrives:

- If the application is visible, create a new session without interrupting current editing.
- If the application is in the background, display a notification.
- Tapping the notification opens the corresponding document.

Do not automatically force the application into the foreground.

The background connection should consume minimal battery and avoid continuous polling.

If reliable background connectivity cannot be achieved through Tailscale alone, evaluate alternative wake-up mechanisms, including push notifications. Do not introduce additional infrastructure until necessary.

## 12. Clipboard and export

The user must be able to copy the latest annotated image to the desktop clipboard from either device.

For example:

- Draw on the tablet.
- Tap Copy to Desktop on the tablet.
- The full-resolution annotated image becomes available in the Linux desktop clipboard.

Alternatively, the user should be able to copy directly from the desktop editor without touching the tablet.

Export requirements:

- Preserve the original image resolution.
- Flatten annotations into the exported image.
- Support PNG initially.
- Ensure annotations are positioned accurately.
- Do not include editor UI, cursor indicators, or selection handles.
- Keep the editable annotation session open.

Test clipboard compatibility with browsers, AI assistants, and common Linux applications.

## 13. Networking and security

Assume the user's desktop and tablet belong to the same Tailscale network.

Requirements:

- Direct communication between devices where available.
- Support Tailscale's transparent relay fallback.
- No publicly exposed application server.
- Explicit device pairing or authorization.
- Persistent connection status.
- Automatic reconnection.
- Safe handling of untrusted image files and network messages.
- Configurable local document retention.

Avoid uploading images to external services.

## 14. Performance objectives

The application should feel immediate and responsive.

Initial performance targets:

- Screenshot-to-tablet delivery: under 1 second for typical screenshots when both devices are awake and connected.
- Remote stroke synchronization: under 100 milliseconds under normal network conditions.
- Shared undo/redo synchronization: under 100 milliseconds.
- Clipboard export: under 500 milliseconds for typical screenshots.
- Local drawing: smooth, ideally 60 FPS or better on supported hardware.
- Minimal background battery consumption.

These are targets to measure, not guarantees.

Local drawing performance must not depend on network latency.

## 15. Technical experiments

Before implementing the complete product, perform small, isolated technical experiments to validate the highest-risk components.

### Experiment 1 — Android background connectivity

Build a minimal Android application capable of receiving an event from the desktop over Tailscale while the tablet is asleep.

Validate notification delivery, Doze behavior, reconnection, and battery consumption.

### Experiment 2 — Linux desktop integration

Validate global shortcuts, screenshot acquisition, file explorer integration, and writing an image to the clipboard.

Investigate Wayland and X11 compatibility.

### Experiment 3 — Stylus input and rendering

Build a minimal annotation canvas.

Validate pressure sensitivity, palm rejection, stroke smoothing, zooming, and local rendering performance.

Evaluate whether the same Flutter canvas can be reused on Linux.

### Experiment 4 — Real-time synchronization

Run an annotation canvas on both devices.

Draw on one device and observe the strokes appearing on the other.

Measure latency and test temporary network interruptions.

### Experiment 5 — Shared editing history

Implement shared undo and redo.

Validate concurrent input, operation ordering, reconnection, duplicate events, and application restarts.

### Experiment 6 — End-to-end workflow

Validate the complete workflow:

`Desktop screenshot → tablet notification → stylus annotation → synchronized desktop image → clipboard → AI assistant.`

Record each experiment's implementation, results, limitations, and unresolved issues.

Do not claim hardware-dependent experiments have passed unless they have actually been tested.

## 16. Explicitly out of scope for the MVP

- iOS support.
- Windows and macOS support.
- Cloud accounts and subscriptions.
- Public multiplayer collaboration.
- Cloud document storage.
- Viewport following.
- AI-powered annotation features.
- Advanced image editing.
- Continuous screen mirroring.
- Direct integrations with individual AI assistants.

The application should remain general-purpose and work with existing desktop software through standard screenshot and clipboard mechanisms.

## 17. Engineering principles

- Favor simplicity over premature abstraction.
- Keep dependencies minimal.
- Separate document state, rendering, networking, and operating system integration.
- Use a versioned, documented communication protocol.
- Prefer shared schemas and generated types where practical.
- Test synchronization logic independently of the UI.
- Include structured logging for connection and synchronization problems.
- Make development setup reproducible.
- Document consequential architectural decisions and their rationale.
- Avoid implementing speculative features.

## 18. Instructions for Amp

Start by inspecting the existing repository and development environment.

Then:

1. Write the product specification into the repository.
2. Identify architectural uncertainties and technical risks.
3. Evaluate the desktop framework options.
4. Propose a concrete implementation plan with independently testable milestones.
5. Establish the monorepo structure.
6. Define the initial synchronization protocol and document model.
7. Begin implementing the technical experiments in order of risk.
8. Build toward a minimal end-to-end working prototype.

Maintain an experiments document and implementation checklist as work progresses.

Run available tests, formatters, and static analysis tools.

Clearly distinguish between functionality that has been implemented, functionality that has been tested, and functionality that still requires physical device testing.

If an implementation detail is unspecified, favor the simplest reversible decision and document it.

The primary objective is to establish a fast, reliable cross-device annotation workflow, not to build a feature-rich screenshot editor.
