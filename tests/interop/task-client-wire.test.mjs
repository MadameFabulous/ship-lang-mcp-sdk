import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { text } from 'node:stream/consumers';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { parseLines, validate, version } from './harness.mjs';
import { TASK_EXTENSION, validateTask } from './task-harness.mjs';

const FIXTURE = fileURLToPath(new URL('./fixtures/task-scripted.mjs', import.meta.url));
const CLIENT_CAPS_KEY = 'io.modelcontextprotocol/clientCapabilities';
const PROTO_VER_KEY = 'io.modelcontextprotocol/protocolVersion';
const CLIENT_INFO_KEY = 'io.modelcontextprotocol/clientInfo';
const NOW = '2026-07-28T12:00:00Z';
const OPTS = { timeout: 25000 };

const encodeHeader = value => '=?base64?' + Buffer.from(value).toString('base64') + '?=';
const acceptTypes = h => (h ?? '').split(',').map(p => p.split(';', 1)[0].trim().toLowerCase());

function taskFields(taskId, status, extra = {}) {
  return {
    taskId,
    status,
    createdAt: NOW,
    lastUpdatedAt: NOW,
    ttlMs: 60000,
    ...extra,
  };
}

function createTaskResult(taskId, status = 'working', extra = {}) {
  return { resultType: 'task', ...taskFields(taskId, status, extra) };
}

function getTaskResult(taskId, status, extra = {}) {
  return { resultType: 'complete', ...taskFields(taskId, status, extra) };
}

function toolResult(textValue, extra = {}) {
  return {
    resultType: 'complete',
    content: [{ type: 'text', text: textValue }],
    isError: false,
    ...extra,
  };
}

const formRequest = (message, field = 'ok') => ({
  method: 'elicitation/create',
  params: {
    mode: 'form',
    message,
    requestedSchema: {
      type: 'object',
      properties: { [field]: { type: 'string' } },
      required: [field],
    },
  },
});

const sampleRequest = (promptText, extraParams = {}) => ({
  method: 'sampling/createMessage',
  params: {
    messages: [{ role: 'user', content: { type: 'text', text: promptText } }],
    maxTokens: 32,
    ...extraParams,
  },
});

const sampleAnswer = (s = 'sampled') => ({
  model: 'local',
  role: 'assistant',
  content: { type: 'text', text: s },
  stopReason: 'endTurn',
});

