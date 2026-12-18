import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { text } from 'node:stream/consumers';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { validate, version } from './harness.mjs';
import { runClient } from './http-harness.mjs';
import { TASK_EXTENSION, validateTask } from './task-harness.mjs';
import { startOfficialHttpServer } from './fixtures/official-http-server.mjs';
import {
  createOfficialTaskServer,
  createOfficialTaskStore,
  officialTaskServerInfo,
} from './fixtures/task-official.mjs';

const fixturePath = fileURLToPath(new URL('./fixtures/task-official.mjs', import.meta.url));
const stdioTarget = [process.execPath, fixturePath];
const testOpts = { timeout: 20_000 };

function parseRawResults(stdout) {
  assert.ok(stdout.endsWith('\n'), `Expected newline-terminated JSON lines on stdout, got: ${JSON.stringify(stdout)}`);
  return stdout
    .slice(0, -1)
    .split('\n')
    .map(line => {
      const value = JSON.parse(line);
      assert.equal(value.jsonrpc, undefined, 'Expected raw MCP result, not JSON-RPC envelope');
      return value;
    });
}

function assertDiscover(disc) {
  validate('DiscoverResult', disc);
  assert.equal(disc.resultType, 'complete');
  assert.deepEqual(disc._meta?.['io.modelcontextprotocol/serverInfo'], officialTaskServerInfo);
  assert.deepEqual(disc.capabilities?.extensions?.[TASK_EXTENSION], {});
}

async function runInteractive(t, args, respond, timeout = 10_000) {
  const proc = spawn(process.env.CLIENT, args, { stdio: ['pipe', 'pipe', 'pipe'], timeout });
  proc.stdin.on('error', () => {});
  t.after(() => proc.kill('SIGKILL'));
  const prompts = [];
  const diagnostics = [];
  const rawStderr = [];

  const readErr = (async () => {
    for await (const line of createInterface({ input: proc.stderr })) {
      rawStderr.push(line);
      let msg;
      try {
        msg = JSON.parse(line);
      } catch {}
      if (
        msg &&
        typeof msg === 'object' &&
        !Array.isArray(msg) &&
        typeof msg.key === 'string' &&
        typeof msg.method === 'string'
      ) {
        prompts.push(msg);
        const reply = respond?.(msg, prompts.length - 1);
        if (reply === null) proc.stdin.end();
        else if (typeof reply === 'string') proc.stdin.write(reply + '\n');
        else if (reply !== undefined) proc.stdin.write(JSON.stringify(reply) + '\n');
      } else if (line) {
        diagnostics.push(line);
      }
    }
  })();

  const [[code, signal], stdout] = await Promise.all([
    once(proc, 'close'),
    text(proc.stdout),
    readErr,
  ]);
  assert.equal(signal, null, `Client terminated by signal ${signal}`);
  return { code, stdout, stderr: rawStderr.join('\n'), prompts, diagnostics };
}

async function waitForStoreStatus(store, taskId, expectedStatus, timeoutMs = 2000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (store.tasks.get(taskId)?.status === expectedStatus) return;
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  const actual = store.tasks.get(taskId)?.status;
  assert.equal(
    actual,
    expectedStatus,
    `Timed out after ${timeoutMs}ms waiting for task ${taskId} to reach ${expectedStatus} (last status: ${actual})`,
  );
}

