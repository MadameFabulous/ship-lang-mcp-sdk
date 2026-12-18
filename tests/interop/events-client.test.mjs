import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { validate, version } from './harness.mjs';
import { runClient } from './http-harness.mjs';
import { startOfficialHttpServer } from './fixtures/official-http-server.mjs';
import { cacheBase, envelope, sendJson, startScriptedCatalogHttpServer } from './fixtures/catalog-scripted-http.mjs';
import { createOfficialEventsServer, eventsServerInfo } from './fixtures/events-stdio.mjs';

const fixturePath = fileURLToPath(new URL('./fixtures/events-stdio.mjs', import.meta.url));
const opts = { timeout: 15000 };
const SYSLOG = ['debug', 'info', 'notice', 'warning', 'error', 'critical', 'alert', 'emergency'];
const LOG_LEVEL_KEY = 'io.modelcontextprotocol/logLevel';

const media = h => (h ?? '').split(';', 1)[0].trim().toLowerCase();
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
const notif = (method, params) => ({ jsonrpc: '2.0', method, params });
const sseEvent = (msg, eol = '\n') => `data: ${JSON.stringify(msg)}${eol}${eol}`;

function sendSse(res, ...items) {
  res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
  res.end(items.map(item => (typeof item === 'string' ? item : sseEvent(item))).join(''));
}

function parseRawStdout(stdout) {
  assert.ok(stdout.endsWith('\n'), 'Expected newline-terminated JSON lines on stdout');
  return stdout.slice(0, -1).split('\n').map(line => {
    const value = JSON.parse(line);
    assert.equal(value.jsonrpc, undefined, 'Expected unwrapped MCP result on stdout');
    assert.equal(value.result, undefined, 'Expected unwrapped MCP result on stdout');
    return value;
  });
}

function parseEventStderr(stderr) {
  if (!stderr) return [];
  assert.ok(stderr.endsWith('\n'), 'Expected newline-terminated JSON notification envelopes on stderr');
  return stderr.slice(0, -1).split('\n').map(line => {
    const msg = JSON.parse(line);
    assert.equal(msg.jsonrpc, '2.0', 'Expected full JSON-RPC envelope on stderr');
    assert.equal(msg.id, undefined, 'Notification must not carry id');
    if (msg.method === 'notifications/message') validate('LoggingMessageNotification', msg);
    else if (msg.method === 'notifications/progress') validate('ProgressNotification', msg);
    else assert.fail(`Unexpected notification method on stderr: ${msg.method}`);
    return msg;
  });
}

function assertCallStdout(stdout) {
  const lines = parseRawStdout(stdout);
  assert.equal(lines.length, 3, `Expected discover, list, final result on stdout; got ${lines.length}`);
  const [disc, list, res] = lines;
  validate('DiscoverResult', disc);
  validate('ListToolsResult', list);
  validate('CallToolResult', res);
  assert.equal(disc.resultType, 'complete');
  assert.equal(list.resultType, 'complete');
  assert.equal(res.resultType, 'complete');
  return { disc, list, res };
}

