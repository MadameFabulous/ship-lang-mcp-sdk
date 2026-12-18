import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import Ajv2020 from 'ajv/dist/2020.js';
import { meta, request } from './harness.mjs';
import { send } from './http-harness.mjs';

const schema = process.env.TASK_SCHEMA ?? new URL('../../.build/tasks-2026-07-28.json', import.meta.url);
const ajv = new Ajv2020({ strict: false, validateFormats: false });
ajv.addSchema(JSON.parse(readFileSync(schema, 'utf8')), 'tasks');

export function validateTask(definition, value) {
  const check = ajv.getSchema('tasks#/$defs/' + definition);
  assert.ok(check, 'Unknown task schema ' + definition);
  assert.ok(check(value), definition + ' ' + ajv.errorsText(check.errors));
}

export const TASK_EXTENSION = 'io.modelcontextprotocol/tasks';
const CLIENT_CAPS_KEY = 'io.modelcontextprotocol/clientCapabilities';
export const taskCaps = { extensions: { [TASK_EXTENSION]: {} } };
const taskInputCaps = { extensions: { [TASK_EXTENSION]: {} }, elicitation: { form: {} } };
export const mediaType = header => (header ?? '').split(';', 1)[0].trim().toLowerCase();

export function metaWithCaps(caps = taskCaps, extra = {}) {
  return {
    ...meta,
    [CLIENT_CAPS_KEY]: caps,
    ...extra,
  };
}

function parseSseFrames(body) {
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
      assert.equal(event, 'message', `Unexpected SSE event type: ${event}`);
      frames.push(JSON.parse(data.join('\n')));
    }
  }
  return frames;
}

const results = {
  'tasks/get': 'GetTaskResult',
  'tasks/update': 'UpdateTaskResult',
  'tasks/cancel': 'CancelTaskResult',
};

export function createRpcClient(url, { defaultToken, expectSse = false } = {}) {
  let seq = 0;
  return async function rpc(method, params = {}, { caps = taskInputCaps, token = defaultToken, extraMeta } = {}) {
    const id = ++seq;
    const msg = request(id, method, { ...params, _meta: metaWithCaps(caps, extraMeta) });
    const res = await send(url, msg, {
      'mcp-name': params.taskId ?? params.name ?? params.uri,
      authorization: token === undefined ? undefined : 'Bearer ' + token,
    });
    const type = mediaType(res.headers['content-type']);
    if (expectSse && res.status === 200) assert.equal(type, 'text/event-stream');
    let reply;
    if (type === 'text/event-stream') {
      const frames = parseSseFrames(res.body);
      if (expectSse) assert.equal(frames.length, 1);
      reply = frames.find(frame => 'id' in frame);
      assert.ok(reply, 'Missing response in SSE body for ' + method);
    } else {
      reply = JSON.parse(res.body);
    }
    assert.equal(reply.id, id);
    if (reply.result?.resultType === 'task') validateTask('CreateTaskResult', reply.result);
    if (reply.result && results[method]) validateTask(results[method], reply.result);
    return { status: res.status, reply };
  };
}
