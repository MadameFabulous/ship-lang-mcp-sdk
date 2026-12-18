import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { existsSync, readFileSync, rmSync } from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { createInterface } from 'node:readline';
import { text } from 'node:stream/consumers';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import Ajv2020 from '../interop/node_modules/ajv/dist/2020.js';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const VERSION = '2026-07-28';
const HEAD_END = Buffer.from('\r\n\r\n');
const META = {
  'io.modelcontextprotocol/protocolVersion': VERSION,
  'io.modelcontextprotocol/clientCapabilities': {},
};

function firstExisting(candidates) {
  for (const candidate of candidates) {
    if (candidate && existsSync(candidate)) return candidate;
  }
  return undefined;
}

const SCHEMA_PATH = process.env.SCHEMA ?? path.join(ROOT, '.build/schema-2026-07-28.json');
const SERVER = process.env.SERVER !== undefined
  ? process.env.SERVER
  : firstExisting([
      path.join(ROOT, '.build/compact/transport-server'),
      path.join(ROOT, '.build/release/transport-server'),
      path.join(ROOT, '.build/transport-server'),
    ]);
const GREETER = process.env.GREETER !== undefined
  ? process.env.GREETER
  : firstExisting([
      path.join(ROOT, '.build/greeter'),
      path.join(ROOT, '.build/release/greeter'),
      path.join(ROOT, '.build/compact/greeter'),
    ]);

assert.ok(existsSync(SCHEMA_PATH), `MCP schema not found at ${SCHEMA_PATH} (run make test-transport or set SCHEMA)`);
assert.ok(SERVER && existsSync(SERVER), `Transport server binary not found at ${SERVER ?? '(auto)'} (run make test-transport / make compact or set SERVER)`);
assert.ok(GREETER && existsSync(GREETER), `Greeter binary not found at ${GREETER ?? '(auto)'} (run make all / make release / make compact or set GREETER)`);

const ajv = new Ajv2020({ strict: false, validateFormats: false });
ajv.addSchema(JSON.parse(readFileSync(SCHEMA_PATH, 'utf8')), 'mcp');

function validate(definition, value) {
  const schema = ajv.getSchema('mcp#/$defs/' + definition);
  assert.ok(schema, 'Unknown MCP definition ' + definition);
  assert.ok(schema(value), definition + ' ' + ajv.errorsText(schema.errors));
}

function request(id, method, params = {}) {
  return { jsonrpc: '2.0', id, method, params: { _meta: META, ...params } };
}

const greetCall = (id, name) => request(id, 'tools/call', { name: 'greet', arguments: { name } });

class HttpConn {
  constructor(socket) {
    this.socket = socket;
    this.reader = socket[Symbol.asyncIterator]();
    this.buf = Buffer.alloc(0);
  }

  async write(data) {
    if (this.socket.destroyed) throw Object.assign(new Error('Socket destroyed'), { code: 'ERR_STREAM_DESTROYED' });
    if (!this.socket.write(data)) {
      const ac = new AbortController();
      try {
        await Promise.race([
          once(this.socket, 'drain', { signal: ac.signal }),
          once(this.socket, 'close', { signal: ac.signal }).then(() => {
            throw Object.assign(new Error('Socket closed during write'), { code: 'ECONNRESET' });
          }),
        ]);
      } finally {
        ac.abort();
      }
    }
  }

  async chunk() {
    const { value, done } = await this.reader.next();
    assert.ok(!done, 'Unexpected EOF in HTTP response');
    return value;
  }

  async waitChunk() {
    if (this.buf.length > 0) return;
    this.buf = Buffer.concat([this.buf, await this.chunk()]);
  }

