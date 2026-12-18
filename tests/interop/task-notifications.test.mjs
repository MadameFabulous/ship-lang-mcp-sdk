import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rename, rm } from 'node:fs/promises';
import { request as http } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { text } from 'node:stream/consumers';
import test from 'node:test';
import { request, validate, version } from './harness.mjs';
import { TASK_EXTENSION, createRpcClient, mediaType, metaWithCaps, taskCaps, validateTask } from './task-harness.mjs';
import { send, startShipHttpServer } from './http-harness.mjs';

const OPTIONS = { timeout: 15000 };
const SUBSCRIPTION_ID_KEY = 'io.modelcontextprotocol/subscriptionId';
const LOG_LEVEL_KEY = 'io.modelcontextprotocol/logLevel';
const COUNTER_URI = 'test://template/greetings/data';
const ISSUER = 'https://issuer.example';
const WRITER_TOKEN = 'test-writer-token';
const READER_TOKEN = 'test-reader-token';

const FORBIDDEN_TASK_STREAM_METHODS = new Set(['notifications/progress', 'notifications/message']);

const isPlainObject = value => Boolean(value) && typeof value === 'object' && !Array.isArray(value);
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

function detailedTaskOf(obj) {
  const { _meta, resultType, ...rest } = obj;
  return rest;
}

function assertAckNotification(ack, expectedSubId, requestedFilter) {
  assert.ok(isPlainObject(ack), 'Expected ACK object');
  assert.equal(ack.jsonrpc, '2.0');
  assert.equal('id' in ack, false, 'ACK notification must not carry id');
  assert.equal(ack.method, 'notifications/subscriptions/acknowledged');
  validate('SubscriptionsAcknowledgedNotification', ack);
  assert.strictEqual(ack.params?._meta?.[SUBSCRIPTION_ID_KEY], expectedSubId);

  const honored = ack.params.notifications;
  validateTask('TaskSubscriptionAcknowledgedNotifications', honored);
  assert.ok(isPlainObject(honored), 'Expected notifications object in ACK');
  for (const flag of ['toolsListChanged', 'promptsListChanged', 'resourcesListChanged']) {
    if (honored[flag]) assert.equal(requestedFilter[flag], true, `ACK enabled unrequested ${flag}`);
  }
  for (const key of ['resourceSubscriptions', 'taskIds']) {
    if (!honored[key]) continue;
    const requested = new Set(requestedFilter[key]);
    assert.ok(honored[key].length > 0, 'Empty ' + key + ' should be omitted');
    for (const item of honored[key]) assert.ok(requested.delete(item), 'Unrequested or duplicate ' + key);
  }
  return honored;
}

function assertTaskNotification(note, expectedSubId, allowedTaskIds) {
  assert.ok(isPlainObject(note), `Expected notification object, got ${JSON.stringify(note)}`);
  assert.equal(note.jsonrpc, '2.0');
  assert.equal('id' in note, false, 'Notification must not carry id');
  assert.equal('result' in note, false, 'Notification must not carry top-level result');
  assert.equal('error' in note, false, 'Notification must not carry top-level error');
  assert.equal(note.method, 'notifications/tasks', `Expected notifications/tasks, got ${note.method}`);
  assert.ok(isPlainObject(note.params), 'Expected notification params object');
  assert.ok(isPlainObject(note.params._meta), 'Expected params._meta object');
  assert.strictEqual(note.params._meta[SUBSCRIPTION_ID_KEY], expectedSubId);
  validateTask('TaskStatusNotification', note);
  const task = note.params;
  assert.ok(task.taskId.length > 0);
  assert.ok(Date.parse(task.lastUpdatedAt) >= Date.parse(task.createdAt));
  for (const key of ['task', 'resultType']) assert.equal(key in task, false);
  for (const [field, state] of [['inputRequests', 'input_required'], ['result', 'completed'], ['error', 'failed']]) {
    assert.equal(field in task, task.status === state, field + ' in ' + task.status);
  }
  if (task.result) validate('CallToolResult', { resultType: 'complete', ...task.result });
  if (task.inputRequests) assert.ok(Object.keys(task.inputRequests).length > 0);
  if (allowedTaskIds !== undefined) {
    assert.ok(allowedTaskIds.has(note.params.taskId), `Leaked unacknowledged taskId: ${note.params.taskId}`);
  }
  return note.params;
}

function assertMissingTasksCapError(reply, expectedId) {
  assert.strictEqual(reply.id, expectedId);
  validate('MissingRequiredClientCapabilityError', reply);
  assert.equal(reply.error.code, -32021);
  assert.deepEqual(reply.error.data?.requiredCapabilities?.extensions?.[TASK_EXTENSION], {});
}

async function waitForTaskStatus(rpc, taskId, targetStatus, { token, timeoutMs = 4000 } = {}) {
  const deadline = Date.now() + timeoutMs;
  let last;
  while (Date.now() < deadline) {
    const { status, reply } = await rpc('tasks/get', { taskId }, { token });
    assert.equal(status, 200, JSON.stringify(reply));
    assert.equal(reply.result.resultType, 'complete');
    last = reply.result;
    if (last.status === targetStatus) return last;
    await delay(50);
  }
  assert.fail(`Timed out waiting for task ${taskId} to reach ${targetStatus}; last=${JSON.stringify(last)}`);
}

async function sendListenRaw(url, { id, notifications, caps = taskCaps, token, validateRequest = true, extraHeaders = {} }) {
  const msg = request(id, 'subscriptions/listen', {
    ...(notifications !== undefined ? { notifications } : {}),
    _meta: metaWithCaps(caps),
  });
  if (validateRequest) validate('SubscriptionsListenRequest', msg);
  const headers = {
    'mcp-name': undefined,
    ...(token !== undefined ? { authorization: `Bearer ${token}` } : {}),
    ...extraHeaders,
  };
  return send(url, msg, headers);
}

