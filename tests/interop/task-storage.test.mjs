import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdir, mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { createRpcClient, validateTask } from './task-harness.mjs';
import { runClient } from './http-harness.mjs';

const startupTimeoutMs = 5000;
const pollTimeoutMs = 10000;

const jobTools = [
  'slow_compute',
  'failing_job',
  'protocol_error_job',
  'confirm_delete',
  'multi_input',
  'test_tool_with_task',
];

function mergedEnv(env) {
  if (!env) return undefined;
  const merged = { ...process.env, ...env };
  for (const key in env) {
    if (env[key] === undefined) delete merged[key];
  }
  return merged;
}

async function listFiles(dir) {
  const entries = await readdir(dir, { withFileTypes: true });
  const files = [];
  for (const entry of entries) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      files.push(...(await listFiles(full)));
    } else if (entry.isFile()) {
      files.push(full);
    }
  }
  return files.sort();
}

async function listJsonFiles(dir) {
  return (await listFiles(dir)).filter(file => file.endsWith('.json'));
}

async function assertNoSecretsInStore(dir, secrets) {
  const files = await listFiles(dir);
  assert.ok(files.length > 0, `Expected persisted files in ${dir}`);
  const forbidden = [];
  for (const secret of secrets) {
    forbidden.push(secret);
    forbidden.push(Buffer.from(secret, 'utf8').toString('base64'));
  }
  for (const file of files) {
    const raw = await readFile(file);
    const text = raw.toString('utf8');
    const lower = text.toLowerCase();
    for (const needle of forbidden) {
      assert.equal(text.includes(needle), false, `Persisted file ${file} leaked credential material`);
      assert.equal(raw.includes(Buffer.from(needle, 'utf8')), false, `Persisted file ${file} leaked raw credential bytes`);
    }
    assert.equal(lower.includes('bearer '), false, `Persisted file ${file} leaked Bearer credential header`);
  }
}

