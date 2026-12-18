import assert from 'node:assert/strict';
import { startShipHttpServer, runHttpClient } from './http-harness.mjs';
import test from 'node:test';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import Ajv2020 from 'ajv/dist/2020.js';
import {
  Client,
  StreamableHTTPClientTransport,
  UnsupportedProtocolVersionError,
} from '@modelcontextprotocol/client';
import { officialInfo, startOfficialHttpServer } from './fixtures/official-http-server.mjs';
import { capabilities, info, validate, version } from './harness.mjs';

const options = { timeout: 15000 };
const rpcOptions = { timeout: 5000 };

const mediaType = header => (header ?? '').split(';', 1)[0].trim().toLowerCase();
const acceptTypes = header =>
  (header ?? '').split(',').map(part => part.split(';', 1)[0].trim().toLowerCase());

function createHttpClient(t, url, { pin, mode, fetch: customFetch } = {}) {
  const versionNegotiation = pin
    ? { mode: { pin } }
    : mode
      ? { mode }
      : undefined;
  const client = new Client(
    { name: 'ship-interop', version: '1' },
    versionNegotiation ? { versionNegotiation } : {},
  );
  const transport = new StreamableHTTPClientTransport(
    new URL(url),
    customFetch ? { fetch: customFetch } : undefined,
  );
  t.after(() => client.close());
  return { client, connect: () => client.connect(transport, rpcOptions) };
}

function parseLines(stdout) {
  assert.ok(stdout.endsWith('\n'), 'Expected newline-terminated JSON lines on stdout');
  return stdout.slice(0, -1).split('\n').map(line => {
    const value = JSON.parse(line);
    assert.equal(value.jsonrpc, undefined, 'Expected raw MCP result, not JSON-RPC envelope');
    assert.equal(value.result, undefined, 'Expected unwrapped MCP result');
    return value;
  });
}

async function runHttpOk(t, url, call) {
  const { code, signal, stdout, stderr } = await runHttpClient(t, url, call);
  assert.equal(signal, null);
  assert.equal(code, 0, `Expected exit 0, got ${code}: ${stderr}`);
  assert.equal(stderr, '');
  const lines = parseLines(stdout);
  assert.equal(lines.length, call ? 3 : 2);
  const [discover, listed, called] = lines;
  validate('DiscoverResult', discover);
  validate('ListToolsResult', listed);
  assert.equal(discover.resultType, 'complete');
  assert.equal(listed.resultType, 'complete');
  if (call) {
    validate('CallToolResult', called);
    assert.equal(called.resultType, 'complete');
  }
  return { discover, listed, called };
}

for (const [label, serverArgs, expectedMediaType] of [
  ['JSON', ['--http', '0'], 'application/json'],
  ['SSE', ['--http', '0', '--sse'], 'text/event-stream'],
]) {
  test(`official TS client discovers, lists, calls and reports tool failures over HTTP (${label})`, options, async t => {
    const { url } = await startShipHttpServer(t, serverArgs);
    const observed = [];
    const spyFetch = async (input, init) => {
      const response = await fetch(input, init);
      const reqHeaders = new Headers(init?.headers);
      observed.push({
        method: reqHeaders.get('mcp-method'),
        status: response.status,
        mediaType: mediaType(response.headers.get('content-type')),
      });
      return response;
    };

    const { client, connect } = createHttpClient(t, url, { pin: version, fetch: spyFetch });
    try {
      await connect();
      assert.equal(client.getProtocolEra(), 'modern');
      assert.equal(client.getNegotiatedProtocolVersion(), version);
      assert.deepEqual(client.getServerVersion(), info);
      assert.deepEqual(client.getServerCapabilities(), capabilities);
      assert.deepEqual(client.getDiscoverResult().supportedVersions, [version]);

      const listed = await client.listTools(undefined, rpcOptions);
      assert.deepEqual(listed.tools.map(tool => tool.name), ['greet', 'add']);

      const call = (name, args) => client.callTool({ name, arguments: args }, rpcOptions);
      for (const name of ['Ship', 'Ship ⚓\nNext\t"quoted" \\ slash']) {
        const result = await call('greet', { name });
        assert.deepEqual(result.content, [{ type: 'text', text: `Hello, ${name}!` }]);
      }
      const sum = await call('add', { a: 19, b: 23 });
      assert.deepEqual(sum.structuredContent, { sum: 42 });
      assert.deepEqual(JSON.parse(sum.content[0].text), sum.structuredContent);

      assert.equal((await call('greet', { name: 42 })).isError, true);
      assert.equal((await call('add', { a: '19', b: 23 })).isError, true);
      await assert.rejects(call('unknown', {}), { code: -32602 });
    } finally {
      await client.close();
    }

    const okResponses = observed.filter(entry => entry.status === 200);
    assert.ok(okResponses.length >= 6, `Expected at least 6 HTTP 200 exchanges, saw ${okResponses.length}`);
    assert.ok(
      okResponses.some(entry => entry.method === 'server/discover'),
      `Expected HTTP 200 server/discover exchange, got ${JSON.stringify(okResponses)}`,
    );
    assert.ok(
      okResponses.some(entry => entry.method === 'tools/list'),
      `Expected HTTP 200 tools/list exchange, got ${JSON.stringify(okResponses)}`,
    );
    assert.ok(
      okResponses.filter(entry => entry.method === 'tools/call').length >= 4,
      `Expected at least 4 HTTP 200 tools/call exchanges, got ${JSON.stringify(okResponses)}`,
    );
    assert.ok(
      okResponses.every(entry => entry.mediaType === expectedMediaType),
      `Expected ${expectedMediaType} responses for ${label} mode across server/discover, tools/list, and tools/call, got ${JSON.stringify(okResponses)}`,
    );
  });
}