for (const responseMode of ['json', 'sse']) {
  test(`native client --task verbs interoperate with official TS server 2.5.0 over HTTP (${responseMode})`, testOpts, async t => {
    const store = createOfficialTaskStore({ pollIntervalMs: 60 });
    t.after(() => store.close());
    const srv = await startOfficialHttpServer({
      responseMode,
      factory: () => createOfficialTaskServer(store),
    });
    t.after(() => srv.close());
    const target = ['--http', srv.url];

    // 1. --task call on delayed completion tool
    {
      const seenBefore = srv.seen.length;
      const reqsBefore = store.requests.length;
      const r = await runClient(t, [
        '--timeout-ms', '5000',
        '--task', 'call', 'slow_greet', JSON.stringify({ name: 'Ada', delayMs: 120 }),
        ...target,
      ]);
      assert.equal(r.code, 0, `slow_greet failed (${r.code}): ${r.stderr}`);
      assert.equal(r.stderr, '');
      const lines = parseRawResults(r.stdout);
      assert.equal(lines.length, 3, `Expected discover + create + final get, got ${lines.length}`);
      const [disc, created, finalTask] = lines;
      assertDiscover(disc);
      validateTask('CreateTaskResult', created);
      validateTask('GetTaskResult', finalTask);
      assert.equal(created.resultType, 'task');
      assert.equal(finalTask.resultType, 'complete');
      assert.equal(finalTask.taskId, created.taskId);
      assert.equal(finalTask.status, 'completed');
      assert.deepEqual(finalTask.result.content, [{ type: 'text', text: 'Hello, Ada!' }]);

      const newReqs = store.requests.slice(reqsBefore);
      assert.ok(newReqs.some(req => req.method === 'tools/call' && req.name === 'slow_greet' && req.hasTasksCap));
      assert.ok(newReqs.some(req => req.method === 'tasks/get' && req.taskId === created.taskId && req.hasTasksCap));

      const taskGets = srv.seen.slice(seenBefore).filter(entry => entry.headers['mcp-method'] === 'tasks/get');
      assert.ok(taskGets.length >= 1, 'Expected at least one HTTP tasks/get');
      for (const entry of taskGets) {
        assert.equal(entry.status, 200);
        assert.equal(entry.headers['mcp-protocol-version'], version);
        assert.equal(entry.headers['mcp-name'], created.taskId);
      }
    }

    // 2. --inputs --task call on mid-task elicitation tool
    {
      const reqsBefore = store.requests.length;
      const r = await runInteractive(
        t,
        [
          '--timeout-ms', '5000',
          '--inputs',
          '--task', 'call', 'ask_name', JSON.stringify({ prefix: 'Welcome', delayMs: 60 }),
          ...target,
        ],
        prompt => {
          assert.equal(prompt.key, 'user_name');
          assert.equal(prompt.method, 'elicitation/create');
          assert.equal(prompt.params?.mode, 'form');
          return { action: 'accept', content: { name: 'Grace' } };
        },
      );
      assert.equal(r.code, 0, `ask_name failed (${r.code}): ${r.stderr}`);
      assert.deepEqual(r.diagnostics, []);
      assert.equal(r.prompts.length, 1, 'Expected exactly one elicitation prompt (no duplicate prompts)');
      const lines = parseRawResults(r.stdout);
      assert.equal(lines.length, 3);
      const [disc, created, finalTask] = lines;
      assertDiscover(disc);
      validateTask('CreateTaskResult', created);
      validateTask('GetTaskResult', finalTask);
      assert.equal(finalTask.taskId, created.taskId);
      assert.equal(finalTask.status, 'completed');
      assert.deepEqual(finalTask.result.content, [{ type: 'text', text: 'Welcome, Grace!' }]);

      const newReqs = store.requests.slice(reqsBefore);
      const updates = newReqs.filter(req => req.method === 'tasks/update' && req.taskId === created.taskId);
      assert.equal(updates.length, 1, 'Expected exactly one tasks/update');
      assert.equal(updates[0].hasTasksCap, true);
      assert.deepEqual(updates[0].inputResponses, {
        user_name: { action: 'accept', content: { name: 'Grace' } },
      });
      assert.equal(updates[0].droppedInputResponseKeys, undefined);
    }

    // 3. --task call on input_required tool WITHOUT --inputs errors and leaves task running
    {
      const reqsBefore = store.requests.length;
      const r = await runClient(t, [
        '--timeout-ms', '5000',
        '--task', 'call', 'ask_name', JSON.stringify({ prefix: 'NoHandler', delayMs: 50 }),
        ...target,
      ]);
      assert.notEqual(r.code, 0, 'Expected non-zero exit when input_required has no handler');
      assert.ok(r.stderr.trim().length > 0, 'Expected diagnostic on stderr');
      const lines = parseRawResults(r.stdout);
      assert.ok(lines.length >= 2, `Expected at least discover + create on stdout, got ${lines.length}`);
      const [disc, created] = lines;
      assertDiscover(disc);
      validateTask('CreateTaskResult', created);

      const newReqs = store.requests.slice(reqsBefore);
      assert.equal(
        newReqs.some(req => req.method === 'tasks/cancel' && req.taskId === created.taskId),
        false,
        'Client must leave input_required task running rather than cancelling it',
      );
      assert.equal(store.tasks.get(created.taskId)?.status, 'input_required');
    }

    // 4. --task call on protocol-error failing tool
    {
      const r = await runClient(t, [
        '--timeout-ms', '5000',
        '--task', 'call', 'fail_task', JSON.stringify({ code: -32099, message: 'Quota exceeded', delayMs: 60 }),
        ...target,
      ]);
      assert.equal(r.code, 1, `Expected exit 1 on failed task, got ${r.code}: ${r.stderr}`);
      assert.match(r.stderr, /Task failed: MCP error -32099: Quota exceeded/);
      const lines = parseRawResults(r.stdout);
      assert.equal(lines.length, 3);
      const [disc, created, finalTask] = lines;
      assertDiscover(disc);
      validateTask('CreateTaskResult', created);
      validateTask('GetTaskResult', finalTask);
      assert.equal(finalTask.taskId, created.taskId);
      assert.equal(finalTask.status, 'failed');
      assert.deepEqual(finalTask.error, { code: -32099, message: 'Quota exceeded' });
    }

    // 5. --task start + --task get + --task cancel (no trailing poll) + --task wait on cancelled task
    {
      const started = await runClient(t, [
        '--timeout-ms', '5000',
        '--task', 'start', 'long_job', JSON.stringify({ label: 'cancel-me' }),
        ...target,
      ]);
      assert.equal(started.code, 0, `start failed: ${started.stderr}`);
      assert.equal(started.stderr, '');
      const [discStart, created] = parseRawResults(started.stdout);
      assertDiscover(discStart);
      validateTask('CreateTaskResult', created);
      assert.equal(created.status, 'working');

      const got = await runClient(t, ['--timeout-ms', '5000', '--task', 'get', created.taskId, ...target]);
      assert.equal(got.code, 0, `get failed: ${got.stderr}`);
      const [discGet, snap] = parseRawResults(got.stdout);
      assertDiscover(discGet);
      validateTask('GetTaskResult', snap);
      assert.equal(snap.taskId, created.taskId);
      assert.equal(snap.status, 'working');

      const reqsBeforeCancel = store.requests.length;
      const cancelled = await runClient(t, ['--timeout-ms', '5000', '--task', 'cancel', created.taskId, ...target]);
      assert.equal(cancelled.code, 0, `cancel failed: ${cancelled.stderr}`);
      assert.equal(cancelled.stderr, '');
      const [discCancel, cancelAck] = parseRawResults(cancelled.stdout);
      assertDiscover(discCancel);
      validateTask('CancelTaskResult', cancelAck);
      assert.equal(cancelAck.resultType, 'complete');

      const cancelReqs = store.requests.slice(reqsBeforeCancel);
      assert.deepEqual(
        cancelReqs.map(req => req.method),
        ['tasks/cancel'],
        'cancel must send only tasks/cancel and not poll tasks/get afterwards',
      );
      assert.equal(cancelReqs[0].taskId, created.taskId);
      assert.equal(cancelReqs[0].hasTasksCap, true);
      assert.equal(store.tasks.get(created.taskId)?.status, 'cancelled');

      const waited = await runClient(t, ['--timeout-ms', '5000', '--task', 'wait', created.taskId, ...target]);
      assert.equal(waited.code, 1, `Expected exit 1 on cancelled wait, got ${waited.code}: ${waited.stderr}`);
      assert.match(waited.stderr, /Task was cancelled/);
      const [discWait, terminal] = parseRawResults(waited.stdout);
      assertDiscover(discWait);
      validateTask('GetTaskResult', terminal);
      assert.equal(terminal.taskId, created.taskId);
      assert.equal(terminal.status, 'cancelled');
    }

    // 6. Manual --task start + --task update + --task wait
    {
      const started = await runClient(t, [
        '--timeout-ms', '5000',
        '--task', 'start', 'ask_name', JSON.stringify({ prefix: 'Manual', delayMs: 20 }),
        ...target,
      ]);
      assert.equal(started.code, 0, `start ask_name failed: ${started.stderr}`);
      const [, created] = parseRawResults(started.stdout);
      validateTask('CreateTaskResult', created);

      // Deterministically wait until task transitions to input_required before manual update.
      await waitForStoreStatus(store, created.taskId, 'input_required');
      assert.equal(store.tasks.get(created.taskId)?.status, 'input_required');

      const updated = await runClient(t, [
        '--timeout-ms', '5000',
        '--task', 'update', created.taskId,
        JSON.stringify({ user_name: { action: 'accept', content: { name: 'Linus' } } }),
        ...target,
      ]);
      assert.equal(updated.code, 0, `update failed: ${updated.stderr}`);
      assert.equal(updated.stderr, '');
      const [discUpd, updAck] = parseRawResults(updated.stdout);
      assertDiscover(discUpd);
      validateTask('UpdateTaskResult', updAck);
      assert.equal(updAck.resultType, 'complete');

      const waited = await runClient(t, ['--timeout-ms', '5000', '--task', 'wait', created.taskId, ...target]);
      assert.equal(waited.code, 0, `wait failed: ${waited.stderr}`);
      assert.equal(waited.stderr, '');
      const [discWait, done] = parseRawResults(waited.stdout);
      assertDiscover(discWait);
      validateTask('GetTaskResult', done);
      assert.equal(done.status, 'completed');
      assert.deepEqual(done.result.content, [{ type: 'text', text: 'Manual, Linus!' }]);
    }

    // 7. --task call on immediate non-task tool returns synchronous CallToolResult
    {
      const r = await runClient(t, [
        '--timeout-ms', '5000',
        '--task', 'call', 'echo_immediate', JSON.stringify({ text: 'instant' }),
        ...target,
      ]);
      assert.equal(r.code, 0, `echo_immediate failed: ${r.stderr}`);
      assert.equal(r.stderr, '');
      const lines = parseRawResults(r.stdout);
      assert.equal(lines.length, 2, 'Immediate non-task result should produce discover + CallToolResult only');
      const [disc, callRes] = lines;
      assertDiscover(disc);
      validate('CallToolResult', callRes);
      assert.equal(callRes.resultType, 'complete');
      assert.deepEqual(callRes.content, [{ type: 'text', text: 'instant' }]);
    }

    // 8. Plain --call omits io.modelcontextprotocol/tasks capability and official server returns -32021 (HTTP 400)
    {
      const seenBefore = srv.seen.length;
      const reqsBefore = store.requests.length;
      const r = await runClient(t, [
        '--timeout-ms', '5000',
        '--call', 'slow_greet', JSON.stringify({ name: 'NoCap' }),
        ...target,
      ]);
      assert.notEqual(r.code, 0, 'Plain --call against task-only tool must fail with -32021');
      assert.match(r.stderr, /-32021/, `Expected -32021 in stderr, got: ${r.stderr}`);
      const callReq = store.requests.slice(reqsBefore).find(req => req.method === 'tools/call' && req.name === 'slow_greet');
      assert.ok(callReq, 'Expected server to receive plain tools/call');
      assert.equal(callReq.hasTasksCap, false, 'Plain --call must NOT declare io.modelcontextprotocol/tasks');
      const httpCall = srv.seen.slice(seenBefore).find(entry => entry.headers['mcp-method'] === 'tools/call');
      assert.ok(httpCall);
      // In json mode, PerRequestHTTPServerTransport answers -32021 with HTTP 400;
      // in eager sse mode, headers are already flushed as HTTP 200 text/event-stream before async middleware runs.
      assert.equal(httpCall.status, responseMode === 'sse' ? 200 : 400);
    }
  });
}

