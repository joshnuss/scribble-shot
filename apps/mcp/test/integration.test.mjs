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

async function fixture(t) {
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
  const daemon = spawn(binary, ['serve', '--listen', '127.0.0.1'], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  let daemonLog = '';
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
  return { home, port, base, env, image, configDir, configPath, tokenPath, docs };
}

async function companion(t, env) {
  const transport = new StdioClientTransport({ command: process.execPath, args: [entry], env, stderr: 'pipe' });
  let stderr = '';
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
    assert.ok(!JSON.stringify(messages).includes(token), 'MCP results must not leak the token');
  });
  return {
    client,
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

test('real MCP stdio client imports file and base64 into the actual daemon store', async (t) => {
  const f = await fixture(t);
  const c = await companion(t, { ...f.env, HTTP_PROXY: 'http://127.0.0.1:1', ALL_PROXY: 'http://127.0.0.1:1', NODE_USE_ENV_PROXY: '1' });
  const { tools } = await c.client.listTools();
  assert.deepEqual(tools.map((tool) => tool.name).sort(), ['scribbleshot_capture', 'scribbleshot_send_image']);
  for (const tool of tools) {
    assert.equal(tool.annotations.idempotentHint, false);
    assert.ok(tool.outputSchema);
    assert.match(tool.description, /not proof/);
  }
  const local = await c.call('scribbleshot_send_image', { path: f.image });
  assert.notEqual(local.isError, true, JSON.stringify(local));
  assert.equal(local.structuredContent.document.title, 'tiny image.png');
  assert.equal(local.structuredContent.document.width, 1);
  assert.equal(local.structuredContent.document.height, 1);
  assert.equal(local.structuredContent.tabletDelivery, 'unconfirmed');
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
  const proxy = createServer(async (req, res) => {
    requests++;
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const upstream = await fetch(`${f.base}${req.url}`, {
      method: req.method, headers: { Authorization: req.headers.authorization, 'Content-Type': 'application/octet-stream' }, body: Buffer.concat(chunks),
    });
    await upstream.arrayBuffer();
    res.destroy();
  });
  const port = await listen(proxy);
  t.after(() => new Promise((resolve) => proxy.close(resolve)));
  const c = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: String(port) });
  failure(await c.call('scribbleshot_send_image', { path: f.image }), /may already exist/);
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

test('capture arguments and defaults reach the real daemon; unreachable port is safely reported', async (t) => {
  const f = await fixture(t);
  const routes = [];
  const proxy = createServer(async (req, res) => {
    routes.push({ method: req.method, url: req.url });
    req.resume();
    const upstream = await fetch(`${f.base}${req.url}`, { method: req.method, headers: { Authorization: req.headers.authorization } });
    res.writeHead(upstream.status);
    res.end(await upstream.text());
  });
  const port = await listen(proxy);
  t.after(() => new Promise((resolve) => proxy.close(resolve)));
  const c = await companion(t, { ...f.env, SCRIBBLESHOT_MCP_PORT: String(port) });
  failure(await c.call('scribbleshot_capture', { mode: 'screen' }), /graphical session/);
  failure(await c.call('scribbleshot_capture', { mode: 'region', delay: 60, pointer: true }), /graphical session/);
  assert.deepEqual(routes, [
    { method: 'POST', url: '/v1/capture?mode=screen&delay=0&pointer=false' },
    { method: 'POST', url: '/v1/capture?mode=region&delay=60&pointer=true' },
  ]);
  await new Promise((resolve) => proxy.close(resolve));
  failure(await c.call('scribbleshot_send_image', { path: f.image }), /Cannot complete.*may already exist/);
  assert.deepEqual(await f.docs(), []);
});
