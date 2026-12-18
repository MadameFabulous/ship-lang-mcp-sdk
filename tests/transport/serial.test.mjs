import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { existsSync } from 'node:fs';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { cancel, request, session, validate } from '../interop/harness.mjs';

const SERVER = process.env.SERVER;
assert.ok(SERVER && existsSync(SERVER), `Transport server binary not found at ${SERVER ?? '(unset)'} (run make test-transport or set SERVER)`);

test('serial stdio preserves framing, validation, typed IDs and recovery across a pipeline', { timeout: 15000 }, async t => {
  const s = session(t);
  s.write('{"jsonrpc":"2.0","id":1,"id":1}\n');
  s.send(cancel('old'));
  s.send({ jsonrpc: '2.0', method: 'notifications/unknown', params: [] });
  s.send({ jsonrpc: '2.0', id: 2, method: 'tools/list' });
  s.send(request('2', 'tools/list'));
  const name = 'Zoë ⚓\n"\\' + 'x'.repeat(8192);
  s.send(request(3, 'tools/call', { name: 'greet', arguments: { name: 1 } }));
  s.send(request('3', 'tools/call', { name: 'greet', arguments: { name } }));
  assert.equal((await s.read(undefined, 'JSONRPCErrorResponse')).error.code, -32700);
  assert.equal((await s.read(2, 'JSONRPCErrorResponse')).error.code, -32602);
  assert.equal((await s.read('2', 'ListToolsResultResponse')).result.tools[0].name, 'greet');
  assert.equal((await s.read(3, 'CallToolResultResponse')).result.isError, true);
  const { result } = await s.read('3', 'CallToolResultResponse');
  assert.deepEqual(result.content, [{ type: 'text', text: `Hello, ${name}!` }]);
  await s.close();
});

test('serial stdio coalesces large pipelined bursts across read and flush thresholds in order', { timeout: 15000 }, async t => {
  const s = session(t);
  const chunks = [];
  const expected = [];

  for (let i = 0; i < 40; i++) {
    if (i % 10 === 3) {
      chunks.push(JSON.stringify(cancel(i)) + '\r\n');
      chunks.push('\n');
      expected.push({ kind: 'error', id: undefined, code: -32700 });
    }
    if (i % 7 === 0) {
      chunks.push(JSON.stringify(request(i, 'tools/list')) + '\r\n');
      expected.push({ kind: 'list', id: i });
    } else {
      const size = i % 5 === 0 ? 4096 : 16;
      const name = `pipe-${i}-` + 'z'.repeat(size);
      const delim = i % 2 === 0 ? '\n' : '\r\n';
      chunks.push(JSON.stringify(request(`p-${i}`, 'tools/call', { name: 'greet', arguments: { name } })) + delim);
      expected.push({ kind: 'greet', id: `p-${i}`, text: `Hello, ${name}!` });
    }
  }

  // Send the entire >45KB burst in one write so both input compaction and mid-burst flushes run.
  s.write(chunks.join(''));

  for (const item of expected) {
    if (item.kind === 'error') {
      const msg = await s.read(item.id, 'JSONRPCErrorResponse');
      assert.equal(msg.error.code, item.code);
    } else if (item.kind === 'list') {
      const msg = await s.read(item.id, 'ListToolsResultResponse');
      assert.equal(msg.result.tools[0].name, 'greet');
    } else {
      const msg = await s.read(item.id, 'CallToolResultResponse');
      assert.deepEqual(msg.result.content, [{ type: 'text', text: item.text }]);
    }
  }

  // Follow up with an oversized >70KB request to exercise buffer shrink and clean recovery.
  const huge = 'H'.repeat(70000);
  const hugeReply = await s.exchange(
    request('huge', 'tools/call', { name: 'greet', arguments: { name: huge } }),
    'CallToolResultResponse',
  );
  assert.deepEqual(hugeReply.result.content, [{ type: 'text', text: `Hello, ${huge}!` }]);
  const after = await s.exchange(
    request('after', 'tools/call', { name: 'greet', arguments: { name: 'ok' } }),
    'CallToolResultResponse',
  );
  assert.deepEqual(after.result.content, [{ type: 'text', text: 'Hello, ok!' }]);
  await s.close();
});