function assertRequestMeta(reqs, { logLevel, progress = false } = {}) {
  const schemaByMethod = {
    'server/discover': 'DiscoverRequest',
    'tools/list': 'ListToolsRequest',
    'tools/call': 'CallToolRequest',
  };
  const seenTokens = new Set();
  let callCount = 0;

  for (const r of reqs) {
    const def = schemaByMethod[r.body.method];
    assert.ok(def, `Unexpected request method ${r.body.method}`);
    validate(def, r.body);
    const meta = r.body.params?._meta ?? {};
    assert.equal(meta['io.modelcontextprotocol/protocolVersion'], version);
    assert.equal(meta['io.modelcontextprotocol/clientInfo']?.name, 'ship-mcp-client');
    assert.equal(typeof meta['io.modelcontextprotocol/clientCapabilities'], 'object');

    if (logLevel === undefined) {
      assert.equal(LOG_LEVEL_KEY in meta, false, `Unexpected logLevel on ${r.body.method}`);
    } else if (LOG_LEVEL_KEY in meta) {
      assert.equal(meta[LOG_LEVEL_KEY], logLevel);
    }

    if (!progress) {
      assert.equal('progressToken' in meta, false, `Unexpected progressToken on ${r.body.method}`);
    } else if ('progressToken' in meta) {
      const tok = meta.progressToken;
      assert.ok(typeof tok === 'number' && Number.isInteger(tok), `Expected integer progressToken, got ${JSON.stringify(tok)}`);
      assert.equal(seenTokens.has(tok), false, `Expected fresh progressToken, saw duplicate ${tok}`);
      seenTokens.add(tok);
    }

    if (r.body.method === 'tools/call') {
      callCount++;
      if (logLevel !== undefined) assert.equal(meta[LOG_LEVEL_KEY], logLevel);
      if (progress) assert.equal('progressToken' in meta, true, 'Expected progressToken on tools/call');
    }
  }
  assert.ok(callCount >= 1, 'Expected at least one tools/call request');
  return [...seenTokens];
}

function deferred() {
  let resolve;
  const promise = new Promise(r => { resolve = r; });
  return { promise, resolve };
}

test('native stdio peers deliver every progress frame immediately preceding the result', opts, async t => {
  const reply = await runClient(t, ['--progress', '--call', 'test_tool_with_progress', '{}', process.env.SERVER, '--events']);
  assert.equal(reply.code, 0, reply.stderr);
  const events = parseEventStderr(reply.stderr);
  assert.deepEqual(events.map(e => e.params.progress), [0, 50, 100]);
  assert.ok(events.every(e => e.params.total === 100 && e.params.progressToken === events[0].params.progressToken));
  assert.equal(assertCallStdout(reply.stdout).res.isError, false);
});

