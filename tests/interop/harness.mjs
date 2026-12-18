import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { readFileSync } from 'node:fs';
import Ajv2020 from 'ajv/dist/2020.js';

export const version = '2026-07-28';
export const capabilities = { tools: {}, resources: { subscribe: true }, prompts: {}, completions: {} };
export const info = { name: 'ship-greeter', version: '0.1.0' };
export const meta = {
  'io.modelcontextprotocol/protocolVersion': version,
  'io.modelcontextprotocol/clientCapabilities': {},
};

export const mediaType = header => (header ?? '').split(';', 1)[0].trim().toLowerCase();

export function parseLines(stdout) {
  assert.ok(stdout.endsWith('\n'), `Expected newline-terminated JSON lines on stdout, got: ${JSON.stringify(stdout)}`);
  return stdout.slice(0, -1).split('\n').map(line => {
    const value = JSON.parse(line);
    assert.equal(value.jsonrpc, undefined, 'Expected raw MCP result, not JSON-RPC envelope');
    assert.equal(value.id, undefined, 'Expected unwrapped MCP result without envelope id');
    return value;
  });
}

const ajv = new Ajv2020({ strict: false, validateFormats: false });
ajv.addSchema(JSON.parse(readFileSync(process.env.SCHEMA, 'utf8')), 'mcp');

export function validate(definition, value) {
  const schema = ajv.getSchema('mcp#/$defs/' + definition);
  assert.ok(schema, 'Unknown MCP definition ' + definition);
  assert.ok(schema(value), definition + ' ' + ajv.errorsText(schema.errors));
}

export function request(id, method, params = {}) {
  return { jsonrpc: '2.0', id, method, params: { _meta: meta, ...params } };
}

export function cancel(requestId) {
  const message = { jsonrpc: '2.0', method: 'notifications/cancelled', params: { requestId } };
  validate('CancelledNotification', message);
  return message;
}

// Reject stray bytes, including a final frame without a newline.
async function* frames(stdout) {
  let buffer = '';
  for await (const chunk of stdout.setEncoding('utf8')) {
    buffer += chunk;
    let end;
    while ((end = buffer.indexOf('\n')) !== -1) {
      yield JSON.parse(buffer.slice(0, end));
      buffer = buffer.slice(end + 1);
    }
  }
  assert.equal(buffer, '');
}

export function session(t, binary = process.env.SERVER, args = []) {
  const proc = spawn(binary, args, { stdio: ['pipe', 'pipe', 'inherit'], timeout: process.env.SHIP_GC === 'stress' ? 15000 : 5000 });
  const exit = once(proc, 'close');
  t.after(() => proc.kill('SIGKILL'));
  const lines = frames(proc.stdout);
  const write = chunk => proc.stdin.write(chunk);
  const send = msg => write(JSON.stringify(msg) + '\n');

  async function nextMessage() {
    const { value, done } = await lines.next();
    assert.equal(done, false, 'Unexpected EOF');
    return value;
  }

  async function read(id, definition) {
    const value = await nextMessage();
    assert.equal(value.id, id);
    validate(definition, value);
    return value;
  }

  async function exchange(msg, definition) {
    send(msg);
    return read(msg.id, definition);
  }

  async function close(code = 0) {
    proc.stdin.end();
    assert.deepEqual(await lines.next(), { done: true, value: undefined });
    assert.deepEqual(await exit, [code, null]);
  }

  return { write, send, read, nextMessage, exchange, close };
}
