import assert from 'node:assert/strict';
import { runClient } from './http-harness.mjs';
import { startOfficialHttpServer } from './fixtures/official-http-server.mjs';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { validate, version } from './harness.mjs';
import { badgeBytes, catalogInfo, readmeText, createCatalogServer } from './fixtures/catalog-official-server.mjs';
import { cacheBase, encodeHeader, envelope, rpcError, sendJson, startScriptedCatalogHttpServer } from './fixtures/catalog-scripted-http.mjs';

const officialStdio = [process.execPath, fileURLToPath(new URL('./fixtures/catalog-official-stdio.mjs', import.meta.url))];
const options = { timeout: 15000 };
const mediaType = h => (h ?? '').split(';', 1)[0].trim().toLowerCase();
const acceptTypes = h => (h ?? '').split(',').map(p => p.split(';', 1)[0].trim().toLowerCase());

function parseLines(stdout) {
  assert.ok(stdout.endsWith('\n'), 'Expected newline-terminated JSON lines on stdout');
  return stdout.slice(0, -1).split('\n').map(line => {
    const value = JSON.parse(line);
    assert.equal(value.jsonrpc, undefined, 'Expected raw MCP result, not JSON-RPC envelope');
    assert.equal(value.result, undefined, 'Expected unwrapped MCP result');
    return value;
  });
}

async function runCatalogOk(t, args, definition, expectedPages = 1) {
  const { code, stdout, stderr } = await runClient(t, args);
  assert.equal(code, 0, `Expected exit 0, got ${code}: ${stderr}`);
  assert.equal(stderr, '');
  const lines = parseLines(stdout);
  assert.equal(lines.length, 1 + expectedPages, `Expected discovery + ${expectedPages} result line(s)`);
  const [discover, ...results] = lines;
  validate('DiscoverResult', discover);
  assert.equal(discover.resultType, 'complete');
  for (const item of results) {
    validate(definition, item);
    assert.equal(item.resultType, 'complete');
  }
  return { discover, results, result: results[0] };
}

test('native client lists resources, templates and reads text/blob/Unicode resources from official TS server (stdio)', options, async t => {
  const { discover, result: listed } = await runCatalogOk(t, ['--resources', ...officialStdio], 'ListResourcesResult');
  assert.ok(discover.supportedVersions.includes(version));
  assert.deepEqual(discover._meta['io.modelcontextprotocol/serverInfo'], catalogInfo);
  assert.equal(typeof discover.capabilities.resources, 'object');
  assert.notEqual(discover.capabilities.resources, null);
  assert.deepEqual(listed._meta['io.modelcontextprotocol/serverInfo'], catalogInfo);
  assert.equal(listed.ttlMs, 5000);
  assert.equal(listed.cacheScope, 'public');
  assert.deepEqual(listed.resources.map(r => r.uri), ['ship://docs/readme', 'ship://assets/badge.bin', 'ship://notes/welcome']);

  const { result: templates } = await runCatalogOk(t, ['--templates', ...officialStdio], 'ListResourceTemplatesResult');
  assert.deepEqual(templates.resourceTemplates.map(tpl => ({ name: tpl.name, uriTemplate: tpl.uriTemplate })), [
    { name: 'note', uriTemplate: 'ship://notes/{slug}' },
  ]);

  const { result: readme } = await runCatalogOk(t, ['--read', 'ship://docs/readme', ...officialStdio], 'ReadResourceResult');
  assert.deepEqual(readme.contents, [{ uri: 'ship://docs/readme', mimeType: 'text/plain; charset=utf-8', text: readmeText }]);

  const { result: badge } = await runCatalogOk(t, ['--read', 'ship://assets/badge.bin', ...officialStdio], 'ReadResourceResult');
  assert.equal(badge.contents.length, 1);
  assert.equal(badge.contents[0].mimeType, 'application/octet-stream');
  assert.deepEqual(Buffer.from(badge.contents[0].blob, 'base64'), badgeBytes);

  const { result: unicodeNote } = await runCatalogOk(t, ['--read', 'ship://notes/caf%C3%A9-%E2%9A%93', ...officialStdio], 'ReadResourceResult');
  assert.deepEqual(unicodeNote.contents, [{ uri: 'ship://notes/caf%C3%A9-%E2%9A%93', mimeType: 'text/markdown', text: '# Note: café-⚓' }]);

  const { result: bundle } = await runCatalogOk(t, ['--read', 'ship://notes/bundle', ...officialStdio], 'ReadResourceResult');
  assert.equal(bundle.contents.length, 2);
  assert.equal(bundle.contents[0].text, '# Bundle ⚓');
  assert.deepEqual(Buffer.from(bundle.contents[1].blob, 'base64'), badgeBytes);

  const missing = await runClient(t, ['--read', 'ship://docs/missing', ...officialStdio]);
  assert.notEqual(missing.code, 0);
  assert.match(missing.stderr, /-32602/);
  if (missing.stdout) assert.ok(parseLines(missing.stdout).length <= 1);
});

