import assert from 'node:assert/strict';
import test from 'node:test';
import { Client, ProtocolError, SdkError, StreamableHTTPClientTransport } from '@modelcontextprotocol/client';
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio';
import { capabilities, info, request, session, validate, version } from './harness.mjs';
import { send, startShipHttpServer } from './http-harness.mjs';

const options = { timeout: 15000 };
const rpc = { timeout: 5000 };
const textUri = 'test://static-text';
const imageUri = 'test://static-binary';
const simple = 'test_simple_prompt';
const pair = 'test_prompt_with_arguments';
const embedded = 'test_prompt_with_embedded_resource';
const image = 'test_prompt_with_image';
const lists = ['resources/list', 'resources/templates/list', 'prompts/list'];
const methods = {
  'resources/list': ['listResources', 'ListResources'],
  'resources/templates/list': ['listResourceTemplates', 'ListResourceTemplates'],
  'resources/read': ['readResource', 'ReadResource'],
  'prompts/list': ['listPrompts', 'ListPrompts'],
  'prompts/get': ['getPrompt', 'GetPrompt'],
};

function checkPng(base64) {
  const bytes = Buffer.from(base64, 'base64');
  assert.equal(bytes.toString('base64'), base64);
  assert.equal(bytes.subarray(0, 8).toString('hex'), '89504e470d0a1a0a');
}

// Run the same assertions on official SDK views and schema-validated wire results.
async function exercise(exchange) {
  async function get(method, params) {
    const result = await exchange(method, params);
    assert.deepEqual(result._meta['io.modelcontextprotocol/serverInfo'], info);
    if (method !== 'prompts/get') {
      assert.equal(result.ttlMs, 0);
      assert.equal(result.cacheScope, 'private');
    }
    return result;
  }
  const read = async uri => {
    const { contents } = await get('resources/read', { uri });
    assert.equal(contents.length, 1);
    assert.equal(contents[0].uri, uri);
    return contents[0];
  };
  const prompt = async (name, args) => {
    const params = args ? { name, arguments: args } : { name };
    const { messages } = await get('prompts/get', params);
    assert.equal(messages[0].role, 'user');
    return messages[0].content;
  };

  // The raw stdio peer deliberately skips discovery before reading.
  assert.deepEqual(await read(textUri), {
    uri: textUri, mimeType: 'text/plain', text: 'This is the content of the static text resource.',
  });
  const binary = await read(imageUri);
  assert.equal(binary.mimeType, 'image/png');
  assert.equal(binary.text, undefined);
  checkPng(binary.blob);
  for (const id of ['123', 'ship-42', 'café ⚓', 'a/b']) {
    const item = await read(`test://template/${encodeURIComponent(id)}/data`);
    assert.equal(item.mimeType, 'application/json');
    assert.deepEqual(JSON.parse(item.text), { id, templateTest: true, data: 'Data for ID: ' + id });
  }

  const resources = await get('resources/list');
  assert.deepEqual(resources.resources.map(r => r.uri), [textUri, imageUri]);
  assert.ok(resources.resources.every(r => r.name && r.description));
  const templates = await get('resources/templates/list');
  assert.deepEqual(templates.resourceTemplates.map(r => r.uriTemplate), ['test://template/{id}/data']);
  const prompts = await get('prompts/list');
  assert.deepEqual(prompts.prompts.map(p => p.name), [simple, pair, embedded, image]);
  assert.ok(prompts.prompts.every(p => p.description));
  assert.deepEqual(prompts.prompts.map(p => (p.arguments ?? []).filter(a => a.required).map(a => a.name)),
    [[], ['arg1', 'arg2'], ['resourceUri'], []]);
  for (const [i, result] of [resources, templates, prompts].entries()) {
    assert.equal(result.nextCursor, undefined);
    assert.deepEqual(await get(lists[i]), result);
  }

  assert.equal((await prompt(simple)).text, 'This is a simple prompt for testing.');
  const args = { arg1: 'Ship ⚓', arg2: 'line\n"quoted"' };
  const rendered = await prompt(pair, args);
  for (const value of Object.values(args)) assert.ok(rendered.text.includes(value));
  const block = await prompt(embedded, { resourceUri: textUri });
  assert.equal(block.type, 'resource');
  assert.equal(block.resource.uri, textUri);
  assert.equal(block.resource.mimeType, 'text/plain');
  assert.ok(block.resource.text);
  const img = await prompt(image);
  assert.equal(img.type, 'image');
  assert.equal(img.mimeType, 'image/png');
  checkPng(img.data);
}

function decode(body, sse) {
  if (!sse) return JSON.parse(body);
  const match = body.match(/^: mcp\r?\n\r?\nevent: message\r?\ndata: ?(.+)\r?\n\r?\n$/);
  assert.ok(match, 'Expected one terminal SSE message');
  return JSON.parse(match[1]);
}

