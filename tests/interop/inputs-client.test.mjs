import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { createInterface } from 'node:readline';
import { text } from 'node:stream/consumers';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { validate, version } from './harness.mjs';
import { runClient } from './http-harness.mjs';
import { startOfficialHttpServer } from './fixtures/official-http-server.mjs';
import { cacheBase, encodeHeader, envelope, sendJson, startScriptedCatalogHttpServer } from './fixtures/catalog-scripted-http.mjs';
import { createOfficialInputsServer, inputsServerInfo } from './fixtures/inputs-stdio.mjs';

const fixturePath = fileURLToPath(new URL('./fixtures/inputs-stdio.mjs', import.meta.url));
const caps = { sampling: {}, elicitation: { form: {}, url: {} }, roots: {} };
const opts = { timeout: 15000 };
const media = h => (h ?? '').split(';', 1)[0].trim().toLowerCase();
const discovery = {
  ...cacheBase, supportedVersions: [version], capabilities: { tools: {}, resources: {}, prompts: {} },
  _meta: { 'io.modelcontextprotocol/serverInfo': { name: 'scripted-inputs', version: '1.0.0' } },
};
const sampleOk = (s = 'sampled') => ({ model: 'local', role: 'assistant', content: { type: 'text', text: s }, stopReason: 'endTurn' });

function parseRaw(stdout) {
  assert.ok(stdout.endsWith('\n'), 'Expected newline-terminated JSON lines on stdout');
  return stdout.slice(0, -1).split('\n').map(line => {
    const v = JSON.parse(line);
    assert.equal(v.jsonrpc, undefined);
    assert.equal(v.result, undefined);
    assert.notEqual(v.resultType, 'input_required', 'Must not print intermediate input_required');
    return v;
  });
}

function assertMeta(req, expected = caps) {
  const m = req.params?._meta;
  assert.equal(m?.['io.modelcontextprotocol/protocolVersion'], version);
  assert.deepEqual(m?.['io.modelcontextprotocol/clientCapabilities'], expected);
  assert.equal(m?.['io.modelcontextprotocol/clientInfo']?.name, 'ship-mcp-client');
}

async function startConsentProbe(t) {
  let hits = 0;
  const server = createServer((_, res) => { hits++; res.writeHead(200).end('ok'); });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => { server.close(); server.closeAllConnections(); });
  return { url: `http://127.0.0.1:${server.address().port}/consent`, hits: () => hits };
}

async function runInteractive(t, args, respond, timeout = 8000) {
  const proc = spawn(process.env.CLIENT, args, { stdio: ['pipe', 'pipe', 'pipe'], timeout });
  proc.stdin.on('error', () => {});
  t.after(() => proc.kill('SIGKILL'));
  const prompts = [], diagnostics = [], rawStderr = [];
  const readErr = (async () => {
    for await (const line of createInterface({ input: proc.stderr })) {
      rawStderr.push(line);
      let msg;
      try { msg = JSON.parse(line); } catch {}
      if (msg && typeof msg === 'object' && !Array.isArray(msg) && typeof msg.key === 'string' && typeof msg.method === 'string') {
        assert.ok(typeof msg.server === 'string' && msg.server.length > 0, 'Expected non-empty server label');
        assert.ok(msg.params && typeof msg.params === 'object' && !Array.isArray(msg.params), 'Expected params object');
        prompts.push(msg);
        const reply = respond?.(msg, prompts.length - 1);
        if (reply === null) proc.stdin.end();
        else if (typeof reply === 'string') proc.stdin.write(reply + '\n');
        else if (reply !== undefined) proc.stdin.write(JSON.stringify(reply) + '\n');
      } else if (line) diagnostics.push(line);
    }
  })();
  const [[code, signal], stdout] = await Promise.all([once(proc, 'close'), text(proc.stdout), readErr]);
  assert.equal(signal, null, 'Client terminated by ' + signal);
  return { code, stdout, stderr: rawStderr.join('\n'), prompts, diagnostics };
}