  async readResponse() {
    while (!this.buf.includes(HEAD_END)) this.buf = Buffer.concat([this.buf, await this.chunk()]);
    const end = this.buf.indexOf(HEAD_END);
    const [line, ...fields] = this.buf.toString('latin1', 0, end).split('\r\n');
    assert.match(line, /^HTTP\/1\.1 \d{3}(?: |$)/);
    const status = Number(line.split(' ')[1]);
    const headers = new Map();
    for (const field of fields) {
      const i = field.indexOf(':');
      assert.ok(i > 0, 'Malformed HTTP header');
      const name = field.slice(0, i).toLowerCase();
      assert.equal(headers.has(name), false, `Duplicate HTTP response header: ${name}`);
      headers.set(name, field.slice(i + 1).trim());
    }
    const rawLen = headers.get('content-length');
    assert.match(rawLen ?? '', /^\d+$/);
    const size = Number(rawLen);
    const chunks = [this.buf.subarray(end + HEAD_END.length)];
    let bytes = chunks[0].length;
    while (bytes < size) {
      const chunk = await this.chunk();
      chunks.push(chunk);
      bytes += chunk.length;
    }
    const data = Buffer.concat(chunks);
    const body = data.subarray(0, size);
    this.buf = data.subarray(size);
    return { status, headers, body, text: () => body.toString(), json: () => JSON.parse(body) };
  }

  async exchange(raw) {
    await this.write(raw);
    return this.readResponse();
  }

  close() {
    this.socket.destroy();
  }
}

function buildReq(authority, message, { method = 'POST', path: reqPath = '/mcp', headers: override = {} } = {}) {
  const bodyBuf = Buffer.from(JSON.stringify(message), 'utf8');
  const headerMap = new Map([
    ['Host', authority],
    ['Content-Type', 'application/json'],
    ['Accept', 'application/json, text/event-stream'],
    ['MCP-Protocol-Version', VERSION],
    ['Mcp-Method', message.method],
    ['Content-Length', String(bodyBuf.length)],
  ]);
  if (message.method === 'tools/call' && typeof message.params?.name === 'string') {
    headerMap.set('Mcp-Name', message.params.name);
  }
  const lower = new Map([...headerMap.keys()].map(k => [k.toLowerCase(), k]));
  for (const [k, v] of Object.entries(override)) {
    const prev = lower.get(k.toLowerCase());
    if (prev) headerMap.delete(prev);
    if (v !== undefined) {
      headerMap.set(k, v);
      lower.set(k.toLowerCase(), k);
    }
  }
  const lines = [`${method} ${reqPath} HTTP/1.1`];
  for (const [k, v] of headerMap) lines.push(`${k}: ${v}`);
  return Buffer.concat([Buffer.from(lines.join('\r\n') + '\r\n\r\n', 'latin1'), bodyBuf]);
}

function assertJsonReply(res, expectedStatus, expectedId, schemaDef) {
  assert.equal(res.status, expectedStatus, `HTTP ${res.status}: ${res.text()}`);
  const ct = res.headers.get('content-type') ?? '';
  assert.equal(ct.split(';', 1)[0].trim().toLowerCase(), 'application/json', `Unexpected Content-Type: ${ct}`);
  assert.equal(res.headers.has('mcp-session-id'), false, 'Stateless server must not emit mcp-session-id');
  const msg = res.json();
  assert.equal(msg.jsonrpc, '2.0');
  assert.strictEqual(msg.id, expectedId);
  validate(schemaDef, msg);
  return msg;
}

function assertGreet(res, id, name) {
  const msg = assertJsonReply(res, 200, id, 'CallToolResultResponse');
  assert.deepEqual(msg.result.content, [{ type: 'text', text: `Hello, ${name}!` }]);
}

async function connectHttp(t, host, port) {
  const socket = net.connect({ host, port });
  socket.setNoDelay(true);
  try {
    await once(socket, 'connect');
  } catch (err) {
    socket.destroy();
    throw err;
  }
  t.after(() => socket.destroy());
  return new HttpConn(socket);
}

