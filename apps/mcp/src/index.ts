#!/usr/bin/env node
import { isAbsolute } from 'node:path';
import { McpServer } from '@modelcontextprotocol/server';
import { StdioServerTransport } from '@modelcontextprotocol/server/stdio';
import { z } from 'zod';
import { base64Image, createSession, documentSchema, localImage, MAX_BASE64_BYTES, SafeError } from './daemon.js';

const server = new McpServer({ name: 'scribbleshot', version: '0.1.0' });
const outcome = 'Creates one editable session in the desktop daemon. Success returns the document and tabletDelivery="unconfirmed", not proof that a tablet received a notification. Repeating a call creates another session; after a timeout or disconnect, inspect ScribbleShot before retrying.';
const outputSchema = z.object({ document: documentSchema, tabletDelivery: z.literal('unconfirmed') });
const annotations = { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false };

async function result(action: () => Promise<z.infer<typeof documentSchema>>) {
  try {
    const structuredContent = { document: await action(), tabletDelivery: 'unconfirmed' as const };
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
  }).refine((input) => (input.path !== undefined) !== (input.imageBase64 !== undefined), 'Supply exactly one of path or imageBase64.'),
  outputSchema,
  annotations,
}, (input, ctx) => result(async () => {
  const image = input.path !== undefined
    ? await localImage(input.path)
    : { bytes: base64Image(input.imageBase64!), title: 'Image' };
  return createSession('/v1/docs', new URLSearchParams({ title: input.title ?? image.title }), image.bytes, ctx.mcpReq.signal);
}));

server.registerTool('scribbleshot_capture', {
  title: 'Capture desktop screenshot',
  description: `Takes a new screenshot on the desktop running the daemon and opens it for tablet annotation. Region or window capture may require the desktop user to select an area. Requires the daemon's graphical login session and an installed screenshot tool; use scribbleshot_send_image for an existing image. ${outcome}`,
  inputSchema: z.strictObject({
    mode: z.enum(['region', 'window', 'screen']).describe('Desktop area to capture. Region and window may prompt for interactive selection.'),
    delay: z.number().int().min(0).max(60).default(0).describe('Seconds before capture; defaults to 0. Allow this delay plus selection time in the MCP client timeout.'),
    pointer: z.boolean().default(false).describe('Request the mouse pointer in the screenshot when the daemon capture backend supports it; defaults to false.'),
  }),
  outputSchema,
  annotations,
}, (input, ctx) => result(() => createSession('/v1/capture', new URLSearchParams({
  mode: input.mode, delay: String(input.delay), pointer: String(input.pointer),
}), undefined, ctx.mcpReq.signal)));

// Keep stdout exclusively for MCP, including startup and transport failures.
server.server.onerror = () => { process.stderr.write('ScribbleShot MCP transport error.\n'); };
try {
  await server.connect(new StdioServerTransport());
} catch {
  process.stderr.write('ScribbleShot MCP could not start.\n');
  process.exitCode = 1;
}
