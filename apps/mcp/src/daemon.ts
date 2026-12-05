import { constants } from 'node:fs';
import { open, readFile } from 'node:fs/promises';
import { request } from 'node:http';
import { basename, join } from 'node:path';
import { z } from 'zod';

export const MAX_IMAGE_BYTES = 50 * 1024 * 1024;
export const MAX_BASE64_BYTES = 6 * 1024 * 1024;
export const documentSchema = z.object({
  id: z.string().regex(/^[a-zA-Z0-9_-]+$/),
  title: z.string(),
  width: z.number().int().positive(),
  height: z.number().int().positive(),
  imageSha256: z.string().regex(/^[a-f0-9]{64}$/),
  createdAt: z.string(),
  updatedAt: z.string(),
  revision: z.number().int().nonnegative(),
});
export const deliverySchema = z.object({
  status: z.enum(['opened', 'offline', 'timeout', 'unknown']),
  deviceId: z.string().regex(/^[a-f0-9]{16}$/).optional(),
  reason: z.enum(['unknown_device', 'no_paired_device', 'multiple_paired_devices']).optional(),
});
export const sessionSchema = z.object({
  document: documentSchema,
  tabletDelivery: deliverySchema.shape.status,
  tabletDeviceId: deliverySchema.shape.deviceId,
  deliveryReason: deliverySchema.shape.reason,
});

// Only these deliberately authored messages cross the MCP boundary. Never expose
// filesystem errors, JSON parse errors, HTTP bodies, headers, or exception causes.
export class SafeError extends Error {}

async function connection() {
  const env = process.env;
  const dir = env.SCRIBBLESHOT_HOME !== undefined
    ? join(env.SCRIBBLESHOT_HOME, 'config')
    : join(env.XDG_CONFIG_HOME ?? join(env.HOME ?? '.', '.config'), 'scribbleshot');
  let port: unknown = 7717;
  try {
    const config: unknown = JSON.parse(await readFile(join(dir, 'config.json'), 'utf8'));
    if (!config || typeof config !== 'object' || Array.isArray(config)) throw new Error();
    if ('port' in config) port = config.port;
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== 'ENOENT') {
      throw new SafeError('Cannot read daemon config.json: expected a JSON object with an optional integer port.');
    }
  }
  if (env.SCRIBBLESHOT_MCP_PORT !== undefined) {
    port = /^\d+$/.test(env.SCRIBBLESHOT_MCP_PORT) ? Number(env.SCRIBBLESHOT_MCP_PORT) : NaN;
  }
  if (typeof port !== 'number' || !Number.isInteger(port) || port < 1 || port > 65535) {
    throw new SafeError('Invalid daemon port: use an integer from 1 to 65535 in config.json or SCRIBBLESHOT_MCP_PORT.');
  }
  let token: string;
  try {
    token = (await readFile(join(dir, 'local-token'), 'utf8')).trim();
  } catch {
    throw new SafeError('Cannot read the daemon local-token. Start `scribbleshot serve` under the same desktop user and configuration home.');
  }
  if (!/^[\x21-\x7e]+$/.test(token)) {
    throw new SafeError('The daemon local-token is empty or invalid. Check the desktop daemon configuration.');
  }
  return { port, token };
}

export async function localImage(path: string) {
  let file;
  try {
    // NONBLOCK avoids hanging on a FIFO supplied in place of an image.
    file = await open(path, constants.O_RDONLY | constants.O_NONBLOCK);
    const stat = await file.stat();
    if (!stat.isFile()) throw new SafeError('The image path must name a regular file on the desktop.');
    if (stat.size === 0 || stat.size > MAX_IMAGE_BYTES) {
      throw new SafeError('The desktop image must contain between 1 byte and 50 MiB.');
    }
    // Bound allocation even if another process grows the file after stat().
    const bytes = Buffer.alloc(stat.size + 1);
    let offset = 0;
    while (offset < bytes.length) {
      const { bytesRead } = await file.read(bytes, offset, bytes.length - offset, null);
      if (!bytesRead) break;
      offset += bytesRead;
    }
    if (offset !== stat.size) throw new SafeError('The desktop image changed while being read; select a stable image file.');
    return { bytes: bytes.subarray(0, offset), title: basename(path) };
  } catch (error) {
    if (error instanceof SafeError) throw error;
    throw new SafeError('Cannot read the desktop image. Use an accessible absolute file path on the machine running this MCP companion.');
  } finally {
    await file?.close();
  }
}

