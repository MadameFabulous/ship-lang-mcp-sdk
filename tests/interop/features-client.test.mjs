import assert from 'node:assert/strict';
import { once } from 'node:events';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { validate, version } from './harness.mjs';
import { runClient } from './http-harness.mjs';
import { startOfficialHttpServer } from './fixtures/official-http-server.mjs';
import {
  cacheBase,
  envelope,
  rpcError,
  sendJson,
  startScriptedCatalogHttpServer,
} from './fixtures/catalog-scripted-http.mjs';
import {
  ack, badCompletions, badSubscriptions, fullDiscovery, graceful, notif, subMeta,
} from './fixtures/features-stdio.mjs';
import { createOfficialFeaturesServer, officialFeaturesInfo } from './fixtures/features-official.mjs';

const fixturePath = fileURLToPath(new URL('./fixtures/features-stdio.mjs', import.meta.url));
const officialStdio = [process.execPath, fixturePath, 'official'];
const scriptedStdio = (mode, submode) => [process.execPath, fixturePath, mode, ...(submode ? [submode] : [])];

const options = { timeout: 15000 };
// The CLI applies the same deadline to discovery (including Node startup)
// and the later request that the scripted peer deliberately leaves open.
const stdioStallTimeout = '1000';
const mediaType = h => (h ?? '').split(';', 1)[0].trim().toLowerCase();
const acceptTypes = h => (h ?? '').split(',').map(p => p.split(';', 1)[0].trim().toLowerCase());
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

const sseEvent = (msg, eol = '\n') => `data: ${JSON.stringify(msg)}${eol}${eol}`;
function sendSse(res, ...msgs) {
  res.writeHead(200, { 'content-type': 'text/event-stream' });
  res.end(msgs.map(m => (typeof m === 'string' ? m : sseEvent(m))).join(''));
}

const notificationSchemas = {
  'notifications/subscriptions/acknowledged': 'SubscriptionsAcknowledgedNotification',
  'notifications/tools/list_changed': 'ToolListChangedNotification',
  'notifications/prompts/list_changed': 'PromptListChangedNotification',
  'notifications/resources/list_changed': 'ResourceListChangedNotification',
  'notifications/resources/updated': 'ResourceUpdatedNotification',
};

function parseJsonLines(stdout) {
  assert.ok(stdout.endsWith('\n'), 'Expected newline-terminated JSON lines on stdout');
  return stdout.slice(0, -1).split('\n').map(line => JSON.parse(line));
}

function parseRawResults(stdout) {
  return parseJsonLines(stdout).map(value => {
    assert.equal(value.jsonrpc, undefined, 'Expected raw MCP result, not JSON-RPC envelope');
    assert.equal(value.result, undefined, 'Expected unwrapped MCP result');
    return value;
  });
}

function parseListenOutput(stdout, expectedId) {
  const lines = parseJsonLines(stdout);
  assert.ok(lines.length >= 2, `Expected discovery + at least ack, got ${lines.length} line(s)`);
  const [discover, ...notifications] = lines;
  assert.equal(discover.jsonrpc, undefined, 'Expected raw discovery result on line 1');
  assert.equal(discover.result, undefined, 'Expected unwrapped discovery result on line 1');
  validate('DiscoverResult', discover);
  assert.equal(discover.resultType, 'complete');
  for (const msg of notifications) {
    assert.equal(msg.jsonrpc, '2.0', 'Expected full JSON-RPC notification envelope');
    assert.equal(msg.id, undefined, 'Graceful result must not be printed as a notification');
    assert.equal(msg.result, undefined, 'Graceful result must not be printed as a notification');
    const schema = notificationSchemas[msg.method];
    assert.ok(schema, `Unexpected notification method: ${msg.method}`);
    validate(schema, msg);
    if (expectedId !== undefined) {
      assert.equal(msg.params?._meta?.['io.modelcontextprotocol/subscriptionId'], expectedId);
    }
  }
  assert.equal(notifications[0].method, 'notifications/subscriptions/acknowledged');
  return { discover, notifications };
}

const sentFrames = stderr =>
  stderr.split('\n').filter(line => line.startsWith('WIRE ')).map(line => JSON.parse(line.slice(5)));