function registerCleanup(t, proc, closed) {
  t.after(async () => {
    if (proc.exitCode === null && proc.signalCode === null) {
      proc.kill('SIGTERM');
      const killer = setTimeout(() => {
        if (proc.exitCode === null && proc.signalCode === null) proc.kill('SIGKILL');
      }, 2000);
      try { await closed; } finally { clearTimeout(killer); }
    }
  });
}

async function probeAlive(conn, authority, id) {
  try {
    const res = await conn.exchange(buildReq(authority, greetCall(id, `alive-${id}`)));
    assertGreet(res, id, `alive-${id}`);
    return true;
  } catch (err) {
    if (
      err?.code === 'ECONNRESET' ||
      err?.code === 'EPIPE' ||
      err?.code === 'ERR_STREAM_DESTROYED' ||
      /Unexpected EOF/.test(err?.message ?? '')
    ) {
      conn.close();
      return false;
    }
    throw err;
  }
}

async function bindSharedListener() {
  const server = net.createServer();
  server.listen({ host: '127.0.0.1', port: 0, backlog: 512 });
  await once(server, 'listening');
  const { port } = server.address();
  const fd = server._handle?.fd;
  assert.ok(typeof fd === 'number' && fd >= 3, 'Expected valid listening socket fd');
  return { server, port, fd };
}

async function waitForReadyLine(proc, closed, stderrPromise, expectedUrl) {
  const output = createInterface({ input: proc.stdout });
  try {
    const [line] = await Promise.race([
      once(output, 'line', { signal: AbortSignal.timeout(5000) }),
      closed.then(async ([code, sig]) => {
        const err = await stderrPromise;
        throw new Error(`Worker exited before startup (code=${code}, signal=${sig}): ${err}`);
      }),
    ]);
    if (expectedUrl) assert.equal(line, expectedUrl);
    return line;
  } finally {
    output.close();
  }
}

async function spawnInheritedWorkers(t, count, binary = SERVER) {
  const { server, port, fd } = await bindSharedListener();
  const authority = `127.0.0.1:${port}`;
  const expectedUrl = `http://${authority}/mcp`;
  const workers = [];
  try {
    for (let i = 0; i < count; i++) {
      const proc = spawn(binary, ['--listen', 'fd:3', '--authority', authority], {
        stdio: ['ignore', 'pipe', 'pipe', fd],
      });
      const closed = once(proc, 'close');
      const stderr = text(proc.stderr);
      registerCleanup(t, proc, closed);
      workers.push({ proc, pid: proc.pid, closed, stderr });
    }
  } finally {
    // Release the parent's copy immediately so only workers hold the listening fd.
    server.close();
  }

  await Promise.all(workers.map(w => waitForReadyLine(w.proc, w.closed, w.stderr, expectedUrl)));
  return { port, authority, workers };
}

async function stopWorkerCleanly(worker, timeoutMs = 3000) {
  worker.proc.kill('SIGTERM');
  let timer;
  const deadline = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`Worker ${worker.pid} did not exit within ${timeoutMs}ms`)), timeoutMs);
  });
  try {
    const result = await Promise.race([worker.closed, deadline]);
    const err = await worker.stderr;
    assert.deepEqual(result, [0, null], `Expected clean exit 0 on SIGTERM for pid ${worker.pid}, got ${JSON.stringify(result)}, stderr: ${err}`);
  } finally {
    clearTimeout(timer);
  }
}

function assertProcessGone(pid) {
  assert.throws(() => process.kill(pid, 0), err => err.code === 'ESRCH', `Process ${pid} still alive`);
}

async function assertPortClosed(port) {
  await new Promise((resolve, reject) => {
    const sock = net.connect({ host: '127.0.0.1', port });
    sock.once('connect', () => {
      sock.destroy();
      reject(new Error(`Port ${port} is still accepting connections after all workers exited`));
    });
    sock.once('error', err => {
      if (err.code === 'ECONNREFUSED') resolve();
      else reject(err);
    });
  });
}