async function openListenStream(t, url, { id, notifications, caps = taskCaps, token, extraHeaders = {} }) {
  const msg = request(id, 'subscriptions/listen', {
    notifications,
    _meta: metaWithCaps(caps),
  });
  validate('SubscriptionsListenRequest', msg);
  validateTask('TaskSubscriptionNotifications', notifications);

  const headers = {
    'content-type': 'application/json; charset=utf-8',
    accept: 'application/json, text/event-stream',
    'mcp-protocol-version': version,
    'mcp-method': 'subscriptions/listen',
    ...(token !== undefined ? { authorization: `Bearer ${token}` } : {}),
    ...extraHeaders,
  };

  const req = http(url, { method: 'POST', headers });
  let res = null;
  let closed = false;
  let ended = false;
  let streamError = null;
  let buffer = '';
  const queue = [];
  const waiters = [];

  function flushWaiters() {
    while (waiters.length > 0 && (queue.length > 0 || ended || streamError)) {
      const waiter = waiters.shift();
      clearTimeout(waiter.timer);
      if (queue.length > 0) waiter.resolve(queue.shift());
      else if (streamError) waiter.reject(streamError);
      else waiter.reject(new Error('Subscription SSE stream ended unexpectedly'));
    }
  }

  function close() {
    if (closed) return;
    closed = true;
    ended = true;
    req.destroy();
    res?.destroy();
    flushWaiters();
  }
  t.after(close);

  const responseReady = new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      req.destroy();
      reject(new Error(`Timed out waiting for subscriptions/listen response headers (id=${JSON.stringify(id)})`));
    }, 3000);
    req.once('response', incoming => {
      clearTimeout(timer);
      resolve(incoming);
    });
    req.once('error', err => {
      clearTimeout(timer);
      reject(err);
    });
  });

  req.end(JSON.stringify(msg));
  res = await responseReady;

  if (res.statusCode !== 200) {
    const body = await text(res);
    assert.fail(`Expected HTTP 200 for subscriptions/listen, got ${res.statusCode}: ${body}`);
  }
  assert.equal(mediaType(res.headers['content-type']), 'text/event-stream');
  assert.equal(res.headers['x-accel-buffering'], 'no');

  res.setEncoding('utf8');
  res.on('data', chunk => {
    buffer += chunk;
    let match;
    while ((match = /\r?\n\r?\n/.exec(buffer)) !== null) {
      const block = buffer.slice(0, match.index);
      buffer = buffer.slice(match.index + match[0].length);
      const data = [];
      let event = 'message';
      for (const line of block.split(/\r?\n/)) {
        if (!line || line.startsWith(':')) continue;
        if (line.startsWith('event:')) event = line.slice(6).trim();
        else if (line.startsWith('data:')) data.push(line.slice(5).replace(/^ /, ''));
      }
      if (data.length > 0) {
        if (event !== 'message') {
          streamError = new Error(`Unexpected SSE event type: ${event}`);
          flushWaiters();
          return;
        }
        try {
          const frame = JSON.parse(data.join('\n'));
          if (FORBIDDEN_TASK_STREAM_METHODS.has(frame.method)) {
            streamError = new Error(`Forbidden notification on subscriptions/listen stream: ${JSON.stringify(frame)}`);
          } else {
            queue.push(frame);
          }
        } catch (err) {
          streamError = err;
        }
        flushWaiters();
      }
    }
  });
  res.on('end', () => {
    ended = true;
    flushWaiters();
  });
  res.on('error', err => {
    if (!closed) streamError = err;
    ended = true;
    flushWaiters();
  });
  req.on('error', err => {
    if (!closed) streamError = err;
    ended = true;
    flushWaiters();
  });

  function nextFrame(timeoutMs = 4000) {
    if (queue.length > 0) return Promise.resolve(queue.shift());
    if (streamError) return Promise.reject(streamError);
    if (ended) return Promise.reject(new Error('Subscription SSE stream already ended'));
    return new Promise((resolve, reject) => {
      const waiter = { resolve, reject, timer: null };
      waiter.timer = setTimeout(() => {
        const idx = waiters.indexOf(waiter);
        if (idx !== -1) waiters.splice(idx, 1);
        reject(new Error(`Timed out after ${timeoutMs}ms waiting for next SSE frame (id=${JSON.stringify(id)})`));
      }, timeoutMs);
      waiters.push(waiter);
    });
  }

  async function expectNoFrame(ms = 300) {
    // Frames stay queued until nextFrame consumes them. Check the whole window,
    // including events delivered just before the timer fires.
    await delay(ms);
    if (streamError) throw streamError;
    assert.ok(!ended, 'Subscription SSE stream ended unexpectedly during quiet window');
    if (queue.length > 0) {
      assert.fail(`Unexpected frame during quiet window: ${JSON.stringify(queue[0])}`);
    }
  }

  return { id, headers: res.headers, nextFrame, expectNoFrame, close };
}

function spawnNativeClient(t, args, { env, timeoutMs = 8000 } = {}) {
  const merged = env ? { ...process.env, ...env } : undefined;
  if (merged) for (const key in env) if (env[key] === undefined) delete merged[key];
  const proc = spawn(process.env.CLIENT, args, {
    stdio: ['ignore', 'pipe', 'pipe'],
    ...(merged ? { env: merged } : {}),
    timeout: timeoutMs,
  });
  t.after(() => proc.kill('SIGKILL'));

  const stdoutLines = [];
  const lineWaiters = [];
  let stdoutDone = false;

  const readErr = text(proc.stderr);
  const closed = once(proc, 'close');

  const readOut = (async () => {
    for await (const line of createInterface({ input: proc.stdout })) {
      stdoutLines.push(line);
      while (lineWaiters.length > 0 && stdoutLines.length >= lineWaiters[0].count) {
        const waiter = lineWaiters.shift();
        clearTimeout(waiter.timer);
        waiter.resolve(stdoutLines.slice(0, waiter.count));
      }
    }
    stdoutDone = true;
    if (lineWaiters.length > 0) {
      const errText = await Promise.race([readErr, delay(200).then(() => '')]);
      while (lineWaiters.length > 0) {
        const waiter = lineWaiters.shift();
        clearTimeout(waiter.timer);
        waiter.reject(new Error(
          `Client stdout ended with ${stdoutLines.length} lines; expected ${waiter.count}${errText ? ` (stderr: ${errText.trim()})` : ''}`,
        ));
      }
    }
  })();

  async function waitForLines(count, waitMs = 4000) {
    if (stdoutLines.length >= count) return stdoutLines.slice(0, count);
    if (stdoutDone) {
      const errText = await Promise.race([readErr, delay(200).then(() => '')]);
      throw new Error(
        `Client stdout ended with ${stdoutLines.length} lines; expected ${count}${errText ? ` (stderr: ${errText.trim()})` : ''}`,
      );
    }
    return new Promise((resolve, reject) => {
      const waiter = { count, resolve, reject, timer: null };
      waiter.timer = setTimeout(() => {
        const idx = lineWaiters.indexOf(waiter);
        if (idx !== -1) lineWaiters.splice(idx, 1);
        reject(new Error(`Timed out waiting for ${count} client stdout lines; saw ${stdoutLines.length}`));
      }, waitMs);
      lineWaiters.push(waiter);
      lineWaiters.sort((a, b) => a.count - b.count);
    });
  }

  async function done() {
    const [[code, signal], stderr] = await Promise.all([closed, readErr, readOut]);
    assert.equal(signal, null, `Client terminated by signal ${signal}`);
    return { code, signal, lines: stdoutLines, stderr };
  }

  return { waitForLines, done };
}

