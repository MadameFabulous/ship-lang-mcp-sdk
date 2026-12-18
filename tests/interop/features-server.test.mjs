import assert from 'node:assert/strict';
import { EventEmitter, once } from 'node:events';
import test from 'node:test';
import {
  Client, ProtocolError, SUBSCRIPTION_ID_META_KEY, StreamableHTTPClientTransport,
} from '@modelcontextprotocol/client';
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio';
import { cancel, capabilities, info, request, session, validate, version } from './harness.mjs';
import { runClient, send, startShipHttpServer } from './http-harness.mjs';

const options = { timeout: 15000 };
const rpc = { timeout: 5000 };
const uri = 'test://template/greetings/data';
const filter = { resourceSubscriptions: [uri] };
const greet = { name: 'greet', arguments: { name: 'Ada' } };
const prompt = { type: 'ref/prompt', name: 'test_prompt_with_arguments' };
const template = { type: 'ref/resource', uri: 'test://template/{id}/data' };
const query = { ref: prompt, argument: { name: 'arg1', value: 'par' } };
const pages = [
  ['tools/list', 'listTools', 'ListTools', 'tools', 'name', ['greet', 'add']],
  ['resources/list', 'listResources', 'ListResources', 'resources', 'uri', ['test://static-text', 'test://static-binary']],
  ['resources/templates/list', 'listResourceTemplates', 'ListResourceTemplates', 'resourceTemplates', 'uriTemplate', [template.uri]],
  ['prompts/list', 'listPrompts', 'ListPrompts', 'prompts', 'name',
    ['test_simple_prompt', prompt.name, 'test_prompt_with_embedded_resource', 'test_prompt_with_image']],
];

for (const mode of ['stdio', 'JSON', 'SSE']) {
  test(`official client follows cursors, completes arguments and watches a live resource via ${mode}`, options, async t => {
    const args = ['--page-size', '1'];
    let transport;
    if (mode === 'stdio') {
      transport = new StdioClientTransport({ command: process.env.SERVER, args });
    } else {
      const { url } = await startShipHttpServer(t, [...args, '--http', '0', ...(mode === 'SSE' ? ['--sse'] : [])]);
      transport = new StreamableHTTPClientTransport(new URL(url), {
        async fetch(input, init) {
          const headers = new Headers(init.headers);
          const method = headers.get('mcp-method');
          if (method !== 'resources/read' && method !== 'tools/call') assert.equal(headers.has('mcp-name'), false);
          const response = await fetch(input, init);
          if (response.ok) {
            const sse = mode === 'SSE' || method === 'subscriptions/listen';
            assert.equal(response.headers.get('content-type').split(';')[0], sse ? 'text/event-stream' : 'application/json');
            if (sse) assert.equal(response.headers.get('x-accel-buffering'), 'no');
          }
          return response;
        },
      });
    }
    const wire = [];
    transport.onmessage = msg => wire.push(msg);
    const client = new Client({ name: 'live-test', version: '1' }, { versionNegotiation: { mode: { pin: version } } });
    t.after(() => client.close());
    await client.connect(transport, rpc);
    assert.deepEqual(client.getServerCapabilities(), capabilities);
    for (const [, method, type, key, field, expected] of pages) {
      const before = wire.length;
      const result = await client[method](undefined, rpc);
      assert.deepEqual(result[key].map(item => item[field]), expected);
      const replies = wire.slice(before);
      assert.equal(replies.length, expected.length);
      for (const [index, reply] of replies.entries()) {
        validate(type + 'ResultResponse', reply);
        assert.equal(reply.result[key].length, 1);
        assert.equal('nextCursor' in reply.result, index < expected.length - 1);
      }
    }
    for (const [params, values] of [
      [query, ['paris', 'park', 'party']],
      [{ ref: template, argument: { name: 'id', value: '1' } }, ['1', '10', '100']],
      [{ ref: prompt, argument: { name: 'arg2', value: 'fr' }, context: { arguments: { arg1: 'paris' } } }, ['france']],
    ]) {
      const result = await client.complete(params, rpc);
      assert.deepEqual(result.completion, { values, total: values.length, hasMore: false });
      validate('CompleteResultResponse', wire.at(-1));
    }
    const fixed = await client.complete({ ...query, ref: { type: 'ref/resource', uri: 'test://static-text' } }, rpc);
    assert.deepEqual(fixed.completion, { values: [] });
    validate('CompleteResultResponse', wire.at(-1));
    await assert.rejects(client.complete({ ...query, ref: template }, rpc),
      err => err instanceof ProtocolError && err.code === -32602);

    const events = new EventEmitter();
    client.setNotificationHandler('notifications/resources/updated', msg => events.emit('update', msg));
    const read = async () => JSON.parse((await client.readResource({ uri }, rpc)).contents[0].text).count;
    const initial = await read();
    const sub = await client.listen({ ...filter, toolsListChanged: true }, rpc);
    assert.deepEqual(sub.honoredFilter, filter);
    const ack = wire.at(-1);
    validate('SubscriptionsAcknowledgedNotification', ack);
    for (let i = 1; i <= 2; i++) {
      const updated = once(events, 'update', { signal: AbortSignal.timeout(5000) });
      const [[note]] = await Promise.all([updated, client.callTool(greet, rpc)]);
      assert.equal(note.params.uri, uri);
      assert.equal(note.params._meta[SUBSCRIPTION_ID_META_KEY], ack.params._meta[SUBSCRIPTION_ID_META_KEY]);
      assert.equal(await read(), initial + i);
    }
    await sub.close();
    assert.equal(await sub.closed, 'local');
    await client.callTool(greet, rpc);
    assert.equal(await read(), initial + 3);
    assert.equal(wire.filter(m => m.method === 'notifications/resources/updated').length, 2);
  });
}

