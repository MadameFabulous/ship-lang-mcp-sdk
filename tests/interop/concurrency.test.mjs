import test from 'node:test';
import assert from 'node:assert/strict';
import { cancel, request, session, validate } from './harness.mjs';

const wait = (id, ms) => request(id, 'tools/call', { name: 'delay', arguments: { ms } });

test('live progress and log filters stay with the originating task across waits and cancellation', async t => {
  const s = session(t, process.env.DELAY);
  function start(id, ms, level) {
    const msg = wait(id, ms);
    msg.params._meta = { ...msg.params._meta, progressToken: id, 'io.modelcontextprotocol/logLevel': level };
    s.send(msg);
  }
  async function progress(token, value) {
    const frame = await s.nextMessage();
    validate('ProgressNotification', frame);
    assert.deepEqual(frame.params, { progressToken: token, progress: value });
  }
  start(1, 60000, 'info');
  await progress(1, 0);
  start('1', 0, 'warning');
  await progress('1', 0);
  await progress('1', 1);
  await s.read('1', 'CallToolResultResponse');
  s.send(cancel(1));
  start(1, 0, 'info');
  await progress(1, 0);
  const log = await s.nextMessage();
  validate('LoggingMessageNotification', log);
  assert.equal(log.params.data, 'Timer completed');
  await progress(1, 1);
  await s.read(1, 'CallToolResultResponse');
  await s.close();
});

test('a fast request overtakes a timer, cancellation suppresses its reply and frees the ID', async t => {
  const s = session(t, process.env.DELAY);
  s.send(wait(1, 200));
  s.send(wait('1', 0));
  await s.read('1', 'CallToolResultResponse');
  s.send(cancel(1));
  // Reuse the numeric ID. The new request ends after the original timer would have fired.
  const reply = await s.exchange(wait(1, 300), 'CallToolResultResponse');
  assert.equal(reply.result.content[0].text, '300');
  await s.close();
});

test('a duplicate in-flight ID does not replace the original task', async t => {
  const s = session(t, process.env.DELAY);
  s.send(wait(7, 80));
  const duplicate = await s.exchange(wait(7, 0), 'JSONRPCErrorResponse');
  assert.equal(duplicate.error.code, -32600);
  const original = await s.read(7, 'CallToolResultResponse');
  assert.equal(original.result.content[0].text, '80');
  await s.close();
});

test('a partial next frame cannot block a running timer', async t => {
  const s = session(t, process.env.DELAY);
  s.send(wait(1, 25));
  const next = JSON.stringify(wait(2, 0));
  s.write(next.slice(0, 17));
  await s.read(1, 'CallToolResultResponse');
  s.write(next.slice(17) + '\r\n');
  await s.read(2, 'CallToolResultResponse');
  await s.close();
});

test('saturated server still accepts cancellation and shuts down with outstanding work', async t => {
  const s = session(t, process.env.DELAY);
  s.send(wait(1, 60000));
  s.send(wait(2, 60000));
  const reply = await s.exchange(wait(3, 0), 'JSONRPCErrorResponse');
  assert.equal(reply.error.code, 429);
  s.send(cancel(1));
  await s.exchange(wait(4, 0), 'CallToolResultResponse');
  await s.close();
});

test('oversized frames terminate the transport without writing to stdout', async t => {
  const s = session(t, process.env.DELAY);
  s.write('x'.repeat(2049) + '\n');
  await s.close(1);
});

test('stdio drains pending updates, signals overflow and releases both subscriptions', async t => {
  const peer = session(t, process.env.DELAY);
  const key = 'io.modelcontextprotocol/subscriptionId';
  for (const overflow of [true, false]) {
    const id = 'listen';
    peer.send(request(id, 'subscriptions/listen', { notifications: { toolsListChanged: true } }));
    const ack = await peer.nextMessage();
    validate('SubscriptionsAcknowledgedNotification', ack);
    assert.equal(ack.params._meta[key], id);
    peer.send(request(2, 'tools/call', { name: 'burst', arguments: { overflow } }));
    const count = overflow ? 64 : 2;
    const messages = [];
    for (let i = 0; i < count + 2; i++) messages.push(await peer.nextMessage());
    validate('CallToolResultResponse', messages.find(m => m.id === 2));
    const events = messages.filter(m => m.id !== 2);
    const last = events.pop();
    for (const event of events) {
      validate('ToolListChangedNotification', event);
      assert.equal(event.params._meta[key], id);
    }
    if (overflow) {
      validate('CancelledNotification', last);
      assert.equal(last.params.requestId, id);
    } else {
      validate('SubscriptionsListenResultResponse', last);
      assert.equal(last.id, id);
      assert.equal(last.result._meta[key], id);
    }
  }
  await peer.close();
});
