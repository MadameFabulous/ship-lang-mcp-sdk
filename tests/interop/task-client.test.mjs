import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { text } from 'node:stream/consumers';
import test from 'node:test';
import { validate } from './harness.mjs';
import { startShipHttpServer } from './http-harness.mjs';
import { TASK_EXTENSION, validateTask } from './task-harness.mjs';

const modes = [
  { name: 'HTTP JSON', sseFlag: [] },
  { name: 'HTTP SSE', sseFlag: ['--sse'] },
];

function mergedEnv(env) {
  if (!env) return undefined;
  const merged = { ...process.env, ...env };
  for (const key in env) {
    if (env[key] === undefined) delete merged[key];
  }
  return merged;
}

async function runTaskClient(t, args, { env, timeout = 15000 } = {}) {
  const envObj = mergedEnv(env);
  const proc = spawn(process.env.CLIENT, args, {
    stdio: ['ignore', 'pipe', 'pipe'],
    timeout,
    ...(envObj ? { env: envObj } : {}),
  });
  t.after(() => proc.kill('SIGKILL'));
  const [[code, signal], stdout, stderr] = await Promise.all([
    once(proc, 'close'),
    text(proc.stdout),
    text(proc.stderr),
  ]);
  assert.equal(signal, null, `Client terminated by ${signal}; stderr: ${stderr}`);
  return { code, signal, stdout, stderr };
}

