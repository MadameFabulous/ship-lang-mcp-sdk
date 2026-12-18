// Scripted MCP 2026-07-28 Tasks peer usable over both Streamable HTTP and stdio.
//
// Usage:
//   node task-scripted.mjs --http [--log PATH] [--scenario JSON]
//   node task-scripted.mjs --stdio [--log PATH] [--scenario JSON]

import { appendFileSync } from 'node:fs';
import { createServer } from 'node:http';
import { performance } from 'node:perf_hooks';
import { createInterface } from 'node:readline';
import { text } from 'node:stream/consumers';

const VERSION = '2026-07-28';
const TASK_EXTENSION = 'io.modelcontextprotocol/tasks';
const CACHE_BASE = { resultType: 'complete', ttlMs: 0, cacheScope: 'private' };

function parseArgs(argv) {
  let mode = null;
  let logPath = null;
  let scenarioArg = '{}';

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--http') mode = 'http';
    else if (arg === '--stdio') mode = 'stdio';
    else if (arg === '--log' && i + 1 < argv.length) logPath = argv[++i];
    else if (arg === '--scenario' && i + 1 < argv.length) scenarioArg = argv[++i];
  }

  if (!mode) {
    throw new Error('Specify --http or --stdio');
  }

  const scenario = JSON.parse(scenarioArg);
  return { mode, logPath, scenario };
}

function normalizeQueue(entry) {
  if (entry === undefined) return null;
  const arr = Array.isArray(entry) ? entry : [entry];
  return arr.map(step => ({ ...step, _served: false }));
}

function createEngine(scenario, logPath, transport) {
  let seq = 0;
  let updateCount = 0;

  const queues = new Map();
  const cursors = new Map();
  const replies = scenario.replies ?? {};
  for (const [method, val] of Object.entries(replies)) {
    queues.set(method, normalizeQueue(val));
    cursors.set(method, 0);
  }

  const defaultDiscover = () => {
    const capabilities = { tools: {} };
    if (scenario.advertiseTasks !== false) {
      capabilities.extensions = { [TASK_EXTENSION]: {} };
    }
    return {
      ...CACHE_BASE,
      supportedVersions: [VERSION],
      capabilities,
      _meta: {
        'io.modelcontextprotocol/serverInfo': { name: 'task-scripted', version: '1.0.0' },
      },
    };
  };

  const defaultTools = scenario.tools ?? [
    { name: 'work', inputSchema: { type: 'object' } },
  ];

  function record(msg, httpMeta = null) {
    seq += 1;
    const entry = {
      seq,
      transport,
      atMs: Math.round(performance.now() * 100) / 100,
      ts: Date.now(),
      id: msg && Object.hasOwn(msg, 'id') ? msg.id : undefined,
      method: msg?.method,
      params: msg?.params,
    };
    if (httpMeta) {
      entry.httpMethod = httpMeta.httpMethod;
      entry.path = httpMeta.path;
      entry.headers = httpMeta.headers;
    }
    if (logPath) {
      appendFileSync(logPath, JSON.stringify(entry) + '\n', 'utf8');
    }
  }

  function advanceHeldGetQueue() {
    const q = queues.get('tasks/get');
    if (!q || q.length === 0) return;
    let idx = cursors.get('tasks/get') ?? 0;
    while (idx < q.length - 1) {
      const step = q[idx];
      if (step._served && step.holdUntilUpdates !== undefined && updateCount >= step.holdUntilUpdates) {
        idx += 1;
      } else {
        break;
      }
    }
    cursors.set('tasks/get', idx);
  }

  function nextStep(method) {
    const q = queues.get(method);
    if (!q || q.length === 0) return null;
    const idx = cursors.get(method) ?? 0;
    const step = q[idx];
    step._served = true;
    const held = step.holdUntilUpdates !== undefined && updateCount < step.holdUntilUpdates;
    if (!held && idx < q.length - 1) {
      cursors.set(method, idx + 1);
    }
    return step;
  }

  function handleMessage(msg, httpMeta = null) {
    record(msg, httpMeta);

    // JSON-RPC notification (no id): record only, no reply.
    if (!msg || typeof msg !== 'object' || !Object.hasOwn(msg, 'id')) {
      return { notification: true };
    }

    const { id, method } = msg;

    if (method === 'tasks/update') {
      updateCount += 1;
      advanceHeldGetQueue();
    }

    const scripted = nextStep(method);
    if (scripted) {
      return { id, step: scripted };
    }

    if (method === 'server/discover') {
      const result = scenario.discover !== undefined ? scenario.discover : defaultDiscover();
      return { id, step: { result } };
    }
    if (method === 'tools/list') {
      return { id, step: { result: { ...CACHE_BASE, tools: defaultTools } } };
    }
    if (method === 'tasks/update' || method === 'tasks/cancel') {
      return { id, step: { result: { resultType: 'complete' } } };
    }
    return {
      id,
      step: {
        status: 404,
        error: { code: -32601, message: `Unexpected method: ${method}` },
      },
    };
  }

  function buildPayload(id, step) {
    const responseId = Object.hasOwn(step, 'id') ? step.id : id;
    if (Object.hasOwn(step, 'error')) {
      return JSON.stringify({ jsonrpc: '2.0', id: responseId, error: step.error });
    }
    return JSON.stringify({ jsonrpc: '2.0', id: responseId, result: step.result });
  }

  return { handleMessage, buildPayload };
}