function makeLogFile(t) {
  const dir = mkdtempSync(join(tmpdir(), 'ship-task-wire-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return join(dir, 'requests.ndjson');
}

function readLog(logPath) {
  if (!existsSync(logPath)) return [];
  const raw = readFileSync(logPath, 'utf8').trim();
  if (!raw) return [];
  return raw.split('\n').map(line => JSON.parse(line));
}

async function startTaskHttp(t, scenario) {
  const logPath = makeLogFile(t);
  const proc = spawn(
    process.execPath,
    [FIXTURE, '--http', '--log', logPath, '--scenario', JSON.stringify(scenario)],
    { stdio: ['ignore', 'pipe', 'inherit'] },
  );
  const closed = once(proc, 'close');
  const close = async () => {
    if (proc.exitCode !== null || proc.signalCode !== null) return;
    proc.kill('SIGTERM');
    const killer = setTimeout(() => proc.kill('SIGKILL'), 1000);
    try { await closed; } finally { clearTimeout(killer); }
  };
  t.after(close);
  const rl = createInterface({ input: proc.stdout });
  let url;
  try {
    [url] = await Promise.race([
      once(rl, 'line', { signal: AbortSignal.timeout(5000) }),
      closed.then(([code]) => { throw new Error(`task-scripted HTTP exited early with code ${code}`); }),
    ]);
  } finally {
    rl.close();
    proc.stdout.resume();
  }
  assert.match(url, /^http:\/\/127\.0\.0\.1:[1-9]\d*\/mcp$/);
  return { url, logPath, readLog: () => readLog(logPath), close };
}

async function withTaskHttp(t, scenario, fn) {
  const srv = await startTaskHttp(t, scenario);
  try {
    return await fn(srv);
  } finally {
    await srv.close();
  }
}

async function withRawTaskHttp(t, onTaskRequest, fn) {
  const server = createServer((req, res) => {
    void (async () => {
      const msg = JSON.parse(await text(req));
      if (msg.method === 'server/discover') {
        res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({
          jsonrpc: '2.0',
          id: msg.id,
          result: {
            resultType: 'complete',
            ttlMs: 0,
            cacheScope: 'private',
            supportedVersions: [version],
            capabilities: { tools: {}, extensions: { [TASK_EXTENSION]: {} } },
            _meta: { 'io.modelcontextprotocol/serverInfo': { name: 'raw-task-wire', version: '1.0.0' } },
          },
        }));
        return;
      }
      onTaskRequest(msg, res);
    })();
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const close = () => {
    server.close();
    server.closeAllConnections();
  };
  t.after(close);
  try {
    return await fn(`http://127.0.0.1:${server.address().port}/mcp`);
  } finally {
    close();
  }
}

function stdioTarget(t, scenario) {
  const logPath = makeLogFile(t);
  return {
    targetArgs: [process.execPath, FIXTURE, '--stdio', '--log', logPath, '--scenario', JSON.stringify(scenario)],
    logPath,
    readLog: () => readLog(logPath),
  };
}

async function runCli(t, args, { timeout = 15000 } = {}) {
  assert.ok(process.env.CLIENT, 'CLIENT env var must point to mcp-client binary');
  const proc = spawn(process.env.CLIENT, args, { stdio: ['ignore', 'pipe', 'pipe'], timeout });
  t.after(() => proc.kill('SIGKILL'));
  const [[code, signal], stdout, stderr] = await Promise.all([
    once(proc, 'close'),
    text(proc.stdout),
    text(proc.stderr),
  ]);
  assert.equal(signal, null, `Client terminated by signal ${signal}`);
  return { code, stdout, stderr };
}

async function runInteractiveCli(t, args, respond, { timeout = 15000 } = {}) {
  assert.ok(process.env.CLIENT, 'CLIENT env var must point to mcp-client binary');
  const proc = spawn(process.env.CLIENT, args, { stdio: ['pipe', 'pipe', 'pipe'], timeout });
  proc.stdin.on('error', () => {});
  t.after(() => proc.kill('SIGKILL'));

  const prompts = [];
  const diagnostics = [];
  const rawStderr = [];

  const readErr = (async () => {
    for await (const line of createInterface({ input: proc.stderr })) {
      rawStderr.push(line);
      let msg;
      try { msg = JSON.parse(line); } catch {}
      if (msg && typeof msg === 'object' && !Array.isArray(msg) && typeof msg.key === 'string' && typeof msg.method === 'string') {
        assert.ok(typeof msg.server === 'string' && msg.server.length > 0, 'Expected non-empty server label in prompt');
        assert.ok(msg.params && typeof msg.params === 'object' && !Array.isArray(msg.params), 'Expected params object in prompt');
        prompts.push(msg);
        const reply = respond?.(msg, prompts.length - 1);
        if (reply === null) proc.stdin.end();
        else if (typeof reply === 'string') proc.stdin.write(reply + '\n');
        else if (reply !== undefined) proc.stdin.write(JSON.stringify(reply) + '\n');
      } else if (line) {
        diagnostics.push(line);
      }
    }
  })();

  const [[code, signal], stdout] = await Promise.all([once(proc, 'close'), text(proc.stdout), readErr]);
  assert.equal(signal, null, `Client terminated by signal ${signal}`);
  return { code, stdout, stderr: rawStderr.join('\n'), prompts, diagnostics };
}

function toRpcFrame(entry) {
  return { jsonrpc: '2.0', id: entry.id, method: entry.method, params: entry.params };
}

function assertHasTaskCap(entry, label = entry.method) {
  const meta = entry.params?._meta;
  assert.equal(meta?.[PROTO_VER_KEY], version, `${label}: protocolVersion`);
  assert.equal(meta?.[CLIENT_INFO_KEY]?.name, 'ship-mcp-client', `${label}: clientInfo.name`);
  assert.deepEqual(
    meta?.[CLIENT_CAPS_KEY]?.extensions?.[TASK_EXTENSION],
    {},
    `${label}: expected clientCapabilities.extensions["${TASK_EXTENSION}"] to be {}`,
  );
}

function assertNoTaskCap(entry, label = entry.method) {
  const meta = entry.params?._meta;
  assert.equal(meta?.[PROTO_VER_KEY], version, `${label}: protocolVersion`);
  assert.equal(
    meta?.[CLIENT_CAPS_KEY]?.extensions?.[TASK_EXTENSION],
    undefined,
    `${label}: tasks extension capability must be absent`,
  );
}

function assertFreshIds(entries, label = 'session') {
  const reqs = entries.filter(e => e.id !== undefined);
  assert.ok(reqs.length > 0, `${label}: expected at least one JSON-RPC request`);
  const ids = reqs.map(e => e.id);
  for (const id of ids) {
    assert.ok(typeof id === 'number' || typeof id === 'string', `${label}: invalid JSON-RPC id ${JSON.stringify(id)}`);
  }
  assert.equal(new Set(ids).size, ids.length, `${label}: JSON-RPC IDs must be fresh/unique, got ${JSON.stringify(ids)}`);
}

function assertNoCancelNotifications(entries, label = 'session') {
  const cancelled = entries.filter(e => e.method === 'notifications/cancelled');
  assert.equal(cancelled.length, 0, `${label}: must never send notifications/cancelled for task operations`);
}

function assertHttpHeaders(entry, expectedMethod, expectedName) {
  assert.equal(entry.httpMethod, 'POST', `${expectedMethod}: HTTP method`);
  assert.equal(entry.headers['mcp-protocol-version'], version, `${expectedMethod}: Mcp-Protocol-Version`);
  assert.equal(entry.headers['mcp-method'], expectedMethod, `${expectedMethod}: Mcp-Method`);
  const accepted = acceptTypes(entry.headers.accept);
  assert.ok(
    accepted.includes('application/json') && accepted.includes('text/event-stream'),
    `${expectedMethod}: Accept must include application/json and text/event-stream`,
  );
  if (expectedName === undefined) {
    assert.equal(entry.headers['mcp-name'], undefined, `${expectedMethod}: Mcp-Name must be absent`);
  } else {
    assert.equal(entry.headers['mcp-name'], expectedName, `${expectedMethod}: Mcp-Name mismatch`);
  }
}

test('HTTP wire rules: task capabilities, routing headers, fresh IDs, all verbs, SSE, and plain --call', OPTS, async t => {
  // 1. --task call (working -> completed) over HTTP JSON
  {
    const taskId = 'task-http-call-1';
    const toolName = 'deploy ⚓';
    const srv = await startTaskHttp(t, {
      tools: [{ name: toolName, inputSchema: { type: 'object' } }],
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
        'tasks/get': [
          { result: getTaskResult(taskId, 'working', { pollIntervalMs: 50 }) },
          { result: getTaskResult(taskId, 'completed', { result: toolResult('deployed-ok') }) },
        ],
      },
    });

    const r = await runCli(t, ['--task', 'call', toolName, '{"env":"prod"}', '--http', srv.url]);
    assert.equal(r.code, 0, `stderr: ${r.stderr}`);
    assert.equal(r.stderr, '');
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 3, 'Expected discover, CreateTaskResult, final GetTaskResult');
    validate('DiscoverResult', lines[0]);
    validateTask('CreateTaskResult', lines[1]);
    validateTask('GetTaskResult', lines[2]);
    validate('CallToolResult', lines[2].result);
    assert.equal(lines[1].taskId, taskId);
    assert.equal(lines[2].status, 'completed');
    assert.equal(lines[2].result.content[0].text, 'deployed-ok');

    const log = srv.readLog();
    const methods = log.map(e => e.method);
    assert.deepEqual(
      methods.filter(m => m !== 'tools/list'),
      ['server/discover', 'tools/call', 'tasks/get', 'tasks/get'],
      `Unexpected method sequence: ${JSON.stringify(methods)}`,
    );
    assertFreshIds(log, 'http --task call');
    assertNoCancelNotifications(log, 'http --task call');

    const discoverReq = log.find(e => e.method === 'server/discover');
    validate('DiscoverRequest', toRpcFrame(discoverReq));
    assertNoTaskCap(discoverReq, 'discover');
    assertHttpHeaders(discoverReq, 'server/discover', undefined);

    for (const listReq of log.filter(e => e.method === 'tools/list')) {
      validate('ListToolsRequest', toRpcFrame(listReq));
      assertNoTaskCap(listReq, 'tools/list');
      assertHttpHeaders(listReq, 'tools/list', undefined);
    }

    const callReq = log.find(e => e.method === 'tools/call');
    validate('CallToolRequest', toRpcFrame(callReq));
    assertHasTaskCap(callReq, 'tools/call');
    assertHttpHeaders(callReq, 'tools/call', encodeHeader(toolName));
    assert.equal(callReq.params.name, toolName);
    assert.deepEqual(callReq.params.arguments, { env: 'prod' });

    for (const getReq of log.filter(e => e.method === 'tasks/get')) {
      validateTask('GetTaskRequest', toRpcFrame(getReq));
      assertHasTaskCap(getReq, 'tasks/get');
      assertHttpHeaders(getReq, 'tasks/get', taskId);
      assert.equal(getReq.params.taskId, taskId);
    }
  }

  // 2. --task start (creates only, does not poll)
  {
    const taskId = 'task-http-start-1';
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
        'tasks/get': [{ error: { code: -32603, message: 'start must not poll' } }],
      },
    });
    const r = await runCli(t, ['--task', 'start', 'work', '{"n":7}', '--http', srv.url]);
    assert.equal(r.code, 0, r.stderr);
    assert.equal(r.stderr, '');
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 2);
    validate('DiscoverResult', lines[0]);
    validateTask('CreateTaskResult', lines[1]);
    assert.equal(lines[1].taskId, taskId);

    const log = srv.readLog();
    assert.deepEqual(log.map(e => e.method).filter(m => m !== 'tools/list'), ['server/discover', 'tools/call']);
    assertFreshIds(log, 'http --task start');
    assertNoTaskCap(log.find(e => e.method === 'server/discover'));
    for (const listReq of log.filter(e => e.method === 'tools/list')) {
      assertNoTaskCap(listReq, 'start tools/list');
    }
    const callReq = log.find(e => e.method === 'tools/call');
    assertHasTaskCap(callReq);
    assertHttpHeaders(callReq, 'tools/call', 'work');
  }

  // 3. --task get (single fetch even when working)
  {
    const taskId = 'task-http-get-1';
    const srv = await startTaskHttp(t, {
      replies: {
        'tasks/get': [{ result: getTaskResult(taskId, 'working', { pollIntervalMs: 100 }) }],
      },
    });
    const r = await runCli(t, ['--task', 'get', taskId, '--http', srv.url]);
    assert.equal(r.code, 0, r.stderr);
    assert.equal(r.stderr, '');
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 2);
    validateTask('GetTaskResult', lines[1]);
    assert.equal(lines[1].status, 'working');

    const log = srv.readLog();
    assert.deepEqual(log.map(e => e.method), ['server/discover', 'tasks/get']);
    assertFreshIds(log, 'http --task get');
    assertNoTaskCap(log[0]);
    assertHasTaskCap(log[1]);
    validateTask('GetTaskRequest', toRpcFrame(log[1]));
    assertHttpHeaders(log[1], 'tasks/get', taskId);
  }

  // 4. --task wait (polls existing task until completed)
  {
    const taskId = 'task-http-wait-1';
    const srv = await startTaskHttp(t, {
      replies: {
        'tasks/get': [
          { result: getTaskResult(taskId, 'working', { pollIntervalMs: 50 }) },
          { result: getTaskResult(taskId, 'completed', { result: toolResult('waited-ok') }) },
        ],
      },
    });
    const r = await runCli(t, ['--task', 'wait', taskId, '--http', srv.url]);
    assert.equal(r.code, 0, r.stderr);
    assert.equal(r.stderr, '');
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 2);
    validateTask('GetTaskResult', lines[1]);
    assert.equal(lines[1].status, 'completed');
    assert.equal(lines[1].result.content[0].text, 'waited-ok');

    const log = srv.readLog();
    assert.deepEqual(log.map(e => e.method), ['server/discover', 'tasks/get', 'tasks/get']);
    assertFreshIds(log, 'http --task wait');
    assertNoTaskCap(log[0]);
    for (const req of log.slice(1)) {
      assertHasTaskCap(req);
      assertHttpHeaders(req, 'tasks/get', taskId);
    }
  }

  // 5. --task update and --task cancel (headers, schema, never notifications/cancelled)
  {
    const taskId = 'task-http-mut-1';
    const srv = await startTaskHttp(t, {
      replies: {
        'tasks/update': [{ result: { resultType: 'complete' } }],
        'tasks/cancel': [{ result: { resultType: 'complete' } }],
      },
    });

    const responsesObj = { k1: { action: 'accept', content: { ok: 'yes' } } };
    const u = await runCli(t, ['--task', 'update', taskId, JSON.stringify(responsesObj), '--http', srv.url]);
    assert.equal(u.code, 0, u.stderr);
    assert.equal(u.stderr, '');
    const uLines = parseLines(u.stdout);
    assert.equal(uLines.length, 2);
    validateTask('UpdateTaskResult', uLines[1]);

    const c = await runCli(t, ['--task', 'cancel', taskId, '--http', srv.url]);
    assert.equal(c.code, 0, c.stderr);
    assert.equal(c.stderr, '');
    const cLines = parseLines(c.stdout);
    assert.equal(cLines.length, 2);
    validateTask('CancelTaskResult', cLines[1]);

    const log = srv.readLog();
    assert.deepEqual(log.map(e => e.method), ['server/discover', 'tasks/update', 'server/discover', 'tasks/cancel']);
    assertNoCancelNotifications(log, 'http update/cancel');
    assertNoTaskCap(log[0]);
    assertHasTaskCap(log[1]);
    validateTask('UpdateTaskRequest', toRpcFrame(log[1]));
    assertHttpHeaders(log[1], 'tasks/update', taskId);
    assert.equal(log[1].params.taskId, taskId);
    assert.deepEqual(log[1].params.inputResponses, responsesObj);

    assertNoTaskCap(log[2]);
    assertHasTaskCap(log[3]);
    validateTask('CancelTaskRequest', toRpcFrame(log[3]));
    assertHttpHeaders(log[3], 'tasks/cancel', taskId);
    assert.equal(log[3].params.taskId, taskId);
  }

  // 6. Plain --call and tools/list must NOT declare io.modelcontextprotocol/tasks
  {
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: toolResult('plain-sync') }],
      },
    });
    const r = await runCli(t, ['--call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 0, r.stderr);
    const log = srv.readLog();
    assert.deepEqual(log.map(e => e.method), ['server/discover', 'tools/list', 'tools/call']);
    assertFreshIds(log, 'plain --call');
    for (const entry of log) {
      assertNoTaskCap(entry, `plain ${entry.method}`);
    }
  }

  // 7. HTTP SSE response framing works for --task call
  {
    const taskId = 'task-http-sse-1';
    const srv = await startTaskHttp(t, {
      httpMode: 'sse',
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
        'tasks/get': [{ result: getTaskResult(taskId, 'completed', { result: toolResult('sse-done') }) }],
      },
    });
    const r = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 0, r.stderr);
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 3);
    assert.equal(lines[2].result.content[0].text, 'sse-done');
  }
});