function parseClientListenLines(lines, expectedCount) {
  assert.equal(
    lines.length,
    expectedCount + 2,
    `Expected discover + ack + ${expectedCount} notification(s) (--count includes ACK), got ${lines.length}: ${JSON.stringify(lines)}`,
  );
  const parsed = lines.map(line => JSON.parse(line));
  const [discover, ack, ...events] = parsed;
  assert.equal(discover.jsonrpc, undefined, 'Expected unwrapped DiscoverResult on line 1');
  validate('DiscoverResult', discover);
  assert.equal(discover.resultType, 'complete');
  assert.deepEqual(discover.capabilities?.extensions?.[TASK_EXTENSION], {});

  assert.equal(ack.method, 'notifications/subscriptions/acknowledged');
  validate('SubscriptionsAcknowledgedNotification', ack);
  const subId = ack.params?._meta?.[SUBSCRIPTION_ID_KEY];
  assert.ok(typeof subId === 'number' || typeof subId === 'string', `Expected subscriptionId on ACK, got ${JSON.stringify(subId)}`);
  for (const event of events) {
    assert.equal(event.jsonrpc, '2.0');
    assert.equal('id' in event, false, 'Graceful result must not be printed as a notification');
    assert.strictEqual(event.params?._meta?.[SUBSCRIPTION_ID_KEY], subId);
  }
  return { discover, ack, subId, events };
}

for (const sse of [false, true]) {
  test(`task notifications deliver initial and terminal transitions (completed, isError, failed, cancelled) in ${sse ? '--sse' : 'JSON'} mode`, OPTIONS, async t => {
    const { url } = await startShipHttpServer(t, ['--conformance', '--http', '0', ...(sse ? ['--sse'] : [])]);
    const rpc = createRpcClient(url);

    const disc = await rpc('server/discover');
    assert.equal(disc.status, 200);
    validate('DiscoverResultResponse', disc.reply);
    assert.deepEqual(disc.reply.result.capabilities?.extensions?.[TASK_EXTENSION], {});

    // 1. Numeric subscription ID: working -> completed with subset/dedup ACK.
    const slowCreate = await rpc('tools/call', { name: 'slow_compute', arguments: { seconds: 1, label: 'ship-done' } });
    assert.equal(slowCreate.status, 200);
    assert.equal(slowCreate.reply.result.resultType, 'task');
    const slowId = slowCreate.reply.result.taskId;

    const slowFilter = { taskIds: [slowId, 'unknown-task', slowId] };
    const slowStream = await openListenStream(t, url, { id: 10, notifications: slowFilter });
    const slowAck = assertAckNotification(await slowStream.nextFrame(), 10, slowFilter);
    assert.deepEqual(slowAck, { taskIds: [slowId] });

    const slowInitial = assertTaskNotification(await slowStream.nextFrame(), 10, new Set([slowId]));
    assert.equal(slowInitial.taskId, slowId);
    assert.equal(slowInitial.status, 'working');

    const slowDone = assertTaskNotification(await slowStream.nextFrame(4000), 10, new Set([slowId]));
    assert.equal(slowDone.taskId, slowId);
    assert.equal(slowDone.status, 'completed');
    assert.equal(slowDone.result.isError, false);
    assert.deepEqual(slowDone.result.content, [{ type: 'text', text: 'ship-done' }]);

    const slowGet = await rpc('tasks/get', { taskId: slowId });
    assert.equal(slowGet.status, 200);
    assert.deepEqual(detailedTaskOf(slowDone), detailedTaskOf(slowGet.reply.result));

    await slowStream.expectNoFrame(250);
    slowStream.close();

    // 2. String subscription ID: failing_job (completed with isError: true), protocol_error_job (failed), and cancelled task.
    const [toolErrCreate, protoErrCreate, cancelCreate] = await Promise.all([
      rpc('tools/call', { name: 'failing_job', arguments: {} }),
      rpc('tools/call', { name: 'protocol_error_job', arguments: {} }),
      rpc('tools/call', { name: 'slow_compute', arguments: { seconds: 10, label: 'never-finishes' } }),
    ]);
    const toolErrId = toolErrCreate.reply.result.taskId;
    const protoErrId = protoErrCreate.reply.result.taskId;
    const cancelId = cancelCreate.reply.result.taskId;
    const tracked = new Set([toolErrId, protoErrId, cancelId]);

    const multiFilter = { taskIds: [toolErrId, protoErrId, cancelId, 'missing-id'] };
    const multiStream = await openListenStream(t, url, { id: 'sub-terminal', notifications: multiFilter });
    const multiAck = assertAckNotification(await multiStream.nextFrame(), 'sub-terminal', multiFilter);
    assert.deepEqual(new Set(multiAck.taskIds), tracked);
    assert.equal(multiAck.taskIds.length, 3);

    const initialByTask = new Map();
    for (let i = 0; i < 3; i++) {
      const p = assertTaskNotification(await multiStream.nextFrame(), 'sub-terminal', tracked);
      assert.equal(initialByTask.has(p.taskId), false, `Duplicate initial snapshot for ${p.taskId}`);
      assert.equal(p.status, 'working');
      initialByTask.set(p.taskId, p);
    }
    assert.deepEqual(new Set(initialByTask.keys()), tracked);

    const cancelReply = await rpc('tasks/cancel', { taskId: cancelId });
    assert.equal(cancelReply.status, 200);
    assert.deepEqual(cancelReply.reply.result, { resultType: 'complete' });

    const terminalByTask = new Map();
    while (terminalByTask.size < 3) {
      const p = assertTaskNotification(await multiStream.nextFrame(4000), 'sub-terminal', tracked);
      assert.equal(terminalByTask.has(p.taskId), false, `Unexpected extra snapshot for ${p.taskId}: ${JSON.stringify(p)}`);
      terminalByTask.set(p.taskId, p);
    }

    const toolErrDone = terminalByTask.get(toolErrId);
    assert.equal(toolErrDone.status, 'completed');
    assert.equal(toolErrDone.result.isError, true);
    assert.deepEqual(toolErrDone.result.content, [{ type: 'text', text: 'Job rejected' }]);

    const protoErrDone = terminalByTask.get(protoErrId);
    assert.equal(protoErrDone.status, 'failed');
    assert.equal(protoErrDone.error.code, -32603);
    assert.ok(protoErrDone.error.message.length > 0);

    const cancelledDone = terminalByTask.get(cancelId);
    assert.equal(cancelledDone.status, 'cancelled');

    // Second cancel on already-cancelled task is a no-op and must not emit a duplicate snapshot.
    assert.deepEqual((await rpc('tasks/cancel', { taskId: cancelId })).reply.result, { resultType: 'complete' });
    await multiStream.expectNoFrame(250);

    for (const [taskId, notifTask] of terminalByTask.entries()) {
      const got = await rpc('tasks/get', { taskId });
      assert.equal(got.status, 200);
      assert.deepEqual(detailedTaskOf(notifTask), detailedTaskOf(got.reply.result));
    }
    multiStream.close();
  });
}

