import assert from 'node:assert/strict';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { text } from 'node:stream/consumers';
import test from 'node:test';
import { request, meta, validate, version } from './harness.mjs';
import { startShipHttpServer, runClient, runHttpClient, send } from './http-harness.mjs';

const discover = request(1, 'server/discover');
const call = request('abc', 'tools/call', { name: 'greet', arguments: { name: 'Ship' } });
const base = { resultType: 'complete', ttlMs: 0, cacheScope: 'private' };
const identity = { ...base, supportedVersions: [version], capabilities: {} };
const envelope = (id, result) => ({ jsonrpc: '2.0', id, result });
const encode = value => '=?base64?' + Buffer.from(value).toString('base64') + '?=';

test('HTTP endpoint enforces authority, origin, path, method and negotiation before dispatch', async t => {
  const { url } = await startShipHttpServer(t);
  const { origin } = new URL(url);
  for (const options of [{ origin: 'null' }, { origin: origin + '.example' },
    { origin: [origin, origin] }, { host: 'other.example' }]) {
    assert.equal((await send(url, discover, options)).status, 403);
  }
  assert.equal((await send(url, discover, { origin })).status, 200);
  assert.equal((await send(url + '/other', discover)).status, 404);
  for (const verb of ['GET', 'DELETE']) {
    const r = await send(url, discover, {}, verb);
    assert.equal(r.status, 405);
    assert.equal(r.headers.allow, 'POST');
  }
  assert.equal((await send(url, discover, { 'content-type': 'text/plain' })).status, 415);
  for (const accept of ['application/json', 'application/json, text/event-stream;q=0']) {
    assert.equal((await send(url, discover, { accept })).status, 406);
  }
});

test('HTTP header mismatches, version errors and unimplemented methods are distinct RPC errors', async t => {
  const { url } = await startShipHttpServer(t);
  for (const headers of [
    { 'mcp-name': undefined }, { 'mcp-name': 'add' }, { 'mcp-name': ['greet', 'greet'] },
    { 'mcp-name': '=?base64?%?=' }, { 'mcp-method': undefined }, { 'mcp-method': 'tools/list' },
    { 'mcp-protocol-version': undefined }, { 'mcp-protocol-version': '2099-01-01' },
  ]) {
    const r = await send(url, call, headers);
    assert.equal(r.status, 400, JSON.stringify(headers));
    const error = JSON.parse(r.body);
    validate('HeaderMismatchError', error);
    assert.equal(error.id, call.id);
    assert.equal(error.error.code, -32020);
  }
  const ok = await send(url, call, { 'mcp-name': encode('greet'), 'mcp-param-unknown': 'ignored' });
  assert.equal(ok.status, 200);
  assert.equal(JSON.parse(ok.body).result.content[0].text, 'Hello, Ship!');
  const bad = await send(url, request(2, 'tools/list', {
    _meta: { ...meta, 'io.modelcontextprotocol/protocolVersion': '2099-01-01' },
  }), { 'mcp-protocol-version': '2099-01-01' });
  assert.equal(bad.status, 400);
  validate('UnsupportedProtocolVersionError', JSON.parse(bad.body));
  const missing = await send(url, request('m', 'unknown/method'));
  assert.equal(missing.status, 404);
  assert.equal(JSON.parse(missing.body).error.code, -32601);
});

test('invalid body targets are parameter errors after version negotiation', async t => {
  const { url } = await startShipHttpServer(t);
  for (const [method, field] of [['tools/call', 'name'], ['resources/read', 'uri'], ['prompts/get', 'name']]) {
    for (const value of [undefined, 3]) {
      const r = await send(url, request(7, method, { [field]: value }), { 'mcp-name': undefined });
      assert.equal(r.status, 400);
      assert.equal(JSON.parse(r.body).error.code, -32602);
    }
  }
  const old = await send(url, request(8, 'tools/call', {
    _meta: { ...meta, 'io.modelcontextprotocol/protocolVersion': '2099-01-01' },
  }), { 'mcp-protocol-version': '2099-01-01' });
  assert.equal(JSON.parse(old.body).error.code, -32022);
  const legacy = await send(url, { jsonrpc: '2.0', id: 9, method: 'initialize' });
  assert.equal(legacy.status, 404);
  assert.equal(JSON.parse(legacy.body).error.code, -32601);
});