async function createEnv(t) {
  const root = await mkdtemp(join(tmpdir(), 'ship-task-store-'));
  const children = new Set();

  async function terminate(child, signal = 'SIGTERM') {
    if (child.exited) return child.closed;
    child.proc.kill(signal);
    if (signal === 'SIGKILL') return child.closed;
    const killer = setTimeout(() => {
      if (!child.exited) child.proc.kill('SIGKILL');
    }, 1000);
    killer.unref?.();
    try {
      return await child.closed;
    } finally {
      clearTimeout(killer);
    }
  }

  t.after(async () => {
    await Promise.all([...children].map(child => terminate(child, 'SIGTERM')));
    await rm(root, { recursive: true, force: true });
  });

  function spawnServer(args, env) {
    const envObj = mergedEnv(env);
    const proc = spawn(process.env.SERVER, args, {
      stdio: ['ignore', 'pipe', 'pipe'],
      ...(envObj ? { env: envObj } : {}),
    });
    const child = { proc, exited: false, stderr: '' };
    proc.stderr.setEncoding('utf8');
    proc.stderr.on('data', chunk => { child.stderr += chunk; });
    child.closed = once(proc, 'close').then(([code, signal]) => {
      child.exited = true;
      children.delete(child);
      return { code, signal };
    });
    children.add(child);
    return child;
  }

  async function startServer(args, { env, sse = false } = {}) {
    const child = spawnServer(args, env);
    try {
      const url = await new Promise((resolve, reject) => {
        let buffer = '';
        let settled = false;
        const finish = fn => value => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          child.proc.stdout.off('data', onData);
          fn(value);
        };
        const done = finish(resolve);
        const fail = finish(reject);
        const timer = setTimeout(() => {
          fail(new Error(`HTTP server did not advertise a URL within ${startupTimeoutMs}ms: ${child.stderr.trim()}`));
        }, startupTimeoutMs);
        const onData = chunk => {
          buffer += chunk;
          const nl = buffer.indexOf('\n');
          if (nl !== -1) done(buffer.slice(0, nl).replace(/\r$/, ''));
        };
        child.proc.stdout.setEncoding('utf8');
        child.proc.stdout.on('data', onData);
        child.closed.then(({ code, signal }) => {
          fail(new Error(`HTTP server exited before startup (code=${code}, signal=${signal}): ${child.stderr.trim()}`));
        });
      });
      assert.match(url, /^http:\/\/127\.0\.0\.1:[1-9]\d*\/mcp$/);
      child.proc.stdout.resume();

      const rpc = createRpcClient(url, { expectSse: sse });
      return {
        url,
        rpc: async (...args) => (await rpc(...args)).reply,
        stderr: () => child.stderr,
        async sigkill() {
          const exit = await terminate(child, 'SIGKILL');
          assert.equal(exit.signal, 'SIGKILL', `Expected SIGKILL exit, got code=${exit.code} signal=${exit.signal}`);
          return exit;
        },
        stop: () => terminate(child, 'SIGTERM'),
      };
    } catch (err) {
      await terminate(child, 'SIGKILL');
      throw err;
    }
  }

  async function expectStartupFailure(args, { env } = {}) {
    const child = spawnServer(args, env);
    let stdout = '';
    try {
      const outcome = await new Promise((resolve, reject) => {
        let settled = false;
        const finish = fn => value => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          child.proc.stdout.off('data', onData);
          fn(value);
        };
        const done = finish(resolve);
        const fail = finish(reject);
        const timer = setTimeout(() => {
          fail(new Error(`Server did not exit within ${startupTimeoutMs}ms for ${JSON.stringify(args)}`));
        }, startupTimeoutMs);
        const onData = chunk => {
          stdout += chunk;
          const nl = stdout.indexOf('\n');
          if (nl !== -1) done({ kind: 'started', line: stdout.slice(0, nl).replace(/\r$/, '') });
        };
        child.proc.stdout.setEncoding('utf8');
        child.proc.stdout.on('data', onData);
        child.closed.then(exit => done({ kind: 'exit', ...exit }));
      });
      if (outcome.kind === 'started') {
        await terminate(child, 'SIGKILL');
        assert.fail(`Expected startup failure for ${JSON.stringify(args)}, but server advertised ${outcome.line}`);
      }
      assert.equal(outcome.signal, null, `Expected clean non-zero exit, got signal ${outcome.signal}`);
      assert.notEqual(outcome.code, 0, `Expected non-zero exit code for ${JSON.stringify(args)}`);
      assert.equal(stdout, '', `Expected no stdout URL on startup failure, got ${JSON.stringify(stdout)}`);
      assert.ok(child.stderr.trim().length > 0, `Expected diagnostic stderr for ${JSON.stringify(args)}`);
      return { code: outcome.code, stderr: child.stderr };
    } catch (err) {
      await terminate(child, 'SIGKILL');
      throw err;
    }
  }

  return { root, startServer, expectStartupFailure };
}

async function waitForTask(server, taskId, predicate, { timeoutMs = pollTimeoutMs, token } = {}) {
  const deadline = Date.now() + timeoutMs;
  let last;
  while (true) {
    const reply = await server.rpc('tasks/get', { taskId }, { token });
    assert.equal(reply.error, undefined, `Unexpected tasks/get error: ${JSON.stringify(reply)}`);
    last = reply.result;
    if (predicate(last)) return last;
    const remaining = deadline - Date.now();
    if (remaining <= 0) {
      assert.fail(`Timed out waiting for task ${taskId}; last snapshot: ${JSON.stringify(last)}`);
    }
    const interval = Math.min(Math.max(25, Math.min(last.pollIntervalMs ?? 100, 100)), remaining);
    await delay(interval);
  }
}

function parseAnswersResult(task) {
  assert.equal(task.status, 'completed');
  assert.equal(task.result.resultType, 'complete');
  assert.equal(task.result.isError, false);
  assert.equal(task.result.content.length, 1);
  assert.equal(task.result.content[0].type, 'text');
  return JSON.parse(task.result.content[0].text);
}