test('already-terminal tasks emit immediate current state after ACK and unknown-only subscriptions omit taskIds', OPTIONS, async t => {
  const { url } = await startShipHttpServer(t, ['--conformance', '--http', '0']);
  const rpc = createRpcClient(url);

  const [doneCreate, failCreate, cancelCreate] = await Promise.all([
    rpc('tools/call', { name: 'slow_compute', arguments: { seconds: 0, label: 'already-complete' } }),
    rpc('tools/call', { name: 'protocol_error_job', arguments: {} }),
    rpc('tools/call', { name: 'slow_compute', arguments: { seconds: 10, label: 'already-cancelled' } }),
  ]);
  const doneId = doneCreate.reply.result.taskId;
  const failId = failCreate.reply.result.taskId;
  const cancelId = cancelCreate.reply.result.taskId;

  await rpc('tasks/cancel', { taskId: cancelId });
  const [doneGet, failGet, cancelGet] = await Promise.all([
    waitForTaskStatus(rpc, doneId, 'completed'),
    waitForTaskStatus(rpc, failId, 'failed'),
    waitForTaskStatus(rpc, cancelId, 'cancelled'),
  ]);

  const filter = { taskIds: [doneId, 'unknown-a', failId, cancelId, doneId, 'unknown-b'] };
  const stream = await openListenStream(t, url, { id: 'sub-already-terminal', notifications: filter });
  const ack = assertAckNotification(await stream.nextFrame(), 'sub-already-terminal', filter);
  const expectedIds = new Set([doneId, failId, cancelId]);
  assert.deepEqual(new Set(ack.taskIds), expectedIds);
  assert.equal(ack.taskIds.length, 3);

  const seen = new Map();
  for (let i = 0; i < 3; i++) {
    const params = assertTaskNotification(await stream.nextFrame(2000), 'sub-already-terminal', expectedIds);
    assert.equal(seen.has(params.taskId), false, `Duplicate initial snapshot for ${params.taskId}`);
    seen.set(params.taskId, params);
  }
  assert.deepEqual(detailedTaskOf(seen.get(doneId)), detailedTaskOf(doneGet));
  assert.deepEqual(detailedTaskOf(seen.get(failId)), detailedTaskOf(failGet));
  assert.deepEqual(detailedTaskOf(seen.get(cancelId)), detailedTaskOf(cancelGet));
  await stream.expectNoFrame(250);
  stream.close();

  // Unknown-only and empty taskIds filters omit taskIds in ACK and emit no task notifications.
  for (const [subId, notifications] of [[21, { taskIds: ['ghost-1', 'ghost-2'] }], ['empty-ids', { taskIds: [] }]]) {
    const emptyStream = await openListenStream(t, url, { id: subId, notifications });
    const emptyAck = assertAckNotification(await emptyStream.nextFrame(), subId, notifications);
    assert.deepEqual(emptyAck, {});
    await emptyStream.expectNoFrame(250);
    emptyStream.close();
  }
});

