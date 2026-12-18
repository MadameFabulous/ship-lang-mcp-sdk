import assert from 'node:assert/strict';
import test from 'node:test';
import {
  Client,
  LOG_LEVEL_META_KEY,
  ProtocolError,
  SdkError,
  SdkErrorCode,
  StreamableHTTPClientTransport,
} from '@modelcontextprotocol/client';
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio';
import { capabilities, info, meta, request, session, validate, version } from './harness.mjs';
import { send, startShipHttpServer } from './http-harness.mjs';

const options = { timeout: 15000 };
const rpc = { timeout: 5000 };
const eventCaps = { ...capabilities, logging: {} };
const logTool = 'test_logging_tool';
const progressTool = 'test_tool_with_progress';
const allTools = ['greet', 'add', logTool, progressTool];
const levelMatrix = [
  ['debug', ['info', 'warning', 'error']],
  ['info', ['info', 'warning', 'error']],
  ['notice', ['warning', 'error']],
  ['warning', ['warning', 'error']],
  ['error', ['error']],
  ['critical', []],
  ['alert', []],
  ['emergency', []],
];
const badMetaCases = [
  { [LOG_LEVEL_META_KEY]: null },
  { [LOG_LEVEL_META_KEY]: '' },
  { [LOG_LEVEL_META_KEY]: 'verbose' },
  { [LOG_LEVEL_META_KEY]: 'INFO' },
  { [LOG_LEVEL_META_KEY]: 123 },
  { [LOG_LEVEL_META_KEY]: {} },
  { progressToken: null },
  { progressToken: 1.5 },
  { progressToken: true },
  { progressToken: [] },
  { progressToken: {} },
  { [LOG_LEVEL_META_KEY]: 'verbose', progressToken: 0 },
  { [LOG_LEVEL_META_KEY]: 'info', progressToken: 1.5 },
];

const mediaType = header => (header ?? '').split(';', 1)[0].trim().toLowerCase();
const callMsg = (id, name, args = {}, extraMeta = {}) => request(id, 'tools/call', {
  _meta: { ...meta, ...extraMeta }, name, arguments: args,
});

function parseSse(body) {
  const frames = [];
  for (const block of body.split(/\r?\n\r?\n/)) {
    const data = [];
    let event = 'message';
    for (const line of block.split(/\r?\n/)) {
      if (!line || line.startsWith(':')) continue;
      if (line.startsWith('event:')) event = line.slice(6).trim();
      else if (line.startsWith('data:')) data.push(line.slice(5).replace(/^ /, ''));
    }
    if (data.length > 0) {
      assert.equal(event, 'message');
      frames.push(JSON.parse(data.join('\n')));
    }
  }
  return frames;
}

function splitNotifications(frames, expectedId) {
  assert.ok(frames.length >= 1, 'Expected at least a final response frame');
  const reply = frames.at(-1);
  assert.strictEqual(reply.id, expectedId);
  validate('CallToolResultResponse', reply);
  validate('CallToolResult', reply.result);
  assert.equal(reply.result.resultType, 'complete');
  const notes = frames.slice(0, -1);
  const logs = [];
  const progress = [];
  for (const note of notes) {
    assert.equal('id' in note, false, `Unexpected response frame before final reply: ${JSON.stringify(note)}`);
    if (note.method === 'notifications/message') logs.push(note);
    else if (note.method === 'notifications/progress') progress.push(note);
    else assert.fail(`Unexpected notification method: ${note.method}`);
  }
  return { logs, progress, reply, result: reply.result };
}

function assertLogs(notes, levels, logger) {
  assert.equal(notes.length, levels.length, `Expected ${levels.length} logs, got ${JSON.stringify(notes)}`);
  for (const [i, note] of notes.entries()) {
    validate('LoggingMessageNotification', note);
    assert.equal(note.params.level, levels[i]);
    if (logger !== undefined) assert.equal(note.params.logger, logger);
    assert.notEqual(note.params.data, undefined);
  }
}