test('stdio wire rules: full task flow, capabilities, fresh IDs, cancel without notifications/cancelled', OPTS, async t => {
  const taskId = 'task-stdio-1';

  // --task call over stdio
  {
    const peer = stdioTarget(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
        'tasks/get': [
          { result: getTaskResult(taskId, 'working', { pollIntervalMs: 50 }) },
          { result: getTaskResult(taskId, 'completed', { result: toolResult('stdio-done') }) },
        ],
      },
    });
    const r = await runCli(t, ['--task', 'call', 'work', '{"mode":"stdio"}', ...peer.targetArgs]);
    assert.equal(r.code, 0, r.stderr);
    assert.equal(r.stderr, '');
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 3);
    validate('DiscoverResult', lines[0]);
    validateTask('CreateTaskResult', lines[1]);
    validateTask('GetTaskResult', lines[2]);
    assert.equal(lines[2].result.content[0].text, 'stdio-done');

    const log = peer.readLog();
    assert.deepEqual(
      log.map(e => e.method).filter(m => m !== 'tools/list'),
      ['server/discover', 'tools/call', 'tasks/get', 'tasks/get'],
    );
    assertFreshIds(log, 'stdio --task call');
    assertNoCancelNotifications(log, 'stdio --task call');
    assertNoTaskCap(log.find(e => e.method === 'server/discover'));
    for (const listReq of log.filter(e => e.method === 'tools/list')) {
      assertNoTaskCap(listReq, 'stdio tools/list');
    }
    assertHasTaskCap(log.find(e => e.method === 'tools/call'));
    const gets = log.filter(e => e.method === 'tasks/get');
    assert.equal(gets.length, 2);
    for (const g of gets) {
      assertHasTaskCap(g);
      validateTask('GetTaskRequest', toRpcFrame(g));
    }
  }

  // --task start, get, wait, update, cancel over stdio
  {
    const peerStart = stdioTarget(t, {
      replies: { 'tools/call': [{ result: createTaskResult('task-s', 'working', { pollIntervalMs: 50 }) }] },
    });
    const rs = await runCli(t, ['--task', 'start', 'work', '{}', ...peerStart.targetArgs]);
    assert.equal(rs.code, 0, rs.stderr);
    assert.equal(parseLines(rs.stdout).length, 2);
    assert.deepEqual(
      peerStart.readLog().map(e => e.method).filter(m => m !== 'tools/list'),
      ['server/discover', 'tools/call'],
    );

    const peerWait = stdioTarget(t, {
      replies: {
        'tasks/get': [
          { result: getTaskResult('task-w', 'working', { pollIntervalMs: 50 }) },
          { result: getTaskResult('task-w', 'completed', { result: toolResult('wait-stdio') }) },
        ],
      },
    });
    const rw = await runCli(t, ['--task', 'wait', 'task-w', ...peerWait.targetArgs]);
    assert.equal(rw.code, 0, rw.stderr);
    assert.equal(parseLines(rw.stdout)[1].result.content[0].text, 'wait-stdio');
    assertFreshIds(peerWait.readLog(), 'stdio --task wait');

    const peerUpdate = stdioTarget(t, {
      replies: { 'tasks/update': [{ result: { resultType: 'complete' } }] },
    });
    const ru = await runCli(t, ['--task', 'update', 'task-u', '{"k":{"roots":[]}}', ...peerUpdate.targetArgs]);
    assert.equal(ru.code, 0, ru.stderr);
    validateTask('UpdateTaskResult', parseLines(ru.stdout)[1]);
    const uLog = peerUpdate.readLog();
    assert.deepEqual(uLog.map(e => e.method), ['server/discover', 'tasks/update']);
    assertHasTaskCap(uLog[1]);
    validateTask('UpdateTaskRequest', toRpcFrame(uLog[1]));

    const peerCancel = stdioTarget(t, {
      replies: { 'tasks/cancel': [{ result: { resultType: 'complete' } }] },
    });
    const rc = await runCli(t, ['--task', 'cancel', 'task-c', ...peerCancel.targetArgs]);
    assert.equal(rc.code, 0, rc.stderr);
    validateTask('CancelTaskResult', parseLines(rc.stdout)[1]);
    const cLog = peerCancel.readLog();
    assert.deepEqual(cLog.map(e => e.method), ['server/discover', 'tasks/cancel']);
    assertNoCancelNotifications(cLog, 'stdio --task cancel');
    assertHasTaskCap(cLog[1]);
    validateTask('CancelTaskRequest', toRpcFrame(cLog[1]));
  }
});