test('official TS client HTTP auto negotiation succeeds and unsupported modern pin fails with version data', options, async t => {
  const { url } = await startShipHttpServer(t, ['--http', '0']);

  const auto = createHttpClient(t, url, { mode: 'auto' });
  try {
    await auto.connect();
    assert.equal(auto.client.getProtocolEra(), 'modern');
    assert.equal(auto.client.getNegotiatedProtocolVersion(), version);
  } finally {
    await auto.client.close();
  }

  const badPin = createHttpClient(t, url, { pin: '2099-01-01' });
  try {
    await assert.rejects(badPin.connect, err => {
      assert.ok(err instanceof UnsupportedProtocolVersionError);
      assert.equal(err.code, -32022);
      assert.deepEqual(err.data, { requested: '2099-01-01', supported: [version] });
      return true;
    });
  } finally {
    await badPin.client.close();
  }
});

for (const responseMode of ['json', 'sse']) {
  const expectedMediaType = responseMode === 'sse' ? 'text/event-stream' : 'application/json';

  test(`native client interoperates with official TS HTTP server (${responseMode.toUpperCase()})`, options, async t => {
    const server = await startOfficialHttpServer({ responseMode });
    t.after(() => server.close());

    const { discover, listed } = await runHttpOk(t, server.url);
    assert.ok(discover.supportedVersions.includes(version));
    assert.deepEqual(discover._meta['io.modelcontextprotocol/serverInfo'], officialInfo);
    assert.equal(typeof discover.capabilities.tools, 'object');
    assert.notEqual(discover.capabilities.tools, null);

    assert.deepEqual(listed._meta['io.modelcontextprotocol/serverInfo'], officialInfo);
    assert.deepEqual(listed.tools.map(tool => tool.name), ['greet']);
    const [greet] = listed.tools;
    assert.equal(greet.description, 'Greet someone by name');
    const validateGreet = new Ajv2020().compile(greet.inputSchema);
    assert.ok(validateGreet({ name: 'Ship' }) && !validateGreet({}) && !validateGreet({ name: 42 }));

    for (const name of ['Ship', '', 'Ship ⚓\nNext\t"quoted" \\ 🚀']) {
      const { called } = await runHttpOk(t, server.url, { name: 'greet', args: { name } });
      assert.notEqual(called.isError, true);
      assert.deepEqual(called.content, [{ type: 'text', text: `Hello, ${name}!` }]);
      assert.deepEqual(called._meta['io.modelcontextprotocol/serverInfo'], officialInfo);
    }

    const { called: badArgs } = await runHttpOk(t, server.url, { name: 'greet', args: { name: 42 } });
    assert.equal(badArgs.isError, true);
    assert.ok(badArgs.content[0].text.trim());

    const err = await runHttpClient(t, server.url, { name: 'unknown', args: {} });
    assert.equal(err.signal, null);
    assert.notEqual(err.code, 0);
    assert.match(err.stderr, /-32602/);
    assert.match(err.stderr, /unknown/i);
    if (err.stdout) assert.ok(parseLines(err.stdout).length <= 2);

    assert.ok(server.seen.length >= 14, `Expected HTTP POST exchanges on TS server, saw ${server.seen.length}`);
    for (const exchange of server.seen) {
      assert.equal(exchange.method, 'POST');
      assert.equal(exchange.headers['mcp-protocol-version'], version);
      assert.ok(exchange.headers['mcp-method'], 'Expected Mcp-Method header');
      const accepted = acceptTypes(exchange.headers.accept);
      assert.ok(
        accepted.includes('application/json') && accepted.includes('text/event-stream'),
        `Expected Accept to include application/json and text/event-stream, got ${exchange.headers.accept}`,
      );
      if (exchange.headers['mcp-method'] === 'tools/call') {
        assert.ok(exchange.headers['mcp-name'], 'Expected Mcp-Name header on tools/call');
      }
      if (exchange.status === 200) {
        assert.equal(mediaType(exchange.contentType), expectedMediaType);
      }
    }
  });
}

test('Ship client receives live list changes from the official HTTP server and disconnects at --count', options, async t => {
  const server = await startOfficialHttpServer();
  t.after(() => server.close());
  const proc = spawn(process.env.CLIENT, [
    '--listen', '{"toolsListChanged":true}', '--count', '3', '--http', server.url,
  ], { stdio: ['ignore', 'pipe', 'inherit'], timeout: 5000 });
  const exit = once(proc, 'close');
  t.after(() => proc.kill('SIGKILL'));
  const lines = createInterface({ input: proc.stdout })[Symbol.asyncIterator]();
  const receive = async schema => {
    const { done, value } = await lines.next();
    assert.equal(done, false, 'Unexpected EOF before ' + schema);
    const message = JSON.parse(value);
    validate(schema, message);
    return message;
  };
  await receive('DiscoverResult');
  const ack = await receive('SubscriptionsAcknowledgedNotification');
  assert.deepEqual(ack.params.notifications, { toolsListChanged: true });
  server.notify.resourcesChanged();
  for (let i = 0; i < 2; i++) {
    server.notify.toolsChanged();
    const update = await receive('ToolListChangedNotification');
    assert.deepEqual(update.params._meta, ack.params._meta);
  }
  assert.deepEqual(await exit, [0, null]);
  assert.equal((await lines.next()).done, true);
});
