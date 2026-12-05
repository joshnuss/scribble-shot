#!/usr/bin/env node
import { isAbsolute } from 'node:path';
import { McpServer } from '@modelcontextprotocol/server';
import { StdioServerTransport } from '@modelcontextprotocol/server/stdio';
import { z } from 'zod';
import { base64Image, claimTokenSchema, createSession, getReturn, returnRequestIdSchema, returnStatusSchema, sessionSchema, localImage, MAX_BASE64_BYTES, SafeError } from './daemon.js';

const server = new McpServer({ name: 'scribbleshot', version: '0.1.0' });
const outcome = 'Creates one editable session without launching a desktop editor. Returns the created document and tabletDelivery: opened only after the intended paired tablet acknowledges opening the image; offline when disconnected, timeout when connected but no acknowledgement arrives within 10 seconds, or unknown when delivery cannot be determined. A socket connection is not proof of receipt. The document remains created for all delivery outcomes: use its ID, not another create call. Repeating a call creates another session; if creation itself times out, inspect ScribbleShot before retrying. On supporting daemons, annotationReturn contains the requestId and secret claimToken for scribbleshot_get_return. This call does not wait for human edits. Automatic return requires a host plugin bound to the originating conversation; plain MCP hosts must explicitly read the return.';
const outputSchema = sessionSchema;
const tabletDeviceId = z.string().regex(/^[a-f0-9]{16}$/).optional().describe('Paired tablet device ID from pairing or the daemon devices configuration. Omit when exactly one device is paired. Multiple paired devices without this selector return unknown delivery, never an arbitrary tablet acknowledgement.');
const annotations = { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false };

async function result(action: () => Promise<z.infer<typeof sessionSchema>>) {
  try {
    const structuredContent = await action();
    return { content: [{ type: 'text' as const, text: JSON.stringify(structuredContent) }], structuredContent };
  } catch (error) {
    return { isError: true, content: [{ type: 'text' as const, text: error instanceof SafeError ? error.message : 'The companion could not complete this operation. Inspect ScribbleShot before retrying; a session may already exist.' }] };
  }
}

server.registerTool('scribbleshot_send_image', {
  title: 'Send an image to ScribbleShot',
  description: `Sends an existing image to the desktop daemon for tablet annotation. Supply exactly one desktop file path or base64 image; use scribbleshot_capture to take a new screenshot. A remote assistant's private file path is not a desktop path: send its bytes as imageBase64 instead. No URLs are fetched. ${outcome}`,
  inputSchema: z.strictObject({
    path: z.string().min(1).max(4096).refine(isAbsolute, 'Use an absolute desktop path.').optional().describe('Absolute image path on the desktop running this companion, for example /home/me/Pictures/screenshot.png.'),
    imageBase64: z.string().min(1).max(4 * Math.ceil(MAX_BASE64_BYTES / 3)).optional().describe('Image bytes in standard padded base64, up to 6 MiB decoded; no whitespace or data URL prefix. Use when the image is not on the desktop filesystem.'),
    title: z.string().trim().min(1).max(200).optional().describe('Session title. Defaults to the desktop filename, or Image for base64 input.'),
    tabletDeviceId,
  }).refine((input) => (input.path !== undefined) !== (input.imageBase64 !== undefined), 'Supply exactly one of path or imageBase64.'),
  outputSchema,
  annotations,
}, (input, ctx) => result(async () => {
  const image = input.path !== undefined
    ? await localImage(input.path)
    : { bytes: base64Image(input.imageBase64!), title: 'Image' };
  return createSession('/v1/docs', new URLSearchParams({ title: input.title ?? image.title, origin: 'mcp' }), image.bytes, ctx.mcpReq.signal, input.tabletDeviceId);
}));

server.registerTool('scribbleshot_capture', {
  title: 'Capture desktop screenshot',
  description: `Takes a new screenshot on the desktop running the daemon and opens it for tablet annotation. Region or window capture may require the desktop user to select an area. Requires the daemon's graphical login session and an installed screenshot tool; use scribbleshot_send_image for an existing image. ${outcome}`,
  inputSchema: z.strictObject({
    mode: z.enum(['region', 'window', 'screen']).describe('Desktop area to capture. Region and window may prompt for interactive selection.'),
    delay: z.number().int().min(0).max(60).default(0).describe('Seconds before capture; defaults to 0. Allow this delay plus selection time in the MCP client timeout.'),
    pointer: z.boolean().default(false).describe('Request the mouse pointer in the screenshot when the daemon capture backend supports it; defaults to false.'),
    tabletDeviceId,
  }),
  outputSchema,
  annotations,
}, (input, ctx) => result(() => createSession('/v1/capture', new URLSearchParams({
  mode: input.mode, delay: String(input.delay), pointer: String(input.pointer), origin: 'mcp',
}), undefined, ctx.mcpReq.signal, input.tabletDeviceId)));

server.registerTool('scribbleshot_get_return', {
  title: 'Read returned ScribbleShot annotations',
  description: 'Checks a return from an earlier send or capture using its annotationReturn capability. Returns editing immediately until the human presses Return, then pending or delivered with the immutable flattened PNG image (maximum 50 MiB). A read never binds a conversation, acknowledges delivery, or wakes an assistant. It is safe to repeat this read; do not create another session to check progress. Automatic exact-conversation delivery, when available, is owned by the host plugin.',
  inputSchema: z.strictObject({
    requestId: returnRequestIdSchema.describe('requestId from annotationReturn in the originating send or capture result; not a document ID.'),
    claimToken: claimTokenSchema.describe('Secret claimToken from the same originating result. Required even with desktop local authentication; do not publish it.'),
  }),
  outputSchema: returnStatusSchema,
  annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
}, async (input, ctx) => {
  try {
    const { status: structuredContent, image } = await getReturn(input.requestId, input.claimToken, ctx.mcpReq.signal);
    return {
      structuredContent,
      content: [
        { type: 'text' as const, text: JSON.stringify(structuredContent) },
        ...(image ? [{ type: 'image' as const, mimeType: 'image/png', data: image.toString('base64') }] : []),
      ],
    };
  } catch (error) {
    return { isError: true, content: [{ type: 'text' as const, text: error instanceof SafeError ? error.message : 'Cannot read the annotation return. Retry this read, not session creation.' }] };
  }
});

// Keep stdout exclusively for MCP, including startup and transport failures.
server.server.onerror = () => { process.stderr.write('ScribbleShot MCP transport error.\n'); };
try {
  await server.connect(new StdioServerTransport());
} catch {
  process.stderr.write('ScribbleShot MCP could not start.\n');
  process.exitCode = 1;
}
