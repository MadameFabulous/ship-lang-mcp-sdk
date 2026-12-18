import assert from 'node:assert/strict';
import test from 'node:test';
import { mediaType, request, validate } from './harness.mjs';
import { send, startShipHttpServer } from './http-harness.mjs';
import { createRpcClient } from './task-harness.mjs';

test('mixed input batches are atomic and cancellation clears pending inputs', { timeout: 10000 }, async t => {
  const { url } = await startShipHttpServer(t, ['--conformance', '--http', '0']);
  const rpc = createRpcClient(url);
  const { taskId } = (await rpc('tools/call', { name: 'multi_input' })).reply.result;
  const get = async () => (await rpc('tasks/get', { taskId })).reply.result;
  const update = async inputResponses => (await rpc('tasks/update', { taskId, inputResponses })).reply;
  const approval = { action: 'accept', content: { confirm: true } };
  const before = await get();
  assert.deepEqual(Object.keys(before.inputRequests).sort(), ['first', 'second']);
  const mixed = await update({ first: approval, second: { action: 'accept', content: { confirm: 1 } } });
  assert.equal(mixed.error.code, -32602);
  assert.deepEqual(await get(), before);
  assert.deepEqual((await update({ first: approval })).result, { resultType: 'complete' });
  assert.deepEqual(Object.keys((await get()).inputRequests), ['second']);

  assert.equal((await rpc('tasks/cancel', { taskId })).status, 200);
  assert.equal((await update({ second: approval })).error.code, -32602);
  const terminal = await get();
  assert.equal(terminal.status, 'cancelled');
  assert.equal(terminal.inputRequests, undefined);
  assert.equal(terminal.result, undefined);
});

test('change triggers update both listing and dispatch on the next request', { timeout: 10000 }, async t => {
  const { url } = await startShipHttpServer(t, ['--conformance', '--http', '0']);
  let id = 0;
  async function rpc(method, params, definition) {
    const reqId = ++id;
    const res = await send(url, request(reqId, method, params));
    assert.equal(res.status, 200, `${method}: expected HTTP 200, got ${res.status}`);
    assert.equal(mediaType(res.headers['content-type']), 'application/json', `${method}: expected JSON content-type`);
    const reply = JSON.parse(res.body);
    assert.equal(reply.id, reqId, `${method}: response id mismatch`);
    validate(definition, reply);
    return reply;
  }
  for (const [kind, method, listSchema, callSchema] of [
    ['tool', 'tools/call', 'ListToolsResultResponse', 'CallToolResultResponse'],
    ['prompt', 'prompts/get', 'ListPromptsResultResponse', 'GetPromptResultResponse'],
  ]) {
    const name = 'optional_' + kind;
    const key = kind + 's';
    const list = async () => (await rpc(key + '/list', {}, listSchema)).result[key].map(item => item.name);
    const before = await list();
    assert.ok(!before.includes(name));
    for (const visible of [true, false]) {
      const triggered = await rpc('tools/call', { name: 'test_trigger_' + kind + '_change' }, 'CallToolResultResponse');
      assert.ok(!triggered.result.isError, `test_trigger_${kind}_change returned tool error`);
      assert.deepEqual(await list(), visible ? [...before, name] : before);
      if (visible) {
        const reply = await rpc(method, { name }, callSchema);
        assert.ok(reply.result, `${method} (${name}) should return a result when visible`);
        if (kind === 'tool') assert.ok(!reply.result.isError, `${name} returned tool error`);
      } else {
        const denied = await rpc(method, { name }, 'JSONRPCErrorResponse');
        assert.equal(denied.result, undefined, `${method} (${name}) must not return result when hidden`);
        assert.equal(denied.error.code, -32602, `${method} (${name}) expected -32602 when hidden`);
      }
    }
  }
});