test('HTTP accepts notifications without replies and rejects batches and client responses', async t => {
  const { url } = await startShipHttpServer(t, ['--http', '0', '--sse']);
  const notification = await send(url, { jsonrpc: '2.0', method: 'notifications/example' });
  assert.equal(notification.status, 202);
  assert.equal(notification.body, '');
  for (const invalid of [[discover], envelope(1, {})]) {
    const r = await send(url, invalid);
    assert.equal(r.status, 400);
    assert.equal(JSON.parse(r.body).error.code, -32600);
  }
  const r = await send(url, discover);
  assert.equal(r.headers['x-accel-buffering'], 'no');
  assert.match(r.body, /^: mcp\n\nevent: message\ndata:/);
});

async function serve(t, respond) {
  const requests = [];
  const server = createServer(async (req, res) => {
    const body = JSON.parse(await text(req));
    requests.push({ headers: req.headers, body });
    respond(body, res);
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => {
    server.close();
    server.closeAllConnections();
  });
  return { url: `http://127.0.0.1:${server.address().port}/mcp`, requests };
}

test('HTTP client decodes a chunked JSON response only after the complete body arrives', async t => {
  const note = 'x'.repeat(70000) + '⚓';
  const { url, requests } = await serve(t, ({ id }, res) => {
    res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
    const body = Buffer.from(JSON.stringify(envelope(id, { ...identity, note })));
    const split = body.indexOf('⚓') + 1;
    res.write(body.subarray(0, split));
    res.write(body.subarray(split));
    res.end(requests.length === 1 ? '' : '{}');
  });
  const good = await runHttpClient(t, url);
  assert.equal(good.code, 0, good.stderr);
  assert.equal(JSON.parse(good.stdout).note, note);
  const extra = await runHttpClient(t, url);
  assert.notEqual(extra.code, 0);
  assert.match(extra.stderr, /JSON/i);
});

test('HTTP client completes a split SSE event, skips notifications and closes without waiting for EOF', async t => {
  let closed;
  const { url, requests } = await serve(t, ({ id }, res) => {
    closed = once(res, 'close');
    res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
    res.write(': keepalive\r\n\r\ndata: {"jsonrpc":"2.0","method":"notifications/progress"}\r\n\r\n');
    const data = Buffer.from('data: ' + JSON.stringify(envelope(id, { ...identity, note: '⚓' })) + '\r\n\r\n');
    const split = data.indexOf('⚓') + 1;
    res.write(data.subarray(0, split));
    res.write(data.subarray(split));
  });
  const r = await runHttpClient(t, url, null, ['--timeout-ms', '1000']);
  assert.equal(r.code, 0, r.stderr);
  assert.equal(JSON.parse(r.stdout).note, '⚓');
  await closed;
  assert.equal(requests.length, 1);
});

test('plain HTTP skips loading system roots while HTTPS and OAuth honor the trust store', async t => {
  const { url } = await startShipHttpServer(t);
  const { origin } = new URL(url);
  const env = { SSL_CERT_FILE: '/dev/null', SSL_CERT_DIR: '/dev/null' };
  const plain = await runClient(t, ['--http', url], env);
  assert.equal(plain.code, 0, plain.stderr);
  const [discovery, page] = plain.stdout.trim().split('\n').map(JSON.parse);
  assert.deepEqual(discovery.supportedVersions, [version]);
  assert.equal(page.tools[0].name, 'greet');
  for (const args of [
    ['--http', url.replace('http:', 'https:')],
    ['--oauth', origin, 'client', origin + '/callback', '--http', url],
  ]) {
    const result = await runClient(t, args, env);
    assert.notEqual(result.code, 0);
    assert.match(result.stderr, /SSL_CERT_FILE .*SSL_CERT_DIR/);
  }
});

test('HTTP client filters invalid tools, retains earlier pages and mirrors only annotated fields', async t => {
  const name = 'search ⚓';
  const tool = { name, title: 'Keep me', inputSchema: { type: 'object', properties: {
    options: { type: 'object', properties: {
      zone: { type: 'string', 'x-mcp-header': 'Zone' },
      count: { type: 'integer', 'x-mcp-header': 'Count' },
      live: { type: 'boolean', 'x-mcp-header': 'Live' },
      absent: { type: 'string', 'x-mcp-header': 'Omit' },
    } },
  } } };
  const invalid = { name: 'bad', inputSchema: { type: 'object', properties: {
    key: { type: 'string', 'x-mcp-header': 'Bad Name' },
  } } };
  const { url, requests } = await serve(t, ({ id, method, params }, res) => {
    let result = { resultType: 'complete', content: [] };
    if (method === 'server/discover') result = { ...identity, capabilities: { tools: {} } };
    if (method === 'tools/list') result = 'cursor' in params
      ? { ...base, tools: [] }
      : { ...base, tools: [tool, invalid], nextCursor: '' };
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify(envelope(id, result)));
  });
  const args = { options: { zone: ' 文\n', count: 0, live: false, absent: null }, other: 'private' };
  const r = await runHttpClient(t, url, { name, args });
  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(JSON.parse(r.stdout.split('\n')[1]).tools, [tool]);
  assert.equal(requests.length, 4);
  const { headers, body } = requests[3];
  assert.deepEqual(body.params.arguments, args);
  assert.equal(headers['mcp-name'], encode(name));
  assert.equal(headers['mcp-param-zone'], encode(args.options.zone));
  assert.equal(headers['mcp-param-count'], '0');
  assert.equal(headers['mcp-param-live'], 'false');
  assert.equal(headers['mcp-param-omit'], undefined);
  assert.equal(headers['mcp-param-other'], undefined);
  const rejected = await runHttpClient(t, url, { name: 'bad', args: {} });
  assert.notEqual(rejected.code, 0);
  assert.match(rejected.stderr, /x-mcp-header/);
  assert.equal(requests.length, 7, 'must reject before invoking the tool');
});