test('native client fulfills multi-round inputs against official TS server 2.5.0 (stdio & HTTP JSON/SSE)', opts, async t => {
  const probe = await startConsentProbe(t);
  for (const mode of ['stdio', 'json', 'sse']) {
    const srv = mode === 'stdio' ? null : await startOfficialHttpServer({ responseMode: mode, factory: () => createOfficialInputsServer(probe.url) });
    if (srv) t.after(() => srv.close());
    const target = srv ? ['--http', srv.url] : [process.execPath, fixturePath, probe.url];

    // --call: multi-key (form + roots) -> consecutive round (sampling)
    const call = await runInteractive(t, ['--timeout-ms', '5000', '--inputs', '--call', 'review', '{"topic":"ship ⚓"}', ...target], p =>
      p.key === 'form' ? { action: 'accept', content: { actor: 'Ada', ok: true } }
      : p.key === 'ws' ? { roots: [{ uri: 'file:///workspace/ship', name: 'Ship' }] } : sampleOk('looks good'));
    assert.equal(call.code, 0, `${mode}: ${call.stderr}`);
    assert.deepEqual(call.diagnostics, []);
    assert.deepEqual(call.prompts.slice(0, 2).map(p => p.key).sort(), ['form', 'ws']);
    assert.equal(call.prompts[2].key, 'draft');
    const [disc, list, res] = parseRaw(call.stdout);
    validate('DiscoverResult', disc); validate('ListToolsResult', list); validate('CallToolResult', res);
    assert.deepEqual(disc._meta['io.modelcontextprotocol/serverInfo'], inputsServerInfo);
    assert.equal(res.content[0].text, 'ship ⚓|step2|Ada|true|file:///workspace/ship|looks good');

    // --call decline, --read sampling, --prompt URL elicitation (accept & cancel, no auto-browse), plain --call (-32021)
    const dec = await runInteractive(t, ['--inputs', '--call', 'review', '{"topic":"x"}', ...target], p =>
      p.key === 'form' ? { action: 'decline' } : { roots: [] });
    assert.equal(dec.code, 0, dec.stderr);
    assert.deepEqual(dec.diagnostics, []);
    assert.equal(parseRaw(dec.stdout)[2].content[0].text, 'aborted:decline');

    const rd = await runInteractive(t, ['--inputs', '--read', 'ship://inputs/report', ...target], p => {
      assert.equal(p.method, 'sampling/createMessage');
      return sampleOk('summary');
    });
    assert.equal(rd.code, 0, rd.stderr);
    assert.deepEqual(rd.diagnostics, []);
    const rdOut = parseRaw(rd.stdout);
    assert.equal(rdOut.length, 2);
    validate('ReadResourceResult', rdOut[1]);
    assert.equal(rdOut[1].contents[0].text, 'summary:res-state-⚓');

    const act = mode === 'json' ? 'accept' : 'cancel';
    const pr = await runInteractive(t, ['--inputs', '--prompt', 'authorize', '{"scope":"repo"}', ...target], p => {
      assert.equal(p.method, 'elicitation/create');
      assert.equal(p.params.mode, 'url');
      assert.equal(p.params.url, probe.url);
      return { action: act };
    });
    assert.equal(pr.code, 0, pr.stderr);
    assert.deepEqual(pr.diagnostics, []);
    const prOut = parseRaw(pr.stdout);
    assert.equal(prOut.length, 2);
    validate('GetPromptResult', prOut[1]);
    assert.equal(prOut[1].messages[0].content.text, `repo:${act}`);

    const plain = await runClient(t, ['--call', 'review', '{"topic":"no"}', ...target]);
    assert.notEqual(plain.code, 0);
    assert.match(plain.stderr, /-32021/);

    if (srv) {
      const want = mode === 'sse' ? 'text/event-stream' : 'application/json';
      for (const ex of srv.seen) {
        assert.equal(ex.headers['mcp-protocol-version'], version);
        if (ex.status === 200) assert.equal(media(ex.contentType), want);
      }
      assert.equal(srv.seen.filter(e => e.headers['mcp-method'] === 'tools/list').length, 3);
    }
  }
  assert.equal(probe.hits(), 0, 'Client must never automatically fetch elicitation URLs');
});

test('interactive CLI keeps child stderr separate from input prompts', opts, async t => {
  const unrelated = { server: 'other', method: 'roots/list', key: 'unexpected', params: {} };
  const child = 'console.error(process.argv[1])';
  const result = await runInteractive(t, ['--inputs', process.execPath, '-e', child, JSON.stringify(unrelated)]);
  assert.notEqual(result.code, 0, 'peer exited without a discovery result');
  assert.deepEqual(result.prompts, []);
  assert.ok(result.diagnostics.length > 0);
});