const nonWireStderr = stderr =>
  stderr.split('\n').filter(line => line && !line.startsWith('WIRE ') && line !== 'EOF').join('\n');

function assertStdioCancellation(stderr, method) {
  const frames = sentFrames(stderr);
  assert.deepEqual(frames.map(frame => frame.method), ['server/discover', method, 'notifications/cancelled']);
  const [, request, cancel] = frames;
  validate('CancelledNotification', cancel);
  assert.equal(cancel.params.requestId, request.id);
  return request.id;
}

function assertClientMeta(req) {
  const meta = req.params?._meta;
  assert.equal(meta?.['io.modelcontextprotocol/protocolVersion'], version);
  assert.deepEqual(meta?.['io.modelcontextprotocol/clientCapabilities'], {});
  assert.equal(meta?.['io.modelcontextprotocol/clientInfo']?.name, 'ship-mcp-client');
}

async function runCompleteOk(t, query, targetArgs, { allowWireStderr = false } = {}) {
  const r = await runClient(t, ['--complete', JSON.stringify(query), ...targetArgs]);
  assert.equal(r.code, 0, `Expected exit 0, got ${r.code}: ${r.stderr}`);
  assert.equal(allowWireStderr ? nonWireStderr(r.stderr) : r.stderr, '');
  const lines = parseRawResults(r.stdout);
  assert.equal(lines.length, 2, 'Expected raw discovery + raw complete result on two stdout lines');
  const [discover, result] = lines;
  validate('DiscoverResult', discover);
  validate('CompleteResult', result);
  assert.equal(discover.resultType, 'complete');
  assert.equal(result.resultType, 'complete');
  return { discover, result, stderr: r.stderr };
}

test('native client completes prompt and resource arguments with context against official TS server (stdio & HTTP)', options, async t => {
  const queries = [
    [
      { ref: { type: 'ref/prompt', name: 'code_review' }, argument: { name: 'language', value: 'py' } },
      ['python', 'pytorch'],
    ],
    [
      {
        ref: { type: 'ref/prompt', name: 'code_review' },
        argument: { name: 'framework', value: 'f' },
        context: { arguments: { language: 'python' } },
      },
      ['flask', 'fastapi'],
    ],
    [
      {
        ref: { type: 'ref/prompt', name: 'code_review' },
        argument: { name: 'framework', value: 'a' },
        context: { arguments: { language: 'rust' } },
      },
      ['axum', 'actix'],
    ],
    [
      { ref: { type: 'ref/resource', uri: 'ship://docs/{lang}/{topic}' }, argument: { name: 'lang', value: 'e' } },
      ['en', 'es'],
    ],
    [
      {
        ref: { type: 'ref/resource', uri: 'ship://docs/{lang}/{topic}' },
        argument: { name: 'topic', value: 'c' },
        context: { arguments: { lang: 'fr' } },
      },
      ['café-⚓'],
    ],
  ];

  const missingQueries = [
    { ref: { type: 'ref/prompt', name: 'missing' }, argument: { name: 'x', value: '' } },
    { ref: { type: 'ref/resource', uri: 'ship://missing/{x}' }, argument: { name: 'x', value: '' } },
  ];

  for (const mode of ['stdio', 'json', 'sse']) {
    const server = mode === 'stdio' ? null : await startOfficialHttpServer({ responseMode: mode, factory: createOfficialFeaturesServer });
    if (server) t.after(() => server.close());
    const target = server ? ['--http', server.url] : officialStdio;
    for (const [query, expected] of queries) {
      const { discover, result } = await runCompleteOk(t, query, target);
      assert.ok(discover.supportedVersions.includes(version));
      assert.deepEqual(discover._meta['io.modelcontextprotocol/serverInfo'], officialFeaturesInfo);
      assert.equal(typeof discover.capabilities.completions, 'object');
      assert.deepEqual(result.completion.values, expected);
      assert.equal(result.completion.hasMore, false);
    }
    for (const query of missingQueries) {
      const r = await runClient(t, ['--complete', JSON.stringify(query), ...target]);
      assert.notEqual(r.code, 0);
      assert.match(r.stderr, /-32602/);
      if (r.stdout) assert.ok(parseRawResults(r.stdout).length <= 1);
    }
    if (!server) continue;
    const expectedMedia = mode === 'sse' ? 'text/event-stream' : 'application/json';
    assert.ok(!server.seen.some(e => e.headers['mcp-method'] === 'tools/list'), 'Complete mode must not call tools/list');
    for (const ex of server.seen) {
      assert.equal(ex.method, 'POST');
      assert.equal(ex.headers['mcp-protocol-version'], version);
      const accepted = acceptTypes(ex.headers.accept);
      assert.ok(accepted.includes('application/json') && accepted.includes('text/event-stream'));
      assert.equal(ex.headers['mcp-name'], undefined);
      if (ex.status === 200) assert.equal(mediaType(ex.contentType), expectedMedia);
    }
    assert.ok(server.seen.some(e => e.headers['mcp-method'] === 'completion/complete'));
  }
});

