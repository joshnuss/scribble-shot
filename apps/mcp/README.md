# ScribbleShot MCP companion

A TypeScript **stdio** MCP server for assistants that need to take a desktop screenshot or send an existing image into ScribbleShot for tablet annotation. The Rust desktop daemon remains the only document authority, image decoder, screenshot implementation, and persistence layer. This companion does not start the daemon, maintain another store, contact the tablet directly, fetch image URLs, or provide an HTTP/cloud relay.

Neither creation tool launches or focuses a desktop editor. Sending an existing image works with a headless daemon; capture requires its graphical session and may show an interactive region/window picker. A connected Android tablet selects the newest live MCP arrival without clearing other edits. Ordinary non-MCP arrivals retain their existing selection behavior. The separate `scribbleshot_get_return` tool reads human-returned annotations without creating a session or waiting for the human.

## Build and connect

Requires Node.js 22 or newer, npm, and a running ScribbleShot desktop daemon. From the repository root:

```sh
npm --prefix apps/mcp ci
npm --prefix apps/mcp run build
```

Start the daemon in the desktop user's graphical login session using the project's daemon setup. For development, the executable is `target/debug/scribbleshot serve`. Captures use the **daemon's** display environment and installed screenshot tools, not the assistant's environment. `scribbleshot doctor` reports capture prerequisites.

Configure a stdio-capable MCP host with an absolute path to the compiled entry point. A typical host configuration is:

```json
{
  "mcpServers": {
    "scribbleshot": {
      "command": "node",
      "args": ["/absolute/path/to/scribble-shot/apps/mcp/dist/index.js"]
    }
  }
}
```

Launch Node directly, not `npm start`: npm can write lifecycle banners to stdout, which is reserved for MCP. The companion writes only protocol messages to stdout; its own diagnostics use stderr. Configure the MCP host's tool-call timeout to at least 140 seconds for interactive capture. Creation has a 120-second HTTP deadline, including capture delay and selection time; the subsequent delivery read waits up to 10 seconds for a tablet acknowledgement with a 12-second HTTP deadline. Cancellation stops waiting for HTTP, but does not guarantee the daemon has cancelled capture or session creation.

A remote assistant must use a trusted host/bridge that actually launches this companion on the desktop. Its own filesystem paths are not desktop paths. This package exposes no network MCP listener and does not set up such a bridge. Base64 input carries an image across that boundary without fetching a URL; the assistant/host handling those bytes is outside ScribbleShot's local-only daemon boundary.

## Configuration and authentication

The companion reads configuration and the token on each call, without writing either:

1. If `SCRIBBLESHOT_HOME` is set: `$SCRIBBLESHOT_HOME/config/{config.json,local-token}`.
2. Otherwise: `${XDG_CONFIG_HOME:-$HOME/.config}/scribbleshot/{config.json,local-token}`.

`config.json` supplies `port` (default `7717` when missing). `SCRIBBLESHOT_MCP_PORT` overrides the port, for example when the daemon was launched with `--port 7790`. Set this variable to `7790` in the MCP host's `env` configuration; it does not change the daemon's port. Ports must be integers from 1 to 65535. An existing unreadable or malformed configuration is an error rather than silently using defaults. Other daemon configuration fields are not used by the companion.

The daemon must listen on IPv4 loopback. Requests go only to `127.0.0.1` at that port, bypass environment proxies, and never follow redirects. The local token is read from the daemon-created file and sent only in the HTTP Authorization header. There is no token command-line option or tool parameter. Start the daemon under the same user/configuration home; do not paste the token into chat. Operational errors suppress raw HTTP bodies, configuration contents, paths, and exception details. The companion can initialize and list its tools before the daemon is available; configuration/authentication failures are returned by tool calls.

Only grant this integration to trusted assistants: it can request screenshots of the desktop and read regular image files accessible to the desktop user. Approve captures and image transfers according to the MCP host's permission controls. It does not sandbox access to a particular image directory.

## Tool contracts

### `scribbleshot_send_image`

Supply exactly one of:

- `path`: absolute path to a regular desktop image file, up to 50 MiB. The default session title is the filename. Relative paths and URLs are rejected; `~` and environment variables are not expanded.
- `imageBase64`: canonical padded base64 for image bytes, up to **6 MiB decoded**, with no whitespace or `data:` prefix. The smaller limit keeps the complete JSON request below the SDK's default 10 MiB stdio limit. The default title is `Image`.

Optional `title` overrides the default (1–200 characters after trimming). The daemon currently decodes PNG, JPEG, WebP, GIF and BMP and normalizes imports to PNG. Its dimension/allocation limits remain authoritative; accepting the MCP input does not mean an image is decodable.

Example arguments:

```json
{"path":"/home/me/Pictures/screenshot.png","title":"Layout feedback"}
```

```json
{"imageBase64":"iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=","title":"Small test image"}
```

The companion sends the bytes once to `POST /v1/docs?title=...&origin=mcp`, with `Content-Type: application/octet-stream`.