test('input_required partial updates, atomic rejection, no-op updates, completion, and cancellation emit accurate snapshots', OPTIONS, async t => {
  const { url } = await startShipHttpServer(t, ['--conformance', '--http', '0']);
  const rpc = createRpcClient(url);

  const multiCreate = await rpc('tools/call', { name: 'multi_input', arguments: {} });
  assert.equal(multiCreate.status, 200);
  const multiId = multiCreate.reply.result.taskId;
  const multiSet = new Set([multiId]);

  const stream = await openListenStream(t, url, { id: 30, notifications: { taskIds: [multiId] } });
  const ack = assertAckNotification(await stream.nextFrame(), 30, { taskIds: [multiId] });
  assert.deepEqual(ack, { taskIds: [multiId] });

  const initial = assertTaskNotification(await stream.nextFrame(), 30, multiSet);
  assert.equal(initial.status, 'input_required');
  assert.deepEqual(Object.keys(initial.inputRequests).sort(), ['first', 'second']);
  assert.deepEqual(detailedTaskOf(initial), detailedTaskOf((await rpc('tasks/get', { taskId: multiId })).reply.result));

  // Rejected atomic batch must leave task unchanged and emit no notification.
  const firstAnswer = { action: 'accept', content: { confirm: true, name: 'Ada' } };
  const badUpdate = await rpc('tasks/update', {
    taskId: multiId,
    inputResponses: { first: firstAnswer, second: { action: 'accept', content: { confirm: 1 } } },
  });
  assert.equal(badUpdate.status, 400);
  assert.equal(badUpdate.reply.error.code, -32602);
  await stream.expectNoFrame(200);

  // Partial update resolves "first" while keeping "second" pending.
  const partialRes = await rpc('tasks/update', {
    taskId: multiId,
    inputResponses: { first: firstAnswer },
  });
  assert.equal(partialRes.status, 200);
  assert.deepEqual(partialRes.reply.result, { resultType: 'complete' });

  const afterPartial = assertTaskNotification(await stream.nextFrame(), 30, multiSet);
  assert.equal(afterPartial.status, 'input_required');
  assert.deepEqual(Object.keys(afterPartial.inputRequests), ['second']);
  assert.deepEqual(detailedTaskOf(afterPartial), detailedTaskOf((await rpc('tasks/get', { taskId: multiId })).reply.result));

  // Re-sending an already-satisfied key or unknown key is a no-op and emits no duplicate snapshot.
  const noopRes = await rpc('tasks/update', {
    taskId: multiId,
    inputResponses: { first: firstAnswer, unknown_key: { action: 'decline' } },
  });
  assert.equal(noopRes.status, 200);
  assert.deepEqual(noopRes.reply.result, { resultType: 'complete' });
  await stream.expectNoFrame(200);

  // Completing the remaining input transitions input_required -> working -> completed.
  const secondAnswer = { action: 'accept', content: { confirm: false } };
  const finalRes = await rpc('tasks/update', {
    taskId: multiId,
    inputResponses: { second: secondAnswer },
  });
  assert.equal(finalRes.status, 200);
  assert.deepEqual(finalRes.reply.result, { resultType: 'complete' });

  const workingSnap = assertTaskNotification(await stream.nextFrame(), 30, multiSet);
  assert.equal(workingSnap.status, 'working');

  const doneSnap = assertTaskNotification(await stream.nextFrame(3000), 30, multiSet);
  assert.equal(doneSnap.status, 'completed');
  assert.equal(doneSnap.result.isError, false);
  const parsedAnswers = JSON.parse(doneSnap.result.content[0].text);
  assert.deepEqual(parsedAnswers.first, firstAnswer);
  assert.deepEqual(parsedAnswers.second, secondAnswer);
  assert.deepEqual(detailedTaskOf(doneSnap), detailedTaskOf((await rpc('tasks/get', { taskId: multiId })).reply.result));
  stream.close();

  // Cancelling a task while in input_required clears inputRequests on the cancelled snapshot.
  const delCreate = await rpc('tools/call', { name: 'confirm_delete', arguments: { filename: 'draft.txt' } });
  const delId = delCreate.reply.result.taskId;
  const delStream = await openListenStream(t, url, { id: 'sub-cancel-input', notifications: { taskIds: [delId] } });
  assertAckNotification(await delStream.nextFrame(), 'sub-cancel-input', { taskIds: [delId] });
  const delInitial = assertTaskNotification(await delStream.nextFrame(), 'sub-cancel-input', new Set([delId]));
  assert.equal(delInitial.status, 'input_required');
  assert.deepEqual(Object.keys(delInitial.inputRequests), ['approval']);

  assert.deepEqual((await rpc('tasks/cancel', { taskId: delId })).reply.result, { resultType: 'complete' });
  const delCancelled = assertTaskNotification(await delStream.nextFrame(), 'sub-cancel-input', new Set([delId]));
  assert.equal(delCancelled.status, 'cancelled');
  assert.deepEqual(detailedTaskOf(delCancelled), detailedTaskOf((await rpc('tasks/get', { taskId: delId })).reply.result));
  delStream.close();
});

test('subscriptions/listen enforces tasks capability (-32021) and validates taskIds schema (-32602)', OPTIONS, async t => {
  const { url } = await startShipHttpServer(t, ['--conformance', '--http', '0']);
  const rpc = createRpcClient(url);

  const created = await rpc('tools/call', { name: 'confirm_delete', arguments: { filename: 'cap-check.txt' } });
  const taskId = created.reply.result.taskId;

  const missingCapCases = [
    ['empty capabilities', {}, { taskIds: [taskId] }],
    ['empty extensions', { extensions: {} }, { taskIds: [taskId] }],
    ['legacy tasks capability only', { tasks: {} }, { taskIds: [taskId] }],
    ['mixed filter with taskIds', {}, { toolsListChanged: true, taskIds: [taskId] }],
  ];
  let reqId = 100;
  for (const [label, caps, notifications] of missingCapCases) {
    const id = ++reqId;
    const res = await sendListenRaw(url, { id, notifications, caps });
    assert.equal(res.status, 400, label);
    assert.equal(mediaType(res.headers['content-type']), 'application/json', label);
    assertMissingTasksCapError(JSON.parse(res.body), id);
  }

  // Non-task subscriptions must still succeed without declaring the tasks extension.
  const nonTaskStream = await openListenStream(t, url, {
    id: ++reqId,
    notifications: { toolsListChanged: true },
    caps: {},
  });
  const nonTaskAck = assertAckNotification(await nonTaskStream.nextFrame(), reqId, { toolsListChanged: true });
  assert.deepEqual(nonTaskAck, { toolsListChanged: true });
  nonTaskStream.close();

  // Malformed taskIds must return -32602 before streaming, even when capability is declared.
  for (const badTaskIds of [null, 'not-an-array', 42, [123], [null], [{}]]) {
    const id = ++reqId;
    const res = await sendListenRaw(url, {
      id,
      notifications: { taskIds: badTaskIds },
      caps: taskCaps,
      validateRequest: false,
    });
    assert.equal(res.status, 400, JSON.stringify(badTaskIds));
    assert.equal(mediaType(res.headers['content-type']), 'application/json', JSON.stringify(badTaskIds));
    const reply = JSON.parse(res.body);
    assert.strictEqual(reply.id, id);
    validate('JSONRPCErrorResponse', reply);
    validate('InvalidParamsError', reply.error);
    assert.equal(reply.error.code, -32602);
  }
});