export function base64Image(value: string) {
  if (value.length % 4 !== 0 || !/^[A-Za-z0-9+/]*={0,2}$/.test(value)) {
    throw new SafeError('imageBase64 must be standard padded base64, without whitespace or a data URL prefix.');
  }
  const bytes = Buffer.from(value, 'base64');
  if (bytes.length === 0 || bytes.length > MAX_BASE64_BYTES || bytes.toString('base64') !== value) {
    throw new SafeError('imageBase64 must encode between 1 byte and 6 MiB using canonical base64.');
  }
  return bytes;
}

const uncertain = 'Session creation could not be confirmed. A session may already exist; inspect ScribbleShot before retrying to avoid duplicates.';

async function daemonRequest(path: string, method: 'POST' | 'GET', bytes: Buffer | undefined, signal: AbortSignal, timeoutMs = 120_000) {
  const { port, token } = await connection();
  const response = await new Promise<{ status: number; body: string }>((resolve, reject) => {
    // node:http goes directly to loopback, ignoring proxy environment variables.
    // One request only: no retry agent and no redirect handling.
    const req = request({
      hostname: '127.0.0.1', port, method, path,
      agent: false,
      signal: AbortSignal.any([signal, AbortSignal.timeout(timeoutMs)]),
      headers: {
        Authorization: `Bearer ${token}`,
        'Content-Type': 'application/octet-stream',
        'Content-Length': bytes?.length ?? 0,
      },
    }, (res) => {
      const chunks: Buffer[] = [];
      let size = 0;
      res.on('data', (chunk: Buffer) => {
        size += chunk.length;
        if (size > 64 * 1024) res.destroy(new Error('Response limit'));
        else chunks.push(chunk);
      });
      res.on('error', () => reject(new SafeError(uncertain)));
      res.on('end', () => resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString('utf8') }));
    });
    req.on('error', () => reject(new SafeError(`Cannot complete the request to the local daemon. ${uncertain}`)));
    req.end(bytes);
  });
  return response;
}

export async function createSession(path: string, query: URLSearchParams, bytes: Buffer | undefined, signal: AbortSignal, tabletDeviceId?: string): Promise<z.infer<typeof sessionSchema>> {
  const response = await daemonRequest(`${path}?${query}`, 'POST', bytes, signal);
  if (response.status === 401 || response.status === 403) {
    throw new SafeError('The daemon rejected local authentication. Check that the companion and daemon use the same local-token and configuration home.');
  }
  if (response.status === 400) {
    if (path === '/v1/capture') {
      throw new SafeError('Desktop capture failed or was cancelled. Check the daemon graphical session and screenshot tools with `scribbleshot doctor`.');
    }
    throw new SafeError('The daemon could not import the image. Check its image format, dimensions and daemon logs before retrying.');
  }
  if (response.status === 413) throw new SafeError('The daemon rejected the image as too large (maximum 50 MiB).');
  if (response.status >= 300 && response.status < 400) {
    throw new SafeError('The local daemon returned a redirect, which was not followed. Check the configured daemon port.');
  }
  if (response.status !== 201) throw new SafeError(uncertain);
  let document: z.infer<typeof documentSchema>;
  try {
    document = documentSchema.parse(JSON.parse(response.body));
  } catch {
    throw new SafeError(uncertain);
  }
  // Creation is complete. Delivery failures must retain its ID and never become
  // a creation error that could encourage an assistant to create a duplicate.
  try {
    const deliveryQuery = new URLSearchParams({ waitMs: '10000' });
    if (tabletDeviceId !== undefined) deliveryQuery.set('deviceId', tabletDeviceId);
    const response = await daemonRequest(`/v1/docs/${document.id}/delivery?${deliveryQuery}`, 'GET', undefined, signal, 12_000);
    if (response.status !== 200) throw new Error();
    const delivery = deliverySchema.parse(JSON.parse(response.body));
    return { document, tabletDelivery: delivery.status, tabletDeviceId: delivery.deviceId, deliveryReason: delivery.reason };
  } catch {
    return { document, tabletDelivery: 'unknown' };
  }
}
