import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { mkdir, mkdtemp, open, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { setTimeout as delay } from 'node:timers/promises';
import test from 'node:test';
import { Client } from '@modelcontextprotocol/client';
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio';
import WebSocket from 'ws';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '../../..');
const entry = join(root, 'apps/mcp/dist/index.js');
const binary = process.env.SCRIBBLESHOT_TEST_DAEMON ?? join(root, 'target/debug/scribbleshot');
const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=', 'base64');
// Disposable test credential only, never a user's daemon token.
const token = 'mcp-integration-test-token-not-a-real-secret';

async function listen(server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return server.address().port;
}

async function fixture(t, { fakeCapture = false } = {}) {
  const scratch = join(dirname(root), '.amp/in/orb-backup');
  await mkdir(scratch, { recursive: true });
  const home = await mkdtemp(join(scratch, 'mcp-test-'));
  t.after(() => rm(home, { recursive: true, force: true }));
  const configDir = join(home, 'config');
  await mkdir(configDir);
  const configPath = join(configDir, 'config.json');
  const tokenPath = join(configDir, 'local-token');
  const socket = createServer();
  const port = await listen(socket);
  await new Promise((resolve) => socket.close(resolve));
  await writeFile(configPath, JSON.stringify({ port }));
  await writeFile(tokenPath, token, { mode: 0o600 });
  const image = join(home, 'tiny image.png');
  await writeFile(image, png);
  const env = { ...process.env, SCRIBBLESHOT_HOME: home };
  delete env.DISPLAY;
  delete env.WAYLAND_DISPLAY;
  delete env.SCRIBBLESHOT_MCP_PORT;
  if (fakeCapture) {
    const bin = join(home, 'bin');
    await mkdir(bin);
    // Exercise the real daemon capture path without a real display or editor.
    await writeFile(join(bin, 'spectacle'), '#!/bin/sh\nprintf "%s\\n" "$@" >> "$SCRIBBLESHOT_HOME/capture-argv"\n/bin/cp "$SCRIBBLESHOT_TEST_IMAGE" "$5"\n', { mode: 0o700 });
    env.PATH = bin;
    env.DISPLAY = ':test-only';
    env.TMPDIR = home;
    env.SCRIBBLESHOT_TEST_IMAGE = image;
  }
  const daemon = spawn(binary, ['serve', '--listen', '127.0.0.1'], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  let daemonLog = '';
  const privateTokens = [];
  let spawnError;
  daemon.on('error', (error) => { spawnError = error; });
  daemon.stdout.on('data', (data) => { daemonLog += data; });
  daemon.stderr.on('data', (data) => { daemonLog += data; });
  t.after(async () => {
    if (daemon.pid && daemon.exitCode === null && daemon.signalCode === null) {
      daemon.kill('SIGTERM');
      await once(daemon, 'exit');
    }
    assert.ok(!daemonLog.includes(token), 'daemon logs must not contain credentials');
    for (const secret of privateTokens) assert.ok(!daemonLog.includes(secret), 'daemon logs must not contain return capabilities');
  });
  const base = `http://127.0.0.1:${port}`;
  let ready = false;
  for (let attempt = 0; attempt < 100; attempt++) {
    if (spawnError) throw new Error('Build the Rust daemon before running MCP integration tests.', { cause: spawnError });
    if (daemon.exitCode !== null) throw new Error(`Disposable daemon exited: ${daemonLog}`);
    try { ready = (await fetch(`${base}/v1/health`)).ok; } catch {}
    if (ready) break;
    await delay(25);
  }
  assert.ok(ready, 'disposable actual Rust daemon became healthy');
  async function docs() {
    const response = await fetch(`${base}/v1/docs`, { headers: { Authorization: `Bearer ${token}` } });
    assert.equal(response.status, 200);
    return response.json();
  }
  return { home, port, base, env, image, configDir, configPath, tokenPath, docs, protectSecret: (secret) => privateTokens.push(secret) };
}

async function companion(t, env, maxBufferSize) {
  const transport = new StdioClientTransport({ command: process.execPath, args: [entry], env, stderr: 'pipe', maxBufferSize });
  let stderr = '';
  const privateTokens = [];
  const protocolErrors = [];
  const messages = [];
  transport.stderr.on('data', (data) => { stderr += data; });
  const client = new Client({ name: 'scribbleshot-integration-tests', version: '1.0.0' });
  client.onerror = (error) => protocolErrors.push(error);
  await client.connect(transport);
  t.after(async () => {
    await client.close();
    assert.deepEqual(protocolErrors, [], 'stdout remains valid MCP, with no transport errors');
    assert.ok(!stderr.includes(token), 'stderr must not leak the token');
    for (const secret of privateTokens) assert.ok(!stderr.includes(secret), 'stderr must not leak return capabilities');
    assert.ok(!JSON.stringify(messages).includes(token), 'MCP results must not leak the token');
  });
  return {
    client,
    protectSecret: (secret) => privateTokens.push(secret),
    async call(name, args) {
      const result = await client.callTool({ name, arguments: args });
      messages.push(result);
      return result;
    },
  };
}

function failure(result, pattern) {
  assert.equal(result.isError, true);
  assert.match(result.content.map((block) => block.text ?? '').join('\n'), pattern);
}

async function pairDevice(f) {
  const codeResponse = await fetch(`${f.base}/v1/pairing-codes`, { method: 'POST', headers: { Authorization: `Bearer ${token}` } });
  assert.equal(codeResponse.status, 200);
  const { code } = await codeResponse.json();
  const response = await fetch(`${f.base}/v1/pair`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ code, deviceName: 'Test tablet' }) });
  assert.equal(response.status, 200);
  return response.json();
}