test('native client exchanges logs and progress with official TS server 2.5.0 (stdio, HTTP auto & sse)', opts, async t => {
  for (const mode of ['stdio', 'auto', 'sse']) {
    const srv = mode === 'stdio' ? null : await startOfficialHttpServer({ responseMode: mode, factory: createOfficialEventsServer });
    if (srv) t.after(() => srv.close());
    const target = srv ? ['--http', srv.url] : [process.execPath, fixturePath];

    // Both --log-level warning and --progress
    const both = await runClient(t, ['--timeout-ms', '5000', '--log-level', 'warning', '--progress', '--call', 'work', '{"label":"ship ⚓"}', ...target]);
    assert.equal(both.code, 0, `${mode}: ${both.stderr}`);
    const { disc, res } = assertCallStdout(both.stdout);
    assert.deepEqual(disc._meta['io.modelcontextprotocol/serverInfo'], eventsServerInfo);
    const summary = JSON.parse(res.content[0].text);
    assert.equal(summary.label, 'ship ⚓');
    assert.equal(summary.logLevel, 'warning');
    assert.equal(summary.progressTokenType, 'number');
    assert.ok(Number.isInteger(summary.progressToken));

    const bothEvents = parseEventStderr(both.stderr);
    const bothLogs = bothEvents.filter(e => e.method === 'notifications/message');
    const bothProg = bothEvents.filter(e => e.method === 'notifications/progress');
    assert.deepEqual(bothLogs.map(e => e.params.level), ['warning', 'error']);
    assert.equal(bothLogs[0].params.logger, 'worker.warn');
    assert.deepEqual(bothLogs[0].params.data, { step: 2, label: 'ship ⚓', nested: { ok: false, count: 2 } });
    assert.equal(bothLogs[1].params.logger, 'worker.err');
    assert.deepEqual(bothLogs[1].params.data, { step: 3, code: 'E_SOFT', items: [1, 'two', { mark: '⚓' }] });
    assert.deepEqual(bothProg.map(e => e.params), [
      { progressToken: summary.progressToken, progress: 0.25, total: 1, message: 'init ship ⚓' },
      { progressToken: summary.progressToken, progress: 0.75, total: 1 },
      { progressToken: summary.progressToken, progress: 1, total: 1, message: 'done ship ⚓' },
    ]);

    // --log-level debug only (no --progress)
    const logOnly = await runClient(t, ['--log-level', 'debug', '--call', 'work', '{"label":"dbg"}', ...target]);
    assert.equal(logOnly.code, 0, `${mode}: ${logOnly.stderr}`);
    const logSummary = JSON.parse(assertCallStdout(logOnly.stdout).res.content[0].text);
    assert.equal(logSummary.logLevel, 'debug');
    assert.equal(logSummary.progressToken, null);
    const logEvents = parseEventStderr(logOnly.stderr);
    assert.ok(logEvents.every(e => e.method === 'notifications/message'));
    assert.deepEqual(logEvents.map(e => e.params.level), ['debug', 'info', 'warning', 'error']);
    assert.deepEqual(logEvents[0].params.data, { step: 1, label: 'dbg', values: ['a', 1, true, null] });
    assert.equal(logEvents[1].params.data, 'starting dbg');
    assert.equal('logger' in logEvents[1].params, false);

    // --progress only (no --log-level)
    const progOnly = await runClient(t, ['--progress', '--call', 'work', '{"label":"prog"}', ...target]);
    assert.equal(progOnly.code, 0, `${mode}: ${progOnly.stderr}`);
    const progSummary = JSON.parse(assertCallStdout(progOnly.stdout).res.content[0].text);
    assert.equal(progSummary.logLevel, null);
    assert.ok(Number.isInteger(progSummary.progressToken));
    const progEvents = parseEventStderr(progOnly.stderr);
    assert.ok(progEvents.every(e => e.method === 'notifications/progress'));
    assert.deepEqual(progEvents.map(e => e.params.progress), [0.25, 0.75, 1]);

    // Neither flag -> no stderr output and no logLevel/progressToken sent
    const plain = await runClient(t, ['--call', 'work', '{"label":"plain"}', ...target]);
    assert.equal(plain.code, 0, `${mode}: ${plain.stderr}`);
    assert.equal(plain.stderr, '');
    const plainSummary = JSON.parse(assertCallStdout(plain.stdout).res.content[0].text);
    assert.deepEqual(plainSummary, { label: 'plain', logLevel: null, progressToken: null, progressTokenType: 'undefined' });

    if (srv) {
      const calls = srv.seen.filter(e => e.headers['mcp-method'] === 'tools/call');
      assert.equal(calls.length, 4);
      for (const c of calls.slice(0, 3)) assert.equal(media(c.contentType), 'text/event-stream');
      assert.equal(media(calls[3].contentType), mode === 'sse' ? 'text/event-stream' : 'application/json');
    }
  }
});

