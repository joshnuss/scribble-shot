# ScribbleShot protocol, version 1

The daemon is the authority. Clients are the desktop UI and the tablet app.
Every example message in this document has a fixture in [fixtures/messages.json](fixtures/messages.json),
which both the Rust and Dart test suites parse.

## Transport

- Default port `7717`. HTTP/1.1 for images and pairing, WebSocket (`GET /v1/ws`) for everything else.
- All endpoints except `POST /v1/pair` and `GET /v1/health` need `Authorization: Bearer <token>`.
  Browsers are not supported clients, so there is no query-string token.
- WebSocket messages are UTF-8 JSON text frames, at most 1 MiB, each an object with a `type` field.
  Unknown `type`s are answered with an `error` and otherwise ignored, so either side can add messages in a
  later protocol version without breaking older peers.
- The server sends a WebSocket ping every 30 s and closes connections that have not answered for 75 s.

### HTTP endpoints

| Method and path | Purpose |
|---|---|
| `GET /v1/health` | `{"ok":true,"protocol":1}`, no auth. |
| `POST /v1/pair` | Body `{"code":"123456","deviceName":"Galaxy Tab"}`, returns `{"token":"…","deviceId":"…","serverId":"…"}`. |
| `POST /v1/pairing-codes` | Local token only. Returns `{"code":"123456","expiresInSeconds":300}`. |
| `GET /v1/status` | Local token only. `{"clients":[{"clientId":"…","deviceName":"…"}]}` for connected clients. |
| `GET /v1/docs` | Summaries of open documents. |
| `POST /v1/docs?title=…` | Body: image bytes (PNG, JPEG, WebP, GIF, BMP). Returns the document summary. |
| `POST /v1/docs/from-clipboard` | Local token only. Reads an image from the desktop clipboard and opens it. |
| `POST /v1/capture?mode=region\|window\|screen&delay=0&pointer=false` | Local token only. Takes a screenshot and opens it. |
| `GET /v1/docs/{id}/image` | The original image as PNG. Cacheable by `imageSha256`. |
| `GET /v1/docs/{id}/export.png` | The flattened annotated image at original resolution. |
| `GET /v1/docs/{id}/delivery?deviceId=…&waitMs=10000` | Local token only. Waits for a paired device's `doc_opened` acknowledgement; see delivery status below. |

`POST /v1/docs` and `POST /v1/capture` accept optional `origin=mcp`. This adds `origin: "mcp"` to the live `doc_added` event only; the HTTP creation response remains the same document summary. Requests without an origin keep the existing event shape. Neither endpoint launches a desktop editor; capture may run an interactive screenshot picker. Origin is an arrival hint, not an authentication claim or persisted document property.

### Tablet delivery status

The companion first obtains the HTTP 201 creation response, retaining its document ID, then reads delivery status. Creation never waits for a tablet and does not require a desktop editor or connected tablet. The delivery endpoint returns `status` and, when a device is selected, `deviceId`:

- `opened`: that paired device sent `doc_opened` for this document. A socket connection, image HTTP request, or desktop-local-token acknowledgement alone is not sufficient.
- `offline`: the selected paired device has no connected WebSocket and no recorded acknowledgement. With no paired devices, returns `reason: "no_paired_device"` instead of a device ID.
- `timeout`: the selected device is connected, but no matching acknowledgement arrived before the deadline.
- `unknown`: delivery cannot be determined, including an untracked/closed document or lost receipt state after daemon restart. An unrecognized `deviceId` returns `reason: "unknown_device"`; omitting it with multiple paired devices returns `reason: "multiple_paired_devices"`.

`deviceId` is optional only when exactly one device is paired; connected peers are not used to guess the intended tablet. The selector scopes delivery confirmation, not document visibility: existing broadcast synchronization still sends the document to all clients. Identity comes from the paired device's bearer token, not client-provided `hello` labels. Local-token peers cannot acknowledge tablet delivery. `waitMs` defaults to 10,000 and is capped at 30,000; zero performs an immediate check. A disconnect wakes the waiter. Receipt state is transient, duplicate acknowledgements are harmless, and a late acknowledgement can be checked again without creating another document. `opened` records that the image was opened, not that it is still on screen or that a human viewed it.

### Annotation return

Local-token creation requests may include `X-ScribbleShot-Return-Request-Id` (32 lowercase hex characters) and `X-ScribbleShot-Return-Token` (64 lowercase hex characters). Both are required together; duplicate request IDs are rejected. The creation summary echoes `returnRequestId`. The capability hash and optional host/conversation binding are private persisted state, never included in editor snapshots or listings.