test('mixed filters correlate task, catalog, and resource events with strict ID typing and zero cross-task or event leaks', OPTIONS, async t => {
  const { url } = await startShipHttpServer(t, ['--conformance', '--http', '0']);
  const rpc = createRpcClient(url);

  const [watchedCreate, otherCreate, unwatchedCreate] = await Promise.all([
    rpc('tools/call', { name: 'confirm_delete', arguments: { filename: 'watched.txt' } }),
    rpc('tools/call', { name: 'multi_input', arguments: {} }),
    rpc('tools/call', { name: 'slow_compute', arguments: { seconds: 0, label: 'unwatched' } }),
  ]);
  const watchedId = watchedCreate.reply.result.taskId;
  const otherId = otherCreate.reply.result.taskId;
  const unwatchedId = unwatchedCreate.reply.result.taskId;

  const filterA = {
    taskIds: [watchedId, 'unknown-mixed'],
    toolsListChanged: true,
    resourceSubscriptions: [COUNTER_URI, 'test://static-text'],
  };
  const filterB = { taskIds: [otherId] };

  // Use numeric 77 vs string "77" concurrently to verify strict correlation typing.
  const streamA = await openListenStream(t, url, { id: 77, notifications: filterA });
  const streamB = await openListenStream(t, url, { id: '77', notifications: filterB });

  const ackA = assertAckNotification(await streamA.nextFrame(), 77, filterA);
  assert.deepEqual(ackA, {
    taskIds: [watchedId],
    toolsListChanged: true,
    resourceSubscriptions: [COUNTER_URI],
  });
  const initA = assertTaskNotification(await streamA.nextFrame(), 77, new Set([watchedId]));
  assert.equal(initA.status, 'input_required');

  const ackB = assertAckNotification(await streamB.nextFrame(), '77', filterB);
  assert.deepEqual(ackB, { taskIds: [otherId] });
  const initB = assertTaskNotification(await streamB.nextFrame(), '77', new Set([otherId]));
  assert.equal(initB.status, 'input_required');

  // Ensure unwatched task finishes; neither stream should see it.
  await waitForTaskStatus(rpc, unwatchedId, 'completed');

  // Calling greet with log/progress metadata must deliver only resources/updated on stream A, never logs or progress.
  const greetRes = await rpc('tools/call', { name: 'greet', arguments: { name: 'Ada' } }, {
    extraMeta: { [LOG_LEVEL_KEY]: 'info', progressToken: 'greet-prog' },
  });
  assert.equal(greetRes.status, 200);
  const resUpdated = await streamA.nextFrame();
  validate('ResourceUpdatedNotification', resUpdated);
  assert.equal(resUpdated.params.uri, COUNTER_URI);
  assert.strictEqual(resUpdated.params._meta[SUBSCRIPTION_ID_KEY], 77);

  // Trigger catalog change -> stream A receives tools/list_changed, stream B does not.
  assert.equal((await rpc('tools/call', { name: 'test_trigger_tool_change', arguments: {} })).status, 200);
  const toolChanged = await streamA.nextFrame();
  validate('ToolListChangedNotification', toolChanged);
  assert.strictEqual(toolChanged.params._meta[SUBSCRIPTION_ID_KEY], 77);

  // Mutate otherId -> stream B gets both transitions; stream A must NOT leak them.
  assert.equal((await rpc('tasks/update', {
    taskId: otherId,
    inputResponses: { first: { action: 'accept', content: { confirm: true } } },
  })).status, 200);
  const bPartial = assertTaskNotification(await streamB.nextFrame(), '77', new Set([otherId]));
  assert.equal(bPartial.status, 'input_required');
  assert.deepEqual(Object.keys(bPartial.inputRequests), ['second']);

  assert.equal((await rpc('tasks/cancel', { taskId: otherId })).status, 200);
  const bCancelled = assertTaskNotification(await streamB.nextFrame(), '77', new Set([otherId]));
  assert.equal(bCancelled.status, 'cancelled');

  // Now cancel watchedId -> stream A's very next frame must be watchedId cancelled (proving no leaks from otherId/unwatchedId).
  assert.equal((await rpc('tasks/cancel', { taskId: watchedId })).status, 200);
  const aCancelled = assertTaskNotification(await streamA.nextFrame(), 77, new Set([watchedId]));
  assert.equal(aCancelled.status, 'cancelled');

  await Promise.all([streamA.expectNoFrame(250), streamB.expectNoFrame(250)]);
  streamA.close();
  streamB.close();
});

test('auth isolates taskIds subscriptions across principals without leaking task existence or updates', OPTIONS, async t => {
  const { url } = await startShipHttpServer(t, ['--conformance', '--auth', ISSUER, '--http', '0'], {
    MCP_ACCESS_TOKEN: WRITER_TOKEN,
    MCP_READ_TOKEN: READER_TOKEN,
  });
  const rpc = createRpcClient(url, { defaultToken: WRITER_TOKEN });

  // Unauthenticated listen must fail with 401 before subscription dispatch.
  const unauth = await sendListenRaw(url, { id: 1, notifications: { taskIds: ['any'] } });
  assert.equal(unauth.status, 401);

  const [writerInputCreate, writerDoneCreate] = await Promise.all([
    rpc('tools/call', { name: 'multi_input', arguments: {} }),
    rpc('tools/call', { name: 'slow_compute', arguments: { seconds: 0, label: 'writer-secret' } }),
  ]);
  const writerInputId = writerInputCreate.reply.result.taskId;
  const writerDoneId = writerDoneCreate.reply.result.taskId;
  await waitForTaskStatus(rpc, writerDoneId, 'completed', { token: WRITER_TOKEN });

  // Reader requesting writer's task IDs gets an empty ACK indistinguishable from unknown IDs.
  const readerOnlyFilter = { taskIds: [writerInputId, writerDoneId, 'unknown-task'] };
  const readerOnly = await openListenStream(t, url, { id: 201, notifications: readerOnlyFilter, token: READER_TOKEN });
  assert.deepEqual(assertAckNotification(await readerOnly.nextFrame(), 201, readerOnlyFilter), {});

  // Reader with a mixed sentinel filter gets toolsListChanged acknowledged, but taskIds omitted.
  const readerMixedFilter = { taskIds: [writerInputId, writerDoneId], toolsListChanged: true };
  const readerMixed = await openListenStream(t, url, { id: 'reader-mixed', notifications: readerMixedFilter, token: READER_TOKEN });
  assert.deepEqual(assertAckNotification(await readerMixed.nextFrame(), 'reader-mixed', readerMixedFilter), {
    toolsListChanged: true,
  });

  // Owner (writer) gets writerInputId acknowledged and receives initial + subsequent transitions.
  const writerFilter = { taskIds: [writerInputId, 'unknown-task'] };
  const writerStream = await openListenStream(t, url, { id: 'writer-sub', notifications: writerFilter, token: WRITER_TOKEN });
  assert.deepEqual(assertAckNotification(await writerStream.nextFrame(), 'writer-sub', writerFilter), {
    taskIds: [writerInputId],
  });
  const writerInit = assertTaskNotification(await writerStream.nextFrame(), 'writer-sub', new Set([writerInputId]));
  assert.equal(writerInit.status, 'input_required');

  // Writer mutates and cancels its task, then triggers a public catalog sentinel event.
  assert.equal((await rpc('tasks/update', {
    taskId: writerInputId,
    inputResponses: { first: { action: 'accept', content: { confirm: true } } },
  })).status, 200);
  assert.equal((await rpc('tasks/cancel', { taskId: writerInputId })).status, 200);
  assert.equal((await rpc('tools/call', { name: 'test_trigger_tool_change', arguments: {} })).status, 200);

  const writerPartial = assertTaskNotification(await writerStream.nextFrame(), 'writer-sub', new Set([writerInputId]));
  assert.equal(writerPartial.status, 'input_required');
  assert.deepEqual(Object.keys(writerPartial.inputRequests), ['second']);
  const writerCancelled = assertTaskNotification(await writerStream.nextFrame(), 'writer-sub', new Set([writerInputId]));
  assert.equal(writerCancelled.status, 'cancelled');

  // Reader's mixed stream must observe tools/list_changed as its first post-ACK event (zero task leaks).
  const sentinel = await readerMixed.nextFrame();
  validate('ToolListChangedNotification', sentinel);
  assert.strictEqual(sentinel.params._meta[SUBSCRIPTION_ID_KEY], 'reader-mixed');

  await Promise.all([readerOnly.expectNoFrame(250), readerMixed.expectNoFrame(200), writerStream.expectNoFrame(200)]);
  readerOnly.close();
  readerMixed.close();
  writerStream.close();
});