test('scripted completions verify wire metadata, split SSE, bad CLI/server payloads, missing cap and timeouts', options, async t => {
  const query = {
    ref: { type: 'ref/prompt', name: 'code_review' },
    argument: { name: 'framework', value: 'fl' },
    context: { arguments: { language: 'python' } },
  };

  // Valid scripted stdio + wire validation
  const stdioOk = await runCompleteOk(t, query, scriptedStdio('complete-ok'), { allowWireStderr: true });
  assert.match(stdioOk.stderr, /\bEOF\b/);
  assert.deepEqual(stdioOk.result.completion, { values: ['python:fl-⚓', 'flask'], total: 5, hasMore: true });
  const stdioSent = sentFrames(stdioOk.stderr);
  assert.deepEqual(stdioSent.map(r => r.method), ['server/discover', 'completion/complete']);
  validate('DiscoverRequest', stdioSent[0]);
  validate('CompleteRequest', stdioSent[1]);
  assertClientMeta(stdioSent[0]);
  assertClientMeta(stdioSent[1]);
  assert.deepEqual(stdioSent[1].params.ref, query.ref);
  assert.deepEqual(stdioSent[1].params.argument, query.argument);
  assert.deepEqual(stdioSent[1].params.context, query.context);

  // Valid scripted HTTP split SSE (split mid-UTF-8 character ⚓)
  const { url: splitUrl, requests: splitReqs } = await startScriptedCatalogHttpServer(t, async ({ body }, res) => {
    if (body.method === 'server/discover') return sendJson(res, envelope(body.id, fullDiscovery));
    res.socket?.setNoDelay(true);
    res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
    res.write(': keepalive\r\n\r\n');
    const frame = Buffer.from(
      sseEvent(envelope(body.id, {
        resultType: 'complete',
        completion: { values: ['café-⚓', 'flask'], total: 5, hasMore: true },
      }), '\r\n'),
    );
    const split = frame.indexOf('⚓') + 1;
    res.write(frame.subarray(0, split));
    await delay(10);
    res.end(frame.subarray(split));
  });
  const httpOk = await runCompleteOk(t, query, ['--http', splitUrl]);
  assert.deepEqual(httpOk.result.completion, { values: ['café-⚓', 'flask'], total: 5, hasMore: true });
  assert.deepEqual(splitReqs.map(r => r.body.method), ['server/discover', 'completion/complete']);
  validate('CompleteRequest', splitReqs[1].body);
  assertClientMeta(splitReqs[1].body);
  assert.equal(splitReqs[1].headers['mcp-method'], 'completion/complete');
  assert.equal(splitReqs[1].headers['mcp-name'], undefined);

  // Bad CLI --complete payloads
  splitReqs.splice(0);
  for (const [badJson, pattern] of [
    ['{bad', /Expected valid JSON after --complete/],
    ['[]', /Expected a params object/],
    ['{}', /Expected a ref object/],
    [JSON.stringify({ argument: { name: 'a', value: 'v' } }), /Expected a ref object/],
    [JSON.stringify({ ref: { type: 'ref/tool', name: 't' }, argument: { name: 'a', value: 'v' } }), /Expected ref\.type/],
    [JSON.stringify({ ref: { type: 'ref/prompt', name: '' }, argument: { name: 'a', value: 'v' } }), /Expected a nonempty prompt reference name/],
    [JSON.stringify({ ref: { type: 'ref/resource', uri: '' }, argument: { name: 'a', value: 'v' } }), /Expected a nonempty resource reference URI/],
    [JSON.stringify({ ref: { type: 'ref/prompt', name: 'p' } }), /Expected an argument object/],
    [JSON.stringify({ ref: { type: 'ref/prompt', name: 'p' }, argument: { name: 'a', value: 42 } }), /Expected a string argument value/],
    [JSON.stringify({ ref: { type: 'ref/prompt', name: 'p' }, argument: { name: 'a', value: 'v' }, context: { arguments: { k: 1 } } }), /Expected a string value for context argument/],
  ]) {
    const r = await runClient(t, ['--complete', badJson, '--http', splitUrl]);
    assert.notEqual(r.code, 0, `Expected bad --complete payload rejection: ${badJson}`);
    assert.match(r.stderr, pattern, `Unexpected stderr for bad --complete payload: ${badJson}`);
    assert.equal(splitReqs.length, 0, `Bad --complete CLI payload must not contact server: ${badJson}`);
  }

  for (const [label, reply] of Object.entries(badCompletions)) {
    const { url } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
      if (body.method === 'server/discover') return sendJson(res, envelope(body.id, fullDiscovery));
      const payload = reply(body.id);
      sendJson(res, payload, payload.error?.code === -32601 ? 404 : 200);
    });
    for (const target of [scriptedStdio('complete-bad', label), ['--http', url]]) {
      const r = await runClient(t, ['--complete', JSON.stringify(query), ...target]);
      assert.notEqual(r.code, 0, label);
      const diagnostic = nonWireStderr(r.stderr);
      assert.ok(diagnostic.trim(), label);
      if (label.startsWith('rpc')) assert.ok(diagnostic.includes(label.slice(3)), label);
      assert.doesNotMatch(diagnostic, /timed out/i);
    }
  }

  // Missing completions capability (stdio & HTTP)
  const noCapStdio = await runClient(t, ['--complete', JSON.stringify(query), ...scriptedStdio('complete-no-cap')]);
  assert.notEqual(noCapStdio.code, 0);
  assert.match(nonWireStderr(noCapStdio.stderr), /Server does not advertise completions/);
  assert.deepEqual(sentFrames(noCapStdio.stderr).map(f => f.method), ['server/discover']);

  const { url: noCapUrl, requests: noCapReqs } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
    if (body.method === 'server/discover') return sendJson(res, envelope(body.id, { ...cacheBase, supportedVersions: [version], capabilities: {} }));
    return sendJson(res, rpcError(body.id, -32601, 'Not supported'), 404);
  });
  const noCapHttp = await runClient(t, ['--complete', JSON.stringify(query), '--http', noCapUrl]);
  assert.notEqual(noCapHttp.code, 0);
  assert.match(noCapHttp.stderr, /Server does not advertise completions/);
  assert.deepEqual(noCapReqs.map(r => r.body.method), ['server/discover']);

  // Completion timeouts (stdio sends notifications/cancelled; HTTP closes SSE without cancel POST)
  const stdioTimed = await runClient(t, ['--timeout-ms', stdioStallTimeout, '--complete', JSON.stringify(query), ...scriptedStdio('complete-stall')]);
  assert.notEqual(stdioTimed.code, 0);
  assert.match(nonWireStderr(stdioTimed.stderr), /timed out/i);
  assert.match(stdioTimed.stderr, /\bEOF\b/);
  assertStdioCancellation(stdioTimed.stderr, 'completion/complete');

  let httpClosed;
  const { url: stallUrl, requests: stallReqs } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
    if (body.method === 'server/discover') return sendJson(res, envelope(body.id, fullDiscovery));
    httpClosed = once(res, 'close');
    res.writeHead(200, { 'content-type': 'text/event-stream' });
    res.write(': waiting\n\n');
  });
  const httpTimed = await runClient(t, ['--timeout-ms', '250', '--complete', JSON.stringify(query), '--http', stallUrl]);
  assert.notEqual(httpTimed.code, 0);
  assert.match(httpTimed.stderr, /timed out/i);
  await httpClosed;
  assert.equal(stallReqs.length, 2);
});