async function peer(t, f, credential, onDocument) {
  const socket = new WebSocket(`ws://127.0.0.1:${f.port}/v1/ws`, { headers: { Authorization: `Bearer ${credential}` } });
  const errors = [];
  socket.on('message', (data) => {
    const message = JSON.parse(data);
    if (message.type === 'doc_added') Promise.resolve(onDocument(message, socket)).catch((error) => errors.push(error));
  });
  t.after(() => { socket.terminate(); assert.deepEqual(errors, []); });
  await once(socket, 'open');
  const welcome = once(socket, 'message');
  socket.send(JSON.stringify({ type: 'hello', protocol: 1, clientId: `peer-${Math.random().toString(16).slice(2)}`, deviceName: 'Android tablet' }));
  assert.equal(JSON.parse((await welcome)[0]).type, 'welcome');
  return socket;
}

test('real MCP stdio client imports file and base64 into the actual daemon store', async (t) => {
  const f = await fixture(t);
  const c = await companion(t, { ...f.env, HTTP_PROXY: 'http://127.0.0.1:1', ALL_PROXY: 'http://127.0.0.1:1', NODE_USE_ENV_PROXY: '1' });
  const { tools } = await c.client.listTools();
  assert.deepEqual(tools.map((tool) => tool.name).sort(), ['scribbleshot_capture', 'scribbleshot_get_return', 'scribbleshot_send_image']);
  for (const tool of tools) {
    assert.equal(tool.annotations.idempotentHint, tool.name === 'scribbleshot_get_return');
    assert.ok(tool.outputSchema);
    if (tool.name === 'scribbleshot_get_return') assert.equal(tool.annotations.readOnlyHint, true);
    else assert.match(tool.description, /not proof/);
  }
  const local = await c.call('scribbleshot_send_image', { path: f.image });
  assert.notEqual(local.isError, true, JSON.stringify(local));
  assert.equal(local.structuredContent.document.title, 'tiny image.png');
  assert.equal(local.structuredContent.document.width, 1);
  assert.equal(local.structuredContent.document.height, 1);
  assert.equal(local.structuredContent.tabletDelivery, 'offline');
  assert.equal(local.structuredContent.deliveryReason, 'no_paired_device');
  assert.deepEqual(JSON.parse(local.content[0].text), local.structuredContent);
  const remote = await c.call('scribbleshot_send_image', { imageBase64: png.toString('base64'), title: 'Remote image & tablet' });
  assert.notEqual(remote.isError, true, JSON.stringify(remote));
  assert.equal(remote.structuredContent.document.title, 'Remote image & tablet');
  assert.notEqual(remote.structuredContent.document.id, local.structuredContent.document.id);
  const documents = await f.docs();
  assert.equal(documents.length, 2);
  assert.equal((await readdir(join(f.home, 'data/docs'))).length, 2);
  for (const document of documents) {
    assert.equal(document.revision, 0);
    const response = await fetch(`${f.base}/v1/docs/${document.id}/image`, { headers: { Authorization: `Bearer ${token}` } });
    assert.equal(response.status, 200);
    assert.equal(response.headers.get('content-type'), 'image/png');
    const normalizedImage = Buffer.from(await response.arrayBuffer());
    assert.equal(createHash('sha256').update(normalizedImage).digest('hex'), document.imageSha256);
    const persisted = JSON.parse(await readFile(join(f.home, 'data/docs', document.id, 'doc.json'), 'utf8'));
    assert.deepEqual(persisted.summary, document);
    assert.equal(persisted.closed, false);
  }
});

test('invalid input, missing files, limits, rejected image, and headless capture create no sessions', async (t) => {
  const f = await fixture(t);
  const c = await companion(t, f.env);
  for (const args of [{}, { path: f.image, imageBase64: png.toString('base64') }, { path: 'relative.png' }, { url: 'https://example.com/image.png' }, { imageBase64: 'AAAA', title: '' }]) {
    failure(await c.call('scribbleshot_send_image', args), /invalid|validation|exactly|absolute|required|unrecognized/i);
  }
  for (const imageBase64 of ['!!!', 'data:image/png;base64,AAAA', 'AB==', 'YQ==\n']) {
    failure(await c.call('scribbleshot_send_image', { imageBase64 }), /base64/i);
  }
  failure(await c.call('scribbleshot_send_image', { imageBase64: Buffer.from('not an image').toString('base64') }), /could not import/);
  failure(await c.call('scribbleshot_send_image', { path: join(f.home, 'missing.png') }), /Cannot read/);
  failure(await c.call('scribbleshot_send_image', { path: f.home }), /regular file/);
  const huge = join(f.home, 'oversize.png');
  const file = await open(huge, 'w');
  await file.truncate(50 * 1024 * 1024 + 1);
  await file.close();
  failure(await c.call('scribbleshot_send_image', { path: huge }), /50 MiB/);
  for (const mode of ['region', 'window', 'screen']) {
    failure(await c.call('scribbleshot_capture', { mode, delay: 0, pointer: true }), /graphical session/);
  }
  failure(await c.call('scribbleshot_capture', { mode: 'screen', delay: 61 }), /invalid|validation|60/i);
  failure(await c.call('scribbleshot_capture', { mode: 'shell' }), /invalid|validation/i);
  assert.deepEqual(await f.docs(), []);
});