test('staged SSE delivers while pending, handles split data/structured payloads/fractional progress, capability-less peer & fresh tokens', opts, async t => {
  // Server intentionally omits capabilities.logging to verify flags work regardless of capability.
  const discoveryNoLogCap = {
    ...cacheBase,
    supportedVersions: [version],
    capabilities: { tools: {} },
    _meta: { 'io.modelcontextprotocol/serverInfo': { name: 'scripted-events', version: '1.0.0' } },
  };
  const tools = [{ name: 'stream', inputSchema: { type: 'object' } }];

  const stage1Gate = deferred();
  const stage2Gate = deferred();
  let stage1Tok;
  let retryRound1Tok;

  const { url, requests } = await startScriptedCatalogHttpServer(t, async ({ body }, res) => {
    const { id, method, params } = body;
    if (method === 'server/discover') return sendJson(res, envelope(id, discoveryNoLogCap));
    if (method === 'tools/list') return sendJson(res, envelope(id, { ...cacheBase, tools }));

    if (params.arguments?.mode === 'staged') {
      const tok = params._meta?.progressToken;
      stage1Tok = tok;
      const closed = once(res, 'close');
      res.socket?.setNoDelay(true);
      res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
      res.flushHeaders();

      // Stage 1: keepalive + event type + structured object log + fractional progress, then wait before continuing.
      const log1 = notif('notifications/message', {
        level: 'info',
        logger: 'stage.1',
        data: { ok: true, count: 0, tags: ['ship', '⚓'], nested: { nil: null } },
      });
      const prog1 = notif('notifications/progress', {
        progressToken: tok,
        progress: 0.25,
        total: 1.5,
        message: 'quarter',
      });
      res.write('\uFEFF: keepalive\r\n\r\nevent: message\r\n' + sseEvent(log1, '\r\n') + sseEvent(prog1, '\r\n'));

      await Promise.race([stage1Gate.promise, closed]);
      if (res.destroyed || res.writableEnded) return;

      // Stage 2: multi-line SSE data + mid-UTF-8 chunk split + null/unicode log payload + fractional progress.
      const log2Json = JSON.stringify(notif('notifications/message', {
        level: 'notice',
        data: { line: 'a\nb "q" ⚓', empty: null, list: [1.5, false] },
      }));
      const log2Cut = log2Json.indexOf(',') + 1;
      const log2Buf = Buffer.from(`data: ${log2Json.slice(0, log2Cut)}\r\ndata: ${log2Json.slice(log2Cut)}\r\n\r\n`);
      const utf8Split = log2Buf.indexOf('⚓') + 1;
      res.write(log2Buf.subarray(0, utf8Split));
      await delay(10);
      res.write(log2Buf.subarray(utf8Split));

      const prog2Json = JSON.stringify(notif('notifications/progress', {
        progressToken: tok,
        progress: 0.75,
        total: 1.5,
      }));
      const prog2Cut = prog2Json.indexOf('"progress":');
      res.write(`data: ${prog2Json.slice(0, prog2Cut)}\n`);
      await delay(10);
      res.write(`data: ${prog2Json.slice(prog2Cut)}\n\n`);

      await Promise.race([stage2Gate.promise, closed]);
      if (res.destroyed || res.writableEnded) return;

      // Final response split across two chunks.
      const finalBuf = Buffer.from(sseEvent(envelope(id, {
        resultType: 'complete',
        content: [{ type: 'text', text: 'staged-done' }],
      }), '\r\n'));
      const half = Math.floor(finalBuf.length / 2);
      res.write(finalBuf.subarray(0, half));
      await delay(10);
      res.end(finalBuf.subarray(half));
      return;
    }

    // State-only --inputs retry to verify fresh integer progressToken across multiple tools/call requests.
    const tok = params._meta?.progressToken;
    if (params.requestState === undefined) {
      retryRound1Tok = tok;
      return sendSse(
        res,
        notif('notifications/progress', { progressToken: tok, progress: 0.25, total: 1, message: 'round 1' }),
        envelope(id, { resultType: 'input_required', requestState: 'step-2' }),
      );
    }
    return sendSse(
      res,
      notif('notifications/progress', { progressToken: retryRound1Tok, progress: 0.9, total: 1, message: 'stale' }),
      notif('notifications/progress', { progressToken: tok, progress: 0.75, total: 1, message: 'round 2' }),
      notif('notifications/message', { level: 'notice', data: null }),
      envelope(id, { resultType: 'complete', content: [{ type: 'text', text: 'retried-ok' }] }),
    );
  });

  // Sub-scenario A: live staged SSE delivery while tools/call is pending
  const proc = spawn(
    process.env.CLIENT,
    ['--timeout-ms', '5000', '--log-level', 'info', '--progress', '--call', 'stream', '{"mode":"staged"}', '--http', url],
    { stdio: ['ignore', 'pipe', 'pipe'], timeout: 8000 },
  );
  t.after(() => proc.kill('SIGKILL'));

  const stdoutLines = [];
  const stderrEvents = [];
  const rawStderr = [];
  let stage1Seen = 0;
  let stage2Seen = 0;

  const readOut = (async () => {
    for await (const line of createInterface({ input: proc.stdout })) stdoutLines.push(line);
  })();
  const readErr = (async () => {
    for await (const line of createInterface({ input: proc.stderr })) {
      rawStderr.push(line);
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }
      stderrEvents.push(msg);
      if (stderrEvents.length === 2 && stage1Seen === 0) {
        stage1Seen = stderrEvents.length;
        assert.ok(stdoutLines.length < 3, 'Final CallToolResult must not arrive before stage 1 completes');
        stage1Gate.resolve();
      } else if (stderrEvents.length === 4 && stage2Seen === 0) {
        stage2Seen = stderrEvents.length;
        assert.ok(stdoutLines.length < 3, 'Final CallToolResult must not arrive before stage 2 completes');
        stage2Gate.resolve();
      }
    }
  })();

  const [[code, signal]] = await Promise.all([once(proc, 'close'), readOut, readErr]);
  assert.equal(signal, null, 'Client terminated by ' + signal);
  assert.equal(code, 0, rawStderr.join('\n'));
  assert.equal(stage1Seen, 2, 'Stage 1 notifications were not delivered while request was pending');
  assert.equal(stage2Seen, 4, 'Stage 2 split notifications were not delivered while request was pending');

  const stagedStdout = assertCallStdout(stdoutLines.join('\n') + '\n');
  assert.equal(stagedStdout.res.content[0].text, 'staged-done');
  const validatedEvents = parseEventStderr(rawStderr.join('\n') + '\n');
  assert.deepEqual(validatedEvents.map(e => e.method), [
    'notifications/message',
    'notifications/progress',
    'notifications/message',
    'notifications/progress',
  ]);
  assert.deepEqual(validatedEvents[0].params, {
    level: 'info',
    logger: 'stage.1',
    data: { ok: true, count: 0, tags: ['ship', '⚓'], nested: { nil: null } },
  });
  assert.deepEqual(validatedEvents[1].params, {
    progressToken: stage1Tok,
    progress: 0.25,
    total: 1.5,
    message: 'quarter',
  });
  assert.deepEqual(validatedEvents[2].params, {
    level: 'notice',
    data: { line: 'a\nb "q" ⚓', empty: null, list: [1.5, false] },
  });
  assert.deepEqual(validatedEvents[3].params, {
    progressToken: stage1Tok,
    progress: 0.75,
    total: 1.5,
  });
  assertRequestMeta(requests.splice(0), { logLevel: 'info', progress: true });

  // Sub-scenario B: --inputs retry sends fresh integer progressToken and ignores stale token
  const retried = await runClient(t, [
    '--timeout-ms', '5000', '--inputs', '--log-level', 'notice', '--progress',
    '--call', 'stream', '{"mode":"retry"}', '--http', url,
  ]);
  assert.equal(retried.code, 0, retried.stderr);
  assert.equal(assertCallStdout(retried.stdout).res.content[0].text, 'retried-ok');
  const retryReqs = requests.splice(0);
  assertRequestMeta(retryReqs, { logLevel: 'notice', progress: true });
  const callReqs = retryReqs.filter(r => r.body.method === 'tools/call');
  assert.equal(callReqs.length, 2);
  const [tok1, tok2] = callReqs.map(r => r.body.params._meta.progressToken);
  assert.notEqual(tok1, tok2, 'Expected distinct progressToken across tools/call retries');
  const retryEvents = parseEventStderr(retried.stderr);
  assert.deepEqual(retryEvents.map(e => e.method), [
    'notifications/progress',
    'notifications/progress',
    'notifications/message',
  ]);
  assert.equal(retryEvents[0].params.progressToken, tok1);
  assert.equal(retryEvents[0].params.progress, 0.25);
  assert.equal(retryEvents[1].params.progressToken, tok2);
  assert.equal(retryEvents[1].params.progress, 0.75);
  assert.deepEqual(retryEvents[2].params, { level: 'notice', data: null });
});