test('complete tool fallback, immediate terminal CreateTaskResult, terminal statuses, ttlMs:null, and capability gating', OPTS, async t => {
  // 1. Server returns ordinary complete CallToolResult in reply to --task call
  {
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: toolResult('immediate-tool-result') }],
        'tasks/get': [{ error: { code: -32603, message: 'Must not poll when tool completed synchronously' } }],
      },
    });
    const r = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 0, r.stderr);
    assert.equal(r.stderr, '');
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 2, 'Expected discover + complete CallToolResult');
    validate('CallToolResult', lines[1]);
    assert.equal(lines[1].resultType, 'complete');
    assert.equal(lines[1].content[0].text, 'immediate-tool-result');
    assert.deepEqual(
      srv.readLog().map(e => e.method).filter(m => m !== 'tools/list'),
      ['server/discover', 'tools/call'],
    );
  }

  // 2. CreateTaskResult with already-terminal status triggers immediate tasks/get (does not sleep pollIntervalMs)
  {
    const taskId = 'task-already-done';
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'completed', { pollIntervalMs: 10000 }) }],
        'tasks/get': [{ result: getTaskResult(taskId, 'completed', { result: toolResult('fast-final') }) }],
      },
    });
    const r = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 0, r.stderr);
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 3);
    assert.equal(lines[1].status, 'completed');
    assert.equal(lines[2].result.content[0].text, 'fast-final');
    const log = srv.readLog();
    assert.deepEqual(
      log.map(e => e.method).filter(m => m !== 'tools/list'),
      ['server/discover', 'tools/call', 'tasks/get'],
    );
    const callReq = log.find(e => e.method === 'tools/call');
    const getReq = log.find(e => e.method === 'tasks/get');
    const gap = getReq.atMs - callReq.atMs;
    assert.ok(gap < 2000, `Expected immediate tasks/get after terminal CreateTaskResult, got ${gap}ms`);
  }

  // 2b. CreateTaskResult with already-terminal status "failed" / "cancelled" triggers immediate tasks/get
  for (const [termStatus, snapshotExtra, expectedStderr] of [
    ['failed', { error: { code: -32603, message: 'instant fail' } }, 'Task failed: MCP error -32603: instant fail'],
    ['cancelled', {}, 'Task was cancelled'],
  ]) {
    const taskId = `task-instant-${termStatus}`;
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, termStatus, { pollIntervalMs: 10000 }) }],
        'tasks/get': [{ result: getTaskResult(taskId, termStatus, snapshotExtra) }],
      },
    });
    const r = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 1, `instant ${termStatus}`);
    assert.equal(r.stderr.trim(), expectedStderr, `instant ${termStatus}`);
    const log = srv.readLog();
    const callReq = log.find(e => e.method === 'tools/call');
    const getReq = log.find(e => e.method === 'tasks/get');
    assert.ok(getReq, `instant ${termStatus}: expected immediate tasks/get`);
    assert.ok(getReq.atMs - callReq.atMs < 2000, `instant ${termStatus}: must not sleep pollIntervalMs`);
  }

  // 2c. CreateTaskResult with status "input_required" triggers immediate tasks/get (does not sleep pollIntervalMs)
  {
    const taskId = 'task-instant-input';
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'input_required', { pollIntervalMs: 10000 }) }],
        'tasks/get': [
          {
            result: getTaskResult(taskId, 'input_required', {
              pollIntervalMs: 50,
              inputRequests: { ws: { method: 'roots/list' } },
            }),
          },
          { result: getTaskResult(taskId, 'completed', { result: toolResult('instant-input-done') }) },
        ],
        'tasks/update': [{ result: { resultType: 'complete' } }],
      },
    });
    const r = await runInteractiveCli(
      t,
      ['--inputs', '--task', 'call', 'work', '{}', '--http', srv.url],
      () => ({ roots: [] }),
    );
    assert.equal(r.code, 0, r.stderr);
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 3);
    assert.equal(lines[1].status, 'input_required');
    assert.equal(lines[2].result.content[0].text, 'instant-input-done');
    const log = srv.readLog();
    const callReq = log.find(e => e.method === 'tools/call');
    const getReq = log.find(e => e.method === 'tasks/get');
    assert.ok(getReq, 'instant input_required: expected immediate tasks/get');
    assert.ok(getReq.atMs - callReq.atMs < 2000, `instant input_required: must not sleep pollIntervalMs (got ${getReq.atMs - callReq.atMs}ms)`);
  }
  {
    const taskId = 'task-instant-input-no-handler';
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'input_required', { pollIntervalMs: 10000 }) }],
        'tasks/get': [
          {
            result: getTaskResult(taskId, 'input_required', {
              pollIntervalMs: 10000,
              inputRequests: { ws: { method: 'roots/list' } },
            }),
          },
        ],
      },
    });
    const r = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 1);
    assert.ok(r.stderr.startsWith('The task requested input'), `Expected input prompt error, got ${JSON.stringify(r.stderr)}`);
    const log = srv.readLog();
    const callReq = log.find(e => e.method === 'tools/call');
    const getReq = log.find(e => e.method === 'tasks/get');
    assert.ok(getReq, 'instant input_required (no --inputs): expected immediate tasks/get');
    assert.ok(getReq.atMs - callReq.atMs < 2000, `instant input_required (no --inputs): must not sleep pollIntervalMs (got ${getReq.atMs - callReq.atMs}ms)`);
  }

  // 3. Completed task with ttlMs: null and tool-level isError: true still exits 0
  {
    const taskId = 'task-null-ttl-iserr';
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { ttlMs: null, pollIntervalMs: 50 }) }],
        'tasks/get': [{ result: getTaskResult(taskId, 'completed', { ttlMs: null, result: toolResult('tool failed softly', { isError: true }) }) }],
      },
    });
    const r = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 0, r.stderr);
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 3);
    assert.equal(lines[1].ttlMs, null);
    assert.equal(lines[2].ttlMs, null);
    assert.equal(lines[2].result.isError, true);
  }

  // 4. Failed task exits 1 with exact stderr format
  {
    const taskId = 'task-failed-1';
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
        'tasks/get': [
          {
            result: getTaskResult(taskId, 'failed', {
              statusMessage: 'boom',
              error: { code: -32603, message: 'worker crashed' },
            }),
          },
        ],
      },
    });
    const rc = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(rc.code, 1);
    assert.equal(rc.stderr.trim(), 'Task failed: MCP error -32603: worker crashed');
    const rcLines = parseLines(rc.stdout);
    assert.equal(rcLines.length, 3);
    assert.equal(rcLines[2].status, 'failed');

    const rw = await runCli(t, ['--task', 'wait', taskId, '--http', srv.url]);
    assert.equal(rw.code, 1);
    assert.equal(rw.stderr.trim(), 'Task failed: MCP error -32603: worker crashed');
    const rwLines = parseLines(rw.stdout);
    assert.equal(rwLines.length, 2);
    assert.equal(rwLines[1].status, 'failed');
  }

  // 5. Cancelled task exits 1 with "Task was cancelled"
  {
    const taskId = 'task-cancelled-1';
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
        'tasks/get': [{ result: getTaskResult(taskId, 'cancelled', { statusMessage: 'aborted' }) }],
      },
    });
    const rc = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(rc.code, 1);
    assert.equal(rc.stderr.trim(), 'Task was cancelled');
    assert.equal(parseLines(rc.stdout)[2].status, 'cancelled');

    const rw = await runCli(t, ['--task', 'wait', taskId, '--http', srv.url]);
    assert.equal(rw.code, 1);
    assert.equal(rw.stderr.trim(), 'Task was cancelled');
    assert.equal(parseLines(rw.stdout)[1].status, 'cancelled');
  }

  // 6. get/wait/update/cancel require server discovery to advertise io.modelcontextprotocol/tasks
  {
    const srv = await startTaskHttp(t, { advertiseTasks: false });
    for (const verbArgs of [
      ['--task', 'get', 't-1'],
      ['--task', 'wait', 't-1'],
      ['--task', 'update', 't-1', '{}'],
      ['--task', 'cancel', 't-1'],
    ]) {
      const r = await runCli(t, [...verbArgs, '--http', srv.url]);
      assert.equal(r.code, 1, `Expected exit 1 for ${verbArgs.join(' ')}`);
      assert.match(r.stderr, /Server does not advertise io\.modelcontextprotocol\/tasks/, verbArgs.join(' '));
    }
    const log = srv.readLog();
    assert.ok(log.every(e => e.method === 'server/discover'), `Must not send tasks/* when unadvertised, saw ${log.map(e => e.method)}`);
  }
});