for (const mode of ['stdio', 'JSON', 'SSE']) {
  test(`official client exercises resources and prompts over ${mode}`, options, async t => {
    let transport;
    if (mode === 'stdio') {
      transport = new StdioClientTransport({ command: process.env.SERVER });
    } else {
      const sse = mode === 'SSE';
      const { url } = await startShipHttpServer(t, ['--http', '0', ...(sse ? ['--sse'] : [])]);
      transport = new StreamableHTTPClientTransport(new URL(url), {
        async fetch(input, init) {
          const response = await fetch(input, init);
          const headers = new Headers(init.headers);
          const method = headers.get('mcp-method');
          if (methods[method] && response.status === 200) {
            assert.equal(headers.has('mcp-name'), !lists.includes(method));
            assert.equal(response.headers.get('content-type').split(';')[0], sse ? 'text/event-stream' : 'application/json');
            const reply = decode(await response.clone().text(), sse);
            validate(reply.error ? 'JSONRPCErrorResponse' : methods[method][1] + 'ResultResponse', reply);
          }
          return response;
        },
      });
    }
    const client = new Client({ name: 'catalog-test', version: '1' }, { versionNegotiation: { mode: { pin: version } } });
    t.after(() => client.close());
    await client.connect(transport, rpc);
    assert.deepEqual(client.getServerCapabilities(), capabilities);
    assert.deepEqual(client.getServerVersion(), info);
    const exchange = (method, params) => client[methods[method][0]](params, rpc);
    await exercise(exchange);
    const invalid = err => err instanceof ProtocolError && err.code === -32602;
    for (const method of lists) await assert.rejects(exchange(method, { cursor: 'invalid' }), invalid);
    await assert.rejects(client.readResource({ uri: 'test://unknown' }, rpc), invalid);
    await assert.rejects(client.getPrompt({ name: 'unknown' }, rpc), invalid);
    await assert.rejects(client.getPrompt({ name: pair, arguments: { arg1: 'only-one' } }, rpc), invalid);
    await assert.rejects(client.subscribeResource({ uri: textUri }, rpc), err => err instanceof SdkError && /subscrib/i.test(err.message));
  });
}

test('raw stdio validates catalog schemas, errors and unsupported legacy subscriptions', options, async t => {
  const s = session(t);
  let id = 0;
  await exercise(async (method, params) => {
    const [, type] = methods[method];
    const msg = request(++id, method, params);
    validate(type + 'Request', msg);
    const { result } = await s.exchange(msg, type + 'ResultResponse');
    assert.equal(result.resultType, 'complete');
    return result;
  });
  async function reject(method, params, code = -32602) {
    const { error } = await s.exchange(request(++id, method, params), 'JSONRPCErrorResponse');
    validate(code === -32602 ? 'InvalidParamsError' : 'MethodNotFoundError', error);
    assert.equal(error.code, code);
    return error;
  }
  for (const method of lists) {
    for (const cursor of ['', 'opaque']) await reject(method, { cursor });
  }
  const missing = await reject('resources/read', { uri: 'test://unknown' });
  assert.deepEqual(missing.data, { uri: 'test://unknown' });
  for (const params of [{}, { uri: 123 }, { uri: '' }, { uri: 'test://template//data' },
    { uri: 'test://template/a/b/data' }, { uri: 'test://template/123/other' }, { uri: textUri, requestState: 's' }]) {
    await reject('resources/read', params);
  }
  for (const params of [{}, { name: 123 }, { name: 'unknown' }, { name: pair }, { name: embedded },
    { name: embedded, arguments: { resourceUri: 42 } }, { name: embedded, arguments: { resourceUri: 'relative' } },
    { name: simple, inputResponses: {} }]) await reject('prompts/get', params);
  for (const args of [null, 'bad', [], {}, { arg1: 'one' }, { arg2: 'two' }, { arg1: 42, arg2: 'two' }]) {
    await reject('prompts/get', { name: pair, arguments: args });
  }
  for (const method of ['resources/subscribe', 'resources/unsubscribe']) {
    await reject(method, { uri: textUri }, -32601);
  }
  await s.close();
});

for (const sse of [false, true]) {
  test(`raw HTTP ${sse ? 'SSE' : 'JSON'} verifies Mcp-Name before invoking a resource or prompt`, options, async t => {
    const { url } = await startShipHttpServer(t, ['--http', '0', ...(sse ? ['--sse'] : [])]);
    async function mismatch(msg, headers) {
      const res = await send(url, msg, headers);
      assert.equal(res.status, 400);
      const reply = JSON.parse(res.body);
      validate('HeaderMismatchError', reply);
      assert.equal(reply.id, msg.id);
      assert.equal(reply.error.code, -32020);
    }
    for (const method of lists) await mismatch(request(1, method), { 'mcp-name': 'unexpected' });
    for (const msg of [request('r', 'resources/read', { uri: textUri }), request('p', 'prompts/get', { name: simple })]) {
      const value = msg.params.uri ?? msg.params.name;
      for (const header of [undefined, 'wrong', [value, value], '=?base64?%?=']) {
        await mismatch(msg, { 'mcp-name': header });
      }
      await mismatch(msg, { 'mcp-method': 'tools/list' });
      const result = await send(url, msg, { 'mcp-name': '=?base64?' + Buffer.from(value).toString('base64') + '?=' });
      assert.equal(result.status, 200);
      if (sse) assert.equal(result.headers['x-accel-buffering'], 'no');
      validate(methods[msg.method][1] + 'ResultResponse', decode(result.body, sse));
    }
    for (const method of ['resources/subscribe', 'resources/unsubscribe']) {
      const res = await send(url, request('sub', method, { uri: textUri }));
      assert.equal(res.status, 404);
      assert.equal(JSON.parse(res.body).error.code, -32601);
    }
  });
}