async function runCli(binary, args, { env, timeout = 5000 } = {}) {
  const proc = spawn(binary, args, {
    stdio: ['ignore', 'pipe', 'pipe'],
    ...(env ? { env } : {}),
    timeout,
  });
  const [[code, signal], stdout, stderr] = await Promise.all([
    once(proc, 'close'),
    text(proc.stdout),
    text(proc.stderr),
  ]);
  return { code, signal, stdout, stderr };
}

test('4 inherited fd:3 workers serve concurrent MCP requests, enforce explicit authority, and drain cleanly on SIGTERM', { timeout: 20000 }, async t => {
  const { port, authority, workers } = await spawnInheritedWorkers(t, 4);
  // Open connections in a burst so the 1 ms post-accept deferral distributes them across workers.
  const conns = await Promise.all(Array.from({ length: 16 }, () => connectHttp(t, '127.0.0.1', port)));
  await Promise.all(conns.map(async (conn, c) => {
    const disc = assertJsonReply(
      await conn.exchange(buildReq(authority, request(`init-${c}`, 'server/discover'))),
      200, `init-${c}`, 'DiscoverResultResponse',
    );
    assert.ok(disc.result.supportedVersions.includes(VERSION));
  }));

  // Concurrent waves of server/discover, tools/list, and tools/call validated against SCHEMA.
  for (let w = 0; w < 8; w++) {
    await Promise.all(conns.map(async (conn, c) => {
      const idx = w * conns.length + c;
      const id = idx % 3 === 0 ? idx : idx % 3 === 1 ? `w${w}-c${c}` : `⚓-${idx}`;
      if (idx % 9 === 0) {
        const msg = assertJsonReply(
          await conn.exchange(buildReq(authority, request(id, 'server/discover'))),
          200, id, 'DiscoverResultResponse',
        );
        assert.ok(msg.result.supportedVersions.includes(VERSION));
      } else if (idx % 5 === 0) {
        const msg = assertJsonReply(
          await conn.exchange(buildReq(authority, request(id, 'tools/list'))),
          200, id, 'ListToolsResultResponse',
        );
        assert.equal(msg.result.tools.length, 1);
        assert.equal(msg.result.tools[0].name, 'greet');
      } else {
        const name = idx % 7 === 0 ? `big-${idx}-${'x'.repeat(4096)}` : `worker-client-${idx}-⚓`;
        assertGreet(await conn.exchange(buildReq(authority, greetCall(id, name))), id, name);
      }
    }));
  }

  // Explicit --authority rejects wildcard 0.0.0.0:<port> (reported by rt.tcp.adopt.fd) and foreign Host/Origin.
  const checkConn = conns[0];
  for (const override of [
    { Host: `0.0.0.0:${port}` },
    { Host: 'evil.example' },
    { Origin: 'http://evil.example' },
    { Origin: `http://0.0.0.0:${port}` },
    { Origin: 'null' },
  ]) {
    const rejected = await checkConn.exchange(buildReq(authority, request('bad', 'server/discover'), { headers: override }));
    assert.equal(rejected.status, 403, `Expected 403 for ${JSON.stringify(override)}`);
  }
  assertGreet(await checkConn.exchange(buildReq(authority, greetCall('rec', 'recovered'))), 'rec', 'recovered');

  // Keep established connections open across individual worker SIGTERMs so we verify both:
  // (1) surviving workers keep serving established and fresh connections after a peer exits, and
  // (2) >1 worker actually accepted and handled connections from the shared fd:3 listener.
  for (const conn of conns) conn.socket.on('error', () => {});
  let alive = [...conns];
  const ownedByWorker = [];
  for (let w = 0; w < workers.length - 1; w++) {
    await stopWorkerCleanly(workers[w]);
    assertProcessGone(workers[w].pid);

    const results = await Promise.all(alive.map((conn, i) => probeAlive(conn, authority, `after-w${w}-${i}`)));
    const nextAlive = alive.filter((_, i) => results[i]);
    ownedByWorker.push(alive.length - nextAlive.length);
    alive = nextAlive;

    if (w === 0) {
      assert.ok(alive.length > 0, 'Expected surviving workers to retain established connections after worker 0 exit');
      const survivorConn = await connectHttp(t, '127.0.0.1', port);
      assertGreet(await survivorConn.exchange(buildReq(authority, greetCall('after-one', 'still-up'))), 'after-one', 'still-up');
      survivorConn.close();
    }
  }
  ownedByWorker.push(alive.length);
  for (const conn of alive) conn.close();
  await stopWorkerCleanly(workers[workers.length - 1]);
  for (const w of workers) assertProcessGone(w.pid);
  await assertPortClosed(port);

  const activeWorkers = ownedByWorker.filter(count => count > 0).length;
  assert.ok(activeWorkers >= 2, `Expected >1 worker to handle connections, got distribution ${JSON.stringify(ownedByWorker)}`);
});