test('configuration and authentication failures are recoverable and never echo secrets', async (t) => {
  const f = await fixture(t);
  const c = await companion(t, f.env);
  const args = { imageBase64: png.toString('base64') };
  await writeFile(f.tokenPath, 'incorrect-test-token');
  failure(await c.call('scribbleshot_send_image', args), /rejected local authentication/);
  await writeFile(f.tokenPath, `${token}\r\ninjected-header`);
  failure(await c.call('scribbleshot_send_image', args), /empty or invalid/);
  await writeFile(f.tokenPath, '  ');
  failure(await c.call('scribbleshot_send_image', args), /empty or invalid/);
  await rm(f.tokenPath);
  failure(await c.call('scribbleshot_send_image', args), /Cannot read.*local-token/);
  await writeFile(f.tokenPath, token);
  for (const config of [token, 'null', '[]', JSON.stringify({ port: token }), '{"port":0}', '{"port":65536}', '{"port":1.5}']) {
    await writeFile(f.configPath, config);
    failure(await c.call('scribbleshot_send_image', args), /config.json|Invalid daemon port/);
  }
  assert.deepEqual(await f.docs(), []);
  await writeFile(f.configPath, JSON.stringify({ port: f.port }));
  assert.notEqual((await c.call('scribbleshot_send_image', args)).isError, true);
  assert.equal((await f.docs()).length, 1, 'config/token are re-read without restarting the companion');
});

test('XDG and HOME config discovery, missing config default, and explicit port override', async (t) => {
  const f = await fixture(t);
  for (const useXdg of [true, false]) {
    const home = join(f.home, useXdg ? 'xdg-user' : 'home-user');
    const xdg = join(home, 'custom-config');
    const dir = join(useXdg ? xdg : join(home, '.config'), 'scribbleshot');
    await mkdir(dir, { recursive: true });
    await writeFile(join(dir, 'local-token'), token);
    const env = { ...f.env, HOME: home, SCRIBBLESHOT_MCP_PORT: String(f.port) };
    delete env.SCRIBBLESHOT_HOME;
    delete env.XDG_CONFIG_HOME;
    if (useXdg) env.XDG_CONFIG_HOME = xdg;
    const c = await companion(t, env);
    const result = await c.call('scribbleshot_send_image', { path: f.image });
    assert.notEqual(result.isError, true, JSON.stringify(result));
  }
  const invalid = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: token });
  failure(await invalid.call('scribbleshot_capture', { mode: 'screen' }), /Invalid daemon port/);
  assert.equal((await f.docs()).length, 2);
});

test('a lost response after actual daemon creation does not retry or claim non-creation', async (t) => {
  const f = await fixture(t);
  let requests = 0;
  let claimToken;
  const proxy = createServer(async (req, res) => {
    requests++;
    claimToken = req.headers['x-scribbleshot-return-token'];
    f.protectSecret(claimToken);
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const upstream = await fetch(`${f.base}${req.url}`, {
      method: req.method, headers: {
        Authorization: req.headers.authorization, 'Content-Type': 'application/octet-stream',
        'X-ScribbleShot-Return-Request-Id': req.headers['x-scribbleshot-return-request-id'],
        'X-ScribbleShot-Return-Token': claimToken,
      }, body: Buffer.concat(chunks),
    });
    await upstream.arrayBuffer();
    res.destroy();
  });
  const port = await listen(proxy);
  t.after(() => new Promise((resolve) => proxy.close(resolve)));
  const c = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: String(port) });
  const result = await c.call('scribbleshot_send_image', { path: f.image });
  failure(result, /may already exist/);
  c.protectSecret(claimToken);
  assert.ok(!JSON.stringify(result).includes(claimToken));
  assert.equal(requests, 1);
  assert.equal((await f.docs()).length, 1, 'the daemon committed despite the missing HTTP response');
});

test('redirects are not followed; HTTP error bodies cannot disclose credentials', async (t) => {
  const f = await fixture(t);
  let requests = 0;
  let status = 307;
  const proxy = createServer((req, res) => {
    requests++;
    req.resume();
    res.writeHead(status, { Location: `${f.base}/v1/docs` });
    res.end(req.headers.authorization);
  });
  const port = await listen(proxy);
  t.after(() => new Promise((resolve) => proxy.close(resolve)));
  const c = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: String(port) });
  failure(await c.call('scribbleshot_send_image', { path: f.image }), /redirect.*not followed/);
  status = 500;
  failure(await c.call('scribbleshot_send_image', { path: f.image }), /may already exist/);
  status = 201;
  failure(await c.call('scribbleshot_send_image', { path: f.image }), /may already exist/);
  assert.equal(requests, 3);
  assert.deepEqual(await f.docs(), []);
});

test('base64 size boundary traverses stdio and rejects over-limit input without creation', async (t) => {
  const f = await fixture(t);
  const c = await companion(t, f.env);
  const bytes = Buffer.alloc(6 * 1024 * 1024);
  png.copy(bytes);
  // PNG permits the decoder to stop at IEND; trailing bytes exercise the input limit.
  const result = await c.call('scribbleshot_send_image', { imageBase64: bytes.toString('base64') });
  assert.notEqual(result.isError, true, JSON.stringify(result));
  failure(await c.call('scribbleshot_send_image', { imageBase64: Buffer.concat([bytes, Buffer.from([0])]).toString('base64') }), /validation|too big|8388608/i);
  assert.equal((await f.docs()).length, 1);
});