test('scripted HTTP verifies params/metadata/headers, fresh IDs, state-only retries, opaque state, no stale keys and plain mode', opts, async t => {
  const toolName = 'deploy ⚓', opaque = '{"opaque":true}+/= ⚓';
  const tool = { name: toolName, inputSchema: { type: 'object', properties: { env: { type: 'string', 'x-mcp-header': 'Env' }, dry: { type: 'boolean' } } } };
  const { url, requests } = await startScriptedCatalogHttpServer(t, ({ body: { id, method, params } }, res) => {
    if (method === 'server/discover') return sendJson(res, envelope(id, discovery));
    if (method === 'tools/list') return sendJson(res, envelope(id, { ...cacheBase, tools: [tool] }));
    if (method === 'tools/call') {
      if (params.requestState === undefined && params.inputResponses === undefined) {
        return sendJson(res, envelope(id, {
          resultType: 'input_required', requestState: opaque,
          inputRequests: {
            approval: { method: 'elicitation/create', params: { message: 'Confirm?', requestedSchema: { type: 'object', properties: { note: { type: 'string' } } } } },
            dirs: { method: 'roots/list' },
          },
        }));
      }
      if (params.requestState === opaque) return sendJson(res, envelope(id, { resultType: 'input_required', requestState: 'poll-2' }));
      if (params.requestState === 'poll-2') return sendJson(res, envelope(id, { resultType: 'input_required', inputRequests: { llm: { method: 'sampling/createMessage', params: { messages: [{ role: 'user', content: { type: 'text', text: 'Go?' } }], maxTokens: 16 } } } }));
      return sendJson(res, envelope(id, { resultType: 'complete', content: [{ type: 'text', text: params.inputResponses?.llm?.content?.text ?? 'missing' }] }));
    }
    if (method === 'prompts/get') return sendJson(res, envelope(id, params.inputResponses ? { resultType: 'complete', messages: [{ role: 'user', content: { type: 'text', text: params.inputResponses.u.action } }] } : { resultType: 'input_required', inputRequests: { u: { method: 'elicitation/create', params: { mode: 'url', url: 'https://consent.example.invalid/p', message: 'Consent' } } } }));
    return sendJson(res, envelope(id, params.requestState === '' ? { ...cacheBase, contents: [{ uri: params.uri, text: 'empty-state-ok' }] } : { resultType: 'input_required', requestState: '' }));
  });

  // Multi-key (omitted form mode + omitted roots params) -> state-only -> sampling (omitted requestState)
  const run = await runInteractive(t, ['--inputs', '--call', toolName, '{"env":"prod","dry":true}', '--http', url], p =>
    p.key === 'approval' ? { action: 'accept', content: { note: 'ship' } } : p.key === 'dirs' ? { roots: [] } : sampleOk('approved'));
  assert.equal(run.code, 0, run.stderr);
  assert.deepEqual(run.diagnostics, []);
  assert.equal(run.prompts.length, 3, 'State-only round must not prompt');
  assert.equal(parseRaw(run.stdout)[2].content[0].text, 'approved');
  const seq = requests.splice(0);
  assert.deepEqual(seq.map(r => r.body.method), ['server/discover', 'tools/list', 'tools/call', 'tools/call', 'tools/call', 'tools/call']);
  assert.equal(new Set(seq.map(r => r.body.id)).size, seq.length, 'Every request/retry needs a fresh ID');
  ['DiscoverRequest', 'ListToolsRequest', 'CallToolRequest', 'CallToolRequest', 'CallToolRequest', 'CallToolRequest'].forEach((def, i) => {
    validate(def, seq[i].body); assertMeta(seq[i].body, caps);
  });
  const [c0, c1, c2, c3] = seq.slice(2);
  for (const c of [c0, c1, c2, c3]) {
    assert.equal(c.body.params.name, toolName);
    assert.deepEqual(c.body.params.arguments, { env: 'prod', dry: true });
    assert.equal(c.headers['mcp-protocol-version'], version);
    assert.equal(c.headers['mcp-method'], 'tools/call');
    assert.equal(c.headers['mcp-name'], encodeHeader(toolName));
    assert.equal(c.headers['mcp-param-env'], 'prod');
  }
  assert.equal('requestState' in c0.body.params, false);
  assert.equal(c1.body.params.requestState, opaque);
  assert.deepEqual(Object.keys(c1.body.params.inputResponses).sort(), ['approval', 'dirs']);
  assert.equal(c2.body.params.requestState, 'poll-2');
  assert.equal('inputResponses' in c2.body.params, false, 'State-only retry must omit inputResponses');
  assert.equal('requestState' in c3.body.params, false, 'Omitted requestState must not be sent');
  assert.deepEqual(Object.keys(c3.body.params.inputResponses), ['llm'], 'No stale keys from earlier rounds');

  // Empty-string opaque requestState on --read, Unicode --prompt decline, and unchanged plain mode (no --inputs)
  const rd = await runInteractive(t, ['--inputs', '--read', 'ship://docs/a%20b', '--http', url]);
  assert.equal(rd.code, 0, rd.stderr); assert.deepEqual(rd.diagnostics, []); assert.equal(rd.prompts.length, 0);
  const rdReqs = requests.splice(0);
  validate('ReadResourceRequest', rdReqs[2].body);
  assert.equal(rdReqs[2].body.params.requestState, '');
  assert.equal(rdReqs[2].headers['mcp-name'], 'ship://docs/a%20b');

  const pr = await runInteractive(t, ['--inputs', '--prompt', 'check ⚓', '{"who":"Ship"}', '--http', url], () => ({ action: 'decline' }));
  assert.equal(pr.code, 0, pr.stderr);
  assert.deepEqual(pr.diagnostics, []);
  const prReqs = requests.splice(0);
  validate('GetPromptRequest', prReqs[2].body);
  assert.equal(prReqs[2].headers['mcp-name'], encodeHeader('check ⚓'));
  assert.deepEqual(prReqs[2].body.params.arguments, { who: 'Ship' });
  assert.equal('requestState' in prReqs[2].body.params, false);

  const plain = await runClient(t, ['--call', toolName, '{"env":"prod","dry":true}', '--http', url]);
  assert.notEqual(plain.code, 0); assert.ok(plain.stderr.trim());
  const plainReqs = requests.splice(0);
  assert.deepEqual(plainReqs.map(r => r.body.method), ['server/discover', 'tools/list', 'tools/call']);
  for (const r of plainReqs) assertMeta(r.body, {});
  if (plain.stdout) assert.ok(parseRaw(plain.stdout).length <= 2);
});

