import assert from 'node:assert/strict';
import { once } from 'node:events';
import net from 'node:net';
import test from 'node:test';
import { meta, request, validate, version } from '../interop/harness.mjs';
import { startShipHttpServer } from '../interop/http-harness.mjs';

const HEAD_END = Buffer.from('\r\n\r\n');
const encodeSentinel = value => '=?base64?' + Buffer.from(value, 'utf8').toString('base64') + '?=';
const greetCall = (id, name) => request(id, 'tools/call', { name: 'greet', arguments: { name } });

// Keep the TCP framing visible so a test can split a frame, pipeline several
// requests, or withhold reads. The stateless transport server sends fixed replies.
class HttpConn {
  constructor(socket) {
    this.socket = socket;
    this.reader = socket[Symbol.asyncIterator]();
    this.buf = Buffer.alloc(0);
  }

  async write(data) {
    if (!this.socket.write(data)) await once(this.socket, 'drain');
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
    assert.match(headers.get('content-length') ?? '', /^\d+$/);
    const size = Number(headers.get('content-length'));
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

  async exchange(raw) { await this.write(raw); return this.readResponse(); }
  async waitClose() {
    assert.equal(this.buf.length, 0);
    assert.ok((await this.reader.next()).done);
  }
  close() { this.socket.destroy(); }
}

async function startTransportServer(t, args) {
  const { url } = await startShipHttpServer(t, args);
  const { host: authority, hostname: host, port } = new URL(url);
  return { authority, async connect() {
    const socket = net.connect({ host, port });
    t.after(() => socket.destroy());
    socket.setNoDelay(true);
    await once(socket, 'connect');
    return new HttpConn(socket);
  } };
}

function buildReq(authority, message, { method = 'POST', path = '/mcp', rawBody, headers: override = {}, replaceHeaders = false } = {}) {
  const bodyBuf = rawBody !== undefined
    ? (Buffer.isBuffer(rawBody) ? rawBody : Buffer.from(rawBody, 'utf8'))
    : (method === 'POST' ? Buffer.from(JSON.stringify(message), 'utf8') : Buffer.alloc(0));

  const headerMap = new Map();
  if (!replaceHeaders) {
    headerMap.set('Host', authority);
    headerMap.set('Content-Type', 'application/json');
    headerMap.set('Accept', 'application/json, text/event-stream');
    headerMap.set('MCP-Protocol-Version', version);
    if (message?.method) headerMap.set('Mcp-Method', message.method);
    if (message?.method === 'tools/call' && typeof message.params?.name === 'string') headerMap.set('Mcp-Name', message.params.name);
    if (method === 'POST' || bodyBuf.length > 0) headerMap.set('Content-Length', String(bodyBuf.length));
  }

  const lower = new Map([...headerMap.keys()].map(k => [k.toLowerCase(), k]));
  for (const [k, v] of Object.entries(override)) {
    const prev = lower.get(k.toLowerCase());
    if (prev && !replaceHeaders) headerMap.delete(prev);
    if (v !== undefined) {
      headerMap.set(k, v);
      lower.set(k.toLowerCase(), k);
    }
  }
  if (replaceHeaders && !lower.has('content-length') && bodyBuf.length > 0) {
    headerMap.set('Content-Length', String(bodyBuf.length));
  }

  const lines = [`${method} ${path} HTTP/1.1`];
  for (const [k, v] of headerMap) {
    for (const item of Array.isArray(v) ? v : [v]) lines.push(`${k}: ${item}`);
  }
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

test('HTTP/1.1 keep-alive reuses one connection across discover, list, calls, notifications, and close', { timeout: 10000 }, async t => {
  const { authority, connect } = await startTransportServer(t);
  const conn = await connect();

  const disc = assertJsonReply(await conn.exchange(buildReq(authority, request(1, 'server/discover'))), 200, 1, 'DiscoverResultResponse');
  assert.ok(disc.result.supportedVersions.includes(version));

  const list = assertJsonReply(await conn.exchange(buildReq(authority, request('list-1', 'tools/list'))), 200, 'list-1', 'ListToolsResultResponse');
  assert.equal(list.result.tools.length, 1);
  assert.equal(list.result.tools[0].name, 'greet');

  assertGreet(await conn.exchange(buildReq(authority, greetCall(2, 'Alice'))), 2, 'Alice');

  const tricky = 'Zoë ⚓\n"\\';
  assertGreet(await conn.exchange(buildReq(authority, greetCall('2', tricky))), '2', tricky);

  const toolErr = assertJsonReply(
    await conn.exchange(buildReq(authority, request(3, 'tools/call', { name: 'greet', arguments: { name: 1 } }))),
    200, 3, 'CallToolResultResponse',
  );
  assert.equal(toolErr.result.isError, true);

  const notif = await conn.exchange(buildReq(
    authority,
    { jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId: 99 } },
    { headers: { 'Mcp-Name': undefined } },
  ));
  assert.equal(notif.status, 202);
  assert.equal(notif.body.length, 0);

  assertGreet(await conn.exchange(buildReq(authority, greetCall(4, 'bye'), { headers: { Connection: 'close' } })), 4, 'bye');
  await conn.waitClose();
});

test('low-latency HTTP handles a burst, a partial frame and clients waking out of order', { timeout: 10000 }, async t => {
  const { authority, connect } = await startTransportServer(t, ['--low-latency', '--http', '0']);
  const active = await connect();
  async function call(conn, id) {
    const name = `caller-${id}`;
    assertGreet(await conn.exchange(buildReq(authority, greetCall(id, name))), id, name);
  }
  for (let i = 1; i <= 32; i++) await call(active, i);

  const split = buildReq(authority, greetCall(34, 'fragment'));
  await active.write(Buffer.concat([buildReq(authority, greetCall(33, 'before')), split.subarray(0, -1)]));
  assertGreet(await active.readResponse(), 33, 'before');
  const peers = await Promise.all(Array.from({ length: 24 }, () => connect()));
  await Promise.all(peers.map((peer, i) => call(peer, 100 + i)));
  await active.write(split.subarray(-1));
  assertGreet(await active.readResponse(), 34, 'fragment');
  for (const i of [23, 3, 17, 0]) {
    await call(peers[i], 200 + i);
    peers[i].close();
    await call(active, 300 + i);
  }
  await call(await connect(), 400);
  await Promise.all(peers.map((peer, i) => peer.socket.destroyed ? undefined : call(peer, 500 + i)));
});

test('burst concurrency sustains 8 keep-alive connections across multiple waves with varied IDs', { timeout: 10000 }, async t => {
  const { authority, connect } = await startTransportServer(t);
  const width = 8;
  const waves = 10;
  const conns = await Promise.all(Array.from({ length: width }, () => connect()));

  for (let w = 0; w < waves; w++) {
    await Promise.all(conns.map(async (conn, c) => {
      const idx = w * width + c;
      const id = idx % 4 === 0 ? idx : idx % 4 === 1 ? `w${w}-c${c}` : idx % 4 === 2 ? -idx : `⚓/${w}:${c}`;

      if (idx % 11 === 0) {
        const msg = assertJsonReply(await conn.exchange(buildReq(authority, request(id, 'server/discover'))), 200, id, 'DiscoverResultResponse');
        assert.ok(msg.result.supportedVersions.includes(version));
      } else if (idx % 7 === 0) {
        const msg = assertJsonReply(await conn.exchange(buildReq(authority, request(id, 'tools/list'))), 200, id, 'ListToolsResultResponse');
        assert.equal(msg.result.tools[0].name, 'greet');
      } else {
        const name = `wave-${w}-conn-${c}-${idx % 5 === 0 ? 'x'.repeat(4096) : '⚓'}`;
        assertGreet(await conn.exchange(buildReq(authority, greetCall(id, name))), id, name);
      }
    }));
  }
});

test('fragmented HTTP request and partial next frame complete without stalling', { timeout: 10000 }, async t => {
  const { authority, connect } = await startTransportServer(t);
  const conn = await connect();

  const fragName = 'Zoë ⚓ café';
  const raw = buildReq(authority, greetCall(10, fragName));
  const headSep = raw.indexOf(HEAD_END);
  const anchorPos = raw.indexOf(Buffer.from('⚓', 'utf8'));
  assert.ok(headSep > 20 && anchorPos > headSep);

  // Split across request line, header name, \r\n\r | \n boundary, and mid-UTF-8 body byte.
  let prev = 0;
  for (const cut of [7, 24, headSep + 3, anchorPos + 1, raw.length]) {
    await conn.write(raw.subarray(prev, cut));
    prev = cut;
  }
  assertGreet(await conn.readResponse(), 10, fragName);

  // Complete request plus incomplete prefix of the next request must flush reply 11 immediately.
  const req11 = buildReq(authority, greetCall(11, 'first'));
  const req12 = buildReq(authority, greetCall('12', 'second'));
  const split = Math.floor(req12.length / 2);

  await conn.write(Buffer.concat([req11, req12.subarray(0, split)]));
  assertGreet(await conn.readResponse(), 11, 'first');

  await conn.write(req12.subarray(split));
  assertGreet(await conn.readResponse(), '12', 'second');
});

test('HTTP pipelining preserves strict FIFO order across mixed calls, lists, notifications, and errors', { timeout: 10000 }, async t => {
  const { authority, connect } = await startTransportServer(t);
  const conn = await connect();

  const bigName = 'pipe-' + 'z'.repeat(4096);
  const items = [
    { req: buildReq(authority, greetCall(1, 'one')), check: r => assertGreet(r, 1, 'one') },
    { req: buildReq(authority, request('d1', 'server/discover')), check: r => assert.ok(assertJsonReply(r, 200, 'd1', 'DiscoverResultResponse').result.supportedVersions.includes(version)) },
    { req: buildReq(authority, greetCall('big', bigName)), check: r => assertGreet(r, 'big', bigName) },
    { req: buildReq(authority, { jsonrpc: '2.0', method: 'notifications/example' }, { headers: { 'Mcp-Name': undefined } }), check: r => { assert.equal(r.status, 202); assert.equal(r.body.length, 0); } },
    { req: buildReq(authority, request(2, 'tools/list')), check: r => assert.equal(assertJsonReply(r, 200, 2, 'ListToolsResultResponse').result.tools[0].name, 'greet') },
    { req: buildReq(authority, greetCall('bad-hdr', 'x'), { headers: { 'Mcp-Name': 'other' } }), check: r => assert.equal(assertJsonReply(r, 400, 'bad-hdr', 'HeaderMismatchError').error.code, -32020) },
    { req: buildReq(authority, request(3, 'tools/call', { name: 'greet', arguments: { name: 42 } })), check: r => assert.equal(assertJsonReply(r, 200, 3, 'CallToolResultResponse').result.isError, true) },
    { req: buildReq(authority, null, { rawBody: '{bad json', headers: { 'Mcp-Method': 'tools/call', 'Mcp-Name': 'greet' } }), check: r => validate('ParseError', assertJsonReply(r, 400, undefined, 'JSONRPCErrorResponse').error) },
    { req: buildReq(authority, greetCall(4, 'four')), check: r => assertGreet(r, 4, 'four') },
    { req: buildReq(authority, greetCall('4', 'four-str')), check: r => assertGreet(r, '4', 'four-str') },
    { req: buildReq(authority, request(5, 'tools/list')), check: r => assert.equal(assertJsonReply(r, 200, 5, 'ListToolsResultResponse').result.tools[0].name, 'greet') },
    { req: buildReq(authority, greetCall(6, 'tail')), check: r => assertGreet(r, 6, 'tail') },
  ];

  await conn.write(Buffer.concat(items.map(item => item.req)));
  for (const item of items) item.check(await conn.readResponse());

  assertGreet(await conn.exchange(buildReq(authority, greetCall(7, 'post-pipe'))), 7, 'post-pipe');
});

test('bounded and large inputs preserve buffer health and server recovery for normal calls', { timeout: 10000 }, async t => {
  const { authority, connect } = await startTransportServer(t);
  const conn = await connect();

  // Large valid body (>64 KiB) exercises buffer growth/compaction, then normal call on same socket.
  const huge = 'H'.repeat(70000);
  assertGreet(await conn.exchange(buildReq(authority, greetCall('huge', huge))), 'huge', huge);
  assertGreet(await conn.exchange(buildReq(authority, greetCall('after-large', 'ok'))), 'after-large', 'ok');

  // Bounded rejections: Content-Length > 16 MiB (headers only) and header block > 64 KiB.
  const c413 = await connect();
  assert.equal((await c413.exchange(buildReq(authority, null, { rawBody: '', headers: { 'Mcp-Method': 'server/discover', 'Content-Length': '16777217' } }))).status, 413);
  c413.close();

  const c431 = await connect();
  assert.equal((await c431.exchange(buildReq(authority, null, { rawBody: '', headers: { 'X-Pad': 'a'.repeat(66000), 'Content-Length': '0' } }))).status, 431);
  c431.close();

  assertGreet(await conn.exchange(buildReq(authority, greetCall('still-ok', 'same'))), 'still-ok', 'same');
  assertGreet(await (await connect()).exchange(buildReq(authority, greetCall('fresh-ok', 'fresh'))), 'fresh-ok', 'fresh');
});

test('noncanonical mixed-case headers succeed and invalid Host or metadata errors recover cleanly', { timeout: 10000 }, async t => {
  const { authority, connect } = await startTransportServer(t);
  const conn = await connect();

  const mixedCall = greetCall('mc-1', 'mixed');
  assertGreet(await conn.exchange(buildReq(authority, mixedCall, {
    replaceHeaders: true,
    headers: {
      hOsT: authority,
      'cOnTeNt-TyPe': 'Application/JSON; charset=utf-8',
      aCcEpT: 'TEXT/EVENT-STREAM;q=0.9, Application/Json',
      'mCp-PrOtOcOl-VeRsIoN': version,
      'mCp-MeThOd': 'tools/call',
      'mCp-NaMe': encodeSentinel('greet'),
      'mCp-PaRaM-uNkNoWn': 'ignored',
      'cOnTeNt-LeNgTh': String(Buffer.byteLength(JSON.stringify(mixedCall), 'utf8')),
      cOnNeCtIoN: 'Keep-Alive',
    },
  })), 'mc-1', 'mixed');

  const splitAccept = await conn.exchange(buildReq(authority, request('mc-2', 'tools/list'), {
    replaceHeaders: true,
    headers: {
      HOST: authority,
      'content-type': 'APPLICATION/JSON',
      accept: 'application/json',
      ACCEPT: 'text/event-stream; q=1',
      'mcp-protocol-version': version,
      'mcp-method': 'tools/list',
    },
  }));
  assert.equal(assertJsonReply(splitAccept, 200, 'mc-2', 'ListToolsResultResponse').result.tools[0].name, 'greet');

  // Invalid Host, Origin, path, method, and content negotiation on the same keep-alive connection.
  const discover = request(100, 'server/discover');
  for (const override of [{ Host: 'other.example' }, { Origin: 'null' }, { Origin: 'http://evil.example' }]) {
    assert.equal((await conn.exchange(buildReq(authority, discover, { headers: override }))).status, 403);
  }
  assert.equal((await conn.exchange(buildReq(authority, discover, { path: '/other' }))).status, 404);
  const getRes = await conn.exchange(buildReq(authority, null, { method: 'GET', rawBody: '' }));
  assert.equal(getRes.status, 405);
  assert.equal(getRes.headers.get('allow'), 'POST');
  assert.equal((await conn.exchange(buildReq(authority, discover, { headers: { 'Content-Type': 'text/plain' } }))).status, 415);
  for (const accept of ['application/json', 'application/json, text/event-stream;q=0']) {
    assert.equal((await conn.exchange(buildReq(authority, discover, { headers: { Accept: accept } }))).status, 406);
  }

  // Invalid MCP metadata headers -> 400 HeaderMismatchError (-32020) preserving request ID.
  const sampleCall = greetCall('hdr-err', 'Ship');
  for (const badHeaders of [
    { 'Mcp-Name': undefined }, { 'Mcp-Name': 'other' }, { 'Mcp-Name': ['greet', 'greet'] },
    { 'Mcp-Name': '=?base64?%?=' }, { 'Mcp-Method': undefined }, { 'Mcp-Method': 'tools/list' },
    { 'MCP-Protocol-Version': undefined }, { 'MCP-Protocol-Version': '2099-01-01' },
  ]) {
    const r = await conn.exchange(buildReq(authority, sampleCall, { headers: badHeaders }));
    assert.equal(assertJsonReply(r, 400, 'hdr-err', 'HeaderMismatchError').error.code, -32020);
  }
  assert.equal(assertJsonReply(
    await conn.exchange(buildReq(authority, request('stray', 'tools/list'), { headers: { 'Mcp-Name': 'greet' } })),
    400, 'stray', 'HeaderMismatchError',
  ).error.code, -32020);

  // Unsupported protocol version and unknown method.
  const badVer = await conn.exchange(buildReq(
    authority,
    request('bad-ver', 'tools/list', { _meta: { ...meta, 'io.modelcontextprotocol/protocolVersion': '2099-01-01' } }),
    { headers: { 'MCP-Protocol-Version': '2099-01-01' } },
  ));
  assertJsonReply(badVer, 400, 'bad-ver', 'UnsupportedProtocolVersionError');
  validate('MethodNotFoundError', assertJsonReply(
    await conn.exchange(buildReq(authority, request('unk', 'unknown/method'))),
    404, 'unk', 'JSONRPCErrorResponse',
  ).error);

  // Recovery on the exact same keep-alive socket after all invalid Host & metadata errors.
  assertGreet(await conn.exchange(buildReq(authority, greetCall('rec-same', 'same-ok'))), 'rec-same', 'same-ok');

  // Framing-level errors (missing HTTP/1.1 Host, malformed request line) reject with 400 and leave server healthy.
  const noHost = await connect();
  assert.equal((await noHost.exchange(buildReq(authority, discover, { headers: { Host: undefined } }))).status, 400);
  noHost.close();

  const badLine = await connect();
  assert.equal((await badLine.exchange('GARBAGE_LINE\r\n\r\n')).status, 400);
  badLine.close();

  assertGreet(await (await connect()).exchange(buildReq(authority, greetCall('rec-fresh', 'fresh-ok'))), 'rec-fresh', 'fresh-ok');
});

test('chunked requests, a following fixed request and conflicting framing', { timeout: 10000 }, async t => {
  const { authority, connect } = await startTransportServer(t);
  const conn = await connect();
  const msg = greetCall(42, 'split');
  const body = JSON.stringify(msg);
  const chunk = s => Buffer.byteLength(s).toString(16) + '\r\n' + s + '\r\n';
  const rawBody = chunk(body.slice(0, 5)) + chunk(body.slice(5)) + '0\r\n\r\n';
  const headers = { 'Content-Length': undefined, 'Transfer-Encoding': 'chunked' };
  await conn.write(Buffer.concat([
    buildReq(authority, msg, { headers, rawBody }),
    buildReq(authority, greetCall(43, 'next')),
  ]));
  assertGreet(await conn.readResponse(), 42, 'split');
  assertGreet(await conn.readResponse(), 43, 'next');
  const bad = await conn.exchange(buildReq(authority, msg, { headers: { 'Transfer-Encoding': 'chunked' }, rawBody }));
  assert.equal(bad.status, 400);
  await conn.waitClose();
});

test('a slow reader does not block another client or lose its response tail', { timeout: 15000 }, async t => {
  const { authority, connect } = await startTransportServer(t);
  const slow = await connect();
  const other = await connect();
  const name = 'q'.repeat(4 * 1024 * 1024);
  await slow.write(Buffer.concat([
    buildReq(authority, greetCall(51, name)),
    buildReq(authority, greetCall(52, 'tail')),
  ]));
  await slow.waitChunk();
  assertGreet(await other.exchange(buildReq(authority, greetCall(53, 'independent'))), 53, 'independent');
  assertGreet(await slow.readResponse(), 51, name);
  assertGreet(await slow.readResponse(), 52, 'tail');
});