test('poll timing smoke: honors wire pollIntervalMs without multi-second sleeps', OPTS, async t => {
  const taskId = 'task-timing-smoke';
  await withTaskHttp(t, {
    replies: {
      'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 120 }) }],
      'tasks/get': [{ result: getTaskResult(taskId, 'completed', { result: toolResult('timed-ok') }) }],
    },
  }, async srv => {
    const r = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 0, r.stderr);
    assert.equal(r.stderr, '');
    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 3);
    validateTask('CreateTaskResult', lines[1]);
    validateTask('GetTaskResult', lines[2]);
    assert.equal(lines[2].result.content[0].text, 'timed-ok');
    const taskSeq = srv.readLog().filter(e => e.method === 'tools/call' || e.method === 'tasks/get');
    assert.deepEqual(taskSeq.map(e => e.method), ['tools/call', 'tasks/get']);
    const gap = taskSeq[1].atMs - taskSeq[0].atMs;
    assert.ok(gap >= 90 && gap < 5000, `Expected poll gap >= 90ms (120ms pollIntervalMs), got ${gap}ms`);
  });
});

test('interactive --inputs: lagging server repeating answered key prompts once and sends one tasks/update', OPTS, async t => {
  const taskId = 'task-lagging-input';
  const inputReq = formRequest('Confirm deployment?', 'answer');
  const srv = await startTaskHttp(t, {
    replies: {
      'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
      'tasks/get': [
        { result: getTaskResult(taskId, 'working', { pollIntervalMs: 50 }) },
        {
          holdUntilUpdates: 1,
          result: getTaskResult(taskId, 'input_required', {
            pollIntervalMs: 50,
            inputRequests: { confirm: inputReq },
          }),
        },
        // Lagging server repeats the already-answered key once after tasks/update ack.
        {
          result: getTaskResult(taskId, 'input_required', {
            pollIntervalMs: 50,
            inputRequests: { confirm: inputReq },
          }),
        },
        { result: getTaskResult(taskId, 'working', { pollIntervalMs: 50 }) },
        { result: getTaskResult(taskId, 'completed', { result: toolResult('lagging-complete') }) },
      ],
      'tasks/update': [{ result: { resultType: 'complete' } }],
    },
  });

  const answer = { action: 'accept', content: { answer: 'go' } };
  const r = await runInteractiveCli(t, ['--inputs', '--task', 'call', 'work', '{}', '--http', srv.url], prompt => {
    assert.equal(prompt.key, 'confirm');
    assert.equal(prompt.method, 'elicitation/create');
    return answer;
  });

  assert.equal(r.code, 0, r.stderr);
  assert.deepEqual(r.diagnostics, []);
  assert.equal(r.prompts.length, 1, `Must prompt exactly once despite lagging snapshot, got ${r.prompts.length}`);
  const lines = parseLines(r.stdout);
  assert.equal(lines.length, 3);
  assert.equal(lines[2].status, 'completed');
  assert.equal(lines[2].result.content[0].text, 'lagging-complete');

  const log = srv.readLog();
  assertFreshIds(log, 'lagging input');
  assertNoCancelNotifications(log, 'lagging input');
  const updates = log.filter(e => e.method === 'tasks/update');
  assert.equal(updates.length, 1, `Expected exactly one tasks/update, got ${updates.length}`);
  validateTask('UpdateTaskRequest', toRpcFrame(updates[0]));
  assertHasTaskCap(updates[0], 'tasks/update');
  assertHttpHeaders(updates[0], 'tasks/update', taskId);
  assert.equal(updates[0].params.taskId, taskId);
  assert.deepEqual(updates[0].params.inputResponses, { confirm: answer });
  // Ensure client also declared input capabilities when --inputs is active.
  const callCaps = log.find(e => e.method === 'tools/call').params._meta[CLIENT_CAPS_KEY];
  assert.deepEqual(callCaps.extensions[TASK_EXTENSION], {});
  assert.ok(callCaps.elicitation && callCaps.roots && callCaps.sampling, 'Expected input capabilities with --inputs');
});

