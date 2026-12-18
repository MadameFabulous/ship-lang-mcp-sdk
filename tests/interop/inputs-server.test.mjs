import assert from 'node:assert/strict';
import test from 'node:test';
import { Client, MissingRequiredClientCapabilityError, StreamableHTTPClientTransport } from '@modelcontextprotocol/client';
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio';
import { capabilities, meta, request, session, validate, version } from './harness.mjs';
import { send, startShipHttpServer } from './http-harness.mjs';

const options = { timeout: 15000 };
const rpc = { timeout: 5000 };
const [sampling, roots, form, urlElicit] = [
  'test_input_required_result_sampling', 'test_input_required_result_list_roots',
  'test_input_required_result_elicitation', 'test_url_elicitation',
];
const allTools = [
  'greet', 'add', sampling, roots, form, urlElicit,
  'test_input_required_result_multiple_inputs', 'test_input_required_result_multi_round',
  'test_input_required_result_request_state', 'test_input_required_result_tampered_state',
  'test_input_required_result_capabilities', 'test_missing_capability', 'test_streaming_elicitation',
];
const allCaps = { sampling: {}, roots: {}, elicitation: { form: {}, url: {} } };
const samplingReply = { role: 'assistant', content: { type: 'text', text: 'Ship reply' }, model: 'test-model', stopReason: 'endTurn' };
const rootsReply = { roots: [{ uri: 'file:///workspace/ship', name: 'ship' }] };
const formAccept = { action: 'accept', content: { name: 'Ada' } };
const isObj = v => typeof v === 'object' && v !== null && !Array.isArray(v);
const callMsg = (id, name, caps = allCaps, extra = {}) => request(id, 'tools/call', {
  _meta: { ...meta, 'io.modelcontextprotocol/clientCapabilities': caps }, name, arguments: {}, ...extra,
});
const capCases = [
  [sampling, {}, rc => isObj(rc.sampling)],
  [roots, {}, rc => isObj(rc.roots)],
  [form, {}, rc => isObj(rc.elicitation)],
  [form, { elicitation: { url: {} } }, rc => isObj(rc.elicitation)],
  [urlElicit, {}, rc => isObj(rc.elicitation?.url)],
  [urlElicit, { elicitation: { form: {} } }, rc => isObj(rc.elicitation?.url)],
  [urlElicit, { elicitation: {} }, rc => isObj(rc.elicitation?.url)],
];

function checkInputReq(tool, req) {
  if (tool === sampling) {
    assert.equal(req.method, 'sampling/createMessage');
    const block = [req.params?.messages?.[0]?.content].flat()[0];
    assert.ok(block?.type === 'text' && typeof block.text === 'string' && block.text.length > 0);
    assert.ok(typeof req.params?.maxTokens === 'number' && req.params.maxTokens > 0 && req.params.tools === undefined);
  } else if (tool === roots) {
    assert.equal(req.method, 'roots/list');
  } else if (tool === form) {
    assert.equal(req.method, 'elicitation/create');
    assert.equal(req.params?.mode ?? 'form', 'form');
    assert.ok(typeof req.params?.message === 'string' && req.params.message.length > 0);
    assert.equal(req.params?.requestedSchema?.type, 'object');
    assert.equal(req.params?.requestedSchema?.properties?.name?.type, 'string');
    assert.ok(req.params?.requestedSchema?.required?.includes('name'));
  } else {
    assert.equal(req.method, 'elicitation/create');
    assert.equal(req.params?.mode, 'url');
    assert.equal(req.params?.url, 'https://example.com/consent');
    assert.ok(typeof req.params?.message === 'string' && req.params.message.length > 0);
  }
}

function parseToolJson(result) {
  assert.notEqual(result.isError, true);
  assert.equal(result.content.length, 1);
  assert.equal(result.content[0].type, 'text');
  return JSON.parse(result.content[0].text);
}

function assertCapError(reply, id, check) {
  assert.equal(reply.id, id);
  validate('MissingRequiredClientCapabilityError', reply);
  assert.equal(reply.error.code, -32021);
  assert.ok(check(reply.error.data.requiredCapabilities), JSON.stringify(reply.error.data));
}

function assertInputRequired(reply, tool) {
  validate('CallToolResultResponse', reply);
  validate('InputRequiredResult', reply.result);
  assert.equal(reply.result.resultType, 'input_required');
  const entries = Object.entries(reply.result.inputRequests ?? {});
  assert.equal(entries.length, 1);
  checkInputReq(tool, entries[0][1]);
  return { key: entries[0][0], state: reply.result.requestState };
}