test('2 inherited fd:3 workers handle pipelined traffic and drain in-flight writes cleanly on SIGTERM', { timeout: 15000 }, async t => {
  const { port, authority, workers } = await spawnInheritedWorkers(t, 2);
  const conns = await Promise.all(Array.from({ length: 6 }, () => connectHttp(t, '127.0.0.1', port)));

  await Promise.all(conns.map(async (conn, c) => {
    const reqs = [
      buildReq(authority, request(`p-${c}-1`, 'server/discover')),
      buildReq(authority, request(`p-${c}-2`, 'tools/list')),
      buildReq(authority, greetCall(`p-${c}-3`, `pipe-${c}`)),
    ];
    await conn.write(Buffer.concat(reqs));
    assertJsonReply(await conn.readResponse(), 200, `p-${c}-1`, 'DiscoverResultResponse');
    assertJsonReply(await conn.readResponse(), 200, `p-${c}-2`, 'ListToolsResultResponse');
    assertGreet(await conn.readResponse(), `p-${c}-3`, `pipe-${c}`);
  }));

  // Keep established connections open across SIGTERM with an in-flight 4 MiB response write
  // queued on conns[0] while the remaining connections sit idle.
  const drainConn = conns[0];
  const bigName = 'd'.repeat(4 * 1024 * 1024);
  await drainConn.write(buildReq(authority, greetCall('drain-big', bigName)));
  await drainConn.waitChunk();

  for (const conn of conns.slice(1)) conn.socket.on('error', () => {});
  const stopped = workers.map(w => stopWorkerCleanly(w));
  const [reply] = await Promise.all([drainConn.readResponse(), ...stopped]);
  assertGreet(reply, 'drain-big', bigName);
  for (const conn of conns) conn.close();
  for (const w of workers) assertProcessGone(w.pid);
  await assertPortClosed(port);
});

test('--listen systemd adopts fd 3 with matching LISTEN_PID/LISTEN_FDS and fails cleanly without them', { timeout: 15000 }, async t => {
  const cleanEnv = { ...process.env };
  delete cleanEnv.LISTEN_PID;
  delete cleanEnv.LISTEN_FDS;
  const missing = await runCli(SERVER, ['--listen', 'systemd', '--authority', '127.0.0.1:8080'], { env: cleanEnv });
  assert.equal(missing.signal, null);
  assert.notEqual(missing.code, 0);
  assert.match(missing.stderr, /no systemd listen socket/i);

  const { server, port, fd } = await bindSharedListener();
  const authority = `127.0.0.1:${port}`;
  const expectedUrl = `http://${authority}/mcp`;
  const proc = spawn('/bin/sh', [
    '-c',
    'LISTEN_PID=$$ LISTEN_FDS=1 exec "$@"',
    '_',
    SERVER,
    '--listen', 'systemd',
    '--authority', authority,
  ], { stdio: ['ignore', 'pipe', 'pipe', fd] });
  server.close();
  const closed = once(proc, 'close');
  const stderr = text(proc.stderr);
  const worker = { proc, pid: proc.pid, closed, stderr };
  registerCleanup(t, proc, closed);

  await waitForReadyLine(proc, closed, stderr, expectedUrl);
  const conn = await connectHttp(t, '127.0.0.1', port);
  assertJsonReply(await conn.exchange(buildReq(authority, request(1, 'server/discover'))), 200, 1, 'DiscoverResultResponse');
  assertGreet(await conn.exchange(buildReq(authority, greetCall(2, 'systemd-user'))), 2, 'systemd-user');
  assert.equal((await conn.exchange(buildReq(authority, request(3, 'server/discover'), { headers: { Host: `0.0.0.0:${port}` } }))).status, 403);
  conn.close();
  await stopWorkerCleanly(worker);
  assertProcessGone(worker.pid);
  await assertPortClosed(port);
});