test('threshold filtering, progress correlation, and suppression without flags', opts, async t => {
  const discoveryNoLogCap = {
    ...cacheBase,
    supportedVersions: [version],
    capabilities: { tools: {} },
    _meta: { 'io.modelcontextprotocol/serverInfo': { name: 'scripted-filter', version: '1.0.0' } },
  };
  const tools = [{ name: 'events', inputSchema: { type: 'object' } }];

  const { url, requests } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
    const { id, method, params } = body;
    if (method === 'server/discover') return sendJson(res, envelope(id, discoveryNoLogCap));
    if (method === 'tools/list') return sendJson(res, envelope(id, { ...cacheBase, tools }));

    const done = envelope(id, { resultType: 'complete', content: [{ type: 'text', text: params.arguments.mode }] });
    if (params.arguments.mode === 'logs') {
      return sendSse(
        res,
        ...SYSLOG.map(level => notif('notifications/message', { level, logger: 'all', data: { level } })),
        done,
      );
    }
    if (params.arguments.mode === 'progress') {
      const tok = params._meta.progressToken;
      return sendSse(
        res,
        notif('notifications/progress', { progressToken: tok + 1, progress: 0.1, message: 'wrong-int-first' }),
        notif('notifications/progress', { progressToken: String(tok), progress: 0.2, message: 'wrong-type-first' }),
        notif('notifications/progress', { progressToken: 'other', progress: 0.3, message: 'wrong-str' }),
        notif('notifications/progress', { progressToken: tok, progress: 0, total: 1, message: 'start' }),
        notif('notifications/progress', { progressToken: tok, progress: 0, total: 1, message: 'repeat-zero' }),
        notif('notifications/progress', { progressToken: tok, progress: 0.25, total: 1 }),
        notif('notifications/progress', { progressToken: tok, progress: 0.25, total: 1, message: 'repeat' }),
        notif('notifications/progress', { progressToken: tok, progress: 0.1, total: 1, message: 'decrease' }),
        notif('notifications/progress', { progressToken: String(tok), progress: 0.5, total: 1, message: 'wrong-type-mid' }),
        notif('notifications/progress', { progressToken: tok + 99, progress: 0.6, total: 1, message: 'wrong-int-mid' }),
        notif('notifications/progress', { progressToken: tok, progress: 0.5, total: 1, message: 'half' }),
        notif('notifications/progress', { progressToken: tok, progress: 0.49, total: 1, message: 'decrease-2' }),
        notif('notifications/progress', { progressToken: tok, progress: 1, message: 'done' }),
        notif('notifications/message', { level: 'emergency', data: 'unsolicited-log' }),
        done,
      );
    }
    if (params.arguments.mode === 'log-only') {
      return sendSse(
        res,
        notif('notifications/message', { level: 'info', data: 'kept' }),
        notif('notifications/progress', { progressToken: 1, progress: 0.5, total: 1 }),
        done,
      );
    }
    // Unsolicited notifications when neither flag is enabled.
    return sendSse(
      res,
      notif('notifications/message', { level: 'emergency', data: 'unsolicited' }),
      notif('notifications/progress', { progressToken: 1, progress: 0.5, total: 1 }),
      done,
    );
  });

  // 1. Threshold filtering across all 8 strict lower-case RFC 5424 syslog levels
  for (let i = 0; i < SYSLOG.length; i++) {
    const minLevel = SYSLOG[i];
    const r = await runClient(t, ['--log-level', minLevel, '--call', 'events', '{"mode":"logs"}', '--http', url]);
    assert.equal(r.code, 0, `${minLevel}: ${r.stderr}`);
    assertCallStdout(r.stdout);
    assertRequestMeta(requests.splice(0), { logLevel: minLevel, progress: false });
    const events = parseEventStderr(r.stderr);
    assert.deepEqual(events.map(e => e.params.level), SYSLOG.slice(i), `threshold ${minLevel}`);
  }

  // 2. Progress correlation: wrong token, wrong token type, repeated & decreasing updates, plus unsolicited log ignored
  const prog = await runClient(t, ['--progress', '--call', 'events', '{"mode":"progress"}', '--http', url]);
  assert.equal(prog.code, 0, prog.stderr);
  assertCallStdout(prog.stdout);
  const progReqs = requests.splice(0);
  assertRequestMeta(progReqs, { logLevel: undefined, progress: true });
  const callTok = progReqs.find(r => r.body.method === 'tools/call').body.params._meta.progressToken;
  const progEvents = parseEventStderr(prog.stderr);
  assert.ok(progEvents.every(e => e.method === 'notifications/progress'));
  assert.deepEqual(progEvents.map(e => e.params), [
    { progressToken: callTok, progress: 0, total: 1, message: 'start' },
    { progressToken: callTok, progress: 0.25, total: 1 },
    { progressToken: callTok, progress: 0.5, total: 1, message: 'half' },
    { progressToken: callTok, progress: 1, message: 'done' },
  ]);

  // 3. Single-flag isolation: --log-level ignores unsolicited progress
  const logOnly = await runClient(t, ['--log-level', 'info', '--call', 'events', '{"mode":"log-only"}', '--http', url]);
  assert.equal(logOnly.code, 0, logOnly.stderr);
  assertCallStdout(logOnly.stdout);
  assertRequestMeta(requests.splice(0), { logLevel: 'info', progress: false });
  const logOnlyEvents = parseEventStderr(logOnly.stderr);
  assert.deepEqual(logOnlyEvents.map(e => e.method), ['notifications/message']);
  assert.equal(logOnlyEvents[0].params.data, 'kept');

  // 4. No flags: metadata absent on discover/list/call and unsolicited notifications suppressed
  const plain = await runClient(t, ['--call', 'events', '{"mode":"unsolicited"}', '--http', url]);
  assert.equal(plain.code, 0, plain.stderr);
  assert.equal(plain.stderr, '');
  assertCallStdout(plain.stdout);
  assertRequestMeta(requests.splice(0), { logLevel: undefined, progress: false });
});