test('a failed persistent write cannot change the polled task or publish to its subscribers', OPTIONS, async t => {
  const root = await mkdtemp(join(tmpdir(), 'ship-task-write-'));
  const dir = join(root, 'tasks');
  const { url } = await startShipHttpServer(t, ['--task-store', dir, '--http', '0'])
    // Register cleanup after the server's shutdown hook, even if startup fails.
    .finally(() => t.after(() => rm(root, { recursive: true, force: true })));
  const rpc = createRpcClient(url);
  const { taskId } = (await rpc('tools/call', { name: 'multi_input' })).reply.result;
  const before = (await rpc('tasks/get', { taskId })).reply.result;
  const notifications = { taskIds: [taskId] };
  const stream = await openListenStream(t, url, { id: 'store', notifications });
  assertAckNotification(await stream.nextFrame(), 'store', notifications);
  assert.deepEqual(detailedTaskOf((await stream.nextFrame()).params), detailedTaskOf(before));

  // Make the parent disappear while the process still owns the lock. This works even as root.
  const moved = join(root, 'offline');
  await rename(dir, moved);
  const update = { taskId, inputResponses: { first: { action: 'decline' } } };
  for (const [method, params] of [
    ['tools/call', { name: 'multi_input' }],
    ['tasks/update', update],
    ['tasks/cancel', { taskId }],
  ]) {
    const failure = await rpc(method, params);
    assert.equal(failure.status, 500);
    assert.equal(failure.reply.error.code, -32603);
    assert.deepEqual((await rpc('tasks/get', { taskId })).reply.result, before);
  }
  await rename(moved, dir);
  assert.equal((await rpc('tasks/update', update)).status, 200);
  const partial = assertTaskNotification(await stream.nextFrame(), 'store', new Set([taskId]));
  assert.deepEqual(Object.keys(partial.inputRequests), ['second']);
  assert.equal((await rpc('tasks/cancel', { taskId })).status, 200);
  const cancelled = assertTaskNotification(await stream.nextFrame(), 'store', new Set([taskId]));
  assert.equal(cancelled.status, 'cancelled');
  stream.close();
});