`POST /v1/docs/{id}/return`, with a paired or local token and JSON body containing `revision`, freezes the flattened PNG at that acknowledged revision. Unsynced/concurrent edits cause HTTP 409. The first successful completion persists `returned.png` and its hash before announcing `pending`, then attempts to copy those exact bytes to the desktop clipboard. The response includes `clipboardCopied` and, on failure, `clipboardError`. Retries reuse the original completion; later edits do not replace it.

Host endpoints require both local Bearer authentication and `X-ScribbleShot-Return-Token`:

- `POST /v1/returns/{requestId}/bind`: JSON `host` and `conversationId`; the first target is immutable, identical retries succeed.
- `GET /v1/returns/{requestId}?waitMs=25000`: `requestId`, `docId`, `status` (`editing`, `pending`, `delivered`), optional `target`, `revision`, and `imageSha256`. Waits only while editing; default wait is zero, maximum 25 seconds.
- `GET /v1/returns/{requestId}/image.png`: immutable completion PNG, HTTP 409 before completion. Reading does not acknowledge delivery.
- `POST /v1/returns/{requestId}/ack`: JSON `host`, `conversationId`, and `imageSha256`; only the bound target and matching image may mark delivery. Adapters must first confirm receipt in the originating conversation, not merely enqueue an append.

Snapshots optionally contain `annotationReturn` with only `requestId`, `status`, `destinationBound`, and completion `revision`. `destinationBound` is false until a host adapter binds the originating conversation; it does not reveal the target or prove the adapter is currently online. Older snapshots without the flag default to false. Initial binding and status changes broadcast `doc_snapshot` without changing annotation history; closed documents are not reopened. Pending completions survive daemon restart and retention cleanup. No endpoint broadcasts to assistants or selects an active conversation. Plain MCP retrieval does not automatically wake an assistant; that requires a host-specific adapter.

## Identifiers

- `docId`, `strokeId`, `opId`, `clientId`: random URL-safe strings, 1 to 64 characters of `[A-Za-z0-9_-]`.
  Clients generate `strokeId` and `opId`; the daemon generates `docId`.
- `revision`: per-document integer, starting at 0, incremented by 1 for every visible change.
- `seq`: per-document integer assigned by the daemon when a stroke is first committed. Strokes are drawn in
  ascending `seq` order. Redo or undo of an erase restores the original `seq`, so z-order is preserved.

## Data types

### Stroke

```json
{"id":"s1","seq":3,"tool":"pen","color":"#E53935FF","width":6.0,
 "points":[[10.0,20.0,0.5],[12.5,21.0,0.6]]}
```

