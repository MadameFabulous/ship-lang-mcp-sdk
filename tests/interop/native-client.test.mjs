import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import Ajv2020 from 'ajv/dist/2020.js';
import { capabilities, info, validate, version } from './harness.mjs';

const officialFixture = fileURLToPath(new URL('./fixtures/official-server.mjs', import.meta.url));
const officialServer = [process.execPath, officialFixture];
const officialInfo = { name: 'official-ts-greeter', version: '1.0.0' };
const options = { timeout: 15000 };

async function collect(stream) {
  let out = '';
  for await (const chunk of stream.setEncoding('utf8')) out += chunk;
  return out;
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

async function runClient(t, serverCmd, call, flags = []) {
  assert.ok(process.env.CLIENT, 'CLIENT env var must point to the Ship client binary');
  const args = call ? ['--call', call.name, JSON.stringify(call.args), ...serverCmd] : serverCmd;
  const proc = spawn(process.env.CLIENT, [...flags, ...args], { stdio: ['ignore', 'pipe', 'pipe'], timeout: 5000 });
  t.after(() => proc.kill('SIGKILL'));
  const stdoutPromise = collect(proc.stdout);
  const stderrPromise = collect(proc.stderr);
  const [[code, signal], stdout, stderr] = await Promise.all([
    once(proc, 'close'),
    stdoutPromise,
    stderrPromise,
  ]);
  return { code, signal, stdout, stderr };
}

async function runOk(t, serverCmd, call) {
  const { code, signal, stdout, stderr } = await runClient(t, serverCmd, call);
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

test('native client discovers and lists tools from official TS server and disconnects cleanly', options, async t => {
  const { discover, listed } = await runOk(t, officialServer);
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
});

test('native client calls greet on official TS server with escaping and handles tool errors', options, async t => {
  for (const name of ['Ship', '', 'Ship ⚓\nNext\t"quoted" \\ 🚀']) {
    const { called } = await runOk(t, officialServer, { name: 'greet', args: { name } });
    assert.notEqual(called.isError, true);
    assert.deepEqual(called.content, [{ type: 'text', text: `Hello, ${name}!` }]);
    assert.deepEqual(called._meta['io.modelcontextprotocol/serverInfo'], officialInfo);
  }

  const { called } = await runOk(t, officialServer, { name: 'greet', args: { name: 42 } });
  assert.equal(called.isError, true);
  assert.ok(called.content[0].text.trim());
});

test('native client reports protocol errors from official TS server on stderr with nonzero exit', options, async t => {
  const { code, signal, stdout, stderr } = await runClient(t, officialServer, { name: 'unknown', args: {} });
  assert.equal(signal, null);
  assert.notEqual(code, 0);
  assert.match(stderr, /-32602/);
  assert.match(stderr, /unknown/i);
  if (stdout) assert.ok(parseLines(stdout).length <= 2);
});

test('native client interoperates with Ship greeter for discover, list, call, structured results and errors', options, async t => {
  const shipServer = [process.env.SERVER];
  const { discover, listed } = await runOk(t, shipServer);
  assert.deepEqual(discover.supportedVersions, [version]);
  assert.deepEqual(discover.capabilities, capabilities);
  assert.deepEqual(discover._meta['io.modelcontextprotocol/serverInfo'], info);
  assert.deepEqual(listed.tools.map(tool => tool.name), ['greet', 'add']);
  assert.equal(listed.tools[0].description, 'Greet someone by name');
  assert.equal(listed.tools[1].description, 'Add two integers');

  for (const name of ['Ship', 'Ship ⚓\nNext\t"quoted" \\ 🚀']) {
    const { called } = await runOk(t, shipServer, { name: 'greet', args: { name } });
    assert.notEqual(called.isError, true);
    assert.deepEqual(called.content, [{ type: 'text', text: `Hello, ${name}!` }]);
  }

  const { called: sum } = await runOk(t, shipServer, { name: 'add', args: { a: 19, b: 23 } });
  assert.notEqual(sum.isError, true);
  assert.deepEqual(sum.structuredContent, { sum: 42 });
  assert.deepEqual(JSON.parse(sum.content[0].text), sum.structuredContent);

  const { called: badArgs } = await runOk(t, shipServer, { name: 'greet', args: { name: 42 } });
  assert.equal(badArgs.isError, true);
  assert.ok(badArgs.content[0].text.trim());

  const err = await runClient(t, shipServer, { name: 'unknown', args: {} });
  assert.equal(err.signal, null);
  assert.notEqual(err.code, 0);
  assert.match(err.stderr, /-32602/);
  assert.match(err.stderr, /unknown/i);
  if (err.stdout) assert.ok(parseLines(err.stdout).length <= 2);
});

const scripted = mode => [process.execPath, fileURLToPath(new URL('./fixtures/scripted-server.mjs', import.meta.url)), mode];
const requests = stderr => stderr.split('\n').filter(line => line.startsWith('{')).map(line => JSON.parse(line));

test('client sends July metadata on every request, follows an empty cursor and reads large frames', async t => {
  const text = '⚓'.repeat(15000);
  const { code, signal, stdout, stderr } = await runClient(t, scripted('pages'), { name: 'echo', args: { text } });
  assert.equal(signal, null);
  assert.equal(code, 0);
  assert.match(stderr, /EOF/);
  const sent = requests(stderr);
  assert.deepEqual(sent.map(req => req.id), [1, 2, 3, 4]);
  for (const [i, type] of ['DiscoverRequest', 'ListToolsRequest', 'ListToolsRequest', 'CallToolRequest'].entries()) {
    validate(type, sent[i]);
    const meta = sent[i].params._meta;
    assert.equal(meta['io.modelcontextprotocol/protocolVersion'], version);
    assert.deepEqual(meta['io.modelcontextprotocol/clientCapabilities'], {});
    assert.equal(meta['io.modelcontextprotocol/clientInfo'].name, 'ship-mcp-client');
  }
  assert.ok(!('cursor' in sent[1].params));
  assert.equal(sent[2].params.cursor, '');
  const results = parseLines(stdout);
  assert.equal(results.length, 4);
  assert.equal(results[3].content[0].text, text);
});

test('a server without tools receives only discovery', async t => {
  const { code, stderr, stdout } = await runClient(t, scripted('no-tools'));
  assert.equal(code, 0);
  assert.deepEqual(requests(stderr).map(r => r.method), ['server/discover']);
  assert.equal(parseLines(stdout).length, 1);
});

test('client rejects an incomplete frame, mismatched ID, wrong version and repeating cursor', async t => {
  for (const [mode, error] of [['truncated', /closed stdout/], ['mismatch', /[Mm]ismatched/],
    ['wrong-version', /2026-07-28/], ['loop', /[Rr]epeated cursor/]]) {
    const { code, signal, stderr } = await runClient(t, scripted(mode));
    assert.equal(signal, null);
    assert.equal(code, 1);
    assert.match(stderr, error);
    assert.equal(requests(stderr).length, mode === 'loop' ? 3 : 1);
  }
});

test('a stalled partial reply triggers correlated cancellation followed by stdin EOF', async t => {
  const { code, signal, stdout, stderr } = await runClient(t, scripted('stall'), null, ['--timeout-ms', '500']);
  assert.equal(signal, null);
  assert.equal(code, 1);
  assert.equal(stdout, '');
  assert.match(stderr, /EOF\nMCP request timed out/);
  const [request, cancel] = requests(stderr);
  validate('CancelledNotification', cancel);
  assert.equal(cancel.params.requestId, request.id);
});

test('client reaps a server that ignores both EOF and SIGTERM', async t => {
  const { code, signal, stderr } = await runClient(t, scripted('stubborn'));
  assert.equal(signal, null);
  assert.equal(code, 0);
  assert.match(stderr, /EOF\nTERM/);
  assert.doesNotMatch(stderr, /fallback/);
  const pid = Number(stderr.match(/PID (\d+)/)[1]);
  assert.throws(() => process.kill(pid, 0), { code: 'ESRCH' });
});