test('native CLIENT --listen with taskIds auto-opts-in, counts the ACK toward --count, and works across JSON, --sse, and --auth', OPTIONS, async t => {
  // 1. Default JSON greeter: already-terminal (--count 2), live input->working->completed (--count 4), partial update (--count 3).
  const { url } = await startShipHttpServer(t, ['--conformance', '--http', '0']);
  const rpc = createRpcClient(url);

  const doneId = (await rpc('tools/call', { name: 'slow_compute', arguments: { seconds: 0, label: 'cli-terminal' } })).reply.result.taskId;
  const doneGet = await waitForTaskStatus(rpc, doneId, 'completed');

  const terminalCli = spawnNativeClient(t, [
    '--timeout-ms', '5000',
    '--listen', JSON.stringify({ taskIds: [doneId, 'unknown-cli'] }),
    '--count', '2',
    '--http', url,
  ]);
  const terminalRes = await terminalCli.done();
  assert.equal(terminalRes.code, 0, terminalRes.stderr);
  assert.equal(terminalRes.stderr, '');
  const terminalParsed = parseClientListenLines(terminalRes.lines, 1);
  assert.deepEqual(terminalParsed.ack.params.notifications, { taskIds: [doneId] });
  const terminalTask = assertTaskNotification(terminalParsed.events[0], terminalParsed.subId, new Set([doneId]));
  assert.equal(terminalTask.status, 'completed');
  assert.deepEqual(detailedTaskOf(terminalTask), detailedTaskOf(doneGet));

  // Live confirm_delete lifecycle: input_required -> working -> completed (--count 4 includes ACK).
  const delId = (await rpc('tools/call', { name: 'confirm_delete', arguments: { filename: 'cli.txt' } })).reply.result.taskId;
  const liveCli = spawnNativeClient(t, [
    '--timeout-ms', '5000',
    '--listen', JSON.stringify({ taskIds: [delId] }),
    '--count', '4',
    '--http', url,
  ]);
  await liveCli.waitForLines(3); // discover + ack + initial input_required
  assert.equal((await rpc('tasks/update', {
    taskId: delId,
    inputResponses: { approval: { action: 'accept', content: { confirm: true } } },
  })).status, 200);
  const liveRes = await liveCli.done();
  assert.equal(liveRes.code, 0, liveRes.stderr);
  assert.equal(liveRes.stderr, '');
  const liveParsed = parseClientListenLines(liveRes.lines, 3);
  assert.deepEqual(liveParsed.ack.params.notifications, { taskIds: [delId] });
  const liveTasks = liveParsed.events.map(e => assertTaskNotification(e, liveParsed.subId, new Set([delId])));
  assert.deepEqual(liveTasks.map(task => task.status), ['input_required', 'working', 'completed']);
  assert.deepEqual(Object.keys(liveTasks[0].inputRequests), ['approval']);
  assert.equal(liveTasks[2].result.isError, false);
  assert.deepEqual(detailedTaskOf(liveTasks[2]), detailedTaskOf((await rpc('tasks/get', { taskId: delId })).reply.result));

  // Partial update on multi_input (--count 3: initial input_required + updated input_required).
  const multiId = (await rpc('tools/call', { name: 'multi_input', arguments: {} })).reply.result.taskId;
  const partialCli = spawnNativeClient(t, [
    '--timeout-ms', '5000',
    '--listen', JSON.stringify({ taskIds: [multiId] }),
    '--count', '3',
    '--http', url,
  ]);
  await partialCli.waitForLines(3); // discover + ack + initial input_required
  assert.equal((await rpc('tasks/update', {
    taskId: multiId,
    inputResponses: { first: { action: 'accept', content: { confirm: true } } },
  })).status, 200);
  const partialRes = await partialCli.done();
  assert.equal(partialRes.code, 0, partialRes.stderr);
  assert.equal(partialRes.stderr, '');
  const partialParsed = parseClientListenLines(partialRes.lines, 2);
  const partialTasks = partialParsed.events.map(e => assertTaskNotification(e, partialParsed.subId, new Set([multiId])));
  assert.deepEqual(partialTasks.map(task => task.status), ['input_required', 'input_required']);
  assert.deepEqual(Object.keys(partialTasks[0].inputRequests).sort(), ['first', 'second']);
  assert.deepEqual(Object.keys(partialTasks[1].inputRequests), ['second']);

  // 2. --sse greeter + mixed filter on native CLI (--count 3: task snapshot + tools/list_changed).
  const { url: sseUrl } = await startShipHttpServer(t, ['--conformance', '--http', '0', '--sse']);
  const sseRpc = createRpcClient(sseUrl);
  const sseTaskId = (await sseRpc('tools/call', { name: 'slow_compute', arguments: { seconds: 0, label: 'cli-sse' } })).reply.result.taskId;
  await waitForTaskStatus(sseRpc, sseTaskId, 'completed');

  const mixedCli = spawnNativeClient(t, [
    '--timeout-ms', '5000',
    '--listen', JSON.stringify({ taskIds: [sseTaskId], toolsListChanged: true }),
    '--count', '3',
    '--http', sseUrl,
  ]);
  await mixedCli.waitForLines(3); // discover + ack + initial completed task
  assert.equal((await sseRpc('tools/call', { name: 'test_trigger_tool_change', arguments: {} })).status, 200);
  const mixedRes = await mixedCli.done();
  assert.equal(mixedRes.code, 0, mixedRes.stderr);
  assert.equal(mixedRes.stderr, '');
  const mixedParsed = parseClientListenLines(mixedRes.lines, 2);
  assert.deepEqual(mixedParsed.ack.params.notifications, { taskIds: [sseTaskId], toolsListChanged: true });
  const mixedTask = assertTaskNotification(mixedParsed.events[0], mixedParsed.subId, new Set([sseTaskId]));
  assert.equal(mixedTask.status, 'completed');
  assert.deepEqual(mixedTask.result.content, [{ type: 'text', text: 'cli-sse' }]);
  validate('ToolListChangedNotification', mixedParsed.events[1]);

  // 3. --auth greeter + --bearer-env on native CLI (owner receives task; other principal does not).
  const { url: authUrl } = await startShipHttpServer(t, ['--conformance', '--auth', ISSUER, '--http', '0'], {
    MCP_ACCESS_TOKEN: WRITER_TOKEN,
    MCP_READ_TOKEN: READER_TOKEN,
  });
  const authRpc = createRpcClient(authUrl, { defaultToken: WRITER_TOKEN });
  const authTaskId = (await authRpc('tools/call', { name: 'slow_compute', arguments: { seconds: 0, label: 'cli-auth' } })).reply.result.taskId;
  await waitForTaskStatus(authRpc, authTaskId, 'completed', { token: WRITER_TOKEN });

  const writerCli = spawnNativeClient(t, [
    '--timeout-ms', '5000',
    '--bearer-env', 'TEST_TASK_TOKEN',
    '--listen', JSON.stringify({ taskIds: [authTaskId] }),
    '--count', '2',
    '--http', authUrl,
  ], { env: { TEST_TASK_TOKEN: WRITER_TOKEN } });
  const writerRes = await writerCli.done();
  assert.equal(writerRes.code, 0, writerRes.stderr);
  assert.equal(writerRes.stderr, '');
  const writerParsed = parseClientListenLines(writerRes.lines, 1);
  assert.deepEqual(writerParsed.ack.params.notifications, { taskIds: [authTaskId] });
  const writerTask = assertTaskNotification(writerParsed.events[0], writerParsed.subId, new Set([authTaskId]));
  assert.equal(writerTask.status, 'completed');
  assert.deepEqual(writerTask.result.content, [{ type: 'text', text: 'cli-auth' }]);

  const readerCli = spawnNativeClient(t, [
    '--timeout-ms', '5000',
    '--bearer-env', 'TEST_TASK_TOKEN',
    '--listen', JSON.stringify({ taskIds: [authTaskId], toolsListChanged: true }),
    '--count', '2',
    '--http', authUrl,
  ], { env: { TEST_TASK_TOKEN: READER_TOKEN } });
  await readerCli.waitForLines(2); // discover + ack (omitting authTaskId)
  assert.equal((await authRpc('tools/call', { name: 'test_trigger_tool_change', arguments: {} })).status, 200);
  const readerRes = await readerCli.done();
  assert.equal(readerRes.code, 0, readerRes.stderr);
  assert.equal(readerRes.stderr, '');
  const readerParsed = parseClientListenLines(readerRes.lines, 1);
  assert.deepEqual(readerParsed.ack.params.notifications, { toolsListChanged: true });
  validate('ToolListChangedNotification', readerParsed.events[0]);

  // 4. Malformed taskIds CLI arguments fail cleanly before hanging.
  for (const badFilter of ['{"taskIds":"bad"}', '{"taskIds":[42]}']) {
    const badCli = spawnNativeClient(t, ['--timeout-ms', '3000', '--listen', badFilter, '--count', '1', '--http', url]);
    const badRes = await badCli.done();
    assert.notEqual(badRes.code, 0, `Expected rejection for --listen ${badFilter}`);
    assert.equal(badRes.lines.length, 0);
    assert.ok(badRes.stderr.trim().length > 0);
  }
});