test('native client lists and fetches prompts including Unicode and empty arguments from official TS server (stdio)', options, async t => {
  const { discover, result: listed } = await runCatalogOk(t, ['--prompts', ...officialStdio], 'ListPromptsResult');
  assert.equal(typeof discover.capabilities.prompts, 'object');
  assert.notEqual(discover.capabilities.prompts, null);
  assert.equal(listed.ttlMs, 5000);
  assert.equal(listed.cacheScope, 'public');
  assert.deepEqual(listed.prompts.map(p => p.name), ['status-check', 'review-note', 'salut ⚓']);
  assert.deepEqual(
    listed.prompts.find(p => p.name === 'review-note').arguments.map(a => ({ name: a.name, required: a.required })),
    [{ name: 'topic', required: true }, { name: 'tone', required: false }],
  );

  const { result: status } = await runCatalogOk(t, ['--prompt', 'status-check', '{}', ...officialStdio], 'GetPromptResult');
  assert.equal(status.description, 'Check server status');
  assert.deepEqual(status.messages, [{ role: 'user', content: { type: 'text', text: 'Report status ⚓' } }]);

  const topic = 'Ship ⚓\nNext\t"quoted" \\ 🚀';
  const { result: review } = await runCatalogOk(
    t, ['--prompt', 'review-note', JSON.stringify({ topic, tone: 'candid' }), ...officialStdio], 'GetPromptResult',
  );
  assert.equal(review.description, `Review ${topic}`);
  assert.deepEqual(review.messages, [
    { role: 'user', content: { type: 'text', text: `Review ${topic} (candid)` } },
    { role: 'assistant', content: { type: 'resource', resource: { uri: 'ship://docs/readme', mimeType: 'text/plain; charset=utf-8', text: 'Embedded ⚓' } } },
  ]);

  const { result: defaultTone } = await runCatalogOk(
    t, ['--prompt', 'review-note', JSON.stringify({ topic: 'only-required' }), ...officialStdio], 'GetPromptResult',
  );
  assert.equal(defaultTone.messages[0].content.text, 'Review only-required (neutral)');

  const { result: salut } = await runCatalogOk(
    t, ['--prompt', 'salut ⚓', JSON.stringify({ who: 'Monde 🚀' }), ...officialStdio], 'GetPromptResult',
  );
  assert.deepEqual(salut.messages, [{ role: 'user', content: { type: 'text', text: 'Salut, Monde 🚀!' } }]);

  for (const [args, pattern] of [
    [['--prompt', 'nope', '{}'], /-32602/],
    [['--prompt', 'review-note', '{}'], /-32602/],
    [['--prompt', 'review-note', JSON.stringify({ topic: 42 })], /\S/],
  ]) {
    const r = await runClient(t, [...args, ...officialStdio]);
    assert.notEqual(r.code, 0);
    assert.match(r.stderr, pattern);
    if (r.stdout) assert.ok(parseLines(r.stdout).length <= 1);
  }
});