test('subscriptions handle all filters, partial ack, graceful close, and split & coalesced frames (stdio & HTTP)', options, async t => {
  const allFilter = {
    toolsListChanged: true,
    promptsListChanged: true,
    resourcesListChanged: true,
    resourceSubscriptions: ['ship://docs/readme'],
  };

  // Stdio: all 4 notification types + graceful close (no result printed)
  const stdioAll = await runClient(t, ['--listen', JSON.stringify(allFilter), ...scriptedStdio('sub-graceful', 'all')]);
  assert.equal(stdioAll.code, 0, stdioAll.stderr);
  assert.equal(nonWireStderr(stdioAll.stderr), '');
  assert.match(stdioAll.stderr, /\bEOF\b/);
  const stdioReqs = sentFrames(stdioAll.stderr);
  assert.deepEqual(stdioReqs.map(r => r.method), ['server/discover', 'subscriptions/listen']);
  validate('SubscriptionsListenRequest', stdioReqs[1]);
  assertClientMeta(stdioReqs[1]);
  assert.deepEqual(stdioReqs[1].params.notifications, allFilter);
  const { notifications: stdioNotifs } = parseListenOutput(stdioAll.stdout, stdioReqs[1].id);
  assert.deepEqual(stdioNotifs.map(n => n.method), [
    'notifications/subscriptions/acknowledged',
    'notifications/tools/list_changed',
    'notifications/prompts/list_changed',
    'notifications/resources/list_changed',
    'notifications/resources/updated',
  ]);
  assert.deepEqual(stdioNotifs[0].params.notifications, allFilter);
  assert.equal(stdioNotifs[4].params.uri, 'ship://docs/readme');

  // Stdio: empty graceful close (ack only -> result -> exit 0)
  const stdioEmpty = await runClient(t, ['--listen', JSON.stringify({ toolsListChanged: true }), ...scriptedStdio('sub-graceful', 'empty')]);
  assert.equal(stdioEmpty.code, 0, stdioEmpty.stderr);
  assert.equal(nonWireStderr(stdioEmpty.stderr), '');
  const emptyParsed = parseListenOutput(stdioEmpty.stdout, sentFrames(stdioEmpty.stderr)[1].id);
  assert.equal(emptyParsed.notifications.length, 1);

  // Stdio: partial server ack (subset of requested filter)
  const partialReq = { toolsListChanged: true, promptsListChanged: true };
  const stdioPartial = await runClient(t, ['--listen', JSON.stringify(partialReq), ...scriptedStdio('sub-graceful', 'partial')]);
  assert.equal(stdioPartial.code, 0, stdioPartial.stderr);
  assert.equal(nonWireStderr(stdioPartial.stderr), '');
  const partialParsed = parseListenOutput(stdioPartial.stdout, sentFrames(stdioPartial.stderr)[1].id);
  assert.deepEqual(partialParsed.notifications[0].params.notifications, { toolsListChanged: true });
  assert.deepEqual(partialParsed.notifications.map(n => n.method), [
    'notifications/subscriptions/acknowledged',
    'notifications/tools/list_changed',
  ]);

  // Stdio: coalesced CRLF write containing ack + 2 events + graceful result
  const coalescedFilter = { toolsListChanged: true, resourceSubscriptions: ['ship://docs/readme'] };
  const stdioCoal = await runClient(t, ['--listen', JSON.stringify(coalescedFilter), ...scriptedStdio('sub-graceful', 'coalesced')]);
  assert.equal(stdioCoal.code, 0, stdioCoal.stderr);
  assert.equal(nonWireStderr(stdioCoal.stderr), '');
  const coalParsed = parseListenOutput(stdioCoal.stdout, sentFrames(stdioCoal.stderr)[1].id);
  assert.deepEqual(coalParsed.notifications.map(n => n.method), [
    'notifications/subscriptions/acknowledged',
    'notifications/tools/list_changed',
    'notifications/resources/updated',
  ]);
  assert.equal(coalParsed.notifications[1].params._meta['example.com/note'], 'Ship ⚓');

  // HTTP: split SSE (BOM, keepalive, event: message, split mid-UTF-8 ⚓, multi-line data:, split graceful result)
  const { url: splitUrl, requests: splitReqs } = await startScriptedCatalogHttpServer(t, async ({ body }, res) => {
    if (body.method === 'server/discover') return sendJson(res, envelope(body.id, fullDiscovery));
    res.socket?.setNoDelay(true);
    res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
    const id = body.id;
    const ackLine = Buffer.from('\uFEFF: keepalive\r\n\r\nevent: message\r\n' + sseEvent(ack(id, allFilter), '\r\n'));
    const toolLine = Buffer.from(
      sseEvent(notif('notifications/tools/list_changed', { _meta: subMeta(id, { 'example.com/note': 'Ship ⚓' }) }), '\r\n'),
    );
    const splitAck = Math.floor(ackLine.length / 2);
    const splitUtf8 = toolLine.indexOf('⚓') + 1;
    const promptJson = JSON.stringify(notif('notifications/prompts/list_changed', { _meta: subMeta(id) }));
    const cut = promptJson.indexOf(',') + 1;
    const multiData = `data: ${promptJson.slice(0, cut)}\r\ndata: ${promptJson.slice(cut)}\r\n\r\n`;
    const resEvents =
      sseEvent(notif('notifications/resources/list_changed', { _meta: subMeta(id) })) +
      sseEvent(notif('notifications/resources/updated', { _meta: subMeta(id), uri: 'ship://docs/readme' }));
    const endLine = Buffer.from(sseEvent(graceful(id), '\r\n'));
    const splitEnd = Math.floor(endLine.length / 2);

    res.write(ackLine.subarray(0, splitAck));
    await delay(10);
    res.write(Buffer.concat([ackLine.subarray(splitAck), toolLine.subarray(0, splitUtf8)]));
    await delay(10);
    res.write(Buffer.concat([toolLine.subarray(splitUtf8), Buffer.from(multiData + resEvents), endLine.subarray(0, splitEnd)]));
    await delay(10);
    res.end(endLine.subarray(splitEnd));
  });

  const httpSplit = await runClient(t, ['--listen', JSON.stringify(allFilter), '--http', splitUrl]);
  assert.equal(httpSplit.code, 0, httpSplit.stderr);
  assert.equal(httpSplit.stderr, '');
  assert.deepEqual(splitReqs.map(r => r.body.method), ['server/discover', 'subscriptions/listen']);
  validate('SubscriptionsListenRequest', splitReqs[1].body);
  assertClientMeta(splitReqs[1].body);
  assert.equal(splitReqs[1].headers['mcp-method'], 'subscriptions/listen');
  assert.equal(splitReqs[1].headers['mcp-name'], undefined);
  assert.equal(splitReqs[1].headers['mcp-protocol-version'], version);
  const httpSplitOut = parseListenOutput(httpSplit.stdout, splitReqs[1].body.id);
  assert.deepEqual(httpSplitOut.notifications.map(n => n.method), [
    'notifications/subscriptions/acknowledged',
    'notifications/tools/list_changed',
    'notifications/prompts/list_changed',
    'notifications/resources/list_changed',
    'notifications/resources/updated',
  ]);
  assert.equal(httpSplitOut.notifications[1].params._meta['example.com/note'], 'Ship ⚓');

  // HTTP: coalesced SSE (ack + 2 events + graceful result in a single write) + partial ack + empty close
  for (const [label, filter, events] of [
    ['coalesced', coalescedFilter, id => [
      ack(id, coalescedFilter),
      notif('notifications/tools/list_changed', { _meta: subMeta(id) }),
      notif('notifications/resources/updated', { _meta: subMeta(id), uri: 'ship://docs/readme' }),
      graceful(id),
    ]],
    ['partial ack', partialReq, id => [
      ack(id, { toolsListChanged: true }),
      notif('notifications/tools/list_changed', { _meta: subMeta(id) }),
      graceful(id),
    ]],
    ['empty graceful', { toolsListChanged: true }, id => [ack(id, { toolsListChanged: true }), graceful(id)]],
  ]) {
    const { url, requests } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
      if (body.method === 'server/discover') return sendJson(res, envelope(body.id, fullDiscovery));
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      res.end(events(body.id).map(m => sseEvent(m)).join(''));
    });
    const r = await runClient(t, ['--listen', JSON.stringify(filter), '--http', url]);
    assert.equal(r.code, 0, `${label}: ${r.stderr}`);
    assert.equal(r.stderr, '');
    const parsed = parseListenOutput(r.stdout, requests[1].body.id);
    assert.equal(parsed.notifications.length, events(requests[1].body.id).length - 1, label);
  }
});