test('task-store enables Jobs.tools without conformance, recovers working jobs with labels across SIGKILL, and preserves completed results', { timeout: 20000 }, async t => {
  const env = await createEnv(t);
  const args = ['--task-store', env.root, '--http', '0'];

  const first = await env.startServer(args);
  const initialJsonCount = (await listJsonFiles(env.root)).length;
  const discovered = await first.rpc('server/discover');
  assert.ok(discovered.result.capabilities.extensions?.['io.modelcontextprotocol/tasks']);

  const listed = (await first.rpc('tools/list')).result.tools.map(tool => tool.name);
  for (const name of jobTools) {
    assert.ok(listed.includes(name), `Expected ${name} in tools/list without --conformance, got ${JSON.stringify(listed)}`);
  }

  const fastCreated = (await first.rpc('tools/call', {
    name: 'slow_compute',
    arguments: { seconds: 0, label: 'already-complete' },
  })).result;
  assert.equal(fastCreated.resultType, 'task');
  const fastBeforeKill = await waitForTask(first, fastCreated.taskId, snap => snap.status === 'completed');
  assert.deepEqual(fastBeforeKill.result.content, [{ type: 'text', text: 'already-complete' }]);

  const alphaCreated = (await first.rpc('tools/call', {
    name: 'slow_compute',
    arguments: { seconds: 2, label: 'alpha-label-survives' },
  })).result;
  const betaCreated = (await first.rpc('tools/call', {
    name: 'slow_compute',
    arguments: { seconds: 2, label: 'beta-label-survives' },
  })).result;
  assert.equal(alphaCreated.status, 'working');
  assert.equal(betaCreated.status, 'working');
  assert.notEqual(alphaCreated.taskId, betaCreated.taskId);

  const alphaBeforeKill = (await first.rpc('tasks/get', { taskId: alphaCreated.taskId })).result;
  const betaBeforeKill = (await first.rpc('tasks/get', { taskId: betaCreated.taskId })).result;
  assert.equal(alphaBeforeKill.status, 'working');
  assert.equal(betaBeforeKill.status, 'working');

  await first.sigkill();
  assert.equal((await listJsonFiles(env.root)).length, initialJsonCount + 3);

  const second = await env.startServer(args);
  const fastAfterRestart = (await second.rpc('tasks/get', { taskId: fastCreated.taskId })).result;
  assert.equal(fastAfterRestart.status, 'completed');
  assert.equal(fastAfterRestart.createdAt, fastBeforeKill.createdAt);
  assert.equal(fastAfterRestart.result.isError, false);
  assert.deepEqual(fastAfterRestart.result.content, [{ type: 'text', text: 'already-complete' }]);

  const [alphaDone, betaDone] = await Promise.all([
    waitForTask(second, alphaCreated.taskId, snap => snap.status !== 'working'),
    waitForTask(second, betaCreated.taskId, snap => snap.status !== 'working'),
  ]);
  for (const [task, expectedLabel, createdAt] of [
    [alphaDone, 'alpha-label-survives', alphaCreated.createdAt],
    [betaDone, 'beta-label-survives', betaCreated.createdAt],
  ]) {
    assert.equal(task.status, 'completed');
    assert.equal(task.createdAt, createdAt);
    assert.equal(task.result.resultType, 'complete');
    assert.equal(task.result.isError, false);
    assert.deepEqual(task.result.content, [{ type: 'text', text: expectedLabel }]);
  }

  const postCreated = (await second.rpc('tools/call', {
    name: 'slow_compute',
    arguments: { seconds: 0, label: 'post-restart' },
  })).result;
  assert.ok(![fastCreated.taskId, alphaCreated.taskId, betaCreated.taskId].includes(postCreated.taskId));
  const postDone = await waitForTask(second, postCreated.taskId, snap => snap.status === 'completed');
  assert.deepEqual(postDone.result.content, [{ type: 'text', text: 'post-restart' }]);

  await second.sigkill();
  assert.equal((await listJsonFiles(env.root)).length, initialJsonCount + 4);

  const third = await env.startServer(args);
  for (const [taskId, expectedLabel] of [
    [fastCreated.taskId, 'already-complete'],
    [alphaCreated.taskId, 'alpha-label-survives'],
    [betaCreated.taskId, 'beta-label-survives'],
    [postCreated.taskId, 'post-restart'],
  ]) {
    const snap = (await third.rpc('tasks/get', { taskId })).result;
    assert.equal(snap.status, 'completed');
    assert.equal(snap.result.isError, false);
    assert.deepEqual(snap.result.content, [{ type: 'text', text: expectedLabel }]);
  }
  await third.stop();
});