test('native client --task call interoperates with official TS server 2.5.0 over stdio', testOpts, async t => {
  // 1. Delayed completion over stdio
  {
    const r = await runClient(t, [
      '--timeout-ms', '5000',
      '--task', 'call', 'slow_greet', JSON.stringify({ name: 'StdioAda', delayMs: 100 }),
      ...stdioTarget,
    ]);
    assert.equal(r.code, 0, `stdio slow_greet failed: ${r.stderr}`);
    assert.equal(r.stderr, '');
    const lines = parseRawResults(r.stdout);
    assert.equal(lines.length, 3);
    const [disc, created, finalTask] = lines;
    assertDiscover(disc);
    validateTask('CreateTaskResult', created);
    validateTask('GetTaskResult', finalTask);
    assert.equal(finalTask.taskId, created.taskId);
    assert.equal(finalTask.status, 'completed');
    assert.deepEqual(finalTask.result.content, [{ type: 'text', text: 'Hello, StdioAda!' }]);
  }

  // 2. Mid-task elicitation over stdio
  {
    const r = await runInteractive(
      t,
      [
        '--timeout-ms', '5000',
        '--inputs',
        '--task', 'call', 'ask_name', JSON.stringify({ prefix: 'Stdio', delayMs: 50 }),
        ...stdioTarget,
      ],
      prompt => {
        assert.equal(prompt.key, 'user_name');
        assert.equal(prompt.method, 'elicitation/create');
        return { action: 'accept', content: { name: 'Hopper' } };
      },
    );
    assert.equal(r.code, 0, `stdio ask_name failed: ${r.stderr}`);
    assert.deepEqual(r.diagnostics, []);
    assert.equal(r.prompts.length, 1);
    const [disc, created, finalTask] = parseRawResults(r.stdout);
    assertDiscover(disc);
    validateTask('CreateTaskResult', created);
    validateTask('GetTaskResult', finalTask);
    assert.equal(finalTask.status, 'completed');
    assert.deepEqual(finalTask.result.content, [{ type: 'text', text: 'Stdio, Hopper!' }]);
  }

  // 3. Protocol error failure over stdio
  {
    const r = await runClient(t, [
      '--timeout-ms', '5000',
      '--task', 'call', 'fail_task', JSON.stringify({ code: -32603, message: 'Stdio failure', delayMs: 50 }),
      ...stdioTarget,
    ]);
    assert.equal(r.code, 1, `Expected exit 1, got ${r.code}: ${r.stderr}`);
    assert.match(r.stderr, /Task failed: MCP error -32603: Stdio failure/);
    const [disc, created, finalTask] = parseRawResults(r.stdout);
    assertDiscover(disc);
    validateTask('CreateTaskResult', created);
    validateTask('GetTaskResult', finalTask);
    assert.equal(finalTask.status, 'failed');
    assert.deepEqual(finalTask.error, { code: -32603, message: 'Stdio failure' });
  }

  // 4. Immediate non-task result over stdio
  {
    const r = await runClient(t, [
      '--timeout-ms', '5000',
      '--task', 'call', 'echo_immediate', JSON.stringify({ text: 'stdio-instant' }),
      ...stdioTarget,
    ]);
    assert.equal(r.code, 0, `stdio echo_immediate failed: ${r.stderr}`);
    assert.equal(r.stderr, '');
    const lines = parseRawResults(r.stdout);
    assert.equal(lines.length, 2);
    assertDiscover(lines[0]);
    validate('CallToolResult', lines[1]);
    assert.deepEqual(lines[1].content, [{ type: 'text', text: 'stdio-instant' }]);
  }
});