test('invalid --log-level CLI and malformed opted-in notifications fail nonzero', opts, async t => {
  const discovery = {
    ...cacheBase,
    supportedVersions: [version],
    capabilities: { tools: {}, logging: {} },
    _meta: { 'io.modelcontextprotocol/serverInfo': { name: 'scripted-bad', version: '1.0.0' } },
  };
  let nextBad = null;
  const { url, requests } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
    const { id, method, params } = body;
    if (method === 'server/discover') return sendJson(res, envelope(id, discovery));
    if (method === 'tools/list') return sendJson(res, envelope(id, { ...cacheBase, tools: [{ name: 't', inputSchema: { type: 'object' } }] }));
    const frame = typeof nextBad === 'function' ? nextBad(params._meta?.progressToken) : nextBad;
    return sendSse(res, frame, envelope(id, { resultType: 'complete', content: [{ type: 'text', text: 'should-not-print' }] }));
  });

  // Invalid --log-level CLI values (must reject before contacting server)
  for (const bad of ['INFO', 'Warning', 'warn', 'trace', 'fatal', '', ' info', 'debug\n']) {
    const r = await runClient(t, ['--log-level', bad, '--call', 't', '{}', '--http', url]);
    assert.notEqual(r.code, 0, `Expected nonzero for --log-level ${JSON.stringify(bad)}`);
    assert.equal(r.stdout, '', `Expected empty stdout for invalid --log-level ${JSON.stringify(bad)}`);
    assert.ok(r.stderr.trim().length > 0, `Expected diagnostic stderr for invalid --log-level ${JSON.stringify(bad)}`);
    assert.equal(requests.splice(0).length, 0, `Expected no HTTP requests for invalid --log-level ${JSON.stringify(bad)}`);
  }
  const missingArg = await runClient(t, ['--log-level']);
  assert.notEqual(missingArg.code, 0);
  assert.equal(missingArg.stdout, '');
  assert.ok(missingArg.stderr.trim().length > 0);

  // Malformed notifications/message for opted-in --log-level request
  for (const [label, frame] of [
    ['log missing params', { jsonrpc: '2.0', method: 'notifications/message' }],
    ['log non-object params', { jsonrpc: '2.0', method: 'notifications/message', params: 'bad' }],
    ['log missing level', { jsonrpc: '2.0', method: 'notifications/message', params: { data: 'hi' } }],
    ['log unknown level', { jsonrpc: '2.0', method: 'notifications/message', params: { level: 'fatal', data: 'hi' } }],
    ['log uppercase level', { jsonrpc: '2.0', method: 'notifications/message', params: { level: 'ERROR', data: 'hi' } }],
    ['log missing data', { jsonrpc: '2.0', method: 'notifications/message', params: { level: 'error' } }],
    ['log non-string logger', { jsonrpc: '2.0', method: 'notifications/message', params: { level: 'error', data: 'hi', logger: 42 } }],
    ['log non-object _meta', { jsonrpc: '2.0', method: 'notifications/message', params: { level: 'error', data: 'hi', _meta: [] } }],
  ]) {
    nextBad = frame;
    const r = await runClient(t, ['--timeout-ms', '4000', '--log-level', 'info', '--call', 't', '{}', '--http', url]);
    assert.notEqual(r.code, 0, label);
    assert.ok(r.stderr.trim().length > 0, label);
    assert.doesNotMatch(r.stderr, /timed out/i, label);
    if (r.stdout) assert.ok(parseRawStdout(r.stdout).length <= 2, `${label}: must not print CallToolResult`);
    requests.splice(0);
  }

  // Malformed notifications/progress for opted-in --progress request
  for (const [label, frame] of [
    ['progress missing params', { jsonrpc: '2.0', method: 'notifications/progress' }],
    ['progress non-object params', { jsonrpc: '2.0', method: 'notifications/progress', params: null }],
    ['progress missing token', { jsonrpc: '2.0', method: 'notifications/progress', params: { progress: 1 } }],
    ['progress boolean token', { jsonrpc: '2.0', method: 'notifications/progress', params: { progressToken: true, progress: 1 } }],
    ['progress float token', { jsonrpc: '2.0', method: 'notifications/progress', params: { progressToken: 1.5, progress: 1 } }],
    ['progress missing progress', tok => ({ jsonrpc: '2.0', method: 'notifications/progress', params: { progressToken: tok } })],
    ['progress non-number progress', tok => ({ jsonrpc: '2.0', method: 'notifications/progress', params: { progressToken: tok, progress: '50' } })],
    ['progress non-number total', tok => ({ jsonrpc: '2.0', method: 'notifications/progress', params: { progressToken: tok, progress: 1, total: '10' } })],
    ['progress non-string message', tok => ({ jsonrpc: '2.0', method: 'notifications/progress', params: { progressToken: tok, progress: 1, message: 123 } })],
    ['progress non-object _meta', tok => ({ jsonrpc: '2.0', method: 'notifications/progress', params: { progressToken: tok, progress: 1, _meta: 'bad' } })],
  ]) {
    nextBad = frame;
    const r = await runClient(t, ['--timeout-ms', '4000', '--progress', '--call', 't', '{}', '--http', url]);
    assert.notEqual(r.code, 0, label);
    assert.ok(r.stderr.trim().length > 0, label);
    assert.doesNotMatch(r.stderr, /timed out/i, label);
    if (r.stdout) assert.ok(parseRawStdout(r.stdout).length <= 2, `${label}: must not print CallToolResult`);
    requests.splice(0);
  }
});