test('a result that outgrows the snapshot limit becomes a recoverable failure', { timeout: 10000 }, async t => {
  const env = await createEnv(t);
  const args = ['--task-store', env.root, '--http', '0'];
  const first = await env.startServer(args);
  const { taskId } = (await first.rpc('tools/call', { name: 'multi_input' })).result;
  // The answers fit. Serializing them as JSON inside the final text block doubles the escaping.
  const update = await first.rpc('tasks/update', { taskId, inputResponses: {
    first: { action: 'accept', content: { confirm: true, name: '"'.repeat(280000) } },
    second: { action: 'decline' },
  } });
  assert.equal(update.result.resultType, 'complete');
  const failed = await waitForTask(first, taskId, task => task.status === 'failed', { timeoutMs: 5000 });
  assert.equal(failed.error.code, -32603);
  await first.sigkill();
  const second = await env.startServer(args);
  assert.deepEqual((await second.rpc('tasks/get', { taskId })).result, failed);
});

test('failed, tool-error, and cancelled task outcomes survive SIGKILL and keep terminal status after restart', { timeout: 20000 }, async t => {
  const env = await createEnv(t);
  const args = ['--task-store', env.root, '--http', '0'];
  const approval = { action: 'accept', content: { confirm: true } };

  const first = await env.startServer(args);

  const cancelWorking = (await first.rpc('tools/call', {
    name: 'slow_compute',
    arguments: { seconds: 30, label: 'should-stay-cancelled' },
  })).result;
  const cancelInput = (await first.rpc('tools/call', { name: 'multi_input' })).result;
  assert.deepEqual((await first.rpc('tasks/cancel', { taskId: cancelWorking.taskId })).result, { resultType: 'complete' });
  assert.deepEqual((await first.rpc('tasks/cancel', { taskId: cancelInput.taskId })).result, { resultType: 'complete' });
  assert.equal((await first.rpc('tasks/get', { taskId: cancelWorking.taskId })).result.status, 'cancelled');
  assert.equal((await first.rpc('tasks/get', { taskId: cancelInput.taskId })).result.status, 'cancelled');

  const protoJob = (await first.rpc('tools/call', { name: 'protocol_error_job' })).result;
  const toolErrorJob = (await first.rpc('tools/call', { name: 'failing_job' })).result;
  assert.equal(protoJob.status, 'working');
  assert.equal(toolErrorJob.status, 'working');

  await first.sigkill();

  const second = await env.startServer(args);
  for (const taskId of [cancelWorking.taskId, cancelInput.taskId]) {
    const cancelled = (await second.rpc('tasks/get', { taskId })).result;
    assert.equal(cancelled.status, 'cancelled');
    assert.equal(cancelled.inputRequests, undefined);
    assert.equal(cancelled.result, undefined);
  }
  const updateCancelled = await second.rpc('tasks/update', {
    taskId: cancelInput.taskId,
    inputResponses: { first: approval },
  });
  assert.equal(updateCancelled.error.code, -32602);

  const [protoDone, toolErrorDone] = await Promise.all([
    waitForTask(second, protoJob.taskId, snap => snap.status !== 'working'),
    waitForTask(second, toolErrorJob.taskId, snap => snap.status !== 'working'),
  ]);
  assert.equal(protoDone.status, 'failed');
  assert.equal(protoDone.error?.code, -32603);
  assert.equal(typeof protoDone.error?.message, 'string');
  assert.equal(protoDone.result, undefined);

  assert.equal(toolErrorDone.status, 'completed');
  assert.equal(toolErrorDone.result.isError, true);
  assert.deepEqual(toolErrorDone.result.content, [{ type: 'text', text: 'Job rejected' }]);

  await second.sigkill();

  const third = await env.startServer(args);
  for (const taskId of [cancelWorking.taskId, cancelInput.taskId]) {
    const cancelled = (await third.rpc('tasks/get', { taskId })).result;
    assert.equal(cancelled.status, 'cancelled');
    assert.equal(cancelled.result, undefined);
  }

  const protoAfter = (await third.rpc('tasks/get', { taskId: protoJob.taskId })).result;
  assert.equal(protoAfter.status, 'failed');
  assert.equal(protoAfter.error?.code, -32603);
  assert.equal(protoAfter.result, undefined);

  const toolErrorAfter = (await third.rpc('tasks/get', { taskId: toolErrorJob.taskId })).result;
  assert.equal(toolErrorAfter.status, 'completed');
  assert.equal(toolErrorAfter.result.isError, true);
  assert.deepEqual(toolErrorAfter.result.content, [{ type: 'text', text: 'Job rejected' }]);

  await third.rpc('tasks/cancel', { taskId: protoJob.taskId });
  await third.rpc('tasks/cancel', { taskId: toolErrorJob.taskId });
  assert.equal((await third.rpc('tasks/get', { taskId: protoJob.taskId })).result.status, 'failed');
  assert.equal((await third.rpc('tasks/get', { taskId: toolErrorJob.taskId })).result.status, 'completed');
  await third.stop();
});