test('--listen loopback, explicit --authority override, and --http backwards compatibility on transport_server', { timeout: 15000 }, async t => {
  // 1. --listen 127.0.0.1:0 (ephemeral loopback)
  {
    const proc = spawn(SERVER, ['--listen', '127.0.0.1:0'], { stdio: ['ignore', 'pipe', 'pipe'] });
    const closed = once(proc, 'close');
    const stderr = text(proc.stderr);
    const worker = { proc, pid: proc.pid, closed, stderr };
    registerCleanup(t, proc, closed);
    const url = await waitForReadyLine(proc, closed, stderr);
    assert.match(url, /^http:\/\/127\.0\.0\.1:[1-9]\d*\/mcp$/);
    const parsed = new URL(url);
    const conn = await connectHttp(t, parsed.hostname, Number(parsed.port));
    assertGreet(await conn.exchange(buildReq(parsed.host, greetCall(1, 'loopback'))), 1, 'loopback');
    conn.close();
    await stopWorkerCleanly(worker);
  }

  // 2. --listen 127.0.0.1:<port> --authority mcp.local pins custom Host authority
  {
    const probe = net.createServer();
    probe.listen({ host: '127.0.0.1', port: 0 });
    await once(probe, 'listening');
    const freePort = probe.address().port;
    probe.close();
    await once(probe, 'close');

    const proc = spawn(SERVER, ['--listen', `127.0.0.1:${freePort}`, '--authority', 'mcp.local'], { stdio: ['ignore', 'pipe', 'pipe'] });
    const closed = once(proc, 'close');
    const stderr = text(proc.stderr);
    const worker = { proc, pid: proc.pid, closed, stderr };
    registerCleanup(t, proc, closed);

    let conn;
    const deadline = Date.now() + 5000;
    while (Date.now() < deadline) {
      if (proc.exitCode !== null || proc.signalCode !== null) {
        throw new Error(`Worker exited before listening (code=${proc.exitCode}, signal=${proc.signalCode}): ${await stderr}`);
      }
      try {
        conn = await connectHttp(t, '127.0.0.1', freePort);
        break;
      } catch (err) {
        if (err.code !== 'ECONNREFUSED') throw err;
        const exited = await Promise.race([
          closed.then(res => res),
          new Promise(r => setTimeout(() => r(null), 10)),
        ]);
        if (exited) {
          const [code, sig] = exited;
          throw new Error(`Worker exited before listening (code=${code}, signal=${sig}): ${await stderr}`);
        }
      }
    }
    assert.ok(conn, 'Failed to connect to transport_server --listen 127.0.0.1:<port>');
    assertGreet(await conn.exchange(buildReq('mcp.local', greetCall(2, 'proxy-host'))), 2, 'proxy-host');
    assert.equal((await conn.exchange(buildReq(`127.0.0.1:${freePort}`, request(3, 'server/discover')))).status, 403);
    conn.close();
    await stopWorkerCleanly(worker);
  }

  // 3. Legacy --http 0 backwards compatibility
  {
    const proc = spawn(SERVER, ['--http', '0'], { stdio: ['ignore', 'pipe', 'pipe'] });
    const closed = once(proc, 'close');
    const stderr = text(proc.stderr);
    const worker = { proc, pid: proc.pid, closed, stderr };
    registerCleanup(t, proc, closed);
    const url = await waitForReadyLine(proc, closed, stderr);
    assert.match(url, /^http:\/\/127\.0\.0\.1:[1-9]\d*\/mcp$/);
    const parsed = new URL(url);
    const conn = await connectHttp(t, parsed.hostname, Number(parsed.port));
    assertGreet(await conn.exchange(buildReq(parsed.host, greetCall(4, 'legacy'))), 4, 'legacy');
    conn.close();
    await stopWorkerCleanly(worker);
  }
});