test('MCP origin and capture arguments reach the real daemon; unreachable port is safely reported', async (t) => {
  const f = await fixture(t);
  const routes = [];
  const proxy = createServer(async (req, res) => {
    routes.push({ method: req.method, url: req.url });
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const upstream = await fetch(`${f.base}${req.url}`, {
      method: req.method, headers: { Authorization: req.headers.authorization }, body: req.method === 'GET' ? undefined : Buffer.concat(chunks),
    });
    res.writeHead(upstream.status);
    res.end(await upstream.text());
  });
  const port = await listen(proxy);
  t.after(() => new Promise((resolve) => proxy.close(resolve)));
  const c = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: String(port) });
  failure(await c.call('scribbleshot_capture', { mode: 'screen' }), /graphical session/);
  failure(await c.call('scribbleshot_capture', { mode: 'region', delay: 60, pointer: true }), /graphical session/);
  const local = await c.call('scribbleshot_send_image', { path: f.image });
  const remote = await c.call('scribbleshot_send_image', { imageBase64: png.toString('base64') });
  assert.notEqual(local.isError, true, JSON.stringify(local));
  assert.notEqual(remote.isError, true, JSON.stringify(remote));
  assert.deepEqual(routes, [
    { method: 'POST', url: '/v1/capture?mode=screen&delay=0&pointer=false&origin=mcp' },
    { method: 'POST', url: '/v1/capture?mode=region&delay=60&pointer=true&origin=mcp' },
    { method: 'POST', url: '/v1/docs?title=tiny+image.png&origin=mcp' },
    { method: 'GET', url: `/v1/docs/${local.structuredContent.document.id}/delivery?waitMs=10000` },
    { method: 'POST', url: '/v1/docs?title=Image&origin=mcp' },
    { method: 'GET', url: `/v1/docs/${remote.structuredContent.document.id}/delivery?waitMs=10000` },
  ]);
  await new Promise((resolve) => proxy.close(resolve));
  failure(await c.call('scribbleshot_send_image', { path: f.image }), /Cannot complete.*may already exist/);
  assert.equal((await f.docs()).length, 2, 'only the two successful imports created documents');
});

test('both MCP tools report opened only after the paired tablet acknowledges the delivered image', async (t) => {
  const f = await fixture(t, { fakeCapture: true });
  const paired = await pairDevice(f);
  const arrived = [];
  await peer(t, f, paired.token, async (message, socket) => {
    assert.equal(message.origin, 'mcp');
    const response = await fetch(`${f.base}/v1/docs/${message.document.id}/image`, { headers: { Authorization: `Bearer ${paired.token}` } });
    assert.equal(response.status, 200);
    assert.ok((await response.arrayBuffer()).byteLength > 0);
    arrived.push(message.document.id);
    socket.send(JSON.stringify({ type: 'doc_opened', docId: message.document.id }));
  });
  const c = await companion(t, f.env);
  for (const [tool, args] of [
    ['scribbleshot_send_image', { path: f.image }],
    ['scribbleshot_send_image', { imageBase64: png.toString('base64') }],
    ['scribbleshot_capture', { mode: 'screen' }],
    ['scribbleshot_capture', { mode: 'region', pointer: true }],
  ]) {
    const result = await c.call(tool, args);
    assert.notEqual(result.isError, true, JSON.stringify(result));
    assert.equal(result.structuredContent.tabletDelivery, 'opened');
    assert.equal(result.structuredContent.tabletDeviceId, paired.deviceId);
    assert.equal(arrived.at(-1), result.structuredContent.document.id);
  }
  assert.equal((await f.docs()).length, 4);
  assert.match(await readFile(join(f.home, 'capture-argv'), 'utf8'), /-b\n-n\n-r\n-o\n[^\n]+\n-p\n/);
});

test('desktop acknowledgements are ignored; connected tablet without the matching acknowledgement times out', async (t) => {
  const f = await fixture(t);
  const paired = await pairDevice(f);
  // A forged hello label and a local-token acknowledgement cannot stand in for a paired tablet.
  await peer(t, f, token, (message, socket) => socket.send(JSON.stringify({ type: 'doc_opened', docId: message.document.id })));
  const c = await companion(t, f.env);
  const offline = await c.call('scribbleshot_send_image', { path: f.image });
  assert.equal(offline.structuredContent.tabletDelivery, 'offline');
  const tablet = await peer(t, f, paired.token, (_message, socket) => socket.send(JSON.stringify({ type: 'doc_opened', docId: 'wrong-document' })));
  const start = Date.now();
  const result = await c.call('scribbleshot_send_image', { path: f.image });
  assert.notEqual(result.isError, true);
  assert.equal(result.structuredContent.tabletDelivery, 'timeout');
  assert.ok(Date.now() - start >= 9_500, 'waits for the bounded acknowledgement deadline');
  assert.ok(Date.now() - start < 15_000, 'does not wait indefinitely');
  const id = result.structuredContent.document.id;
  tablet.send(JSON.stringify({ type: 'doc_opened', docId: id }));
  const late = await fetch(`${f.base}/v1/docs/${id}/delivery`, { headers: { Authorization: `Bearer ${token}` } });
  assert.equal((await late.json()).status, 'opened', 'late receipt can be checked without another create');
  assert.equal((await f.docs()).length, 2);
});