test('HTTP client propagates JSON-RPC failures and rejects redirects, mismatched IDs and premature EOF', async t => {
  for (const [status, media, body, diagnostic] of [
    [400, 'application/json', JSON.stringify({ jsonrpc: '2.0', id: 1, error: { code: -32020, message: 'Invalid header' } }), /-32020: Invalid header/],
    [404, 'application/json', JSON.stringify({ jsonrpc: '2.0', id: 1, error: { code: -32601, message: 'Unknown' } }), /-32601: Unknown/],
    [307, 'text/html', 'Moved', /HTTP 307/],
    [403, 'application/json', JSON.stringify({ error: 'Forbidden' }), /HTTP 403/],
    [200, 'text/event-stream', 'data: ' + JSON.stringify(envelope('1', identity)) + '\n\n', /Mismatched response id/],
    [200, 'text/event-stream', ': ping\n\n', /ended before a final response/],
  ]) {
    const { url, requests } = await serve(t, (_, res) => {
      res.writeHead(status, { 'content-type': media, location: '/redirect' });
      res.end(body);
    });
    const r = await runHttpClient(t, url);
    assert.notEqual(r.code, 0);
    assert.match(r.stderr, diagnostic);
    assert.equal(requests.length, 1);
  }
});

test('HTTP client timeout closes a stalled response without a cancellation POST', { timeout: 6000 }, async t => {
  let closed;
  const { url, requests } = await serve(t, (_, res) => {
    closed = once(res, 'close');
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    res.write(': waiting\n\n');
  });
  const r = await runHttpClient(t, url, null, ['--timeout-ms', '200']);
  assert.notEqual(r.code, 0);
  assert.match(r.stderr, /timed out/i);
  await closed;
  assert.equal(requests.length, 1);
});

test('discovery retries once with a fresh ID only for a mutually supported revision', async t => {
  for (const [supported, recover, attempts] of [[[version], true, 2], [[version], false, 2], [['2025-11-25'], false, 1]]) {
    const { url, requests } = await serve(t, ({ id }, res) => {
      if (recover && requests.length === 2) {
        res.writeHead(200, { 'content-type': 'application/json' });
        res.end(JSON.stringify(envelope(id, identity)));
        return;
      }
      res.writeHead(400, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        jsonrpc: '2.0', id,
        error: { code: -32022, message: 'Unsupported version', data: { requested: version, supported } },
      }));
    });
    const r = await runHttpClient(t, url);
    assert.equal(r.code === 0, recover, r.stderr);
    if (!recover) assert.match(r.stderr, /-32022/);
    assert.equal(requests.length, attempts);
    assert.equal(new Set(requests.map(req => req.body.id)).size, attempts);
    assert.ok(requests.every(req => req.body.method === 'server/discover'));
  }
});

test('native client and server exchange a structured result over both HTTP response formats', async t => {
  for (const flags of [[], ['--sse']]) {
    const { url } = await startShipHttpServer(t, ['--http', '0', ...flags]);
    const result = await runHttpClient(t, url, { name: 'add', args: { a: 19, b: 23 } });
    assert.equal(result.code, 0, result.stderr);
    const lines = result.stdout.trim().split('\n').map(JSON.parse);
    assert.equal(lines.length, 3);
    assert.deepEqual(lines[2].structuredContent, { sum: 42 });
  }
});