for (const responseMode of ['json', 'sse']) {
  const expectedMediaType = responseMode === 'sse' ? 'text/event-stream' : 'application/json';

  test(`native client interoperates with official TS catalog server over HTTP (${responseMode.toUpperCase()})`, options, async t => {
    const server = await startOfficialHttpServer({ responseMode, factory: createCatalogServer });
    t.after(() => server.close());

    const { result: resources } = await runCatalogOk(t, ['--resources', '--http', server.url], 'ListResourcesResult');
    assert.deepEqual(resources.resources.map(r => r.uri), ['ship://docs/readme', 'ship://assets/badge.bin', 'ship://notes/welcome']);
    const { result: templates } = await runCatalogOk(t, ['--templates', '--http', server.url], 'ListResourceTemplatesResult');
    assert.equal(templates.resourceTemplates[0].uriTemplate, 'ship://notes/{slug}');
    const { result: readme } = await runCatalogOk(t, ['--read', 'ship://docs/readme', '--http', server.url], 'ReadResourceResult');
    assert.equal(readme.contents[0].text, readmeText);
    const { result: badge } = await runCatalogOk(t, ['--read', 'ship://assets/badge.bin', '--http', server.url], 'ReadResourceResult');
    assert.deepEqual(Buffer.from(badge.contents[0].blob, 'base64'), badgeBytes);
    const { result: unicodeRead } = await runCatalogOk(t, ['--read', 'ship://notes/caf%C3%A9', '--http', server.url], 'ReadResourceResult');
    assert.equal(unicodeRead.contents[0].text, '# Note: café');
    const { result: prompts } = await runCatalogOk(t, ['--prompts', '--http', server.url], 'ListPromptsResult');
    assert.deepEqual(prompts.prompts.map(p => p.name), ['status-check', 'review-note', 'salut ⚓']);
    const { result: status } = await runCatalogOk(t, ['--prompt', 'status-check', '{}', '--http', server.url], 'GetPromptResult');
    assert.equal(status.messages[0].content.text, 'Report status ⚓');
    const { result: salut } = await runCatalogOk(t, ['--prompt', 'salut ⚓', JSON.stringify({ who: 'Ship 🚀' }), '--http', server.url], 'GetPromptResult');
    assert.equal(salut.messages[0].content.text, 'Salut, Ship 🚀!');

    for (const args of [['--read', 'ship://docs/missing'], ['--prompt', 'nope', '{}']]) {
      const r = await runClient(t, [...args, '--http', server.url]);
      assert.notEqual(r.code, 0);
      assert.match(r.stderr, /-32602/);
    }

    assert.ok(!server.seen.some(e => e.headers['mcp-method'] === 'tools/list'), 'Catalog modes must not invoke tools/list');
    for (const exchange of server.seen) {
      assert.equal(exchange.method, 'POST');
      assert.equal(exchange.headers['mcp-protocol-version'], version);
      const accepted = acceptTypes(exchange.headers.accept);
      assert.ok(accepted.includes('application/json') && accepted.includes('text/event-stream'));
      if (['server/discover', 'resources/list', 'resources/templates/list', 'prompts/list'].includes(exchange.headers['mcp-method'])) {
        assert.equal(exchange.headers['mcp-name'], undefined);
      }
      if (exchange.status === 200) assert.equal(mediaType(exchange.contentType), expectedMediaType);
    }

    assert.deepEqual(
      server.seen.filter(e => e.headers['mcp-method'] === 'resources/read').map(e => e.headers['mcp-name']),
      ['ship://docs/readme', 'ship://assets/badge.bin', 'ship://notes/caf%C3%A9', 'ship://docs/missing'],
    );
    assert.deepEqual(
      server.seen.filter(e => e.headers['mcp-method'] === 'prompts/get').map(e => e.headers['mcp-name']),
      ['status-check', encodeHeader('salut ⚓'), 'nope'],
    );
  });
}