test('a second writer waits for the directory lock and sees changes made while it waited', { timeout: 10000 }, async t => {
  const env = await createEnv(t);
  const args = ['--task-store', env.root, '--http', '0'];
  const first = await env.startServer(args);
  const waiting = env.startServer(args);
  assert.equal(await Promise.race([waiting, delay(200, 'locked')]), 'locked');
  const { taskId } = (await first.rpc('tools/call', { name: 'multi_input' })).result;
  await first.sigkill();
  const second = await waiting;
  assert.equal((await second.rpc('tasks/get', { taskId })).result.status, 'input_required');
});

test('partial multi_input survives SIGKILL and resumes with earlier answers intact', { timeout: 15000 }, async t => {
  const env = await createEnv(t);
  const args = ['--task-store', env.root, '--http', '0'];
  const firstAnswer = { action: 'accept', content: { confirm: true, name: 'Ada' } };
  const secondAnswer = { action: 'accept', content: { confirm: false, name: 'Grace' } };

  const first = await env.startServer(args);
  const created = (await first.rpc('tools/call', { name: 'multi_input' })).result;
  assert.equal(created.status, 'input_required');

  const initial = (await first.rpc('tasks/get', { taskId: created.taskId })).result;
  assert.deepEqual(Object.keys(initial.inputRequests).sort(), ['first', 'second']);

  const firstUpdate = await first.rpc('tasks/update', {
    taskId: created.taskId,
    inputResponses: { first: firstAnswer },
  });
  assert.deepEqual(firstUpdate.result, { resultType: 'complete' });

  const partialBeforeKill = (await first.rpc('tasks/get', { taskId: created.taskId })).result;
  assert.equal(partialBeforeKill.status, 'input_required');
  assert.deepEqual(Object.keys(partialBeforeKill.inputRequests), ['second']);

  await first.sigkill();

  const second = await env.startServer(args);
  const partialAfterRestart = (await second.rpc('tasks/get', { taskId: created.taskId })).result;
  assert.equal(partialAfterRestart.status, 'input_required');
  assert.equal(partialAfterRestart.createdAt, created.createdAt);
  assert.deepEqual(Object.keys(partialAfterRestart.inputRequests), ['second']);
  assert.equal(partialAfterRestart.inputRequests.second.method, 'elicitation/create');

  const listener = await runClient(t, ['--listen', JSON.stringify({ taskIds: [created.taskId] }),
    '--count', '2', '--http', second.url]);
  assert.equal(listener.code, 0, listener.stderr);
  const [, ack, snapshot] = listener.stdout.trim().split('\n').map(line => JSON.parse(line));
  assert.deepEqual(ack.params.notifications.taskIds, [created.taskId]);
  validateTask('TaskStatusNotification', snapshot);
  const { _meta, ...detail } = snapshot.params;
  assert.deepEqual({ resultType: 'complete', ...detail }, partialAfterRestart);

  const badSecond = await second.rpc('tasks/update', {
    taskId: created.taskId,
    inputResponses: { second: { action: 'accept', content: { confirm: 'not-a-boolean' } } },
  });
  assert.equal(badSecond.error.code, -32602);
  assert.deepEqual(Object.keys((await second.rpc('tasks/get', { taskId: created.taskId })).result.inputRequests), ['second']);

  const secondUpdate = await second.rpc('tasks/update', {
    taskId: created.taskId,
    inputResponses: { second: secondAnswer },
  });
  assert.deepEqual(secondUpdate.result, { resultType: 'complete' });

  const completed = await waitForTask(second, created.taskId, snap => snap.status !== 'working');
  assert.equal(completed.inputRequests, undefined);
  assert.deepEqual(parseAnswersResult(completed), { first: firstAnswer, second: secondAnswer });

  await second.sigkill();

  const third = await env.startServer(args);
  const completedAfterRestart = (await third.rpc('tasks/get', { taskId: created.taskId })).result;
  assert.deepEqual(parseAnswersResult(completedAfterRestart), { first: firstAnswer, second: secondAnswer });
  await third.stop();
});