test('stdio pages have stable, method-bound cursors and reject malformed parameters', options, async t => {
  const peer = session(t, process.env.SERVER, ['--page-size', '1']);
  let id = 0;
  const reject = async (method, params) => {
    const { error } = await peer.exchange(request(++id, method, params), 'JSONRPCErrorResponse');
    validate('InvalidParamsError', error);
    assert.equal(error.code, -32602);
  };
  let toolCursor;
  for (const [method, , type, key, field, expected] of pages) {
    let cursor;
    for (const name of expected) {
      const msg = request(++id, method, cursor === undefined ? {} : { cursor });
      validate(type + 'Request', msg);
      const { result } = await peer.exchange(msg, type + 'ResultResponse');
      assert.equal(result.ttlMs, 0);
      assert.equal(result.cacheScope, 'private');
      assert.deepEqual(result._meta['io.modelcontextprotocol/serverInfo'], info);
      assert.deepEqual(result[key].map(x => x[field]), [name]);
      cursor = result.nextCursor;
      if (method === 'tools/list' && name === 'greet') toolCursor = cursor;
    }
    assert.equal(cursor, undefined);
    if (method !== 'tools/list') await reject(method, { cursor: toolCursor });
  }
  const replay = await peer.exchange(request(++id, 'tools/list', { cursor: toolCursor }), 'ListToolsResultResponse');
  assert.equal(replay.result.tools[0].name, 'add');
  for (const cursor of ['', 'opaque', toolCursor + '!', 123, null]) await reject('tools/list', { cursor });
  for (const params of [{}, { ...query, ref: { ...prompt, name: 'missing' } }, { ...query, ref: template },
    { ...query, ref: { ...template, uri: 'test://other/{arg1}' } }, { ...query, context: { arguments: { arg2: 3 } } },
    { ...query, argument: { name: 'arg1', value: 1 } }]) await reject('completion/complete', params);
  for (const notifications of [null, [], 42, { toolsListChanged: 'yes' }, { resourceSubscriptions: ['relative'] }]) {
    await reject('subscriptions/listen', { notifications });
  }
  await peer.close();
});

test('stdio filters, interleaves and cancels subscriptions by exact ID type', options, async t => {
  const peer = session(t);
  let seq = 10;
  async function open(id, notifications, expected) {
    const msg = request(id, 'subscriptions/listen', { notifications });
    validate('SubscriptionsListenRequest', msg);
    peer.send(msg);
    const ack = await peer.nextMessage();
    validate('SubscriptionsAcknowledgedNotification', ack);
    assert.equal(ack.params._meta[SUBSCRIPTION_ID_META_KEY], id);
    assert.deepEqual(ack.params.notifications, expected);
  }
  async function trigger(...ids) {
    peer.send(request(++seq, 'tools/call', greet));
    const batch = [];
    for (let i = 0; i <= ids.length; i++) batch.push(await peer.nextMessage());
    validate('CallToolResultResponse', batch.find(m => m.id === seq));
    for (const note of batch.filter(m => m.method)) {
      validate('ResourceUpdatedNotification', note);
      assert.equal(note.params.uri, uri);
      assert.ok(ids.includes(note.params._meta[SUBSCRIPTION_ID_META_KEY]));
    }
    assert.deepEqual(new Set(batch.filter(m => m.method).map(m => m.params._meta[SUBSCRIPTION_ID_META_KEY])), new Set(ids));
    await peer.exchange(request(++seq, 'server/discover'), 'DiscoverResultResponse');
  }
  await open(1, { ...filter, toolsListChanged: true }, filter);
  await open('1', { resourceSubscriptions: ['test://static-text', 'test://template/other/data'] }, {});
  await trigger(1);
  peer.send(cancel('1'));
  await open('1', filter, filter);
  await trigger(1, '1');
  peer.send(cancel(1));
  await trigger('1');
  peer.send(cancel('1'));
  await trigger();
  await peer.close();
});

test('HTTP rejects invalid listen filters and unexpected completion headers before streaming', options, async t => {
  const { url } = await startShipHttpServer(t);
  const bad = await send(url, request(1, 'subscriptions/listen'));
  assert.equal(bad.status, 400);
  validate('InvalidParamsError', JSON.parse(bad.body).error);
  const mismatch = await send(url, request(2, 'completion/complete', query), { 'mcp-name': 'unexpected' });
  assert.equal(mismatch.status, 400);
  validate('HeaderMismatchError', JSON.parse(mismatch.body));
});

test('native CLI follows Ship pages without losing the last tool or prompt', options, async t => {
  for (const [flags, lines] of [[['--prompts'], 5], [['--call', 'add', '{"a":19,"b":23}'], 4]]) {
    const { code, stdout, stderr } = await runClient(t, [...flags, process.env.SERVER, '--page-size', '1']);
    assert.equal(code, 0, stderr);
    const results = stdout.trim().split('\n').map(JSON.parse);
    assert.equal(results.length, lines);
    if (flags[0] === '--call') assert.deepEqual(results.at(-1).structuredContent, { sum: 42 });
    else assert.equal(results.at(-1).prompts[0].name, 'test_prompt_with_image');
  }
});