for (const mode of ['stdio', 'JSON', 'SSE']) {
  test(`official client auto-fulfills MRTR inputs including declines and cancels via ${mode}`, options, async t => {
    const sse = mode === 'SSE';
    const url = mode === 'stdio' ? null : (await startShipHttpServer(t, ['--inputs', '--http', '0', ...(sse ? ['--sse'] : [])])).url;
    const makeTransport = () => (mode === 'stdio'
      ? new StdioClientTransport({ command: process.env.SERVER, args: ['--inputs'] })
      : new StreamableHTTPClientTransport(new URL(url), {
          async fetch(input, init) {
            const response = await fetch(input, init);
            if (response.ok) {
              assert.equal(response.headers.get('content-type').split(';')[0], sse ? 'text/event-stream' : 'application/json');
              if (sse) assert.equal(response.headers.get('x-accel-buffering'), 'no');
            }
            return response;
          },
        }));
    const wire = [];
    const transport = makeTransport();
    transport.onmessage = msg => wire.push(msg);
    const client = new Client({ name: 'inputs-test', version: '1' }, {
      capabilities: allCaps, versionNegotiation: { mode: { pin: version } }, inputRequired: { autoFulfill: true },
    });
    t.after(() => client.close());
    let nextElicit = () => formAccept;
    client.setRequestHandler('sampling/createMessage', req => (checkInputReq(sampling, req), samplingReply));
    client.setRequestHandler('roots/list', req => (checkInputReq(roots, req), rootsReply));
    client.setRequestHandler('elicitation/create', req => (checkInputReq((req.params.mode ?? 'form') === 'url' ? urlElicit : form, req), nextElicit()));
    await client.connect(transport, rpc);
    assert.deepEqual(client.getServerCapabilities(), capabilities);
    const listed = await client.listTools(undefined, rpc);
    assert.equal(listed.tools.length, allTools.length);
    assert.deepEqual(new Set(listed.tools.map(tool => tool.name)), new Set(allTools));

    async function runCall(name, expected) {
      const before = wire.length;
      assert.deepEqual(parseToolJson(await client.callTool({ name, arguments: {} }, rpc)), expected);
      const replies = wire.slice(before);
      assert.equal(replies.length, 2);
      assertInputRequired(replies[0], name);
      validate('CallToolResultResponse', replies[1]);
      validate('CallToolResult', replies[1].result);
      assert.equal(replies[1].result.resultType, 'complete');
      assert.notEqual(replies[0].id, replies[1].id);
    }

    await runCall(sampling, samplingReply);
    await runCall(roots, rootsReply);
    for (const [tool, accept] of [[form, formAccept], [urlElicit, { action: 'accept' }]]) {
      for (const reply of [accept, { action: 'decline' }, { action: 'cancel' }]) {
        nextElicit = () => reply;
        await runCall(tool, reply);
      }
    }
    assert.equal(wire.some(m => 'method' in m && 'id' in m), false);

    const bare = new Client({ name: 'bare-client', version: '1' }, { versionNegotiation: { mode: { pin: version } } });
    t.after(() => bare.close());
    await bare.connect(makeTransport(), rpc);
    await assert.rejects(bare.callTool({ name: roots, arguments: {} }, rpc), err =>
      err instanceof MissingRequiredClientCapabilityError && err.code === -32021 && isObj(err.requiredCapabilities.roots));
  });
}