test('subscriptions cancel promptly on --count N and enforce pre-ack/post-ack timeouts (stdio & HTTP)', options, async t => {
  const filter = { toolsListChanged: true };
  const filterArg = JSON.stringify(filter);

  // Stdio --count 1 (ack only), --count 3 (paced), --count 2 (coalesced burst of 4)
  for (const [submode, count] of [['paced', 1], ['paced', 3], ['coalesced', 2]]) {
    const r = await runClient(t, ['--listen', filterArg, '--count', String(count), ...scriptedStdio('sub-stream', submode)]);
    assert.equal(r.code, 0, `stdio --count ${count} (${submode}): ${r.stderr}`);
    assert.equal(nonWireStderr(r.stderr), '');
    assert.match(r.stderr, /\bEOF\b/);
    const id = assertStdioCancellation(r.stderr, 'subscriptions/listen');
    const { notifications } = parseListenOutput(r.stdout, id);
    assert.equal(notifications.length, count, `Expected exactly ${count} notification(s) incl ack`);
  }

  // HTTP --count 1 (open stream), --count 3 (paced open stream), --count 2 (coalesced SSE burst of 4)
  for (const [mode, count] of [['paced', 1], ['paced', 3], ['coalesced', 2]]) {
    let closed;
    const { url, requests } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
      if (body.method === 'server/discover') return sendJson(res, envelope(body.id, fullDiscovery));
      closed = once(res, 'close');
      const timers = [];
      res.on('close', () => { for (const timer of timers) clearTimeout(timer); });
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      const id = body.id;
      if (mode === 'coalesced') {
        res.write(
          sseEvent(ack(id, filter)) +
          sseEvent(notif('notifications/tools/list_changed', { _meta: subMeta(id, { 'example.com/seq': 1 }) })) +
          sseEvent(notif('notifications/tools/list_changed', { _meta: subMeta(id, { 'example.com/seq': 2 }) })) +
          sseEvent(notif('notifications/tools/list_changed', { _meta: subMeta(id, { 'example.com/seq': 3 }) })),
        );
      } else {
        res.write(sseEvent(ack(id, filter)));
        for (let seq = 1; seq <= 5; seq += 1) {
          timers.push(setTimeout(() => {
            if (!res.destroyed && !res.writableEnded) {
              res.write(sseEvent(notif('notifications/tools/list_changed', { _meta: subMeta(id, { 'example.com/seq': seq }) })));
            }
          }, seq * 25));
        }
      }
    });

    const r = await runClient(t, ['--listen', filterArg, '--count', String(count), '--http', url]);
    assert.equal(r.code, 0, `http --count ${count} (${mode}): ${r.stderr}`);
    assert.equal(r.stderr, '');
    await closed;
    assert.equal(requests.length, 2, 'HTTP cancellation closes SSE stream without an extra POST');
    const { notifications } = parseListenOutput(r.stdout, requests[1].body.id);
    assert.equal(notifications.length, count, `Expected exactly ${count} notification(s) incl ack`);
  }

  // Stdio timeouts (pre-ack and post-ack, with and without --count)
  for (const [submode, extra] of [
    ['stall-ack', []],
    ['stall-after-ack', []],
    ['stall-after-ack', ['--count', '2']],
  ]) {
    const r = await runClient(t, ['--timeout-ms', stdioStallTimeout, '--listen', filterArg, ...extra, ...scriptedStdio('sub-stream', submode)]);
    assert.notEqual(r.code, 0, `Expected stdio timeout for ${submode}`);
    assert.match(nonWireStderr(r.stderr), /timed out/i);
    assert.match(r.stderr, /\bEOF\b/);
    const id = assertStdioCancellation(r.stderr, 'subscriptions/listen');
    if (submode === 'stall-ack') {
      const lines = parseRawResults(r.stdout);
      assert.equal(lines.length, 1, 'Only discovery should complete before the acknowledgment');
      validate('DiscoverResult', lines[0]);
    } else {
      const { notifications } = parseListenOutput(r.stdout, id);
      assert.equal(notifications.length, 1, 'Expected only the acknowledgment before timeout');
    }
  }

  // HTTP timeouts (pre-ack and post-ack, with and without --count)
  for (const [sendAck, extra] of [[false, []], [true, []], [true, ['--count', '2']]]) {
    let closed;
    const { url, requests } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
      if (body.method === 'server/discover') return sendJson(res, envelope(body.id, fullDiscovery));
      closed = once(res, 'close');
      res.writeHead(200, { 'content-type': 'text/event-stream' });
      res.write(sendAck ? sseEvent(ack(body.id, filter)) : ': waiting\n\n');
    });
    const r = await runClient(t, ['--timeout-ms', '250', '--listen', filterArg, ...extra, '--http', url]);
    assert.notEqual(r.code, 0);
    assert.match(r.stderr, /timed out/i);
    await closed;
    assert.equal(requests.length, 2);
  }

  // Bad CLI --listen filters and --count values
  const { url: dummyUrl, requests: dummyReqs } = await startScriptedCatalogHttpServer(t, ({ body }, res) =>
    sendJson(res, envelope(body.id, fullDiscovery)),
  );
  for (const [badArgs, pattern] of [
    [['--listen', '{bad'], /Expected valid JSON after --listen/],
    [['--listen', '[]'], /Expected notifications object/],
    [['--listen', JSON.stringify({ toolsListChanged: 'yes' })], /Expected boolean toolsListChanged/],
    [['--listen', JSON.stringify({ resourceSubscriptions: [42] })], /Expected string URIs in resourceSubscriptions/],
    [['--listen', filterArg, '--count', '0'], /Expected a positive --count/],
    [['--listen', filterArg, '--count', '-1'], /Expected a positive --count/],
    [['--listen', filterArg, '--count', 'abc'], /Expected a positive --count/],
  ]) {
    const r = await runClient(t, [...badArgs, '--http', dummyUrl]);
    assert.notEqual(r.code, 0, `Expected CLI rejection for ${badArgs.join(' ')}`);
    assert.match(r.stderr, pattern, `Unexpected stderr for ${badArgs.join(' ')}`);
    assert.equal(dummyReqs.length, 0, `Bad CLI args must not contact server: ${badArgs.join(' ')}`);
  }
});