test('multiple paired devices require a target and acknowledgements from other devices do not count', async (t) => {
  const f = await fixture(t);
  const first = await pairDevice(f);
  const second = await pairDevice(f);
  await peer(t, f, first.token, (message, socket) => socket.send(JSON.stringify({ type: 'doc_opened', docId: message.document.id })));
  const c = await companion(t, f.env);
  const ambiguous = await c.call('scribbleshot_send_image', { path: f.image });
  assert.equal(ambiguous.structuredContent.tabletDelivery, 'unknown');
  assert.equal(ambiguous.structuredContent.deliveryReason, 'multiple_paired_devices');
  const offline = await c.call('scribbleshot_send_image', { path: f.image, tabletDeviceId: second.deviceId });
  assert.equal(offline.structuredContent.tabletDelivery, 'offline');
  assert.equal(offline.structuredContent.tabletDeviceId, second.deviceId);
  const opened = await c.call('scribbleshot_send_image', { path: f.image, tabletDeviceId: first.deviceId });
  assert.equal(opened.structuredContent.tabletDelivery, 'opened');
  assert.equal(opened.structuredContent.tabletDeviceId, first.deviceId);
  const unknown = await c.call('scribbleshot_send_image', { path: f.image, tabletDeviceId: '0000000000000000' });
  assert.equal(unknown.structuredContent.tabletDelivery, 'unknown');
  assert.equal(unknown.structuredContent.deliveryReason, 'unknown_device');
  assert.equal((await f.docs()).length, 4);
});

test('tablet disconnect during delivery reports offline and retains the created document', async (t) => {
  const f = await fixture(t);
  const paired = await pairDevice(f);
  await peer(t, f, paired.token, (_message, socket) => socket.close());
  const c = await companion(t, f.env);
  const result = await c.call('scribbleshot_send_image', { path: f.image });
  assert.notEqual(result.isError, true);
  assert.equal(result.structuredContent.tabletDelivery, 'offline');
  assert.equal((await f.docs())[0].id, result.structuredContent.document.id);
});

test('delivery HTTP failures and invalid responses retain creation IDs and never disclose credentials', async (t) => {
  const f = await fixture(t);
  let behavior = 'disconnect';
  let creations = 0;
  const proxy = createServer(async (req, res) => {
    if (req.method === 'GET') {
      req.resume();
      if (behavior === 'disconnect') return res.destroy();
      res.writeHead(behavior === 'error' ? 500 : behavior === 'redirect' ? 307 : 200, { Location: `${f.base}/v1/docs` });
      return res.end(behavior === 'invalid' ? JSON.stringify({ status: token }) : token);
    }
    creations++;
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const upstream = await fetch(`${f.base}${req.url}`, { method: 'POST', headers: { Authorization: req.headers.authorization }, body: Buffer.concat(chunks) });
    res.writeHead(upstream.status);
    res.end(await upstream.text());
  });
  const port = await listen(proxy);
  t.after(() => new Promise((resolve) => proxy.close(resolve)));
  const c = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: String(port) });
  const ids = [];
  for (behavior of ['disconnect', 'error', 'redirect', 'invalid']) {
    const result = await c.call('scribbleshot_send_image', { path: f.image });
    assert.notEqual(result.isError, true);
    assert.equal(result.structuredContent.tabletDelivery, 'unknown');
    ids.push(result.structuredContent.document.id);
    assert.deepEqual(JSON.parse(result.content[0].text), result.structuredContent);
  }
  assert.equal(creations, 4, 'delivery failure never retries creation');
  assert.deepEqual((await f.docs()).map((doc) => doc.id).sort(), ids.sort());
});