test('transport_server rejects malformed flags, unsafe fds, non-loopback binds, wildcard authorities, and --low-latency with inherited fd', { timeout: 15000 }, async () => {
  const cases = [
    { args: ['--listen', 'fd:3'], match: /requires --authority/i },
    { args: ['--listen', 'systemd'], match: /requires --authority/i },
    { args: ['--listen', 'fd:0', '--authority', '127.0.0.1:8080'], match: /fd must be >= 3/i },
    { args: ['--listen', 'fd:1', '--authority', '127.0.0.1:8080'], match: /fd must be >= 3/i },
    { args: ['--listen', 'fd:2', '--authority', '127.0.0.1:8080'], match: /fd must be >= 3/i },
    { args: ['--listen', 'fd:-1', '--authority', '127.0.0.1:8080'], match: /Invalid inherited file descriptor/i },
    { args: ['--listen', 'fd:03', '--authority', '127.0.0.1:8080'], match: /leading zeros/i },
    { args: ['--listen', 'fd:abc', '--authority', '127.0.0.1:8080'], match: /Invalid inherited file descriptor/i },
    { args: ['--listen', 'fd:systemd', '--authority', '127.0.0.1:8080'], match: /Invalid inherited file descriptor/i },
    { args: ['--listen', 'fd:99', '--authority', '127.0.0.1:8080'], match: /tcp bind:.*Bad file descriptor|EBADF/i },
    { args: ['--listen', '0.0.0.0:8080'], match: /Refusing wildcard listen address/i },
    { args: ['--listen', ':8080'], match: /Refusing wildcard listen address/i },
    { args: ['--listen', '[::]:8080'], match: /Refusing wildcard listen address/i },
    { args: ['--listen', '192.0.2.1:8080'], match: /restricted to loopback/i },
    { args: ['--listen', '127.0.0.1:0', '--authority', '0.0.0.0:8080'], match: /Authority host cannot be a wildcard/i },
    { args: ['--listen', '127.0.0.1:0', '--authority', '[::]:8080'], match: /Authority host cannot be a wildcard/i },
    { args: ['--listen', '127.0.0.1:0', '--authority', '[1::2::3]:8080'], match: /Invalid IPv6 authority host/i },
    { args: ['--listen', '127.0.0.1:0', '--authority', '127.0.0.1:0'], match: /Authority port must be 1\.\.65535/i },
    { args: ['--listen', '127.0.0.1:0', '--authority', 'http://127.0.0.1:8080'], match: /Bracket IPv6 literals in authority/i },
    { args: ['--listen', '127.0.0.1:0', '--authority', '127.0.0.1:8080/mcp'], match: /Invalid authority port/i },
    { args: ['--http', '0', '--listen', '127.0.0.1:0'], match: /not both/i },
    { args: ['--low-latency', '--listen', 'fd:3', '--authority', '127.0.0.1:8080'], match: /--low-latency cannot be combined with inherited listeners/i },
    { args: ['--authority', '127.0.0.1:8080'], match: /^Usage: transport_server / },
    { args: ['--listen'], match: /^Usage: transport_server / },
    { args: ['--authority'], match: /^Usage: transport_server / },
    { args: ['--listen', '127.0.0.1:0', '--listen', '127.0.0.1:0'], match: /^Usage: transport_server / },
    { args: ['--unknown'], match: /^Usage: transport_server / },
  ];

  for (const { args, match } of cases) {
    const res = await runCli(SERVER, args);
    assert.equal(res.signal, null, `Unexpected signal for ${JSON.stringify(args)}`);
    assert.notEqual(res.code, 0, `Expected non-zero exit for ${JSON.stringify(args)}`);
    assert.match(res.stderr, match, `Unexpected stderr for ${JSON.stringify(args)}: ${res.stderr}`);
  }
});