test('serial stdio handles fragmented UTF-8, split CRLF, partial next frame without stalling, and EOF line', { timeout: 15000 }, async t => {
  const s = session(t);

  // Split a single request mid-UTF-8 and between \r and \n across separate writes.
  const fragName = 'Zoë ⚓ café';
  const raw = Buffer.from(JSON.stringify(request(10, 'tools/call', { name: 'greet', arguments: { name: fragName } })) + '\r\n', 'utf8');
  const crIdx = raw.length - 2;
  const utf8Pos = raw.indexOf(Buffer.from('⚓', 'utf8')) + 1;
  s.write(raw.subarray(0, 17));
  await delay(5);
  s.write(raw.subarray(17, utf8Pos));
  await delay(5);
  s.write(raw.subarray(utf8Pos, crIdx + 1)); // ends with '\r'
  await delay(5);
  s.write(raw.subarray(crIdx + 1)); // '\n' alone
  const fragReply = await s.read(10, 'CallToolResultResponse');
  assert.deepEqual(fragReply.result.content, [{ type: 'text', text: `Hello, ${fragName}!` }]);

  // Send one complete request plus an incomplete prefix of the next request in one write.
  // The server must flush reply 11 immediately without waiting for the rest of request 12.
  const req11 = JSON.stringify(request(11, 'tools/call', { name: 'greet', arguments: { name: 'first' } })) + '\n';
  const req12 = JSON.stringify(request(12, 'tools/call', { name: 'greet', arguments: { name: 'second' } })) + '\n';
  const split = Math.floor(req12.length / 2);
  s.write(req11 + req12.slice(0, split));
  const reply11 = await s.read(11, 'CallToolResultResponse');
  assert.deepEqual(reply11.result.content, [{ type: 'text', text: 'Hello, first!' }]);

  // Complete request 12 and close the interactive session cleanly.
  s.write(req12.slice(split));
  const reply12 = await s.read(12, 'CallToolResultResponse');
  assert.deepEqual(reply12.result.content, [{ type: 'text', text: 'Hello, second!' }]);
  await s.close();

  // A final request without a trailing newline must still be processed and flushed on stdin EOF.
  const proc = spawn(SERVER, [], { stdio: ['pipe', 'pipe', 'inherit'], timeout: 15000 });
  t.after(() => proc.kill('SIGKILL'));
  const chunks = [];
  proc.stdout.setEncoding('utf8');
  proc.stdout.on('data', chunk => chunks.push(chunk));
  const exit = once(proc, 'close');
  proc.stdin.end(JSON.stringify(request(13, 'tools/call', { name: 'greet', arguments: { name: 'eof' } })));
  assert.deepEqual(await exit, [0, null]);
  const output = chunks.join('');
  assert.ok(output.endsWith('\n'));
  const lines = output.slice(0, -1).split('\n');
  assert.equal(lines.length, 1);
  const reply13 = JSON.parse(lines[0]);
  assert.equal(reply13.id, 13);
  validate('CallToolResultResponse', reply13);
  assert.deepEqual(reply13.result.content, [{ type: 'text', text: 'Hello, eof!' }]);
});

test('serial stdio flushes interactive turns immediately including after notifications and errors', { timeout: 15000 }, async t => {
  const s = session(t);

  for (let i = 1; i <= 5; i++) {
    const reply = await s.exchange(
      request(i, 'tools/call', { name: 'greet', arguments: { name: `turn-${i}` } }),
      'CallToolResultResponse',
    );
    assert.deepEqual(reply.result.content, [{ type: 'text', text: `Hello, turn-${i}!` }]);
  }

  // Request followed immediately by an ignored notification must still flush without extra input.
  s.write(JSON.stringify(request(6, 'tools/list')) + '\n' + JSON.stringify(cancel(999)) + '\n');
  const listReply = await s.read(6, 'ListToolsResultResponse');
  assert.equal(listReply.result.tools[0].name, 'greet');

  // Interactive error turn followed by another interactive valid turn.
  s.write('{bad json\n');
  const errReply = await s.read(undefined, 'JSONRPCErrorResponse');
  assert.equal(errReply.error.code, -32700);

  const finalReply = await s.exchange(
    request(7, 'tools/call', { name: 'greet', arguments: { name: 'interactive' } }),
    'CallToolResultResponse',
  );
  assert.deepEqual(finalReply.result.content, [{ type: 'text', text: 'Hello, interactive!' }]);
  await s.close();
});