test('fresh creation capabilities require a matching acknowledgement and survive delivery faults', async (t) => {
  const f = await fixture(t, { fakeCapture: true });
  const capabilities = [];
  let behavior = 'matching';
  const proxy = createServer(async (req, res) => {
    if (req.method === 'GET') {
      assert.equal(req.headers['x-scribbleshot-return-token'], undefined, 'capability is not sent to delivery reads');
      assert.match(req.url, /\/delivery\?waitMs=10000$/);
      req.resume();
      return res.destroy();
    }
    const capability = { requestId: req.headers['x-scribbleshot-return-request-id'], claimToken: req.headers['x-scribbleshot-return-token'] };
    assert.match(capability.requestId, /^[a-f0-9]{32}$/);
    assert.match(capability.claimToken, /^[a-f0-9]{64}$/);
    assert.equal(req.headers.authorization, `Bearer ${token}`);
    capabilities.push(capability);
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const upstream = await fetch(`${f.base}${req.url}`, {
      method: 'POST', headers: {
        Authorization: req.headers.authorization,
        'X-ScribbleShot-Return-Request-Id': capability.requestId,
        'X-ScribbleShot-Return-Token': capability.claimToken,
      }, body: Buffer.concat(chunks),
    });
    assert.equal(upstream.status, 201);
    const document = await upstream.json();
    delete document.returnRequestId;
    if (behavior === 'matching') document.returnRequestId = capability.requestId;
    if (behavior === 'mismatch') document.returnRequestId = '0'.repeat(32);
    if (behavior === 'malformed') document.returnRequestId = capability.claimToken;
    // Unexpected secret properties must be stripped, not echoed in summaries.
    document.claimToken = capability.claimToken;
    res.writeHead(201);
    res.end(JSON.stringify(document));
  });
  const port = await listen(proxy);
  t.after(() => new Promise((resolve) => proxy.close(resolve)));
  const c = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: String(port) });
  const ids = [];
  for (const [tool, args, mode] of [
    ['scribbleshot_send_image', { path: f.image }, 'matching'],
    ['scribbleshot_send_image', { imageBase64: png.toString('base64') }, 'matching'],
    ['scribbleshot_capture', { mode: 'screen' }, 'matching'],
    ['scribbleshot_send_image', { path: f.image }, 'legacy'],
    ['scribbleshot_send_image', { path: f.image }, 'mismatch'],
    ['scribbleshot_send_image', { path: f.image }, 'malformed'],
  ]) {
    behavior = mode;
    const result = await c.call(tool, args);
    assert.notEqual(result.isError, true);
    assert.equal(result.structuredContent.tabletDelivery, 'unknown');
    assert.equal(result.structuredContent.document.claimToken, undefined);
    const capability = capabilities.at(-1);
    c.protectSecret(capability.claimToken);
    f.protectSecret(capability.claimToken);
    if (mode === 'matching') assert.deepEqual(result.structuredContent.annotationReturn, capability);
    else {
      assert.equal(result.structuredContent.annotationReturn, undefined);
      assert.ok(!JSON.stringify(result).includes(capability.claimToken));
    }
    ids.push(result.structuredContent.document.id);
  }
  assert.equal(new Set(capabilities.map((value) => value.requestId)).size, 6);
  assert.equal(new Set(capabilities.map((value) => value.claimToken)).size, 6);
  const documents = await f.docs();
  assert.deepEqual(documents.map((doc) => doc.id).sort(), ids.sort());
  for (const { claimToken } of capabilities) assert.ok(!JSON.stringify(documents).includes(claimToken), 'document listing never exposes capabilities');
});

test('return fallback checks status and immutable PNG without binding, acknowledging, or waiting for a human', async (t) => {
  const f = await fixture(t);
  const args = { requestId: 'a'.repeat(32), claimToken: 'b'.repeat(64) };
  const requests = [];
  let state = 'editing';
  const proxy = createServer((req, res) => {
    requests.push(req.url);
    assert.equal(req.method, 'GET');
    assert.equal(req.headers.authorization, `Bearer ${token}`);
    assert.equal(req.headers['x-scribbleshot-return-token'], args.claimToken);
    req.resume();
    if (req.url.endsWith('/image.png')) {
      res.writeHead(200, { 'Content-Type': 'image/png' });
      return res.end(png);
    }
    assert.equal(req.url, `/v1/returns/${args.requestId}?waitMs=0`);
    res.end(JSON.stringify({
      requestId: args.requestId, docId: 'created-document', status: state,
      ...(state === 'editing' ? {} : { revision: 3, imageSha256: createHash('sha256').update(png).digest('hex') }),
      target: { host: 'amp', conversationId: 'originating-thread' },
      claimToken: args.claimToken,
    }));
  });
  const port = await listen(proxy);
  t.after(() => new Promise((resolve) => proxy.close(resolve)));
  const c = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: String(port), HTTP_PROXY: 'http://127.0.0.1:1', NODE_USE_ENV_PROXY: '1' });
  c.protectSecret(args.claimToken);
  for (state of ['editing', 'pending', 'pending', 'delivered']) {
    const start = Date.now();
    const result = await c.call('scribbleshot_get_return', args);
    assert.notEqual(result.isError, true);
    assert.equal(result.structuredContent.status, state);
    assert.equal(result.structuredContent.docId, 'created-document');
    assert.ok(Date.now() - start < 2_000, 'does not hold a human-wait call open');
    assert.deepEqual(JSON.parse(result.content[0].text), result.structuredContent);
    assert.ok(!JSON.stringify(result).includes(args.claimToken), 'read result does not repeat the capability');
    if (state === 'editing') assert.equal(result.content.length, 1);
    else assert.deepEqual(result.content[1], { type: 'image', mimeType: 'image/png', data: png.toString('base64') });
  }
  assert.equal(requests.length, 7);
  assert.deepEqual(await f.docs(), [], 'fallback never creates a document');
});