test('client rejects invalid input_required/stdin shapes, unsupported sampling.tools and caps runaway retries at 8 rounds', opts, async t => {
  const sBase = { messages: [{ role: 'user', content: { type: 'text', text: 'hi' } }], maxTokens: 8 };
  const reqs = {
    'ship://in/roots': { ws: { method: 'roots/list' } },
    'ship://in/elicit': { e: { method: 'elicitation/create', params: { mode: 'form', message: 'x', requestedSchema: { type: 'object', properties: { a: { type: 'string' } } } } } },
    'ship://in/sample': { s: { method: 'sampling/createMessage', params: sBase } },
  };
  let cur, loopCount = 0;
  const { url, requests } = await startScriptedCatalogHttpServer(t, ({ body: { id, method, params } }, res) => {
    if (method === 'server/discover') return sendJson(res, envelope(id, cur === 'discover' ? { resultType: 'input_required', requestState: 'x' } : discovery));
    if (method === 'tools/list') return sendJson(res, envelope(id, cur === 'tools' ? { resultType: 'input_required', requestState: 'x' } : { ...cacheBase, tools: [] }));
    if (params.uri === 'ship://in/loop') {
      const n = ++loopCount;
      return sendJson(res, envelope(id, n % 2 ? { resultType: 'input_required', requestState: `loop-${n}` } : { resultType: 'input_required', requestState: `loop-${n}`, inputRequests: { ws: { method: 'roots/list' } } }));
    }
    return sendJson(res, envelope(id, reqs[params.uri] ? { resultType: 'input_required', inputRequests: reqs[params.uri] } : cur));
  });

  for (const [label, payload] of [
    ['neither field', { resultType: 'input_required' }],
    ['empty inputRequests only', { resultType: 'input_required', inputRequests: {} }],
    ['non-string requestState', { resultType: 'input_required', requestState: 42 }],
    ['non-object inputRequests', { resultType: 'input_required', inputRequests: [] }],
    ['invalid metadata', { resultType: 'input_required', _meta: null, inputRequests: reqs['ship://in/roots'] }],
    ['enveloped input', { resultType: 'input_required', inputRequests: { ws: { id: 12, method: 'roots/list' } } }],
    ['unknown embedded method', { resultType: 'input_required', inputRequests: { k: { method: 'tools/call', params: {} } } }],
    ['unsupported sampling.tools', { resultType: 'input_required', inputRequests: { s: { method: 'sampling/createMessage', params: { ...sBase, tools: [{ name: 't', inputSchema: { type: 'object' } }] } } } }],
    ['unsupported sampling toolChoice', { resultType: 'input_required', inputRequests: { s: { method: 'sampling/createMessage', params: { ...sBase, toolChoice: { mode: 'auto' } } } } }],
    ['unsupported sampling.context', { resultType: 'input_required', inputRequests: { s: { method: 'sampling/createMessage', params: { ...sBase, includeContext: 'allServers' } } } }],
    ['sampling missing maxTokens', { resultType: 'input_required', inputRequests: { s: { method: 'sampling/createMessage', params: { messages: sBase.messages } } } }],
    ['form missing requestedSchema', { resultType: 'input_required', inputRequests: { e: { method: 'elicitation/create', params: { mode: 'form', message: 'hi' } } } }],
    ['url missing url', { resultType: 'input_required', inputRequests: { e: { method: 'elicitation/create', params: { mode: 'url', message: 'hi' } } } }],
    ['unknown elicitation mode', { resultType: 'input_required', inputRequests: { e: { method: 'elicitation/create', params: { mode: 'other', message: 'hi' } } } }],
  ]) {
    cur = payload;
    const r = await runInteractive(t, ['--inputs', '--read', 'ship://bad', '--http', url], () => { throw Error('Should not prompt: ' + label); });
    assert.notEqual(r.code, 0, label); assert.ok(r.diagnostics.length > 0 && r.prompts.length === 0, label);
    assert.equal(requests.splice(0).filter(x => x.body.method === 'resources/read').length, 1, label);
  }
  for (const [kind, flag] of [['discover', ['--read', 'ship://x']], ['tools', ['--call', 't', '{}']]]) {
    cur = kind;
    const r = await runInteractive(t, ['--inputs', ...flag, '--http', url]);
    assert.notEqual(r.code, 0, kind); assert.ok(r.diagnostics.length > 0, kind);
    assert.equal(requests.splice(0).length, kind === 'discover' ? 1 : 2);
  }
  cur = null;
  for (const [uri, reply, label] of [
    ['ship://in/roots', '{bad', 'invalid json'], ['ship://in/roots', null, 'premature EOF'],
    ['ship://in/roots', {}, 'missing roots'], ['ship://in/roots', { roots: [{ uri: 'https://example.com/a' }] }, 'non-file root uri'],
    ['ship://in/roots', { action: 'decline' }, 'wrong kind for roots'],
    ['ship://in/elicit', { action: 'maybe' }, 'invalid elicit action'], ['ship://in/elicit', { action: 'accept', content: 'oops' }, 'non-object elicit content'],
    ['ship://in/elicit', { roots: [] }, 'wrong kind for elicit'],
    ['ship://in/sample', { model: 'local', role: 'assistant' }, 'missing sample content'],
    ['ship://in/sample', { role: 'assistant', content: { type: 'text', text: 'x' } }, 'missing sample model'],
    ['ship://in/sample', { model: 'local', role: 'system', content: { type: 'text', text: 'x' } }, 'invalid sample role'],
    ['ship://in/sample', { action: 'accept' }, 'wrong kind for sample'],
  ]) {
    const r = await runInteractive(t, ['--inputs', '--read', uri, '--http', url], () => reply);
    assert.notEqual(r.code, 0, label); assert.ok(r.diagnostics.length > 0 && r.prompts.length === 1, label);
    assert.equal(requests.splice(0).filter(x => x.body.method === 'resources/read').length, 1, `Must not retry on ${label}`);
  }

  // Runaway cap: 1 initial + 8 retries = 9 reads (alternating state-only and input rounds)
  const runaway = await runInteractive(t, ['--timeout-ms', '4000', '--inputs', '--read', 'ship://in/loop', '--http', url], () => ({ roots: [] }));
  assert.notEqual(runaway.code, 0); assert.ok(runaway.diagnostics.length > 0); assert.doesNotMatch(runaway.stderr, /timed out/i);
  const loopReqs = requests.splice(0).filter(x => x.body.method === 'resources/read');
  assert.equal(loopReqs.length, 9, 'Expected default cap of 8 input_required rounds (1 initial + 8 retries)');
  assert.equal(new Set(loopReqs.map(r => r.body.id)).size, 9);
});