async function runStdio(scenario, logPath) {
  const engine = createEngine(scenario, logPath, 'stdio');
  const rl = createInterface({ input: process.stdin, crlfDelay: Infinity });
  for await (const line of rl) {
    if (!line.trim()) continue;
    let msg;
    try {
      msg = JSON.parse(line);
    } catch {
      continue;
    }
    const outcome = engine.handleMessage(msg);
    if (outcome.notification) continue;
    const { id, step } = outcome;
    if (step.hang || step.hangSse) {
      // Intentionally do not answer; keep reading stdin for any cancellation/EOF.
      continue;
    }
    const payload = engine.buildPayload(id, step);
    process.stdout.write(payload + '\n');
  }
}

async function runHttp(scenario, logPath) {
  const engine = createEngine(scenario, logPath, 'http');
  const defaultSse = scenario.httpMode === 'sse';

  const server = createServer((req, res) => {
    void (async () => {
      if (req.method !== 'POST') {
        res.writeHead(405, { 'content-type': 'text/plain; charset=utf-8' });
        res.end('Method Not Allowed');
        return;
      }
      const rawBody = await text(req);
      let msg;
      try {
        msg = JSON.parse(rawBody);
      } catch {
        res.writeHead(400, { 'content-type': 'application/json; charset=utf-8' });
        res.end(JSON.stringify({ jsonrpc: '2.0', id: null, error: { code: -32700, message: 'Parse error' } }));
        return;
      }

      const outcome = engine.handleMessage(msg, {
        httpMethod: req.method,
        path: req.url,
        headers: { ...req.headers },
      });

      if (outcome.notification) {
        res.writeHead(202);
        res.end();
        return;
      }

      const { id, step } = outcome;
      if (step.hang) {
        // Leave connection open without sending headers/body.
        return;
      }
      if (step.hangSse) {
        res.writeHead(200, { 'content-type': 'text/event-stream; charset=utf-8' });
        res.write(': waiting\n\n');
        return;
      }

      const payload = engine.buildPayload(id, step);
      const useSse = step.sse ?? (defaultSse && !Object.hasOwn(step, 'error'));
      const status = step.status ?? 200;
      if (useSse) {
        res.writeHead(status, { 'content-type': 'text/event-stream; charset=utf-8' });
        res.end(`event: message\ndata: ${payload}\n\n`);
      } else {
        res.writeHead(status, { 'content-type': 'application/json; charset=utf-8' });
        res.end(payload);
      }
    })().catch(err => {
      if (!res.headersSent) res.writeHead(500, { 'content-type': 'text/plain; charset=utf-8' });
      if (!res.writableEnded) res.end(String(err));
    });
  });

  const shutdown = () => {
    server.close();
    server.closeAllConnections();
    process.exit(0);
  };
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);

  server.listen(0, '127.0.0.1', () => {
    const addr = server.address();
    process.stdout.write(`http://127.0.0.1:${addr.port}/mcp\n`);
  });
}

const { mode, logPath, scenario } = parseArgs(process.argv.slice(2));
if (mode === 'http') {
  await runHttp(scenario, logPath);
} else {
  await runStdio(scenario, logPath);
}