function assertProgress(notes, values, total, token) {
  assert.equal(notes.length, values.length, `Expected ${values.length} progress notifications, got ${JSON.stringify(notes)}`);
  for (const [i, note] of notes.entries()) {
    validate('ProgressNotification', note);
    assert.strictEqual(note.params.progressToken, token);
    assert.equal(note.params.progress, values[i]);
    assert.equal(note.params.total, total);
  }
}

function assertOkTool(result, expectedText) {
  assert.notEqual(result.isError, true);
  if (expectedText !== undefined) assert.deepEqual(result.content, [{ type: 'text', text: expectedText }]);
  else assert.ok(Array.isArray(result.content) && result.content.length > 0);
}

for (const mode of ['stdio', 'JSON', 'SSE']) {
  test(`official client receives logging and progress notifications over ${mode}`, options, async t => {
    const sse = mode === 'SSE';
    const observed = [];
    let transport;
    if (mode === 'stdio') {
      transport = new StdioClientTransport({ command: process.env.SERVER, args: ['--events'] });
    } else {
      const { url } = await startShipHttpServer(t, ['--events', '--http', '0', ...(sse ? ['--sse'] : [])]);
      transport = new StreamableHTTPClientTransport(new URL(url), {
        async fetch(input, init) {
          const req = typeof init?.body === 'string' ? JSON.parse(init.body) : null;
          const reqMeta = req?.params?._meta ?? {};
          const wantsEvents = sse || LOG_LEVEL_META_KEY in reqMeta || 'progressToken' in reqMeta;
          const response = await fetch(input, init);
          const type = mediaType(response.headers.get('content-type'));
          observed.push({ method: req?.method, status: response.status, type, wantsEvents });
          if (response.ok) {
            assert.equal(type, wantsEvents ? 'text/event-stream' : 'application/json');
            if (wantsEvents) assert.equal(response.headers.get('x-accel-buffering'), 'no');
          } else if (response.status === 400) {
            assert.equal(type, 'application/json');
          }
          return response;
        },
      });
    }

    const wire = [];
    transport.onmessage = msg => wire.push(msg);
    const client = new Client({ name: 'events-test', version: '1' }, { versionNegotiation: { mode: { pin: version } } });
    t.after(() => client.close());
    const sdkLogs = [];
    const sdkErrors = [];
    client.onerror = err => sdkErrors.push(err);
    client.setNotificationHandler('notifications/message', note => sdkLogs.push(note));

    await client.connect(transport, rpc);
    assert.deepEqual(client.getServerCapabilities(), eventCaps);
    assert.deepEqual(client.getServerVersion(), info);
    const listed = await client.listTools(undefined, rpc);
    assert.equal(listed.tools.length, allTools.length);
    assert.deepEqual(new Set(listed.tools.map(tool => tool.name)), new Set(allTools));

    async function call(name, args, { level, watchProgress = false } = {}) {
      const beforeWire = wire.length;
      const beforeLogs = sdkLogs.length;
      const beforeErrors = sdkErrors.length;
      const progress = [];
      const params = { name, arguments: args, ...(level !== undefined ? { _meta: { [LOG_LEVEL_META_KEY]: level } } : {}) };
      const callOpts = watchProgress ? { ...rpc, onprogress: p => progress.push(p) } : rpc;
      const result = await client.callTool(params, callOpts);
      const frames = wire.slice(beforeWire);
      const { logs, progress: wireProgress, reply } = splitNotifications(frames, frames.at(-1)?.id);
      const deliveredLogs = sdkLogs.slice(beforeLogs);
      const errors = sdkErrors.slice(beforeErrors);
      assert.deepEqual(deliveredLogs.map(n => n.params), logs.map(n => n.params));
      return { result, logs, wireProgress, progress, errors, token: reply.id };
    }

    function assertSdkProgress(step, expectedValues, total) {
      assertProgress(step.wireProgress, expectedValues, total, step.token);
      if (mode !== 'stdio') {
        assert.deepEqual(step.errors, []);
        assert.deepEqual(step.progress.map(p => p.progress), expectedValues);
        assert.ok(step.progress.every(p => p.total === total));
      } else {
        // TS SDK 2.5.0 stdio drains a read chunk synchronously while _onnotification defers _onprogress
        // by a microtask, so fast back-to-back writes can settle the response before _onprogress runs.
        assert.ok(step.errors.every(err => /unknown token/i.test(err.message)), JSON.stringify(step.errors.map(e => e.message)));
        assert.equal(step.progress.length + step.errors.length, expectedValues.length);
        assert.deepEqual(step.progress.map(p => p.progress), expectedValues.slice(0, step.progress.length));
        assert.ok(step.progress.every(p => p.total === total));
      }
    }

    for (const [level, expected] of [['info', ['info', 'warning', 'error']], ['warning', ['warning', 'error']], ['critical', []]]) {
      const step = await call(logTool, {}, { level });
      assertOkTool(step.result);
      assertLogs(step.logs, expected, 'greeter');
      assert.equal(step.wireProgress.length, 0);
      assert.deepEqual(step.errors, []);
    }
    const quietLog = await call(logTool, {});
    assertOkTool(quietLog.result);
    assert.equal(quietLog.logs.length, 0);
    assert.equal(quietLog.wireProgress.length, 0);

    const prog = await call(progressTool, {}, { watchProgress: true });
    assertOkTool(prog.result);
    assert.equal(prog.logs.length, 0);
    assertSdkProgress(prog, [0, 50, 100], 100);

    const quietProg = await call(progressTool, {});
    assertOkTool(quietProg.result);
    assert.equal(quietProg.logs.length, 0);
    assert.equal(quietProg.wireProgress.length, 0);

    const both = await call('greet', { name: 'Ship' }, { level: 'info', watchProgress: true });
    assertOkTool(both.result, 'Hello, Ship!');
    assertLogs(both.logs, ['info']);
    assertSdkProgress(both, [0, 1], 1);

    const quietGreet = await call('greet', { name: 'Ship' });
    assertOkTool(quietGreet.result, 'Hello, Ship!');
    assert.equal(quietGreet.logs.length, 0);
    assert.equal(quietGreet.wireProgress.length, 0);

    const wireBeforeLegacy = wire.length;
    await assert.rejects(client.setLoggingLevel('info', rpc), err =>
      err instanceof SdkError && err.code === SdkErrorCode.MethodNotSupportedByProtocolVersion);
    assert.equal(wire.length, wireBeforeLegacy);

    await assert.rejects(
      client.callTool({ name: logTool, arguments: {}, _meta: { [LOG_LEVEL_META_KEY]: 'bogus' } }, rpc),
      err => err instanceof ProtocolError && err.code === -32602,
    );

    if (mode === 'JSON') {
      assert.ok(observed.some(e => e.status === 200 && !e.wantsEvents && e.type === 'application/json'));
      assert.ok(observed.some(e => e.status === 200 && e.wantsEvents && e.type === 'text/event-stream'));
    }
  });
}