test('task-store combines with --conformance and --sse across SIGKILL and restart', { timeout: 20000 }, async t => {
  const env = await createEnv(t);
  const args = ['--conformance', '--task-store', env.root, '--http', '0', '--sse'];
  const firstAnswer = { action: 'accept', content: { confirm: true, name: 'SSE-1' } };
  const secondAnswer = { action: 'accept', content: { confirm: true, name: 'SSE-2' } };

  const first = await env.startServer(args, { sse: true });
  const listed = (await first.rpc('tools/list')).result.tools.map(tool => tool.name);
  assert.ok(listed.includes('test_trigger_tool_change'), 'Expected conformance tools with --conformance');
  assert.ok(listed.includes('slow_compute'), 'Expected Jobs.tools with --conformance --task-store');
  assert.ok(listed.includes('multi_input'), 'Expected Jobs.tools with --conformance --task-store');

  const work = (await first.rpc('tools/call', {
    name: 'slow_compute',
    arguments: { seconds: 2, label: 'conformance-sse-label' },
  })).result;
  const input = (await first.rpc('tools/call', { name: 'multi_input' })).result;
  assert.deepEqual(
    (await first.rpc('tasks/update', { taskId: input.taskId, inputResponses: { first: firstAnswer } })).result,
    { resultType: 'complete' },
  );
  assert.equal((await first.rpc('tasks/get', { taskId: work.taskId })).result.status, 'working');
  assert.deepEqual(Object.keys((await first.rpc('tasks/get', { taskId: input.taskId })).result.inputRequests), ['second']);

  await first.sigkill();

  const second = await env.startServer(args, { sse: true });
  const workDone = await waitForTask(second, work.taskId, snap => snap.status !== 'working');
  assert.equal(workDone.status, 'completed');
  assert.equal(workDone.result.isError, false);
  assert.deepEqual(workDone.result.content, [{ type: 'text', text: 'conformance-sse-label' }]);

  assert.deepEqual(
    (await second.rpc('tasks/update', { taskId: input.taskId, inputResponses: { second: secondAnswer } })).result,
    { resultType: 'complete' },
  );
  const inputDone = await waitForTask(second, input.taskId, snap => snap.status !== 'working');
  assert.deepEqual(parseAnswersResult(inputDone), { first: firstAnswer, second: secondAnswer });
  await second.stop();
});