- `tool`: `pen` (width varies with pressure), `marker` (constant width), or `highlighter` (constant width,
  drawn at 35 % of the color's alpha).
- `color`: `#RRGGBBAA`.
- `width`: base diameter in image pixels, 0.5 to 512.
- `points`: 1 to 10,000 `[x, y, pressure]` triples in original-image pixels, finite, pressure 0 to 1. Clients
  send pressure 1.0 when the device reports none.
- `seq` is absent in client messages and always present in server messages.

### Document summary

```json
{"id":"d1","title":"Screenshot","width":1920,"height":1080,"imageSha256":"…",
 "createdAt":"2026-12-04T19:32:00Z","updatedAt":"2026-12-04T19:33:10Z","revision":12}
```

### Document snapshot

A summary plus `strokes` (visible strokes only, any order), `canUndo`, and `canRedo`.

## Client → server messages

| `type` | Fields | Notes |
|---|---|---|
| `hello` | `protocol`, `clientId`, `deviceName` | Must be the first message. |
| `add_stroke` | `docId`, `opId`, `stroke` | Commits a finished stroke. Undoable. |
| `erase` | `docId`, `opId`, `strokeIds` | Removes strokes. IDs that are not visible are ignored; if none are visible it is a no-op. Undoable. |
| `undo` / `redo` | `docId`, `opId` | Applies to the shared history. |
| `close_doc` | `docId`, `opId` | Closes the session on all devices. Not undoable. |
| `stroke_preview` | `docId`, `strokeId`, `tool`, `color`, `width`, `points` | Transient. `points` holds only the points since the previous preview of this stroke. |
| `stroke_preview_cancel` | `docId`, `strokeId` | Transient. Sent when a stroke is abandoned (for example, palm rejected). |
| `cursor` | `docId` (or `null` to hide), `x`, `y`, `hover` | Transient. |
| `copy_to_clipboard` | `docId`, `requestId` | Renders the export and puts it on the desktop clipboard. |
| `sync` | `docId` | Requests a fresh `doc_snapshot`, for example after a revision gap. |
| `doc_opened` | `docId` | Paired tablet acknowledgement, sent only after selecting the document and decoding/rendering its image while foreground. Not sent merely on metadata receipt. No `opId`, response, history change, or rebroadcast. |

Every op (`add_stroke`, `erase`, `undo`, `redo`, `close_doc`) carries a client-generated `opId`. The daemon
remembers applied op IDs per document; a repeated `opId` is acknowledged with an `ack` and not applied again.
That makes resending after a reconnect safe.

## Server → client messages

| `type` | Fields | Notes |
|---|---|---|
| `welcome` | `protocol`, `serverId`, `clientId`, `documents` (array of snapshots) | Reply to `hello`. |
| `doc_added` | `document` (snapshot), optional `origin` | A new session was created in the daemon. `origin: "mcp"` identifies a live MCP arrival; absent for ordinary opens/imports/captures. |
| `doc_closed` | `docId` | |
| `applied` | `docId`, `revision`, `opId`, `clientId`, `add` (strokes), `remove` (stroke IDs), `canUndo`, `canRedo` | Broadcast to every client, the sender included, for each op that changed the document. |
| `ack` | `docId`, `opId`, `revision` | Sent only to the sender, for ops that changed nothing (duplicates, no-op erase, empty undo) and for `close_doc`. |
| `rejected` | `docId`, `opId`, `reason` | The op is invalid and will never apply. The client drops it from its pending queue. |
| `doc_snapshot` | `document` | Reply to `sync`. |
| `stroke_preview`, `stroke_preview_cancel`, `cursor` | as sent, plus `clientId` | Relayed to every other client. |
| `peer_left` | `clientId` | Drop that peer's previews and cursor. |
| `clipboard_result` | `requestId`, `ok`, `error` (optional) | |
| `error` | `message` | Protocol error that is not tied to an op. |

## Client rules

1. On connect, send `hello`; replace local state with the `welcome` snapshots; then resend the pending queue
   in its original order.
2. Render pending strokes above confirmed strokes, and hide strokes named by pending erases.
3. When `applied` or `ack` names a pending `opId`, remove it from the queue. When `rejected` does, drop it.
4. If `applied.revision` is not exactly one more than the local revision, send `sync`.
5. Remove a peer's preview when its `add_stroke` with the same `strokeId` is applied, when
   `stroke_preview_cancel` or `peer_left` arrives, or when no update arrives for 5 s. Hide cursors after 2 s
   without updates.
6. Persist the pending queue so strokes drawn offline survive an app restart.
7. On Android, a live `doc_added` with `origin: "mcp"` selects that document without clearing any other document's strokes, undo history, or pending edits. Ordinary arrivals retain existing selection behavior. Do not replay the focus hint from `welcome` or `doc_snapshot`; those messages have no origin metadata. After the selected image has decoded and rendered while foreground, send `{"type":"doc_opened","docId":"…"}` on the paired connection. Background notification, metadata receipt, or download alone must not send this acknowledgement.

## Stroke geometry

Both renderers turn a stroke into the same polygons, then fill them non-zero, in opaque color, into an
offscreen layer, then composite that layer once with the stroke's opacity (`alpha`, or `0.35 × alpha` for the
highlighter). This avoids darker spots where a translucent stroke overlaps itself.

For point *i* with pressure *pᵢ*, the radius is:

- `pen`: `rᵢ = width/2 × (0.3 + 0.7 × pᵢ)`
- `marker`, `highlighter`: `rᵢ = width/2`

Then:

1. Each point gives a regular 24-gon of radius `rᵢ` centered on it, with vertex *k* at angle `2πk/24`
   (`x = cx + r cos a`, `y = cy + r sin a`).
2. Each consecutive pair of points whose distance `d` satisfies `d > |rᵢ − rᵢ₊₁|` gives a quad tangent to both
   discs: with unit direction `u` from point *i* to *i+1*, `cos θ = (rᵢ − rᵢ₊₁)/d`, and unit normals
   `n± = rotate(u, ±θ)`, the quad is `pᵢ + rᵢn₊, pᵢ₊₁ + rᵢ₊₁n₊, pᵢ₊₁ + rᵢ₊₁n₋, pᵢ + rᵢn₋`.
   Pairs where one disc contains the other add no quad.
3. Every polygon must have positive shoelace area `Σ (xₖyₖ₊₁ − xₖ₊₁yₖ) / 2`; a polygon with negative area is
   reversed. All polygons then wind the same way, so non-zero filling draws their union.

[fixtures/geometry.json](fixtures/geometry.json) lists strokes and their expected polygons.

## Versioning

`hello.protocol` and `welcome.protocol` carry the integer version. A server that does not support the
client's version replies with `error` and closes the socket with code 4001. Additive changes (new optional
fields, new message types) do not change the version.