test('raw stdio enforces capabilities, validates input responses and re-requests missing inputs', options, async t => {
  const peer = session(t, process.env.SERVER, ['--inputs']);
  let id = 0;
  const retry = (name, inputResponses, state, caps = allCaps) => callMsg(++id, name, caps, {
    ...(inputResponses !== undefined && { inputResponses }), ...(state !== undefined && { requestState: state }),
  });
  const ask = async (name, caps = allCaps) => {
    const msg = callMsg(++id, name, caps);
    validate('CallToolRequest', msg);
    return assertInputRequired(await peer.exchange(msg, 'CallToolResultResponse'), name);
  };
  const reject = async msg => {
    const { error } = await peer.exchange(msg, 'JSONRPCErrorResponse');
    validate('InvalidParamsError', error);
    assert.equal(error.code, -32602);
  };
  const rejectInputs = async (tool, badPayloads) => {
    for (const bad of badPayloads) {
      const { key, state } = await ask(tool);
      await reject(retry(tool, { [key]: bad }, state));
    }
  };

  for (const [tool, caps, check] of capCases) assertCapError(await peer.exchange(callMsg(++id, tool, caps), 'JSONRPCErrorResponse'), id, check);
  await ask(form, { elicitation: {} });
  for (const bad of [null, [], 'bad']) await reject(retry(roots, bad, (await ask(roots)).state));
  const probed = await ask(roots);
  await reject(retry(roots, { [probed.key]: rootsReply }, 123));
  for (const forge of probed.state === undefined ? [() => 'forged-state'] : [s => '!' + s + '!', () => 'forged-state']) {
    const fresh = await ask(roots);
    await reject(retry(roots, { [fresh.key]: rootsReply }, forge(fresh.state)));
  }
  await rejectInputs(sampling, [
    { role: 'assistant', model: 'm' }, { role: 'assistant', content: { type: 'text', text: 'x' } },
    { role: 'bad', content: { type: 'text', text: 'x' }, model: 'm' },
  ]);
  await rejectInputs(roots, [
    null, 'bad', {}, { roots: 'bad' }, { roots: [{}] },
    { roots: [{ uri: 'https://example.com/not-file' }] }, { roots: [{ uri: 'file:///ok', name: 42 }] },
  ]);
  await rejectInputs(form, [
    {}, { action: 'bogus' }, { action: 'accept' }, { action: 'accept', content: {} },
    { action: 'accept', content: { name: 42 } }, { action: 'accept', content: 'Ada' },
  ]);
  await rejectInputs(urlElicit, [{}, { action: 'bogus' }]);

  const first = await ask(roots);
  const second = assertInputRequired(await peer.exchange(retry(roots, {}, first.state), 'CallToolResultResponse'), roots);
  const third = assertInputRequired(await peer.exchange(retry(roots, { [second.key + '_other']: rootsReply }, second.state), 'CallToolResultResponse'), roots);
  const done = await peer.exchange(retry(roots, { [third.key]: rootsReply }, third.state), 'CallToolResultResponse');
  validate('CallToolResult', done.result);
  assert.equal(done.result.resultType, 'complete');
  assert.deepEqual(parseToolJson(done.result), rootsReply);
  await peer.close();
});

test('HTTP rejects unadvertised capabilities and malformed inputs with status 400 in JSON and SSE modes', options, async t => {
  let id = 0;
  for (const flags of [[], ['--sse']]) {
    const { url } = await startShipHttpServer(t, ['--inputs', '--http', '0', ...flags]);
    for (const [tool, caps, check] of capCases) {
      const res = await send(url, callMsg(++id, tool, caps));
      assert.equal(res.status, 400);
      assert.equal(res.headers['content-type'].split(';')[0], 'application/json');
      assertCapError(JSON.parse(res.body), id, check);
    }
    const bad = await send(url, callMsg(++id, roots, allCaps, { inputResponses: null }));
    assert.equal(bad.status, 400);
    assert.equal(bad.headers['content-type'].split(';')[0], 'application/json');
    validate('InvalidParamsError', JSON.parse(bad.body).error);
  }
});

test('signed state separates stages, operations and greeter processes', options, async t => {
  const peer = session(t, process.env.SERVER, ['--inputs']);
  const other = session(t, process.env.SERVER, ['--inputs']);
  let id = 0;
  const name = 'test_input_required_result_multi_round';
  async function step(extra) {
    const { result } = await peer.exchange(callMsg(++id, name, allCaps, extra), 'CallToolResultResponse');
    return result;
  }
  const first = await step({});
  validate('InputRequiredResult', first);
  assert.ok(first.requestState);
  assert.deepEqual(Object.keys(first.inputRequests), ['step1']);
  const reply = { requestState: first.requestState, inputResponses: { step1: formAccept } };
  for (const [server, tool, token] of [
    [other, name, first.requestState],
    [peer, 'test_input_required_result_tampered_state', first.requestState],
    [peer, name, first.requestState + '!'],
  ]) {
    const msg = callMsg(++id, tool, allCaps, { ...reply, requestState: token });
    const { error } = await server.exchange(msg, 'JSONRPCErrorResponse');
    validate('InvalidParamsError', error);
  }
  const second = await step(reply);
  validate('InputRequiredResult', second);
  assert.notEqual(first.requestState, second.requestState);
  assert.deepEqual(Object.keys(second.inputRequests), ['step2']);
  const color = { action: 'accept', content: { color: 'green' } };
  assert.deepEqual(parseToolJson(await step({ requestState: second.requestState, inputResponses: { step2: color } })), color);
  // The demonstration has no one-time side effects. A decline must stop at the first question.
  const decline = { action: 'decline' };
  assert.deepEqual(parseToolJson(await step({ ...reply, inputResponses: { step1: decline } })), decline);
  await peer.close();
  await other.close();
});