test('owner isolation survives restart across subjects, issuers, and unauthenticated mode without persisting credentials', { timeout: 20000 }, async t => {
  const env = await createEnv(t);
  const issuer = 'https://issuer.example';
  const otherIssuer = 'https://other-issuer.example';
  const writerToken1 = 'ship-durable-writer-secret-9a4e2c';
  const writerToken2 = 'ship-durable-writer-rotated-7d1b5f';
  const readerToken = 'ship-durable-reader-secret-3f8c1a';
  const allSecrets = [writerToken1, writerToken2, readerToken];
  const firstAnswer = { action: 'accept', content: { confirm: true, name: 'Owner-First' } };
  const secondAnswer = { action: 'accept', content: { confirm: true, name: 'Owner-Second' } };

  async function assertDeniedAsUnknown(server, taskId, token) {
    for (const method of ['tasks/get', 'tasks/update', 'tasks/cancel']) {
      const params = method === 'tasks/update'
        ? { taskId, inputResponses: { second: secondAnswer } }
        : { taskId };
      const unknownParams = method === 'tasks/update'
        ? { taskId: 'unknown', inputResponses: { second: secondAnswer } }
        : { taskId: 'unknown' };
      const denied = await server.rpc(method, params, { token });
      const unknown = await server.rpc(method, unknownParams, { token });
      assert.equal(denied.error?.code, -32602, `Expected -32602 for ${method}`);
      assert.deepEqual(denied.error, unknown.error, `Expected ${method} denial to match unknown task error`);
    }
  }

  const first = await env.startServer(['--task-store', env.root, '--auth', issuer, '--http', '0'], {
    env: { MCP_ACCESS_TOKEN: writerToken1, MCP_READ_TOKEN: readerToken },
  });
  const initialJsonCount = (await listJsonFiles(env.root)).length;
  const ownedDone = (await first.rpc('tools/call', {
    name: 'slow_compute',
    arguments: { seconds: 0, label: 'owner-only-result' },
  }, { token: writerToken1 })).result;
  await waitForTask(first, ownedDone.taskId, snap => snap.status === 'completed', { token: writerToken1 });

  const ownedInput = (await first.rpc('tools/call', { name: 'multi_input' }, { token: writerToken1 })).result;
  assert.deepEqual(
    (await first.rpc('tasks/update', {
      taskId: ownedInput.taskId,
      inputResponses: { first: firstAnswer },
    }, { token: writerToken1 })).result,
    { resultType: 'complete' },
  );

  await assertDeniedAsUnknown(first, ownedInput.taskId, readerToken);
  await assertDeniedAsUnknown(first, ownedDone.taskId, readerToken);

  await first.sigkill();
  assert.equal((await listJsonFiles(env.root)).length, initialJsonCount + 2);
  await assertNoSecretsInStore(env.root, [writerToken1, readerToken]);

  const unauth = await env.startServer(['--task-store', env.root, '--http', '0']);
  await assertDeniedAsUnknown(unauth, ownedInput.taskId, undefined);
  await assertDeniedAsUnknown(unauth, ownedDone.taskId, undefined);
  const unauthTask = (await unauth.rpc('tools/call', {
    name: 'slow_compute',
    arguments: { seconds: 0, label: 'unauth-only-result' },
  })).result;
  await waitForTask(unauth, unauthTask.taskId, snap => snap.status === 'completed');
  await unauth.stop();

  const wrongIssuer = await env.startServer(['--task-store', env.root, '--auth', otherIssuer, '--http', '0'], {
    env: { MCP_ACCESS_TOKEN: writerToken1, MCP_READ_TOKEN: readerToken },
  });
  await assertDeniedAsUnknown(wrongIssuer, ownedInput.taskId, writerToken1);
  await assertDeniedAsUnknown(wrongIssuer, ownedDone.taskId, writerToken1);
  await wrongIssuer.stop();

  const resumed = await env.startServer(['--task-store', env.root, '--auth', issuer, '--http', '0'], {
    env: { MCP_ACCESS_TOKEN: writerToken2, MCP_READ_TOKEN: readerToken },
  });
  await assertDeniedAsUnknown(resumed, ownedInput.taskId, readerToken);
  await assertDeniedAsUnknown(resumed, ownedDone.taskId, readerToken);
  await assertDeniedAsUnknown(resumed, unauthTask.taskId, writerToken2);

  const recoveredDone = (await resumed.rpc('tasks/get', { taskId: ownedDone.taskId }, { token: writerToken2 })).result;
  assert.equal(recoveredDone.status, 'completed');
  assert.deepEqual(recoveredDone.result.content, [{ type: 'text', text: 'owner-only-result' }]);

  const recoveredInput = (await resumed.rpc('tasks/get', { taskId: ownedInput.taskId }, { token: writerToken2 })).result;
  assert.equal(recoveredInput.status, 'input_required');
  assert.deepEqual(Object.keys(recoveredInput.inputRequests), ['second']);

  assert.deepEqual(
    (await resumed.rpc('tasks/update', {
      taskId: ownedInput.taskId,
      inputResponses: { second: secondAnswer },
    }, { token: writerToken2 })).result,
    { resultType: 'complete' },
  );
  const finishedOwned = await waitForTask(resumed, ownedInput.taskId, snap => snap.status !== 'working', {
    token: writerToken2,
  });
  assert.deepEqual(parseAnswersResult(finishedOwned), { first: firstAnswer, second: secondAnswer });

  for (const secret of allSecrets) {
    assert.equal(resumed.stderr().includes(secret), false, 'Server stderr leaked credential material');
  }
  await resumed.stop();
  await assertNoSecretsInStore(env.root, allSecrets);
});

