import assert from 'node:assert/strict';
import test from 'node:test';
import Ajv2020 from 'ajv/dist/2020.js';
import { cancel, capabilities, info, meta, request, session, validate, version } from './harness.mjs';

const methods = {
  'server/discover': ['DiscoverRequest', 'DiscoverResultResponse'],
  'tools/list': ['ListToolsRequest', 'ListToolsResultResponse'],
  'tools/call': ['CallToolRequest', 'CallToolResultResponse'],
};
const errors = {
  '-32700': 'ParseError',
  '-32600': 'InvalidRequestError',
  '-32601': 'MethodNotFoundError',
  '-32602': 'InvalidParamsError',
};

async function success(s, msg) {
  const [input, output] = methods[msg.method];
  validate(input, msg);
  const { result } = await s.exchange(msg, output);
  assert.equal(result.resultType, 'complete');
  assert.deepEqual(result._meta['io.modelcontextprotocol/serverInfo'], info);
  if (msg.method !== 'tools/call') {
    assert.equal(result.ttlMs, 0);
    assert.equal(result.cacheScope, 'private');
  }
  return result;
}

async function reject(s, msg, code, id = msg?.id) {
  if (typeof msg === 'string') s.write(msg + '\n');
  else s.send(msg);
  const { error } = await s.read(id, 'JSONRPCErrorResponse');
  validate(errors[code], error);
  assert.equal(error.code, code);
  return error;
}

test('list and call work on a fresh transport without discovery', async t => {
  const s = session(t);
  const result = await success(s, request(0, 'tools/call', { name: 'greet', arguments: { name: 'Ship' } }));
  assert.deepEqual(result.content, [{ type: 'text', text: 'Hello, Ship!' }]);
  const { tools } = await success(s, request('0', 'tools/list'));
  assert.deepEqual(tools.map(tool => tool.name), ['greet', 'add']);
  await s.close();
});

test('discovery and deterministic listing match the advertised argument schemas', async t => {
  const s = session(t);
  const discovery = await success(s, request(1, 'server/discover'));
  assert.deepEqual(discovery.supportedVersions, [version]);
  assert.deepEqual(discovery.capabilities, capabilities);
  const { tools } = await success(s, request(2, 'tools/list'));
  assert.deepEqual((await success(s, request(3, 'tools/list'))).tools, tools);
  const ajv = new Ajv2020();
  const greet = ajv.compile(tools[0].inputSchema);
  const add = ajv.compile(tools[1].inputSchema);
  assert.ok(greet({ name: 'Ship' }) && !greet({}) && !greet({ name: 0 }));
  assert.ok(add({ a: 1, b: 2 }) && !add({ a: 1 }) && !add({ a: 1, b: 0.5 }));
  await reject(s, request(4, 'tools/list', { cursor: '' }), -32602);
  await s.close();
});

test('malformed frames omit unknown IDs and the next call succeeds', async t => {
  const s = session(t);
  await reject(s, '{bad', -32700);
  for (const msg of [[request(1, 'tools/list')], '"scalar"', 42, [], null]) {
    await reject(s, msg, -32600);
  }
  for (const id of [null, 1.5, true, [], {}]) {
    await reject(s, JSON.stringify(request(id, 'server/discover')), -32600);
  }
  for (const invalid of [{ jsonrpc: undefined }, { jsonrpc: '1.0' }, { method: undefined }]) {
    await reject(s, { ...request(2, 'tools/list'), ...invalid }, -32600);
  }
  await success(s, request('recovered', 'server/discover'));
  await s.close();
});

test('metadata is required even after successful discovery', async t => {
  const s = session(t);
  for (const params of [undefined, {}, { _meta: {} }, { _meta: null },
    { _meta: { 'io.modelcontextprotocol/protocolVersion': version } },
    { _meta: { 'io.modelcontextprotocol/clientCapabilities': {} } },
    { _meta: { ...meta, 'io.modelcontextprotocol/clientCapabilities': [] } },
    { _meta: { ...meta, 'io.modelcontextprotocol/protocolVersion': 123 } }]) {
    await reject(s, { ...request(1, 'tools/list'), params }, -32602);
  }
  await success(s, request(2, 'server/discover'));
  await reject(s, { ...request(3, 'tools/list'), params: {} }, -32602);
  await s.close();
});