### `scribbleshot_capture`

- `mode`: required; `region`, `window`, or `screen`.
- `delay`: integer seconds from 0 to 60; defaults to 0.
- `pointer`: boolean; defaults to false. Requests pointer inclusion only where the daemon's screenshot backend supports it.

```json
{"mode":"region","delay":0,"pointer":false}
```

The companion sends one `POST /v1/capture?mode=...&delay=...&pointer=...&origin=mcp`. Selection can be interactive. A headless daemon, missing capture tools, or cancelled selection returns an error; no alternative capture is automatically attempted by this companion.

Both tools accept optional `tabletDeviceId`, the 16-character lowercase hexadecimal device ID returned by pairing (also present in the daemon's `devices.json`). Omit it when exactly one device is paired. If multiple devices are paired, the companion returns unknown delivery unless a device is selected explicitly; it does not guess from whichever socket happens to be connected. This selects whose acknowledgement counts, not who can see the document: existing broadcast synchronization is unchanged.

### Results and retries

Both tools are non-idempotent and create a new session on every successful call. Creation requires HTTP 201 and a valid daemon `DocSummary`. The companion retains that summary before making a separate `GET /v1/docs/{id}/delivery?waitMs=10000` request (with `deviceId` when specified). The result has JSON text and matching `structuredContent`:

```text
{
  document: { id, title, width, height, imageSha256, createdAt, updatedAt, revision, returnRequestId? },
  tabletDelivery: "opened" | "offline" | "timeout" | "unknown",
  tabletDeviceId?: "paired device ID",
  deliveryReason?: "no_paired_device" | "multiple_paired_devices" | "unknown_device",
  annotationReturn?: { requestId, claimToken }
}
```

`opened` means the intended paired tablet sent `{"type":"doc_opened","docId":"…"}` after selecting the image and decoding/rendering it while foreground. A connected socket, metadata event, image download, desktop-local-token acknowledgement, or another tablet's acknowledgement is not proof of intended delivery. It does not prove a human saw the image or that it remains on screen.

`offline` means the intended device is disconnected (or none is paired), with no recorded receipt. `timeout` means it was connected but did not acknowledge before the deadline. `unknown` covers ambiguous/unknown targets, unavailable receipt state after daemon restart, old daemons without this endpoint, and failed/malformed/cancelled delivery reads. Every outcome after a confirmed creation retains `document.id` and is **not** a creation error: the image remains saved. Do not repeat a create tool to check delivery. The local-authenticated delivery endpoint can be read again for that ID, including after a late acknowledgement. Receipt state is transient and does not change document history.

Creation failures return MCP `isError: true` with a safe explanation. Input schema violations also return SDK tool errors. No session creation is automatically retried. If the initial creation response itself is lost or malformed, the companion may not know the committed document ID; inspect the daemon's sessions with `scribbleshot list` before deciding whether to repeat the request. Later delivery failures do not discard the already-confirmed creation response.

### Return to the originating assistant

Every send/capture creation request includes a fresh random 16-byte lowercase hexadecimal `X-ScribbleShot-Return-Request-Id` and a fresh random 32-byte lowercase hexadecimal `X-ScribbleShot-Return-Token`. These are sent only with the desktop local-token authentication. The companion exposes `annotationReturn: {requestId, claimToken}` only after confirmed creation and only when the daemon summary echoes the matching `returnRequestId`. The original `document` and bounded tablet-open acknowledgement are unchanged, including when later delivery reads fail. Older daemons that ignore the optional headers continue to work without `annotationReturn`. A missing, mismatched, or malformed optional return ID does not invalidate a confirmed document or trigger another creation.

The claim token is a secret capability, not a document identifier. It is intentionally present in the originating MCP result so a trusted host plugin can capture it; it is not a daemon local-token. Do not publish it, log it, or put it in document listings. The companion has no persistent capability store. If the creation response is lost, creation is still uncertain and the capability is not exposed: inspect the existing sessions instead of automatically creating another one.

Amp's host plugin can capture the originating tool result together with its real `ctx.thread.id`, bind that exact conversation, append the returned image there, and acknowledge only after the host accepts the append. This generic MCP companion does **not** implement that plugin, broadcast return notifications, bind a guessed conversation, or acknowledge delivery. Plain MCP hosts are not automatically awakened by a human Return.

### `scribbleshot_get_return`

Supply both `requestId` (32 lowercase hexadecimal characters) and `claimToken` (64 lowercase hexadecimal characters) from the same originating `annotationReturn`. A document ID or local-token alone is insufficient. The read is idempotent and calls `GET /v1/returns/{requestId}?waitMs=0` with local Bearer authentication and the return capability header. It returns matching JSON text and structured status:

```text
{
  requestId, docId,
  status: "editing" | "pending" | "delivered",
  target?: { host, conversationId },
  revision?: number,
  imageSha256?: string
}
```

`editing` returns immediately without an image. After the human presses Return, `pending` and `delivered` also include a standard MCP `image` block containing the immutable flattened PNG from `/v1/returns/{requestId}/image.png`. Reading it does not change `pending` to `delivered`: only the host plugin's exact-conversation append and acknowledgement do that. This fallback never calls `/bind` or `/ack`, never fetches supplied URLs, and never re-creates a document. Repeating the fallback is safe; it is not a background subscription or a long-held human-wait tool call.

Status responses are bounded to 64 KiB and image responses to **50 MiB of PNG payload**, inclusive, before base64 encoding. The companion checks the PNG MIME type, signature/chunk framing, and SHA-256 against the status response; full decoding remains the daemon's responsibility. A larger response, malformed PNG, or hash mismatch returns a safe error. Once status identifies a document, image-read errors retain that document ID. Each HTTP read has a 12-second network deadline, uses IPv4 loopback, and refuses redirects. Return capabilities and raw error bodies are not included in read results or diagnostics.

**Host transport limit:** 50 MiB expands to about 66.7 MiB of base64 plus JSON. Hosts must permit that response size; for the official TypeScript stdio client, configure `StdioClientTransport` with `maxBufferSize: 72 * 1024 * 1024` (its default is 10 MiB). The companion cannot change the receiving host's limit. This does not increase the existing 6 MiB base64 upload limit.

## Checks

From the repository root:

```sh
cargo build -p scribbleshot
npm --prefix apps/mcp ci
npm --prefix apps/mcp test
```

`npm test` first compiles strict TypeScript, then runs Node's test runner with the official MCP client over actual child-process stdio. It starts disposable **actual Rust daemons**, bound only to loopback with isolated homes and synthetic test credentials; it never uses the user's daemon data. Set `SCRIBBLESHOT_TEST_DAEMON` to an absolute executable path to test another build. Fixtures live temporarily in the workspace's `.amp/in/orb-backup/` and are removed after each test.

Tests cover tool discovery; local and base64 imports; persisted daemon documents and image retrieval; base64 size boundaries; malformed arguments, images, configuration and tokens; XDG/HOME discovery and port override; headless capture errors and exact capture query routing; proxy bypass; unreachable daemon; redirect refusal; safe error output; and no retry after a proxy loses the response **after the real daemon has created a document**. Paired WebSocket clients cover matching acknowledgements, a forged desktop hello, wrong-document acknowledgements, bounded timeout, disconnect, late receipt, multiple devices and explicit targeting. A fake screenshot executable exercises successful capture through the real daemon with no desktop editor. Delivery HTTP faults verify that IDs survive and credentials do not escape. Fault-injection HTTP proxies and screenshot executables are test-only. Stdout protocol parsing and credential checks run across tool results and process diagnostics.

Return tests cover fresh capabilities for file/base64/capture, old or mismatched daemon extensions, retained IDs/capabilities after delivery failure, safe errors, immediate editing reads, pending/delivered image blocks, exact PNG size boundary through real MCP stdio, malformed/oversized responses, PNG/hash validation, and the absence of bind/ack calls by the companion. Actual-daemon tests cover capability authorization, editing reads, a simulated tablet committing a stroke and pressing Return, the immutable image surviving later edits, and repeated reads staying pending until a test host stand-in explicitly binds and acknowledges. Those tests report an explicit skip when the selected binary has not yet implemented return creation headers/routes. HTTP fault fixtures also cover ready-image reads independently of daemon rollout. Real host-plugin automatic delivery and exact-thread message append are not exercised by this package.

These tests validate daemon integration and capture command/error routing, **not successful graphical capture**, physical tablet delivery, Android background notifications, stylus behavior, or assistant UI configuration. Those require the user's desktop session, tablet, and MCP host. No model-behavior evaluation of the tool descriptions is claimed.

After updating: run `cargo build -p scribbleshot`, restart the daemon using the rebuilt binary, run `npm --prefix apps/mcp ci && npm --prefix apps/mcp run build`, and restart/reconnect the MCP host so it reloads the tool schemas. Rebuild/install the Android client with the foreground `doc_opened` acknowledgement support; older connected clients report `timeout`, not false delivery success.

## SDK source/API verification

Runtime dependencies are pinned to the official [`@modelcontextprotocol/server` 2.4.0](https://www.npmjs.com/package/@modelcontextprotocol/server/v/2.4.0) and Zod 4.6.7; tests use [`@modelcontextprotocol/client` 2.4.0](https://www.npmjs.com/package/@modelcontextprotocol/client/v/2.4.0). The lockfile fixes transitive packages. Imports and signatures were verified against the installed official package exports, declaration examples, and implementation: `McpServer` from `@modelcontextprotocol/server`, `StdioServerTransport` from `@modelcontextprotocol/server/stdio`, `registerTool` with Zod object schemas and structured output, and cancellation through `ctx.mcpReq.signal`. The [official TypeScript SDK repository](https://github.com/modelcontextprotocol/typescript-sdk) is the upstream source. No legacy v1 SDK or Java companion is used.