test('subscriptions reject ack-first violations, abrupt closes, wrong IDs and unrequested events (stdio & HTTP)', options, async t => {
  for (const [label, reply] of Object.entries(badSubscriptions)) {
    const filter = label === 'unrequested URI' ? { resourceSubscriptions: ['ship://docs/readme'] } : { toolsListChanged: true };
    const { url } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
      if (body.method === 'server/discover') return sendJson(res, envelope(body.id, fullDiscovery));
      const messages = reply(body.id);
      if (messages[0]?.error) return sendJson(res, messages[0], 404);
      sendSse(res, ...messages);
    });
    for (const target of [scriptedStdio('sub-bad', label), ['--http', url]]) {
      const r = await runClient(t, ['--listen', JSON.stringify(filter), ...target]);
      assert.notEqual(r.code, 0, label);
      const diagnostic = nonWireStderr(r.stderr);
      assert.ok(diagnostic.trim(), label);
      assert.doesNotMatch(diagnostic, /timed out/i);
      if (label === 'rpc-32601') assert.match(diagnostic, /-32601/);
      if (r.stdout && label !== 'abrupt after ack') {
        const printed = parseJsonLines(r.stdout).slice(1);
        assert.ok(printed.length <= 1, label);
        for (const msg of printed) assert.equal(msg.method, 'notifications/subscriptions/acknowledged', label);
      }
    }
  }

  const { url } = await startScriptedCatalogHttpServer(t, ({ body }, res) =>
    sendJson(res, body.method === 'server/discover' ? envelope(body.id, fullDiscovery) : graceful(body.id)));
  const r = await runClient(t, ['--listen', '{}', '--http', url]);
  assert.notEqual(r.code, 0);
  assert.match(r.stderr, /SSE/);
});