test('legacy initialize, unsupported versions and unadvertised methods are distinct', async t => {
  const s = session(t);
  for (const method of ['tools/call', 'server/discover']) {
    const requested = '2025-11-25';
    const msg = request('v', method, { _meta: { ...meta, 'io.modelcontextprotocol/protocolVersion': requested } });
    const { error } = await s.exchange(msg, 'UnsupportedProtocolVersionError');
    assert.deepEqual(error.data, { requested, supported: [version] });
  }
  for (const params of [{ protocolVersion: '2025-11-25' }, { _meta: meta }]) {
    const error = await reject(s, { ...request(1, 'initialize'), params }, -32601);
    assert.ok(error.message.includes(version));
  }
  await reject(s, request(2, 'unknown/method'), -32601);
  await s.close();
});

test('tool failures return a completed result, malformed calls return protocol errors', async t => {
  const s = session(t);
  for (const params of [{}, { name: 123 }, { name: 'unknown' }, { name: 'greet', arguments: null },
    { name: 'greet', arguments: 'Ship' }, { name: 'add', arguments: [1, 2] }]) {
    await reject(s, request('bad-call', 'tools/call', params), -32602);
  }
  for (const [name, args] of [['greet', undefined], ['greet', {}], ['greet', { name: 42 }],
    ['add', { a: 1 }], ['add', { a: '1', b: 2 }], ['add', { a: 1.5, b: 2 }]]) {
    const result = await success(s, request('bad-args', 'tools/call', { name, arguments: args }));
    assert.equal(result.isError, true);
    assert.ok(result.content[0].text.trim());
  }
  await s.close();
});

test('a continuation cannot be mistaken for a new tool invocation', async t => {
  const s = session(t);
  const call = { name: 'greet', arguments: { name: 'Ship' } };
  for (const params of [{ requestState: 'opaque' }, { inputResponses: {} }, { requestState: null }]) {
    const error = await reject(s, request(1, 'tools/call', { ...call, ...params }), -32602);
    assert.match(error.message, /requestState|inputResponses/);
  }
  await success(s, request(2, 'tools/call', call));
  await s.close();
});

test('a handler can report overflow without ending the session', async t => {
  const s = session(t);
  const add = (id, a, b) => request(id, 'tools/call', { name: 'add', arguments: { a, b } });
  // Each operand is exactly representable as a JS number and fits a signed Ship Int.
  const overflow = await success(s, add(1, 5e18, 5e18));
  assert.equal(overflow.isError, true);
  assert.match(overflow.content[0].text, /range/);
  assert.deepEqual((await success(s, add(2, 1, 2))).structuredContent, { sum: 3 });
  await s.close();
});

test('notifications never generate replies', async t => {
  const s = session(t);
  await success(s, request(1, 'tools/list'));
  s.send(cancel(1));
  s.send({ jsonrpc: '2.0', method: 'notifications/initialized' });
  s.send({ jsonrpc: '2.0', method: 'notifications/unknown', params: {} });
  await success(s, request(2, 'tools/list'));
  s.send(cancel(2));
  await s.close();
});

test('escaping, integer IDs and structured results survive framing', async t => {
  const s = session(t);
  for (const name of ['', 'Ship ⚓\nNext\t"quoted" \\ 🚀']) {
    const result = await success(s, request('1', 'tools/call', { name: 'greet', arguments: { name } }));
    assert.deepEqual(result.content, [{ type: 'text', text: `Hello, ${name}!` }]);
  }
  for (const [a, b] of [[19, 23], [-12, 0], [2147483647, 1]]) {
    const result = await success(s, request(1, 'tools/call', { name: 'add', arguments: { a, b } }));
    assert.deepEqual(result.structuredContent, { sum: a + b });
    assert.deepEqual(JSON.parse(result.content[0].text), result.structuredContent);
  }
  await s.close();
});

test('idle EOF produces no output', async t => {
  await session(t).close();
});