test('scripted HTTP server verifies pagination with empty cursors, no tool listing and Mcp-Name headers', options, async t => {
  const discovery = { ...cacheBase, supportedVersions: [version], capabilities: { tools: {}, resources: {}, prompts: {} } };
  const { url, requests } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
    const { id, method, params } = body;
    if (method === 'server/discover') return sendJson(res, envelope(id, discovery));
    if (method === 'resources/list') {
      if (!('cursor' in params)) return sendJson(res, envelope(id, { ...cacheBase, resources: [{ uri: 'ship://r/1', name: 'r1' }], nextCursor: '' }));
      if (params.cursor === '') return sendJson(res, envelope(id, { ...cacheBase, resources: [{ uri: 'ship://r/2', name: 'r2' }], nextCursor: 'p2' }));
      return sendJson(res, envelope(id, { ...cacheBase, resources: [{ uri: 'ship://r/3', name: 'r3' }] }));
    }
    if (method === 'resources/templates/list') {
      return sendJson(res, envelope(id, 'cursor' in params
        ? { ...cacheBase, resourceTemplates: [{ uriTemplate: 'ship://t/{b}', name: 't2' }] }
        : { ...cacheBase, resourceTemplates: [{ uriTemplate: 'ship://t/{a}', name: 't1' }], nextCursor: '' }));
    }
    if (method === 'prompts/list') {
      return sendJson(res, envelope(id, 'cursor' in params
        ? { ...cacheBase, prompts: [{ name: 'p2' }] }
        : { ...cacheBase, prompts: [{ name: 'p1' }], nextCursor: '' }));
    }
    if (method === 'resources/read') {
      if (params.uri === 'ship://slow') {
        res.writeHead(200, { 'content-type': 'text/event-stream' });
        res.write(': waiting\n\n');
        return;
      }
      return sendJson(res, envelope(id, { ...cacheBase, contents: [{ uri: params.uri, text: 'ok' }] }));
    }
    if (method === 'prompts/get') {
      return sendJson(res, envelope(id, { resultType: 'complete', messages: [{ role: 'user', content: { type: 'text', text: params.name } }] }));
    }
    return sendJson(res, rpcError(id, -32601, 'Unexpected method ' + method), 404);
  });

  const resPages = await runCatalogOk(t, ['--timeout-ms', '2000', '--resources', '--http', url], 'ListResourcesResult', 3);
  assert.deepEqual(resPages.results.map(p => p.resources[0].name), ['r1', 'r2', 'r3']);
  const resReqs = requests.splice(0);
  assert.deepEqual(resReqs.map(r => r.body.method), ['server/discover', 'resources/list', 'resources/list', 'resources/list']);
  assert.ok(!('cursor' in resReqs[1].body.params));
  assert.equal(resReqs[2].body.params.cursor, '');
  assert.equal(resReqs[3].body.params.cursor, 'p2');
  for (const [i, def] of ['DiscoverRequest', 'ListResourcesRequest', 'ListResourcesRequest', 'ListResourcesRequest'].entries()) {
    validate(def, resReqs[i].body);
    assert.equal(resReqs[i].headers['mcp-name'], undefined);
    const meta = resReqs[i].body.params._meta;
    assert.equal(meta['io.modelcontextprotocol/protocolVersion'], version);
    assert.deepEqual(meta['io.modelcontextprotocol/clientCapabilities'], {});
    assert.equal(meta['io.modelcontextprotocol/clientInfo'].name, 'ship-mcp-client');
  }

  const tplPages = await runCatalogOk(t, ['--templates', '--http', url], 'ListResourceTemplatesResult', 2);
  assert.deepEqual(tplPages.results.map(p => p.resourceTemplates[0].name), ['t1', 't2']);
  const tplReqs = requests.splice(0);
  assert.deepEqual(tplReqs.map(r => r.body.method), ['server/discover', 'resources/templates/list', 'resources/templates/list']);
  validate('ListResourceTemplatesRequest', tplReqs[1].body);
  validate('ListResourceTemplatesRequest', tplReqs[2].body);
  assert.equal(tplReqs[2].body.params.cursor, '');

  const prmPages = await runCatalogOk(t, ['--prompts', '--http', url], 'ListPromptsResult', 2);
  assert.deepEqual(prmPages.results.map(p => p.prompts[0].name), ['p1', 'p2']);
  const prmReqs = requests.splice(0);
  assert.deepEqual(prmReqs.map(r => r.body.method), ['server/discover', 'prompts/list', 'prompts/list']);
  validate('ListPromptsRequest', prmReqs[1].body);
  validate('ListPromptsRequest', prmReqs[2].body);
  assert.equal(prmReqs[2].body.params.cursor, '');

  const unicodeUri = 'ship://items/a%20b%20%E2%9A%93';
  await runCatalogOk(t, ['--read', unicodeUri, '--http', url], 'ReadResourceResult');
  const readReqs = requests.splice(0);
  assert.deepEqual(readReqs.map(r => r.body.method), ['server/discover', 'resources/read']);
  validate('ReadResourceRequest', readReqs[1].body);
  assert.equal(readReqs[1].body.params.uri, unicodeUri);
  assert.equal(readReqs[1].headers['mcp-name'], unicodeUri);

  await runCatalogOk(t, ['--prompt', 'hello ⚓', '{}', '--http', url], 'GetPromptResult');
  const getReqs = requests.splice(0);
  assert.deepEqual(getReqs.map(r => r.body.method), ['server/discover', 'prompts/get']);
  validate('GetPromptRequest', getReqs[1].body);
  assert.equal(getReqs[1].body.params.name, 'hello ⚓');
  assert.deepEqual(getReqs[1].body.params.arguments ?? {}, {});
  assert.equal(getReqs[1].headers['mcp-name'], encodeHeader('hello ⚓'));

  for (const uri of ['ship://items/a b', 'ship://items/⚓', 'relative/path', 'ship://items/%ZZ']) {
    const invalid = await runClient(t, ['--read', uri, '--http', url]);
    assert.notEqual(invalid.code, 0);
    assert.match(invalid.stderr, /absolute resource URI/);
    assert.deepEqual(requests.splice(0).map(r => r.body.method), ['server/discover']);
  }

  const timedOut = await runClient(t, ['--timeout-ms', '200', '--read', 'ship://slow', '--http', url]);
  assert.notEqual(timedOut.code, 0);
  assert.match(timedOut.stderr, /timed out/i);
});