test('corrupting an existing task JSON file fails startup closed without losing other tasks', { timeout: 15000 }, async t => {
  const env = await createEnv(t);
  const args = ['--task-store', env.root, '--http', '0'];

  const first = await env.startServer(args);
  const before = new Set(await listJsonFiles(env.root));

  const survivor = (await first.rpc('tools/call', {
    name: 'slow_compute',
    arguments: { seconds: 0, label: 'intact-survivor' },
  })).result;
  await waitForTask(first, survivor.taskId, snap => snap.status === 'completed');
  const afterSurvivor = await listJsonFiles(env.root);
  const survivorFiles = afterSurvivor.filter(file => !before.has(file));
  assert.equal(survivorFiles.length, 1, `Expected one JSON file for first task, found ${JSON.stringify(survivorFiles)}`);
  const survivorFile = survivorFiles[0];

  const victim = (await first.rpc('tools/call', {
    name: 'slow_compute',
    arguments: { seconds: 0, label: 'corrupted-victim' },
  })).result;
  await waitForTask(first, victim.taskId, snap => snap.status === 'completed');
  const afterVictim = await listJsonFiles(env.root);
  const seen = new Set(afterSurvivor);
  const victimFiles = afterVictim.filter(file => !seen.has(file));
  assert.equal(victimFiles.length, 1, `Expected one JSON file for second task, found ${JSON.stringify(victimFiles)}`);
  const victimFile = victimFiles[0];

  await first.sigkill();
  const survivorBytes = await readFile(survivorFile);

  for (const corruptPayload of ['{"truncated":', '{}']) {
    await writeFile(victimFile, corruptPayload, 'utf8');
    await env.expectStartupFailure(args);
    assert.deepEqual(await readFile(survivorFile), survivorBytes, 'Failed startup modified another task file');
  }

  await rm(victimFile);

  const recovered = await env.startServer(args);
  const intact = (await recovered.rpc('tasks/get', { taskId: survivor.taskId })).result;
  assert.equal(intact.status, 'completed');
  assert.equal(intact.result.isError, false);
  assert.deepEqual(intact.result.content, [{ type: 'text', text: 'intact-survivor' }]);

  const removed = await recovered.rpc('tasks/get', { taskId: victim.taskId });
  assert.equal(removed.error?.code, -32602);
  await recovered.stop();
});

test('unsupported --task-store paths and invalid CLI invocations fail closed at startup', { timeout: 15000 }, async t => {
  const env = await createEnv(t);
  const regularFile = join(env.root, 'not-a-directory');
  const emptyDir = join(env.root, 'empty-store');
  await writeFile(regularFile, 'keep-me-intact', 'utf8');
  await mkdir(emptyDir);

  const cases = [
    ['--task-store', regularFile, '--http', '0'],
    ['--task-store', join(regularFile, 'nested'), '--http', '0'],
    ['--task-store', '', '--http', '0'],
    ['--task-store'],
    ['--task-store', emptyDir],
    ['--task-store', emptyDir, '--task-store', emptyDir, '--http', '0'],
  ];

  for (const args of cases) {
    await env.expectStartupFailure(args);
  }

  assert.equal(await readFile(regularFile, 'utf8'), 'keep-me-intact');
});