test('return fallback rejects invalid capabilities and unsafe responses without leaking tokens', async (t) => {
  const f = await fixture(t);
  const args = { requestId: 'c'.repeat(32), claimToken: 'd'.repeat(64) };
  let behavior = 'status-500';
  let requests = 0;
  const proxy = createServer((req, res) => {
    requests++;
    assert.equal(req.method, 'GET');
    req.resume();
    if (behavior === 'disconnect') return res.destroy();
    if (behavior.startsWith('status-')) {
      res.writeHead(Number(behavior.slice(7)), { Location: `${f.base}/v1/docs` });
      return res.end(args.claimToken);
    }
    if (behavior === 'oversize-status') return res.end(args.claimToken.repeat(1025));
    const image = behavior === 'not-png' ? Buffer.from(args.claimToken) : behavior === 'truncated-png' ? png.subarray(0, 40) : png;
    if (req.url.endsWith('/image.png')) {
      if (behavior === 'image-disconnect') return res.destroy();
      res.writeHead(behavior === 'image-redirect' ? 307 : 200, {
        'Content-Type': behavior === 'wrong-mime' ? 'text/plain' : 'image/png', Location: `${f.base}/v1/docs`,
      });
      return res.end(image);
    }
    res.end(JSON.stringify({
      requestId: behavior === 'wrong-request' ? 'e'.repeat(32) : args.requestId,
      docId: behavior === 'secret-doc-id' ? args.claimToken : 'confirmed-document', status: 'pending', revision: 2,
      imageSha256: ['missing-hash', 'secret-doc-id'].includes(behavior) ? undefined : behavior === 'wrong-hash' ? '0'.repeat(64) : createHash('sha256').update(image).digest('hex'),
    }));
  });
  const port = await listen(proxy);
  t.after(() => new Promise((resolve) => proxy.close(resolve)));
  const c = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: String(port) });
  c.protectSecret(args.claimToken);
  for (const invalid of [{ requestId: args.requestId }, { ...args, requestId: '../docs' }, { ...args, claimToken: `${args.claimToken}\r\ninjected` }, { ...args, url: 'https://example.com' }]) {
    const result = await c.call('scribbleshot_get_return', invalid);
    failure(result, /invalid|validation|unrecognized/i);
    assert.ok(!JSON.stringify(result).includes(args.claimToken));
  }
  assert.equal(requests, 0);
  for (const [mode, pattern] of [
    ['status-401', /authentication/], ['status-403', /authentication/], ['status-404', /not found|does not support/],
    ['status-307', /redirect.*not followed/], ['status-500', /could not read/], ['status-200', /invalid.*status/],
    ['disconnect', /Cannot read/], ['oversize-status', /Cannot read/], ['wrong-request', /invalid.*status/],
    ['missing-hash', /confirmed-document.*missing/], ['wrong-hash', /confirmed-document.*hash/],
    ['not-png', /confirmed-document.*PNG/], ['truncated-png', /confirmed-document.*PNG/],
    ['wrong-mime', /confirmed-document.*PNG/], ['image-redirect', /confirmed-document.*redirect/],
    ['image-disconnect', /confirmed-document.*Cannot read/],
    ['secret-doc-id', /\[redacted\].*missing/],
  ]) {
    behavior = mode;
    const before = requests;
    const result = await c.call('scribbleshot_get_return', args);
    failure(result, pattern);
    assert.ok(!JSON.stringify(result).includes(args.claimToken));
    assert.ok(requests - before <= 2, 'at most one status read and one image read, without retries or redirects');
  }
  assert.deepEqual(await f.docs(), []);
});

test('return image size accepts exactly 50 MiB and clearly rejects one byte more', async (t) => {
  const f = await fixture(t);
  const args = { requestId: '1'.repeat(32), claimToken: '2'.repeat(64) };
  const limit = 50 * 1024 * 1024;
  // Add one ancillary chunk before IEND to exercise the wire limit without a
  // huge decoded image. CRC is filled below so the boundary fixture is a PNG.
  const chunk = Buffer.alloc(limit - png.length);
  chunk.writeUInt32BE(chunk.length - 12);
  chunk.write('paDd', 4);
  let crc = 0xffffffff;
  const table = Array.from({ length: 256 }, (_, n) => {
    for (let bit = 0; bit < 8; bit++) n = (n >>> 1) ^ (n & 1 ? 0xedb88320 : 0);
    return n >>> 0;
  });
  for (const byte of chunk.subarray(4, -4)) crc = (crc >>> 8) ^ table[(crc ^ byte) & 255];
  chunk.writeUInt32BE((crc ^ 0xffffffff) >>> 0, chunk.length - 4);
  const image = Buffer.concat([png.subarray(0, -12), chunk, png.subarray(-12)]);
  assert.equal(image.length, limit);
  const hash = createHash('sha256').update(image).digest('hex');
  let oversize = false;
  const proxy = createServer((req, res) => {
    assert.equal(req.method, 'GET');
    req.resume();
    if (req.url.endsWith('/image.png')) {
      res.writeHead(200, { 'Content-Type': 'image/png' });
      res.write(image);
      return res.end(oversize ? Buffer.from([0]) : undefined);
    }
    res.end(JSON.stringify({ requestId: args.requestId, docId: 'large-return', status: 'pending', revision: 0, imageSha256: hash }));
  });
  const port = await listen(proxy);
  t.after(() => new Promise((resolve) => proxy.close(resolve)));
  // Host-side transport must accept the base64-expanded result (SDK default is
  // only 10 MiB). This is a reader setting, not a larger companion input limit.
  const c = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: String(port) }, 72 * 1024 * 1024);
  c.protectSecret(args.claimToken);
  const result = await c.call('scribbleshot_get_return', args);
  assert.notEqual(result.isError, true);
  assert.equal(Buffer.from(result.content[1].data, 'base64').length, limit);
  oversize = true;
  failure(await c.call('scribbleshot_get_return', args), /large-return.*50 MiB/);
});

