# ScribbleShot MCP companion

A TypeScript **stdio** MCP server for assistants that need to take a desktop screenshot or send an existing image into ScribbleShot for tablet annotation. The Rust desktop daemon remains the only document authority, image decoder, screenshot implementation, and persistence layer. This companion does not start the daemon, maintain another store, contact the tablet directly, fetch image URLs, or provide an HTTP/cloud relay.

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

Launch Node directly, not `npm start`: npm can write lifecycle banners to stdout, which is reserved for MCP. The companion writes only protocol messages to stdout; its own diagnostics use stderr. Configure the MCP host's tool-call timeout to at least 130 seconds for interactive capture. The companion's HTTP request deadline is 120 seconds, including capture delay and selection time. Cancellation stops waiting for HTTP, but does not guarantee the daemon has cancelled capture or session creation.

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

The companion sends the bytes once to `POST /v1/docs?title=...`, with `Content-Type: application/octet-stream`.

### `scribbleshot_capture`

- `mode`: required; `region`, `window`, or `screen`.
- `delay`: integer seconds from 0 to 60; defaults to 0.
- `pointer`: boolean; defaults to false. Requests pointer inclusion only where the daemon's screenshot backend supports it.

```json
{"mode":"region","delay":0,"pointer":false}
```

The companion sends one `POST /v1/capture?mode=...&delay=...&pointer=...`. Selection can be interactive. A headless daemon, missing capture tools, or cancelled selection returns an error; no alternative capture is automatically attempted by this companion.

### Results and retries

Both tools are non-idempotent and create a new session on every successful call. Success requires HTTP 201 and a valid daemon `DocSummary`. The result has JSON text and matching `structuredContent`:

```text
{
  document: { id, title, width, height, imageSha256, createdAt, updatedAt, revision },
  tabletDelivery: "unconfirmed"
}
```

This confirms the daemon created the document, **not** that a tablet received it or displayed a notification. Existing daemon synchronization and Android notification behavior apply. There is no tablet acknowledgment in this API.

Operational failures return MCP `isError: true` with a safe explanation. Input schema violations also return SDK tool errors. No session creation is automatically retried. A timeout, cancellation, broken connection, server failure, or malformed success response can occur after the daemon committed a session; inspect the desktop's sessions or run `scribbleshot list` before deciding whether to repeat the request.

## Checks

From the repository root:

```sh
cargo build -p scribbleshot
npm --prefix apps/mcp ci
npm --prefix apps/mcp test
```

`npm test` first compiles strict TypeScript, then runs Node's test runner with the official MCP client over actual child-process stdio. It starts disposable **actual Rust daemons**, bound only to loopback with isolated homes and synthetic test credentials; it never uses the user's daemon data. Set `SCRIBBLESHOT_TEST_DAEMON` to an absolute executable path to test another build. Fixtures live temporarily in the workspace's `.amp/in/orb-backup/` and are removed after each test.

Tests cover tool discovery; local and base64 imports; persisted daemon documents and image retrieval; base64 size boundaries; malformed arguments, images, configuration and tokens; XDG/HOME discovery and port override; headless capture errors and exact capture query routing; proxy bypass; unreachable daemon; redirect refusal; safe error output; and no retry after a proxy loses the response **after the real daemon has created a document**. Fault-injection HTTP proxies are test-only. Stdout protocol parsing and credential checks run across tool results and process diagnostics.

These tests validate daemon integration and capture command/error routing, **not successful graphical capture**, physical tablet delivery, Android background notifications, stylus behavior, or assistant UI configuration. Those require the user's desktop session, tablet, and MCP host. No model-behavior evaluation of the tool descriptions is claimed.

## SDK source/API verification

Runtime dependencies are pinned to the official [`@modelcontextprotocol/server` 2.4.0](https://www.npmjs.com/package/@modelcontextprotocol/server/v/2.4.0) and Zod 4.6.7; tests use [`@modelcontextprotocol/client` 2.4.0](https://www.npmjs.com/package/@modelcontextprotocol/client/v/2.4.0). The lockfile fixes transitive packages. Imports and signatures were verified against the installed official package exports, declaration examples, and implementation: `McpServer` from `@modelcontextprotocol/server`, `StdioServerTransport` from `@modelcontextprotocol/server/stdio`, `registerTool` with Zod object schemas and structured output, and cancellation through `ctx.mcpReq.signal`. The [official TypeScript SDK repository](https://github.com/modelcontextprotocol/typescript-sdk) is the upstream source. No legacy v1 SDK or Java companion is used.