test('greeter enforces stateless guard for inherited listeners, loopback protection, and --listen loopback', { timeout: 15000 }, async t => {
  // Stateful greeter must reject inherited listeners before touching fd or task-store directory.
  const unusedDir = path.join(ROOT, '.build', `should-not-exist-${process.pid}`);
  t.after(() => rmSync(unusedDir, { recursive: true, force: true }));
  const rejectCases = [
    { args: ['--listen', 'fd:3', '--authority', '127.0.0.1:8080'], match: /stateless|Changes\.Hub/i },
    { args: ['--conformance', '--listen', 'fd:3', '--authority', '127.0.0.1:8080'], match: /--conformance/i },
    { args: ['--task-store', unusedDir, '--listen', 'fd:3', '--authority', '127.0.0.1:8080'], match: /--task-store/i },
    { args: ['--listen', 'systemd', '--authority', '127.0.0.1:8080'], match: /stateless|Changes\.Hub/i },
    { args: ['--listen', 'fd:3'], match: /--authority/i },
    { args: ['--listen', 'fd:0', '--authority', '127.0.0.1:8080'], match: /fd must be >= 3/i },
    { args: ['--listen', '0.0.0.0:8080'], match: /loopback|wildcard/i },
    { args: ['--listen', '192.0.2.1:8080'], match: /loopback/i },
    { args: ['--http', '0', '--listen', '127.0.0.1:0'], match: /not both/i },
    { args: ['--authority', '127.0.0.1:8080'], match: /Usage:/i },
  ];

  for (const { args, match } of rejectCases) {
    const res = await runCli(GREETER, args);
    assert.equal(res.signal, null, `Unexpected signal for greeter ${JSON.stringify(args)}`);
    assert.notEqual(res.code, 0, `Expected non-zero exit for greeter ${JSON.stringify(args)}`);
    assert.match(res.stderr, match, `Unexpected stderr for greeter ${JSON.stringify(args)}: ${res.stderr}`);
  }
  assert.equal(existsSync(unusedDir), false, 'Rejected --task-store with inherited listener must not create directory');

  // Single-process --listen 127.0.0.1:0 works on greeter with Host and Origin protection.
  const proc = spawn(GREETER, ['--listen', '127.0.0.1:0'], { stdio: ['ignore', 'pipe', 'pipe'] });
  const closed = once(proc, 'close');
  const stderr = text(proc.stderr);
  const worker = { proc, pid: proc.pid, closed, stderr };
  registerCleanup(t, proc, closed);

  const url = await waitForReadyLine(proc, closed, stderr);
  assert.match(url, /^http:\/\/127\.0\.0\.1:[1-9]\d*\/mcp$/);
  const parsed = new URL(url);
  const conn = await connectHttp(t, parsed.hostname, Number(parsed.port));
  assertJsonReply(
    await conn.exchange(buildReq(parsed.host, request(1, 'server/discover'), { headers: { Origin: parsed.origin } })),
    200, 1, 'DiscoverResultResponse',
  );
  assert.equal(
    (await conn.exchange(buildReq(parsed.host, request(2, 'server/discover'), { headers: { Origin: 'http://evil.example' } }))).status,
    403,
  );
  conn.close();
  await stopWorkerCleanly(worker);
});