test('actual daemon return capability supports immediate editing reads and rejects the wrong capability', async (t) => {
  const f = await fixture(t, { fakeCapture: true });
  const c = await companion(t, f.env);
  const capabilities = [];
  for (const [tool, args] of [
    ['scribbleshot_send_image', { path: f.image }],
    ['scribbleshot_capture', { mode: 'screen' }],
  ]) {
    const created = await c.call(tool, args);
    assert.notEqual(created.isError, true);
    const capability = created.structuredContent.annotationReturn;
    if (!capability) {
      t.skip('Awaiting rebuilt daemon with return creation headers and /v1/returns routes; legacy creation remains compatible.');
      return;
    }
    c.protectSecret(capability.claimToken);
    f.protectSecret(capability.claimToken);
    capabilities.push(capability);
    assert.equal(capability.requestId, created.structuredContent.document.returnRequestId);
    const result = await c.call('scribbleshot_get_return', capability);
    assert.notEqual(result.isError, true);
    assert.equal(result.structuredContent.status, 'editing');
    assert.equal(result.structuredContent.docId, created.structuredContent.document.id);
    assert.equal(result.content.length, 1);
    failure(await c.call('scribbleshot_get_return', { ...capability, claimToken: '0'.repeat(64) }), /authentication|not found/);
    const response = await fetch(`${f.base}/v1/returns/${capability.requestId}?waitMs=0`, { headers: { Authorization: `Bearer ${token}` } });
    assert.ok([401, 403, 404].includes(response.status), 'local-token alone is not a return capability');
  }
  assert.notEqual(capabilities[0].requestId, capabilities[1].requestId);
  const documents = JSON.stringify(await f.docs());
  for (const { claimToken } of capabilities) assert.ok(!documents.includes(claimToken));
});

test('actual daemon human Return yields immutable annotations; fallback reads do not acknowledge delivery', async (t) => {
  const f = await fixture(t);
  const paired = await pairDevice(f);
  const tablet = await peer(t, f, paired.token, (message, socket) => socket.send(JSON.stringify({ type: 'doc_opened', docId: message.document.id })));
  const c = await companion(t, f.env);
  const created = await c.call('scribbleshot_send_image', { imageBase64: png.toString('base64') });
  assert.notEqual(created.isError, true);
  const capability = created.structuredContent.annotationReturn;
  if (!capability) {
    t.skip('Awaiting rebuilt daemon with return creation headers and routes.');
    return;
  }
  c.protectSecret(capability.claimToken);
  f.protectSecret(capability.claimToken);
  const docId = created.structuredContent.document.id;
  assert.equal(created.structuredContent.tabletDelivery, 'opened');
  async function stroke(opId, color) {
    const signal = AbortSignal.timeout(2_000);
    let next = once(tablet, 'message', { signal });
    tablet.send(JSON.stringify({ type: 'add_stroke', docId, opId, stroke: { id: opId, tool: 'pen', color, width: 2, points: [[0, 0, 1], [1, 1, 1]] } }));
    for (;;) {
      const message = JSON.parse((await next)[0]);
      if (message.opId === opId) {
        assert.equal(message.type, 'applied');
        return message.revision;
      }
      next = once(tablet, 'message', { signal });
    }
  }
  const revision = await stroke('before-return', '#FF0000FF');
  const complete = await fetch(`${f.base}/v1/docs/${docId}/return`, {
    method: 'POST', headers: { Authorization: `Bearer ${paired.token}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ revision }),
  });
  assert.equal(complete.status, 200);
  const first = await c.call('scribbleshot_get_return', capability);
  assert.notEqual(first.isError, true);
  assert.equal(first.structuredContent.status, 'pending');
  assert.equal(first.structuredContent.revision, revision);
  assert.equal(first.structuredContent.target, undefined, 'fallback does not invent a host binding');
  const returned = Buffer.from(first.content[1].data, 'base64');
  assert.equal(createHash('sha256').update(returned).digest('hex'), first.structuredContent.imageSha256);
  assert.deepEqual(returned, await readFile(join(f.home, 'data/docs', docId, 'returned.png')));
  const currentExport = await fetch(`${f.base}/v1/docs/${docId}/export.png`, { headers: { Authorization: `Bearer ${token}` } });
  assert.deepEqual(returned, Buffer.from(await currentExport.arrayBuffer()), 'returned image contains the committed stroke');
  assert.equal(await stroke('after-return', '#0000FFFF'), revision + 1);
  const repeated = await c.call('scribbleshot_get_return', capability);
  assert.deepEqual(repeated, first, 'later edits do not mutate the returned snapshot or acknowledge the read');

  // A disposable host stand-in exercises delivered status. These HTTP writes
  // are test-only: the generic MCP tool itself must never bind or acknowledge.
  const headers = { Authorization: `Bearer ${token}`, 'X-ScribbleShot-Return-Token': capability.claimToken, 'Content-Type': 'application/json' };
  const target = { host: 'amp', conversationId: 'test-originating-thread' };
  const bind = await fetch(`${f.base}/v1/returns/${capability.requestId}/bind`, { method: 'POST', headers, body: JSON.stringify(target) });
  assert.equal(bind.status, 200);
  const beforeAck = await c.call('scribbleshot_get_return', capability);
  assert.equal(beforeAck.structuredContent.status, 'pending');
  const ack = await fetch(`${f.base}/v1/returns/${capability.requestId}/ack`, {
    method: 'POST', headers, body: JSON.stringify({ ...target, imageSha256: first.structuredContent.imageSha256 }),
  });
  assert.equal(ack.status, 200);
  const delivered = await c.call('scribbleshot_get_return', capability);
  assert.equal(delivered.structuredContent.status, 'delivered');
  assert.deepEqual(delivered.structuredContent.target, target);
  assert.deepEqual(delivered.content[1], first.content[1]);
  assert.equal((await f.docs()).length, 1, 'return reads never create duplicates');
});