test('interactive --inputs: two outstanding keys answered in one update, then new key in second update (HTTP and stdio)', OPTS, async t => {
  const taskId = 'task-multi-input';
  const scenario = {
    replies: {
      'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
      'tasks/get': [
        {
          holdUntilUpdates: 1,
          result: getTaskResult(taskId, 'input_required', {
            pollIntervalMs: 50,
            inputRequests: {
              ask: formRequest('Enter actor', 'actor'),
              ws: { method: 'roots/list' },
            },
          }),
        },
        {
          holdUntilUpdates: 2,
          result: getTaskResult(taskId, 'input_required', {
            pollIntervalMs: 50,
            inputRequests: {
              // Repeat already-answered ws alongside brand-new draft key.
              ws: { method: 'roots/list' },
              draft: sampleRequest('Summarize work'),
            },
          }),
        },
        { result: getTaskResult(taskId, 'completed', { result: toolResult('multi-round-done') }) },
      ],
      'tasks/update': [{ result: { resultType: 'complete' } }],
    },
  };

  for (const mode of ['http', 'stdio']) {
    const peer = mode === 'http' ? await startTaskHttp(t, scenario) : stdioTarget(t, scenario);
    const targetArgs = mode === 'http' ? ['--http', peer.url] : peer.targetArgs;

    const r = await runInteractiveCli(t, ['--inputs', '--task', 'call', 'work', '{}', ...targetArgs], p => {
      if (p.key === 'ask') return { action: 'accept', content: { actor: 'Ada' } };
      if (p.key === 'ws') return { roots: [{ uri: 'file:///workspace/ship', name: 'Ship' }] };
      if (p.key === 'draft') return sampleAnswer('ship-it');
      throw new Error(`Unexpected prompt key (${mode}): ${p.key}`);
    });

    assert.equal(r.code, 0, `${mode}: ${r.stderr}`);
    assert.deepEqual(r.diagnostics, [], `${mode}: unexpected diagnostics`);
    assert.equal(r.prompts.length, 3, `${mode}: expected 3 prompts total, got ${r.prompts.map(p => p.key)}`);
    assert.deepEqual(r.prompts.slice(0, 2).map(p => p.key).sort(), ['ask', 'ws'], `${mode}: round 1 keys`);
    assert.equal(r.prompts[2].key, 'draft', `${mode}: round 2 key`);

    const lines = parseLines(r.stdout);
    assert.equal(lines.length, 3, `${mode}: stdout lines`);
    assert.equal(lines[2].result.content[0].text, 'multi-round-done');

    const log = peer.readLog();
    assertFreshIds(log, `${mode} multi-input`);
    assertNoCancelNotifications(log, `${mode} multi-input`);
    const updates = log.filter(e => e.method === 'tasks/update');
    assert.equal(updates.length, 2, `${mode}: expected 2 tasks/update calls`);
    for (const u of updates) {
      validateTask('UpdateTaskRequest', toRpcFrame(u));
      assertHasTaskCap(u, `${mode} tasks/update`);
      assert.equal(u.params.taskId, taskId);
      if (mode === 'http') assertHttpHeaders(u, 'tasks/update', taskId);
    }
    assert.deepEqual(Object.keys(updates[0].params.inputResponses).sort(), ['ask', 'ws'], `${mode}: update 1 keys`);
    assert.deepEqual(Object.keys(updates[1].params.inputResponses), ['draft'], `${mode}: update 2 must only send new key`);
    assert.equal(updates[1].params.inputResponses.draft.content.text, 'ship-it');
  }
});