test('raw stdio enforces inclusive log thresholds, token types, no bleed, validation and legacy rejection', options, async t => {
  const peer = session(t, process.env.SERVER, ['--events']);
  let id = 0;

  async function callAndCollect(msg) {
    validate('CallToolRequest', msg);
    peer.send(msg);
    const frames = [];
    while (true) {
      const frame = await peer.nextMessage();
      frames.push(frame);
      if ('id' in frame) return splitNotifications(frames, msg.id);
    }
  }

  const discover = await peer.exchange(request(++id, 'server/discover'), 'DiscoverResultResponse');
  assert.deepEqual(discover.result.capabilities, eventCaps);
  const listed = await peer.exchange(request(++id, 'tools/list'), 'ListToolsResultResponse');
  assert.deepEqual(new Set(listed.result.tools.map(tool => tool.name)), new Set(allTools));

  for (const [level, expected] of levelMatrix) {
    const { logs, progress, result } = await callAndCollect(callMsg(++id, logTool, {}, { [LOG_LEVEL_META_KEY]: level }));
    assertOkTool(result);
    assertLogs(logs, expected, 'greeter');
    assert.equal(progress.length, 0);
  }

  // Omitted metadata must suppress events and never bleed from prior calls.
  const quietLog = await callAndCollect(callMsg(++id, logTool));
  assertOkTool(quietLog.result);
  assert.equal(quietLog.logs.length, 0);
  assert.equal(quietLog.progress.length, 0);

  for (const token of [0, 7, 'prog-str']) {
    const { logs, progress, result } = await callAndCollect(callMsg(++id, progressTool, {}, { progressToken: token }));
    assertOkTool(result);
    assert.equal(logs.length, 0);
    assertProgress(progress, [0, 50, 100], 100, token);
  }
  const quietProg = await callAndCollect(callMsg(++id, progressTool));
  assertOkTool(quietProg.result);
  assert.equal(quietProg.logs.length, 0);
  assert.equal(quietProg.progress.length, 0);

  const greetNone = await callAndCollect(callMsg(++id, 'greet', { name: 'Ada' }));
  assertOkTool(greetNone.result, 'Hello, Ada!');
  assert.equal(greetNone.logs.length + greetNone.progress.length, 0);

  const greetInfo = await callAndCollect(callMsg(++id, 'greet', { name: 'Ada' }, { [LOG_LEVEL_META_KEY]: 'info' }));
  assertOkTool(greetInfo.result, 'Hello, Ada!');
  assertLogs(greetInfo.logs, ['info']);
  assert.equal(greetInfo.progress.length, 0);

  const greetNotice = await callAndCollect(callMsg(++id, 'greet', { name: 'Ada' }, { [LOG_LEVEL_META_KEY]: 'notice' }));
  assertOkTool(greetNotice.result, 'Hello, Ada!');
  assert.equal(greetNotice.logs.length + greetNotice.progress.length, 0);

  const greetZero = await callAndCollect(callMsg(++id, 'greet', { name: 'Ada' }, { progressToken: 0 }));
  assertOkTool(greetZero.result, 'Hello, Ada!');
  assert.equal(greetZero.logs.length, 0);
  assertProgress(greetZero.progress, [0, 1], 1, 0);

  const greetBoth = await callAndCollect(
    callMsg(++id, 'greet', { name: 'Ada' }, { [LOG_LEVEL_META_KEY]: 'debug', progressToken: 'greet-1' }),
  );
  assertOkTool(greetBoth.result, 'Hello, Ada!');
  assertLogs(greetBoth.logs, ['info']);
  assertProgress(greetBoth.progress, [0, 1], 1, 'greet-1');

  const greetAfter = await callAndCollect(callMsg(++id, 'greet', { name: 'Ada' }));
  assertOkTool(greetAfter.result, 'Hello, Ada!');
  assert.equal(greetAfter.logs.length + greetAfter.progress.length, 0);

  for (const extra of badMetaCases) {
    const reply = await peer.exchange(callMsg(++id, logTool, {}, extra), 'JSONRPCErrorResponse');
    validate('InvalidParamsError', reply.error);
    assert.equal(reply.error.code, -32602);
  }

  const legacy = await peer.exchange(request(++id, 'logging/setLevel', { level: 'info' }), 'JSONRPCErrorResponse');
  validate('MethodNotFoundError', legacy.error);
  assert.equal(legacy.error.code, -32601);

  const recovered = await callAndCollect(callMsg(++id, 'greet', { name: 'Recovered' }));
  assertOkTool(recovered.result, 'Hello, Recovered!');
  assert.equal(recovered.logs.length + recovered.progress.length, 0);
  await peer.close();
});