test('client rejects repeating cursors, RPC error codes and malformed catalog responses', options, async t => {
  const fullDiscovery = { ...cacheBase, supportedVersions: [version], capabilities: { resources: {}, prompts: {} } };

  for (const [flag, method, field] of [
    ['--resources', 'resources/list', 'resources'],
    ['--templates', 'resources/templates/list', 'resourceTemplates'],
    ['--prompts', 'prompts/list', 'prompts'],
  ]) {
    const { url, requests } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
      if (body.method === 'server/discover') return sendJson(res, envelope(body.id, fullDiscovery));
      if (body.method === method) return sendJson(res, envelope(body.id, { ...cacheBase, [field]: [], nextCursor: '' }));
      return sendJson(res, rpcError(body.id, -32601, 'Unexpected'), 404);
    });
    const r = await runClient(t, [flag, '--http', url]);
    assert.notEqual(r.code, 0, `Expected repeating cursor failure for ${flag}`);
    assert.ok(r.stderr.trim());
    assert.equal(requests.length, 3, `Expected discover + 2 pages before cursor loop stop for ${flag}`);
  }

  for (const [label, args, reply, pattern] of [
    ['legacy -32002 resource not found', ['--read', 'ship://gone'], id => [200, rpcError(id, -32002, 'Resource not found', { uri: 'ship://gone' })], /-32002/],
    ['-32601 method not found', ['--prompts'], id => [404, rpcError(id, -32601, 'Method not found')], /-32601/],
    ['missing resources array', ['--resources'], id => [200, envelope(id, { ...cacheBase })], /Missing result field resources/],
    ['non-string nextCursor', ['--resources'], id => [200, envelope(id, { ...cacheBase, resources: [], nextCursor: 123 })], /Expected a string nextCursor/],
    ['template missing uriTemplate', ['--templates'], id => [200, envelope(id, { ...cacheBase, resourceTemplates: [{ name: 'bad' }] })], /Invalid resourceTemplates:/],
    ['read missing cache hints', ['--read', 'ship://a'], id => [200, envelope(id, { resultType: 'complete', contents: [{ uri: 'ship://a', text: 'x' }] })], /Expected ttlMs and cacheScope/],
    ['read content missing text and blob', ['--read', 'ship://a'], id => [200, envelope(id, { ...cacheBase, contents: [{ uri: 'ship://a' }] })], /text or blob/],
    ['read input_required', ['--read', 'ship://a'], id => [200, envelope(id, { resultType: 'input_required', inputRequests: [] })], /The server requested input\. Use --inputs/],
    ['prompt entry missing name', ['--prompts'], id => [200, envelope(id, { ...cacheBase, prompts: [{ title: 'unnamed' }] })], /Invalid prompts:/],
    ['prompt get missing messages', ['--prompt', 'p', '{}'], id => [200, envelope(id, { resultType: 'complete' })], /Expected prompt messages/],
    ['prompt get invalid role', ['--prompt', 'p', '{}'], id => [200, envelope(id, { resultType: 'complete', messages: [{ role: 'system', content: { type: 'text', text: 'no' } }] })], /Invalid prompt message role or content/],
    ['prompt get input_required', ['--prompt', 'p', '{}'], id => [200, envelope(id, { resultType: 'input_required', inputRequests: [] })], /The server requested input\. Use --inputs/],
  ]) {
    const { url } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
      if (body.method === 'server/discover') return sendJson(res, envelope(body.id, fullDiscovery));
      const [status, payload] = reply(body.id);
      return sendJson(res, payload, status);
    });
    const r = await runClient(t, [...args, '--http', url]);
    assert.notEqual(r.code, 0, `Expected failure for ${label}`);
    assert.match(r.stderr, pattern, label);
  }

  const noCaps = { ...cacheBase, supportedVersions: [version], capabilities: {} };
  const { url: noCapsUrl, requests: noCapsReqs } = await startScriptedCatalogHttpServer(t, ({ body }, res) => {
    if (body.method === 'server/discover') return sendJson(res, envelope(body.id, noCaps));
    return sendJson(res, rpcError(body.id, -32601, 'Not supported'), 404);
  });
  for (const [args, capability] of [
    [['--read', 'ship://docs/readme'], 'resources'],
    [['--prompt', 'status-check', '{}'], 'prompts'],
  ]) {
    const r = await runClient(t, [...args, '--http', noCapsUrl]);
    assert.notEqual(r.code, 0, `Expected failure without capability for ${args[0]}`);
    assert.match(r.stderr, new RegExp(`Server does not advertise ${capability}`));
    assert.deepEqual(
      noCapsReqs.splice(0).map(req => req.body.method),
      ['server/discover'],
      `Client must stop after discovery without sending ${args[0]}`,
    );
  }
});