test('input_required without --inputs fails; invalid or undeclared embedded requests fail before any prompt', OPTS, async t => {
  // 1. input_required without --inputs on both --task call and --task wait
  {
    const taskId = 'task-needs-inputs';
    await withTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
        'tasks/get': [
          {
            result: getTaskResult(taskId, 'input_required', {
              pollIntervalMs: 50,
              inputRequests: { ws: { method: 'roots/list' } },
            }),
          },
        ],
      },
    }, async srv => {
      for (const args of [['--task', 'call', 'work', '{}'], ['--task', 'wait', taskId]]) {
        const r = await runCli(t, [...args, '--http', srv.url]);
        assert.equal(r.code, 1, args.join(' '));
        assert.ok(
          r.stderr.startsWith('The task requested input'),
          `Expected stderr to start with "The task requested input", got: ${JSON.stringify(r.stderr)}`,
        );
      }
      assert.equal(srv.readLog().filter(e => e.method === 'tasks/update').length, 0);
    });
  }

  // 2. Validate EVERY outstanding request before prompting for ANY:
  //    pair a valid key (a_valid) with an undeclared capability or malformed embedded request.
  const badEmbeddedCases = [
    [
      'undeclared sampling.tools',
      sampleRequest('use tools', { tools: [{ name: 't', inputSchema: { type: 'object' } }] }),
    ],
    [
      'malformed sampling missing maxTokens',
      { method: 'sampling/createMessage', params: { messages: [{ role: 'user', content: { type: 'text', text: 'hi' } }] } },
    ],
  ];

  for (const [label, badReq] of badEmbeddedCases) {
    const taskId = 'task-bad-embed';
    await withTaskHttp(t, {
      replies: {
        'tasks/get': [
          {
            result: getTaskResult(taskId, 'input_required', {
              pollIntervalMs: 50,
              inputRequests: {
                a_valid: { method: 'roots/list' },
                z_bad: badReq,
              },
            }),
          },
        ],
      },
    }, async srv => {
      const r = await runInteractiveCli(
        t,
        ['--inputs', '--task', 'wait', taskId, '--http', srv.url],
        p => { throw new Error(`Must not prompt on invalid batch (${label}), prompted for ${p.key}`); },
      );
      assert.equal(r.code, 1, `${label}: expected exit 1`);
      assert.equal(r.prompts.length, 0, `${label}: must prompt nothing`);
      assert.ok(
        r.stderr.startsWith('Invalid MCP response: '),
        `${label}: expected "Invalid MCP response: ...", got: ${JSON.stringify(r.stderr)}`,
      );
      assert.equal(srv.readLog().filter(e => e.method === 'tasks/update').length, 0, `${label}: must not send tasks/update`);
    });
  }
});