async function runInteractiveTaskClient(t, args, respond, { env, timeout = 15000 } = {}) {
  const envObj = mergedEnv(env);
  const proc = spawn(process.env.CLIENT, args, {
    stdio: ['pipe', 'pipe', 'pipe'],
    timeout,
    ...(envObj ? { env: envObj } : {}),
  });
  proc.stdin.on('error', () => {});
  t.after(() => proc.kill('SIGKILL'));
  const prompts = [];
  const diagnostics = [];
  const rawStderr = [];
  const readErr = (async () => {
    for await (const line of createInterface({ input: proc.stderr })) {
      rawStderr.push(line);
      let msg;
      try { msg = JSON.parse(line); } catch {}
      if (msg && typeof msg === 'object' && !Array.isArray(msg) && typeof msg.key === 'string' && typeof msg.method === 'string') {
        assert.ok(typeof msg.server === 'string' && msg.server.length > 0, 'Expected non-empty server label');
        assert.ok(msg.params && typeof msg.params === 'object' && !Array.isArray(msg.params), 'Expected params object');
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
  const [[code, signal], stdout] = await Promise.all([once(proc, 'close'), text(proc.stdout), readErr]);
  assert.equal(signal, null, `Client terminated by ${signal}; stderr: ${rawStderr.join('\n')}`);
  return { code, stdout, stderr: rawStderr.join('\n'), prompts, diagnostics };
}

function parseStdoutLines(stdout) {
  assert.ok(stdout.endsWith('\n'), `Expected newline-terminated JSON lines on stdout, got ${JSON.stringify(stdout)}`);
  return stdout.slice(0, -1).split('\n').map((line, index) => {
    const value = JSON.parse(line);
    assert.ok(value && typeof value === 'object' && !Array.isArray(value), `Line ${index + 1} must be a JSON object`);
    assert.equal(value.jsonrpc, undefined, `Line ${index + 1} must be a raw result, not a JSON-RPC envelope`);
    assert.equal(value.id, undefined, `Line ${index + 1} must not carry a JSON-RPC envelope id`);
    assert.equal(value.method, undefined, `Line ${index + 1} must not be a JSON-RPC request or notification`);
    assert.notEqual(value.resultType, 'input_required', `Line ${index + 1} must not print intermediate input_required`);
    return value;
  });
}

async function startManagedGreeter(t, args, env) {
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
    return { code, signal };
  });

  async function terminate(signal = 'SIGTERM') {
    if (child.exited) return child.closed;
    proc.kill(signal);
    if (signal === 'SIGKILL') return child.closed;
    const killer = setTimeout(() => {
      if (!child.exited) proc.kill('SIGKILL');
    }, 1000);
    killer.unref?.();
    try {
      return await child.closed;
    } finally {
      clearTimeout(killer);
    }
  }

  t.after(() => terminate('SIGTERM'));

  try {
    const url = await new Promise((resolve, reject) => {
      let buffer = '';
      let settled = false;
      const finish = fn => value => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        proc.stdout.off('data', onData);
        fn(value);
      };
      const done = finish(resolve);
      const fail = finish(reject);
      const timer = setTimeout(() => {
        fail(new Error(`HTTP server did not advertise a URL within 5000ms: ${child.stderr.trim()}`));
      }, 5000);
      const onData = chunk => {
        buffer += chunk;
        const nl = buffer.indexOf('\n');
        if (nl !== -1) done(buffer.slice(0, nl).replace(/\r$/, ''));
      };
      proc.stdout.setEncoding('utf8');
      proc.stdout.on('data', onData);
      child.closed.then(({ code, signal }) => {
        fail(new Error(`HTTP server exited before startup (code=${code}, signal=${signal}): ${child.stderr.trim()}`));
      });
    });
    assert.match(url, /^http:\/\/127\.0\.0\.1:[1-9]\d*\/mcp$/);
    proc.stdout.resume();
    return {
      url,
      port: new URL(url).port,
      stderr: () => child.stderr,
      async sigkill() {
        const exit = await terminate('SIGKILL');
        assert.equal(exit.signal, 'SIGKILL', `Expected SIGKILL exit, got code=${exit.code} signal=${exit.signal}`);
        return exit;
      },
      stop: () => terminate('SIGTERM'),
    };
  } catch (err) {
    await terminate('SIGKILL');
    throw err;
  }
}

test('task start, get, and wait lifecycle over HTTP JSON and SSE', { timeout: 25000 }, async t => {
  for (const mode of modes) {
    await t.test(mode.name, async st => {
      const { url } = await startShipHttpServer(st, ['--conformance', '--http', '0', ...mode.sseFlag]);

      const started = await runTaskClient(st, [
        '--task', 'start', 'slow_compute', JSON.stringify({ seconds: 1, label: `ready-${mode.name}` }),
        '--http', url,
      ]);
      assert.equal(started.code, 0, started.stderr);
      assert.equal(started.stderr, '');
      const [startDisc, created] = parseStdoutLines(started.stdout);
      assert.equal(parseStdoutLines(started.stdout).length, 2);
      validate('DiscoverResult', startDisc);
      assert.ok(startDisc.capabilities.extensions?.[TASK_EXTENSION]);
      validateTask('CreateTaskResult', created);
      assert.equal(created.resultType, 'task');
      assert.equal(created.status, 'working');
      assert.ok(created.taskId.length > 0);

      const polled = await runTaskClient(st, ['--task', 'get', created.taskId, '--http', url]);
      assert.equal(polled.code, 0, polled.stderr);
      assert.equal(polled.stderr, '');
      const pollLines = parseStdoutLines(polled.stdout);
      assert.equal(pollLines.length, 2);
      validate('DiscoverResult', pollLines[0]);
      validateTask('GetTaskResult', pollLines[1]);
      assert.equal(pollLines[1].taskId, created.taskId);
      assert.ok(['working', 'completed'].includes(pollLines[1].status), `Unexpected status ${pollLines[1].status}`);

      const waited = await runTaskClient(st, ['--task', 'wait', created.taskId, '--http', url]);
      assert.equal(waited.code, 0, waited.stderr);
      assert.equal(waited.stderr, '');
      const waitLines = parseStdoutLines(waited.stdout);
      assert.equal(waitLines.length, 2);
      validate('DiscoverResult', waitLines[0]);
      const done = waitLines[1];
      validateTask('GetTaskResult', done);
      assert.equal(done.taskId, created.taskId);
      assert.equal(done.status, 'completed');
      validate('CallToolResult', done.result);
      assert.equal(done.result.isError, false);
      assert.deepEqual(done.result.content, [{ type: 'text', text: `ready-${mode.name}` }]);
    });
  }
});

test('task call end to end for slow_compute, failing_job, and protocol_error_job', { timeout: 30000 }, async t => {
  for (const mode of modes) {
    await t.test(mode.name, async st => {
      const { url } = await startShipHttpServer(st, ['--conformance', '--http', '0', ...mode.sseFlag]);

      const ok = await runTaskClient(st, [
        '--task', 'call', 'slow_compute', JSON.stringify({ seconds: 1, label: 'done-e2e' }),
        '--http', url,
      ]);
      assert.equal(ok.code, 0, ok.stderr);
      assert.equal(ok.stderr, '');
      const okLines = parseStdoutLines(ok.stdout);
      assert.equal(okLines.length, 3);
      validate('DiscoverResult', okLines[0]);
      validateTask('CreateTaskResult', okLines[1]);
      validateTask('GetTaskResult', okLines[2]);
      assert.equal(okLines[2].taskId, okLines[1].taskId);
      assert.equal(okLines[2].status, 'completed');
      validate('CallToolResult', okLines[2].result);
      assert.equal(okLines[2].result.isError, false);
      assert.deepEqual(okLines[2].result.content, [{ type: 'text', text: 'done-e2e' }]);

      const toolErr = await runTaskClient(st, ['--task', 'call', 'failing_job', '{}', '--http', url]);
      assert.equal(toolErr.code, 0, toolErr.stderr);
      assert.equal(toolErr.stderr, '');
      const toolErrLines = parseStdoutLines(toolErr.stdout);
      assert.equal(toolErrLines.length, 3);
      validate('DiscoverResult', toolErrLines[0]);
      validateTask('CreateTaskResult', toolErrLines[1]);
      validateTask('GetTaskResult', toolErrLines[2]);
      assert.equal(toolErrLines[2].taskId, toolErrLines[1].taskId);
      assert.equal(toolErrLines[2].status, 'completed');
      validate('CallToolResult', toolErrLines[2].result);
      assert.equal(toolErrLines[2].result.isError, true);
      assert.deepEqual(toolErrLines[2].result.content, [{ type: 'text', text: 'Job rejected' }]);

      const protoErr = await runTaskClient(st, ['--task', 'call', 'protocol_error_job', '{}', '--http', url]);
      assert.equal(protoErr.code, 1);
      const protoLines = parseStdoutLines(protoErr.stdout);
      assert.equal(protoLines.length, 3);
      validate('DiscoverResult', protoLines[0]);
      validateTask('CreateTaskResult', protoLines[1]);
      const failed = protoLines[2];
      validateTask('GetTaskResult', failed);
      assert.equal(failed.taskId, protoLines[1].taskId);
      assert.equal(failed.status, 'failed');
      assert.equal(failed.result, undefined);
      assert.equal(failed.error.code, -32603);
      assert.equal(typeof failed.error.message, 'string');
      assert.ok(failed.error.message.length > 0);
      assert.equal(protoErr.stderr.trim(), `Task failed: MCP error ${failed.error.code}: ${failed.error.message}`);
    });
  }
});

test('task inputs via --inputs, failure without --inputs leaving task running, and manual update + wait', { timeout: 30000 }, async t => {
  for (const mode of modes) {
    await t.test(mode.name, async st => {
      const { url } = await startShipHttpServer(st, ['--conformance', '--http', '0', ...mode.sseFlag]);

      // 1. confirm_delete with --inputs
      const confirmAnswer = { action: 'accept', content: { confirm: true } };
      const confirmRun = await runInteractiveTaskClient(
        st,
        ['--inputs', '--task', 'call', 'confirm_delete', JSON.stringify({ filename: 'report.txt' }), '--http', url],
        prompt => {
          assert.equal(prompt.key, 'approval');
          assert.equal(prompt.method, 'elicitation/create');
          assert.equal(prompt.params.message, 'Simulate deleting report.txt?');
          return confirmAnswer;
        },
      );
      assert.equal(confirmRun.code, 0, confirmRun.stderr);
      assert.deepEqual(confirmRun.diagnostics, []);
      assert.equal(confirmRun.prompts.length, 1);
      const confirmLines = parseStdoutLines(confirmRun.stdout);
      assert.equal(confirmLines.length, 3);
      validate('DiscoverResult', confirmLines[0]);
      validateTask('CreateTaskResult', confirmLines[1]);
      validateTask('GetTaskResult', confirmLines[2]);
      assert.equal(confirmLines[2].taskId, confirmLines[1].taskId);
      assert.equal(confirmLines[2].status, 'completed');
      validate('CallToolResult', confirmLines[2].result);
      assert.equal(confirmLines[2].result.isError, false);
      assert.deepEqual(JSON.parse(confirmLines[2].result.content[0].text), { approval: confirmAnswer });

      // 2. multi_input with --inputs
      const firstAnswer = { action: 'accept', content: { confirm: true, name: 'Ada' } };
      const secondAnswer = { action: 'accept', content: { confirm: false, name: 'Grace' } };
      const multiRun = await runInteractiveTaskClient(
        st,
        ['--inputs', '--task', 'call', 'multi_input', '{}', '--http', url],
        prompt => {
          assert.equal(prompt.method, 'elicitation/create');
          if (prompt.key === 'first') {
            assert.equal(prompt.params.message, 'Confirm first step?');
            return firstAnswer;
          }
          if (prompt.key === 'second') {
            assert.equal(prompt.params.message, 'Confirm second step?');
            return secondAnswer;
          }
          assert.fail(`Unexpected input key: ${prompt.key}`);
        },
      );
      assert.equal(multiRun.code, 0, multiRun.stderr);
      assert.deepEqual(multiRun.diagnostics, []);
      assert.equal(multiRun.prompts.length, 2);
      assert.deepEqual(multiRun.prompts.map(p => p.key).sort(), ['first', 'second']);
      const multiLines = parseStdoutLines(multiRun.stdout);
      assert.equal(multiLines.length, 3);
      validate('DiscoverResult', multiLines[0]);
      validateTask('CreateTaskResult', multiLines[1]);
      validateTask('GetTaskResult', multiLines[2]);
      assert.equal(multiLines[2].status, 'completed');
      validate('CallToolResult', multiLines[2].result);
      assert.equal(multiLines[2].result.isError, false);
      assert.deepEqual(JSON.parse(multiLines[2].result.content[0].text), {
        first: firstAnswer,
        second: secondAnswer,
      });

      // 3. Without --inputs: call confirm_delete is rejected with -32021 (client does not falsely advertise elicitation);
      //    starting it with --inputs and waiting without --inputs exits 1 and leaves task input_required; finish via update + wait
      const noCapCall = await runTaskClient(st, [
        '--task', 'call', 'confirm_delete', JSON.stringify({ filename: 'draft.txt' }),
        '--http', url,
      ]);
      assert.equal(noCapCall.code, 1);
      assert.match(noCapCall.stderr, /MCP error -32021/);

      const startedConfirm = await runTaskClient(st, [
        '--inputs', '--task', 'start', 'confirm_delete', JSON.stringify({ filename: 'draft.txt' }),
        '--http', url,
      ]);
      assert.equal(startedConfirm.code, 0, startedConfirm.stderr);
      assert.equal(startedConfirm.stderr, '');
      const startedConfirmLines = parseStdoutLines(startedConfirm.stdout);
      assert.equal(startedConfirmLines.length, 2);
      validate('DiscoverResult', startedConfirmLines[0]);
      validateTask('CreateTaskResult', startedConfirmLines[1]);
      const taskId = startedConfirmLines[1].taskId;
      assert.equal(startedConfirmLines[1].status, 'input_required');

      const waitNoInputs = await runTaskClient(st, ['--task', 'wait', taskId, '--http', url]);
      assert.equal(waitNoInputs.code, 1);
      assert.ok(
        waitNoInputs.stderr.trim().startsWith('The task requested input'),
        `Expected stderr starting with "The task requested input", got ${JSON.stringify(waitNoInputs.stderr)}`,
      );
      const waitNoInputsLines = parseStdoutLines(waitNoInputs.stdout);
      assert.equal(waitNoInputsLines.length, 2);
      validate('DiscoverResult', waitNoInputsLines[0]);
      validateTask('GetTaskResult', waitNoInputsLines[1]);
      assert.equal(waitNoInputsLines[1].taskId, taskId);
      assert.equal(waitNoInputsLines[1].status, 'input_required');
      assert.deepEqual(Object.keys(waitNoInputsLines[1].inputRequests), ['approval']);

      const stillWaiting = await runTaskClient(st, ['--task', 'get', taskId, '--http', url]);
      assert.equal(stillWaiting.code, 0, stillWaiting.stderr);
      assert.equal(stillWaiting.stderr, '');
      const getLines = parseStdoutLines(stillWaiting.stdout);
      assert.equal(getLines.length, 2);
      validateTask('GetTaskResult', getLines[1]);
      assert.equal(getLines[1].status, 'input_required');
      assert.deepEqual(Object.keys(getLines[1].inputRequests), ['approval']);

      const manualAnswer = { action: 'accept', content: { confirm: false } };
      const updated = await runTaskClient(st, [
        '--task', 'update', taskId, JSON.stringify({ approval: manualAnswer }),
        '--http', url,
      ]);
      assert.equal(updated.code, 0, updated.stderr);
      assert.equal(updated.stderr, '');
      const updateLines = parseStdoutLines(updated.stdout);
      assert.equal(updateLines.length, 2);
      validate('DiscoverResult', updateLines[0]);
      validateTask('UpdateTaskResult', updateLines[1]);
      assert.deepEqual(updateLines[1], { resultType: 'complete' });

      const finished = await runTaskClient(st, ['--task', 'wait', taskId, '--http', url]);
      assert.equal(finished.code, 0, finished.stderr);
      assert.equal(finished.stderr, '');
      const finishLines = parseStdoutLines(finished.stdout);
      assert.equal(finishLines.length, 2);
      validateTask('GetTaskResult', finishLines[1]);
      assert.equal(finishLines[1].status, 'completed');
      validate('CallToolResult', finishLines[1].result);
      assert.equal(finishLines[1].result.isError, false);
      assert.deepEqual(JSON.parse(finishLines[1].result.content[0].text), { approval: manualAnswer });

      // 4. Partial update followed by --inputs --task wait only prompts the remaining key
      const partialStart = await runTaskClient(st, ['--inputs', '--task', 'start', 'multi_input', '{}', '--http', url]);
      assert.equal(partialStart.code, 0, partialStart.stderr);
      const partialId = parseStdoutLines(partialStart.stdout)[1].taskId;

      const partialUpdate = await runTaskClient(st, [
        '--task', 'update', partialId, JSON.stringify({ first: firstAnswer }),
        '--http', url,
      ]);
      assert.equal(partialUpdate.code, 0, partialUpdate.stderr);
      assert.deepEqual(parseStdoutLines(partialUpdate.stdout)[1], { resultType: 'complete' });

      const partialWait = await runInteractiveTaskClient(
        st,
        ['--inputs', '--task', 'wait', partialId, '--http', url],
        prompt => {
          assert.equal(prompt.key, 'second');
          assert.equal(prompt.method, 'elicitation/create');
          return secondAnswer;
        },
      );
      assert.equal(partialWait.code, 0, partialWait.stderr);
      assert.deepEqual(partialWait.diagnostics, []);
      assert.equal(partialWait.prompts.length, 1);
      const partialDone = parseStdoutLines(partialWait.stdout)[1];
      validateTask('GetTaskResult', partialDone);
      assert.equal(partialDone.status, 'completed');
      assert.deepEqual(JSON.parse(partialDone.result.content[0].text), {
        first: firstAnswer,
        second: secondAnswer,
      });
    });
  }
});

test('test_tool_with_task completes an ordinary input_required round before scheduling the task', { timeout: 25000 }, async t => {
  for (const mode of modes) {
    await t.test(mode.name, async st => {
      const { url } = await startShipHttpServer(st, ['--conformance', '--http', '0', ...mode.sseFlag]);
      const nameAnswer = { action: 'accept', content: { name: 'Ada' } };

      const run = await runInteractiveTaskClient(
        st,
        ['--inputs', '--task', 'call', 'test_tool_with_task', '{}', '--http', url],
        prompt => {
          assert.equal(prompt.key, 'user');
          assert.equal(prompt.method, 'elicitation/create');
          assert.equal(prompt.params.message, 'What display name should I use?');
          return nameAnswer;
        },
      );
      assert.equal(run.code, 0, run.stderr);
      assert.deepEqual(run.diagnostics, []);
      assert.equal(run.prompts.length, 1);

      const lines = parseStdoutLines(run.stdout);
      assert.equal(lines.length, 3);
      validate('DiscoverResult', lines[0]);
      validateTask('CreateTaskResult', lines[1]);
      validateTask('GetTaskResult', lines[2]);
      assert.equal(lines[2].taskId, lines[1].taskId);
      assert.equal(lines[2].status, 'completed');
      validate('CallToolResult', lines[2].result);
      assert.equal(lines[2].result.isError, false);
      assert.deepEqual(JSON.parse(lines[2].result.content[0].text), { user: nameAnswer });
    });
  }
});

test('task cancel transitions to cancelled, wait exits 1, and repeated cancel is idempotent', { timeout: 25000 }, async t => {
  for (const mode of modes) {
    await t.test(mode.name, async st => {
      const { url } = await startShipHttpServer(st, ['--conformance', '--http', '0', ...mode.sseFlag]);

      const started = await runTaskClient(st, [
        '--task', 'start', 'slow_compute', JSON.stringify({ seconds: 30, label: 'never' }),
        '--http', url,
      ]);
      assert.equal(started.code, 0, started.stderr);
      const created = parseStdoutLines(started.stdout)[1];
      validateTask('CreateTaskResult', created);
      assert.equal(created.status, 'working');

      const cancelled = await runTaskClient(st, ['--task', 'cancel', created.taskId, '--http', url]);
      assert.equal(cancelled.code, 0, cancelled.stderr);
      assert.equal(cancelled.stderr, '');
      const cancelLines = parseStdoutLines(cancelled.stdout);
      assert.equal(cancelLines.length, 2);
      validate('DiscoverResult', cancelLines[0]);
      validateTask('CancelTaskResult', cancelLines[1]);
      assert.deepEqual(cancelLines[1], { resultType: 'complete' });

      const got = await runTaskClient(st, ['--task', 'get', created.taskId, '--http', url]);
      assert.equal(got.code, 0, got.stderr);
      assert.equal(got.stderr, '');
      const gotSnap = parseStdoutLines(got.stdout)[1];
      validateTask('GetTaskResult', gotSnap);
      assert.equal(gotSnap.taskId, created.taskId);
      assert.equal(gotSnap.status, 'cancelled');
      assert.equal(gotSnap.result, undefined);

      const waited = await runTaskClient(st, ['--task', 'wait', created.taskId, '--http', url]);
      assert.equal(waited.code, 1);
      assert.equal(waited.stderr.trim(), 'Task was cancelled');
      const waitLines = parseStdoutLines(waited.stdout);
      assert.equal(waitLines.length, 2);
      validate('DiscoverResult', waitLines[0]);
      validateTask('GetTaskResult', waitLines[1]);
      assert.equal(waitLines[1].taskId, created.taskId);
      assert.equal(waitLines[1].status, 'cancelled');

      const cancelledAgain = await runTaskClient(st, ['--task', 'cancel', created.taskId, '--http', url]);
      assert.equal(cancelledAgain.code, 0, cancelledAgain.stderr);
      assert.equal(cancelledAgain.stderr, '');
      const cancelAgainLines = parseStdoutLines(cancelledAgain.stdout);
      assert.equal(cancelAgainLines.length, 2);
      validateTask('CancelTaskResult', cancelAgainLines[1]);
      assert.deepEqual(cancelAgainLines[1], { resultType: 'complete' });
    });
  }
});

test('--wait-ms exits 1 promptly on a long-running task while leaving it working', { timeout: 25000 }, async t => {
  for (const mode of modes) {
    await t.test(mode.name, async st => {
      const { url } = await startShipHttpServer(st, ['--conformance', '--http', '0', ...mode.sseFlag]);

      const t0 = Date.now();
      const timedOutCall = await runTaskClient(st, [
        '--wait-ms', '300',
        '--task', 'call', 'slow_compute', JSON.stringify({ seconds: 30, label: 'too-slow' }),
        '--http', url,
      ]);
      const callElapsed = Date.now() - t0;
      assert.equal(timedOutCall.code, 1);
      assert.ok(callElapsed < 5000, `Expected --wait-ms 300 to stop quickly, took ${callElapsed}ms`);
      const callLines = parseStdoutLines(timedOutCall.stdout);
      assert.equal(callLines.length, 3);
      validate('DiscoverResult', callLines[0]);
      validateTask('CreateTaskResult', callLines[1]);
      validateTask('GetTaskResult', callLines[2]);
      const taskId = callLines[1].taskId;
      assert.equal(callLines[2].taskId, taskId);
      assert.equal(callLines[2].status, 'working');
      assert.ok(
        timedOutCall.stderr.trim().startsWith('Task is still '),
        `Expected stderr starting with "Task is still ", got ${JSON.stringify(timedOutCall.stderr)}`,
      );
      assert.ok(
        timedOutCall.stderr.includes(`--task wait ${taskId}`),
        `Expected stderr to mention "--task wait ${taskId}", got ${JSON.stringify(timedOutCall.stderr)}`,
      );

      const stillWorking = await runTaskClient(st, ['--task', 'get', taskId, '--http', url]);
      assert.equal(stillWorking.code, 0, stillWorking.stderr);
      const getSnap = parseStdoutLines(stillWorking.stdout)[1];
      validateTask('GetTaskResult', getSnap);
      assert.equal(getSnap.status, 'working');

      const t1 = Date.now();
      const timedOutWait = await runTaskClient(st, ['--wait-ms', '300', '--task', 'wait', taskId, '--http', url]);
      const waitElapsed = Date.now() - t1;
      assert.equal(timedOutWait.code, 1);
      assert.ok(waitElapsed < 5000, `Expected --wait-ms 300 on wait to stop quickly, took ${waitElapsed}ms`);
      const waitLines = parseStdoutLines(timedOutWait.stdout);
      assert.equal(waitLines.length, 2);
      validateTask('GetTaskResult', waitLines[1]);
      assert.equal(waitLines[1].status, 'working');
      assert.ok(
        timedOutWait.stderr.trim().startsWith('Task is still '),
        `Expected stderr starting with "Task is still ", got ${JSON.stringify(timedOutWait.stderr)}`,
      );
      assert.ok(
        timedOutWait.stderr.includes(`--task wait ${taskId}`),
        `Expected stderr to mention "--task wait ${taskId}", got ${JSON.stringify(timedOutWait.stderr)}`,
      );
    });
  }
});

test('task ownership with --auth denies reader access with -32602 matching unknown ID', { timeout: 25000 }, async t => {
  const tokens = { MCP_ACCESS_TOKEN: 'test-writer-token-1', MCP_READ_TOKEN: 'test-reader-token-1' };
  const updateBody = JSON.stringify({ first: { action: 'accept', content: { confirm: true } } });

  for (const mode of modes) {
    await t.test(mode.name, async st => {
      const { url } = await startShipHttpServer(
        st,
        ['--conformance', '--auth', 'https://issuer.example', '--http', '0', ...mode.sseFlag],
        tokens,
      );

      const started = await runTaskClient(
        st,
        ['--inputs', '--bearer-env', 'MCP_ACCESS_TOKEN', '--task', 'start', 'multi_input', '{}', '--http', url],
        { env: tokens },
      );
      assert.equal(started.code, 0, started.stderr);
      const created = parseStdoutLines(started.stdout)[1];
      validateTask('CreateTaskResult', created);
      const taskId = created.taskId;

      const checks = [
        ['get', [taskId], ['unknown-task-id']],
        ['wait', [taskId], ['unknown-task-id']],
        ['update', [taskId, updateBody], ['unknown-task-id', updateBody]],
        ['cancel', [taskId], ['unknown-task-id']],
      ];
      for (const [verb, ownedArgs, unknownArgs] of checks) {
        const denied = await runTaskClient(
          st,
          ['--bearer-env', 'MCP_READ_TOKEN', '--task', verb, ...ownedArgs, '--http', url],
          { env: tokens },
        );
        const unknown = await runTaskClient(
          st,
          ['--bearer-env', 'MCP_ACCESS_TOKEN', '--task', verb, ...unknownArgs, '--http', url],
          { env: tokens },
        );
        assert.equal(denied.code, 1, `Expected reader ${verb} to exit 1`);
        assert.equal(unknown.code, 1, `Expected unknown ${verb} to exit 1`);
        assert.match(denied.stderr, /MCP error -32602/, `Expected -32602 for reader ${verb}`);
        assert.match(unknown.stderr, /MCP error -32602/, `Expected -32602 for unknown ${verb}`);
        assert.equal(denied.stderr, unknown.stderr, `Expected reader ${verb} error to match unknown task error`);
      }

      const writerGet = await runTaskClient(
        st,
        ['--bearer-env', 'MCP_ACCESS_TOKEN', '--task', 'get', taskId, '--http', url],
        { env: tokens },
      );
      assert.equal(writerGet.code, 0, writerGet.stderr);
      assert.equal(parseStdoutLines(writerGet.stdout)[1].status, 'input_required');

      const writerCancel = await runTaskClient(
        st,
        ['--bearer-env', 'MCP_ACCESS_TOKEN', '--task', 'cancel', taskId, '--http', url],
        { env: tokens },
      );
      assert.equal(writerCancel.code, 0, writerCancel.stderr);
    });
  }
});

test('task persists across greeter SIGKILL and restart on the same directory', { timeout: 25000 }, async t => {
  const storeDir = await mkdtemp(join(tmpdir(), 'ship-task-client-'));
  t.after(() => rm(storeDir, { recursive: true, force: true }));

  const first = await startManagedGreeter(t, ['--task-store', storeDir, '--http', '0']);
  const started = await runTaskClient(t, [
    '--task', 'start', 'slow_compute', JSON.stringify({ seconds: 2, label: 'survived-sigkill' }),
    '--http', first.url,
  ]);
  assert.equal(started.code, 0, started.stderr);
  assert.equal(started.stderr, '');
  const startLines = parseStdoutLines(started.stdout);
  assert.equal(startLines.length, 2);
  const created = startLines[1];
  validateTask('CreateTaskResult', created);
  assert.equal(created.status, 'working');

  await first.sigkill();

  const restarted = await startManagedGreeter(t, ['--task-store', storeDir, '--http', '0']);

  const waited = await runTaskClient(t, ['--task', 'wait', created.taskId, '--http', restarted.url]);
  assert.equal(waited.code, 0, waited.stderr);
  assert.equal(waited.stderr, '');
  const waitLines = parseStdoutLines(waited.stdout);
  assert.equal(waitLines.length, 2);
  validate('DiscoverResult', waitLines[0]);
  const done = waitLines[1];
  validateTask('GetTaskResult', done);
  assert.equal(done.taskId, created.taskId);
  assert.equal(done.createdAt, created.createdAt);
  assert.equal(done.status, 'completed');
  validate('CallToolResult', done.result);
  assert.equal(done.result.isError, false);
  assert.deepEqual(done.result.content, [{ type: 'text', text: 'survived-sigkill' }]);
  await restarted.stop();
});

test('server without tasks rejects task operations but accepts ordinary --task call/start results', { timeout: 20000 }, async t => {
  for (const mode of modes) {
    await t.test(mode.name, async st => {
      const { url } = await startShipHttpServer(st, ['--http', '0', ...mode.sseFlag]);

      for (const verbArgs of [
        ['get', 'x'],
        ['wait', 'x'],
        ['update', 'x', '{}'],
        ['cancel', 'x'],
      ]) {
        const res = await runTaskClient(st, ['--task', ...verbArgs, '--http', url]);
        assert.equal(res.code, 1, `Expected --task ${verbArgs[0]} to exit 1`);
        assert.equal(res.stderr.trim(), `Server does not advertise ${TASK_EXTENSION}`);
        const lines = parseStdoutLines(res.stdout);
        assert.equal(lines.length, 1);
        validate('DiscoverResult', lines[0]);
        assert.equal(lines[0].capabilities.extensions?.[TASK_EXTENSION], undefined);
      }

      for (const verb of ['call', 'start']) {
        const res = await runTaskClient(st, [
          '--task', verb, 'greet', JSON.stringify({ name: 'Ada' }),
          '--http', url,
        ]);
        assert.equal(res.code, 0, res.stderr);
        assert.equal(res.stderr, '');
        const lines = parseStdoutLines(res.stdout);
        assert.equal(lines.length, 2);
        validate('DiscoverResult', lines[0]);
        validate('CallToolResult', lines[1]);
        assert.equal(lines[1].resultType, 'complete');
        assert.equal(lines[1].isError, false);
        assert.deepEqual(lines[1].content, [{ type: 'text', text: 'Hello, Ada!' }]);
      }
    });
  }
});

test('plain --call does not declare tasks extension against a task-capable server', { timeout: 20000 }, async t => {
  for (const mode of modes) {
    await t.test(mode.name, async st => {
      const { url } = await startShipHttpServer(st, ['--conformance', '--http', '0', ...mode.sseFlag]);

      const plain = await runTaskClient(st, [
        '--call', 'slow_compute', JSON.stringify({ seconds: 0, label: 'x' }),
        '--http', url,
      ]);
      assert.equal(plain.code, 0, plain.stderr);
      assert.equal(plain.stderr, '');
      const plainLines = parseStdoutLines(plain.stdout);
      assert.equal(plainLines.length, 3);
      validate('DiscoverResult', plainLines[0]);
      assert.ok(plainLines[0].capabilities.extensions?.[TASK_EXTENSION]);
      validate('ListToolsResult', plainLines[1]);
      validate('CallToolResult', plainLines[2]);
      assert.equal(plainLines[2].resultType, 'complete');
      assert.equal(plainLines[2].taskId, undefined);
      assert.equal(plainLines[2].isError, false);
      assert.deepEqual(plainLines[2].content, [{ type: 'text', text: 'x' }]);

      // Contrast: with --task, the same tool and arguments schedule a task
      const taskStart = await runTaskClient(st, [
        '--task', 'start', 'slow_compute', JSON.stringify({ seconds: 0, label: 'x' }),
        '--http', url,
      ]);
      assert.equal(taskStart.code, 0, taskStart.stderr);
      assert.equal(taskStart.stderr, '');
      const taskLines = parseStdoutLines(taskStart.stdout);
      assert.equal(taskLines.length, 2);
      validateTask('CreateTaskResult', taskLines[1]);
      assert.equal(taskLines[1].resultType, 'task');
    });
  }
});