for (const sse of [false, true]) {
  test(`raw HTTP (${sse ? 'SSE' : 'JSON'} default) upgrades to SSE only when requested and validates metadata`, options, async t => {
    const { url } = await startShipHttpServer(t, ['--events', '--http', '0', ...(sse ? ['--sse'] : [])]);
    let id = 0;

    async function callHttp(msg, expectSse) {
      validate('CallToolRequest', msg);
      const res = await send(url, msg);
      assert.equal(res.status, 200);
      assert.equal(mediaType(res.headers['content-type']), expectSse ? 'text/event-stream' : 'application/json');
      if (expectSse) assert.equal(res.headers['x-accel-buffering'], 'no');
      const frames = expectSse ? parseSse(res.body) : [JSON.parse(res.body)];
      return splitNotifications(frames, msg.id);
    }

    const discRes = await send(url, request(++id, 'server/discover'));
    assert.equal(discRes.status, 200);
    assert.equal(mediaType(discRes.headers['content-type']), sse ? 'text/event-stream' : 'application/json');
    if (sse) assert.equal(discRes.headers['x-accel-buffering'], 'no');
    const discFrames = sse ? parseSse(discRes.body) : [JSON.parse(discRes.body)];
    assert.equal(discFrames.length, 1);
    validate('DiscoverResultResponse', discFrames[0]);
    assert.deepEqual(discFrames[0].result.capabilities, eventCaps);

    const quietLog = await callHttp(callMsg(++id, logTool), sse);
    assertOkTool(quietLog.result);
    assert.equal(quietLog.logs.length + quietLog.progress.length, 0);

    const warnLog = await callHttp(callMsg(++id, logTool, {}, { [LOG_LEVEL_META_KEY]: 'warning' }), true);
    assertOkTool(warnLog.result);
    assertLogs(warnLog.logs, ['warning', 'error'], 'greeter');
    assert.equal(warnLog.progress.length, 0);

    const critLog = await callHttp(callMsg(++id, logTool, {}, { [LOG_LEVEL_META_KEY]: 'critical' }), true);
    assertOkTool(critLog.result);
    assert.equal(critLog.logs.length + critLog.progress.length, 0);

    for (const token of [0, 'http-tok']) {
      const prog = await callHttp(callMsg(++id, progressTool, {}, { progressToken: token }), true);
      assertOkTool(prog.result);
      assert.equal(prog.logs.length, 0);
      assertProgress(prog.progress, [0, 50, 100], 100, token);
    }

    const both = await callHttp(
      callMsg(++id, 'greet', { name: 'Ship' }, { [LOG_LEVEL_META_KEY]: 'info', progressToken: 'both-1' }),
      true,
    );
    assertOkTool(both.result, 'Hello, Ship!');
    assertLogs(both.logs, ['info']);
    assertProgress(both.progress, [0, 1], 1, 'both-1');

    // Next call without event metadata returns to normal JSON (or event-free SSE) with no bleed.
    const after = await callHttp(callMsg(++id, 'greet', { name: 'Ship' }), sse);
    assertOkTool(after.result, 'Hello, Ship!');
    assert.equal(after.logs.length + after.progress.length, 0);

    for (const extra of badMetaCases) {
      const msg = callMsg(++id, logTool, {}, extra);
      const res = await send(url, msg);
      assert.equal(res.status, 400, JSON.stringify(extra));
      assert.equal(mediaType(res.headers['content-type']), 'application/json');
      const reply = JSON.parse(res.body);
      assert.strictEqual(reply.id, msg.id);
      validate('JSONRPCErrorResponse', reply);
      validate('InvalidParamsError', reply.error);
      assert.equal(reply.error.code, -32602);
    }

    const legacyMsg = request(++id, 'logging/setLevel', { level: 'info' });
    const legacy = await send(url, legacyMsg);
    assert.equal(legacy.status, 404);
    assert.equal(mediaType(legacy.headers['content-type']), 'application/json');
    const legacyReply = JSON.parse(legacy.body);
    assert.strictEqual(legacyReply.id, legacyMsg.id);
    validate('JSONRPCErrorResponse', legacyReply);
    validate('MethodNotFoundError', legacyReply.error);
    assert.equal(legacyReply.error.code, -32601);
  });
}