test('wire HTTP framing and malformed task envelopes fail closed', OPTS, async t => {
  // 1. Wrong HTTP status (503) on tasks/get
  await withRawTaskHttp(t, (_msg, res) => {
    res.writeHead(503, { 'content-type': 'text/plain; charset=utf-8' });
    res.end('service unavailable');
  }, async url => {
    const r = await runCli(t, ['--task', 'get', 'task-http-503', '--http', url]);
    assert.equal(r.code, 1);
    assert.equal(r.stderr.trim(), 'MCP transport failed: Unexpected HTTP 503 response');
  });

  // 2. Non-JSON body with application/json content-type on tasks/get
  await withRawTaskHttp(t, (_msg, res) => {
    res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
    res.end('not valid json at all');
  }, async url => {
    const r = await runCli(t, ['--task', 'get', 'task-non-json', '--http', url]);
    assert.equal(r.code, 1);
    assert.ok(
      r.stderr.startsWith('Invalid MCP response: '),
      `Expected "Invalid MCP response: ...", got ${JSON.stringify(r.stderr)}`,
    );
  });

  // 3. Truncated JSON envelope on tasks/get
  await withRawTaskHttp(t, (msg, res) => {
    res.writeHead(200, { 'content-type': 'application/json; charset=utf-8' });
    res.end(`{"jsonrpc":"2.0","id":${JSON.stringify(msg.id)},"result":{"resultType":"complete","taskId":"task-trunc"`);
  }, async url => {
    const r = await runCli(t, ['--task', 'get', 'task-trunc', '--http', url]);
    assert.equal(r.code, 1);
    assert.ok(
      r.stderr.startsWith('Invalid MCP response: '),
      `Expected "Invalid MCP response: ...", got ${JSON.stringify(r.stderr)}`,
    );
  });

  // 4. Malformed CreateTaskResult envelope stops before polling
  {
    const badCreate = createTaskResult('t-bad', 'working');
    delete badCreate.taskId;
    await withTaskHttp(t, {
      replies: {
        'tools/call': [{ result: badCreate }],
        'tasks/get': [{ error: { code: -32603, message: 'Must not poll malformed CreateTaskResult' } }],
      },
    }, async srv => {
      const r = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
      assert.equal(r.code, 1);
      assert.ok(
        r.stderr.startsWith('Invalid MCP response: '),
        `Expected "Invalid MCP response: ...", got ${JSON.stringify(r.stderr)}`,
      );
      assert.equal(srv.readLog().filter(e => e.method === 'tasks/get').length, 0);
    });
  }

  // 5. Wrong taskId in tasks/get snapshot is rejected
  await withTaskHttp(t, {
    replies: { 'tasks/get': [{ result: getTaskResult('task-other-id', 'working') }] },
  }, async srv => {
    const r = await runCli(t, ['--task', 'get', 'task-expected-id', '--http', srv.url]);
    assert.equal(r.code, 1);
    assert.ok(
      r.stderr.startsWith('Invalid MCP response: '),
      `Expected "Invalid MCP response: ...", got ${JSON.stringify(r.stderr)}`,
    );
  });

  // 6. Plain --call (tasks extension not declared) receiving resultType: "task" is rejected
  await withTaskHttp(t, {
    replies: {
      'tools/call': [{ result: createTaskResult('task-unrequested', 'working', { pollIntervalMs: 50 }) }],
    },
  }, async srv => {
    const r = await runCli(t, ['--call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 1);
    assert.ok(
      r.stderr.startsWith('Invalid MCP response: '),
      `Expected "Invalid MCP response: ...", got ${JSON.stringify(r.stderr)}`,
    );
    assert.equal(srv.readLog().filter(e => e.method === 'tasks/get').length, 0);
  });
});

test('wait timeout (--wait-ms), request timeout (--timeout-ms), and tasks/* JSON-RPC errors', OPTS, async t => {
  // 1. Task that never finishes + --wait-ms 400 exits 1 with "Task is still working" and sends no further requests
  {
    const taskId = 'task-never-finishes';
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 80 }) }],
        'tasks/get': [{ result: getTaskResult(taskId, 'working', { pollIntervalMs: 80 }) }],
      },
    });
    const r = await runCli(t, ['--wait-ms', '400', '--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 1);
    assert.ok(
      r.stderr.startsWith('Task is still working'),
      `Expected stderr starting "Task is still working", got ${JSON.stringify(r.stderr)}`,
    );
    const countAtExit = srv.readLog().length;
    assert.ok(countAtExit >= 2, 'Expected at least discover + tools/call');

    // Same check for --task wait
    const rw = await runCli(t, ['--wait-ms', '400', '--task', 'wait', taskId, '--http', srv.url]);
    assert.equal(rw.code, 1);
    assert.ok(
      rw.stderr.startsWith('Task is still working'),
      `Expected stderr starting "Task is still working" on --task wait, got ${JSON.stringify(rw.stderr)}`,
    );

    // Overflowing --wait-ms is rejected before sending tools/call
    const ro = await runCli(t, ['--wait-ms', '2147483648', '--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(ro.code, 1);
    assert.match(ro.stderr, /timeout_ms/);
    assert.equal(
      srv.readLog().filter(e => e.method === 'tools/call').length,
      1,
      'Overflowing --wait-ms must reject before sending tools/call',
    );

    // Lagging input_required that never transitions after answer hits --wait-ms without re-prompting
    const lagSrv = await startTaskHttp(t, {
      replies: {
        'tasks/get': [
          {
            result: getTaskResult('task-stuck-input', 'input_required', {
              pollIntervalMs: 80,
              inputRequests: { ws: { method: 'roots/list' } },
            }),
          },
        ],
        'tasks/update': [{ result: { resultType: 'complete' } }],
      },
    });
    const rl = await runInteractiveCli(
      t,
      ['--wait-ms', '400', '--inputs', '--task', 'wait', 'task-stuck-input', '--http', lagSrv.url],
      () => ({ roots: [] }),
    );
    assert.equal(rl.code, 1);
    assert.equal(rl.prompts.length, 1, 'Must prompt only once while stuck in input_required');
    assert.ok(
      rl.diagnostics.some(d => d.startsWith('Task is still input_required')),
      `Expected "Task is still input_required", got diagnostics: ${JSON.stringify(rl.diagnostics)}`,
    );
    assert.equal(lagSrv.readLog().filter(e => e.method === 'tasks/update').length, 1);
  }

  // 2. Server stops answering tasks/get -> --timeout-ms exits 1 with "MCP request timed out" (HTTP JSON, SSE, stdio)
  for (const [label, hangStep] of [['stalled JSON', { hang: true }], ['stalled SSE', { hangSse: true }]]) {
    const taskId = 'task-stalled-get';
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
        'tasks/get': [hangStep],
      },
    });
    const r = await runCli(t, ['--timeout-ms', '400', '--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(r.code, 1, `${label}: expected exit 1`);
    assert.equal(r.stderr.trim(), 'MCP request timed out', `${label}: stderr mismatch`);
  }
  {
    const taskId = 'task-stalled-stdio';
    const peer = stdioTarget(t, {
      replies: {
        'tools/call': [{ result: createTaskResult(taskId, 'working', { pollIntervalMs: 50 }) }],
        'tasks/get': [{ hang: true }],
      },
    });
    const r = await runCli(t, ['--timeout-ms', '400', '--task', 'call', 'work', '{}', ...peer.targetArgs]);
    assert.equal(r.code, 1, 'stalled stdio: expected exit 1');
    assert.equal(r.stderr.trim(), 'MCP request timed out', 'stalled stdio: stderr mismatch');
  }

  // 3. JSON-RPC error on tasks/get (and tasks/update, tasks/cancel) surfaces as "MCP error <code>: <message>"
  {
    const srv = await startTaskHttp(t, {
      replies: {
        'tools/call': [{ result: createTaskResult('task-vanished', 'working', { pollIntervalMs: 50 }) }],
        'tasks/get': [{ error: { code: -32602, message: 'Task not found' } }],
        'tasks/update': [{ error: { code: -32602, message: 'Unknown task for update' } }],
        'tasks/cancel': [{ error: { code: -32602, message: 'Unknown task for cancel' } }],
      },
    });

    const rg = await runCli(t, ['--task', 'get', 'missing-task', '--http', srv.url]);
    assert.equal(rg.code, 1);
    assert.equal(rg.stderr.trim(), 'MCP error -32602: Task not found');

    const rc = await runCli(t, ['--task', 'call', 'work', '{}', '--http', srv.url]);
    assert.equal(rc.code, 1);
    assert.equal(rc.stderr.trim(), 'MCP error -32602: Task not found');

    const ru = await runCli(t, ['--task', 'update', 'missing-task', '{}', '--http', srv.url]);
    assert.equal(ru.code, 1);
    assert.equal(ru.stderr.trim(), 'MCP error -32602: Unknown task for update');

    const rx = await runCli(t, ['--task', 'cancel', 'missing-task', '--http', srv.url]);
    assert.equal(rx.code, 1);
    assert.equal(rx.stderr.trim(), 'MCP error -32602: Unknown task for cancel');
  }
});
