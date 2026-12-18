import { randomUUID } from 'node:crypto';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  McpServer,
  MissingRequiredClientCapabilityError,
  ProtocolError,
  ProtocolErrorCode,
} from '@modelcontextprotocol/server';
import { serveStdio } from '@modelcontextprotocol/server/stdio';
import { z } from 'zod';

const TASK_EXTENSION_ID = 'io.modelcontextprotocol/tasks';
const CLIENT_CAPS_META_KEY = 'io.modelcontextprotocol/clientCapabilities';
export const officialTaskServerInfo = { name: 'official-ts-tasks', version: '1.0.0' };

const DEFAULT_TTL_MS = 60_000;
const DEFAULT_POLL_INTERVAL_MS = 60;

const TASK_TOOLS = new Set(['slow_greet', 'ask_name', 'fail_task', 'long_job']);

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function hasTasksCapability(ctx) {
  const caps = ctx.mcpReq.envelope?.[CLIENT_CAPS_META_KEY];
  if (!isPlainObject(caps)) return false;
  const extensions = caps.extensions;
  if (!isPlainObject(extensions)) return false;
  if (!Object.hasOwn(extensions, TASK_EXTENSION_ID)) return false;
  const setting = extensions[TASK_EXTENSION_ID];
  return isPlainObject(setting) && Object.keys(setting).length === 0;
}

function requireTasksCapability(ctx) {
  if (!hasTasksCapability(ctx)) {
    throw new MissingRequiredClientCapabilityError(
      { requiredCapabilities: { extensions: { [TASK_EXTENSION_ID]: {} } } },
      'Missing required client capability: io.modelcontextprotocol/tasks',
    );
  }
}

function isTerminal(status) {
  return status === 'completed' || status === 'failed' || status === 'cancelled';
}

export function createOfficialTaskStore({ pollIntervalMs = DEFAULT_POLL_INTERVAL_MS } = {}) {
  const tasks = new Map();
  const requests = [];
  const timers = new Set();

  function schedule(fn, ms) {
    const timer = setTimeout(() => {
      timers.delete(timer);
      fn();
    }, ms);
    timer.unref();
    timers.add(timer);
    return timer;
  }

  function clearTaskTimer(record) {
    if (record.timer !== undefined) {
      clearTimeout(record.timer);
      timers.delete(record.timer);
      record.timer = undefined;
    }
  }

  function snapshot(record) {
    const base = {
      taskId: record.taskId,
      status: record.status,
      ...(record.statusMessage !== undefined ? { statusMessage: record.statusMessage } : {}),
      createdAt: record.createdAt,
      lastUpdatedAt: record.lastUpdatedAt,
      ttlMs: record.ttlMs,
      ...(!isTerminal(record.status) && record.pollIntervalMs !== undefined
        ? { pollIntervalMs: record.pollIntervalMs }
        : {}),
    };
    if (record.status === 'input_required') {
      return { ...base, inputRequests: structuredClone(record.inputRequests) };
    }
    if (record.status === 'completed') {
      return { ...base, result: structuredClone(record.result) };
    }
    if (record.status === 'failed') {
      return { ...base, error: structuredClone(record.error) };
    }
    return base;
  }

  function createTask(toolName, args) {
    const now = new Date().toISOString();
    const taskId = `task-${randomUUID()}`;
    const record = {
      taskId,
      toolName,
      args,
      status: 'working',
      statusMessage: `Started ${toolName}`,
      createdAt: now,
      lastUpdatedAt: now,
      ttlMs: DEFAULT_TTL_MS,
      pollIntervalMs,
      inputRequests: {},
      answeredKeys: new Set(),
      result: undefined,
      error: undefined,
      timer: undefined,
    };
    tasks.set(taskId, record);

    if (toolName === 'slow_greet') {
      const name = typeof args.name === 'string' ? args.name : 'world';
      const delayMs = Number.isInteger(args.delayMs) && args.delayMs >= 0 ? args.delayMs : 120;
      record.timer = schedule(() => {
        if (isTerminal(record.status)) return;
        record.status = 'completed';
        record.statusMessage = 'Greeting ready';
        record.lastUpdatedAt = new Date().toISOString();
        record.result = {
          resultType: 'complete',
          content: [{ type: 'text', text: `Hello, ${name}!` }],
          isError: false,
        };
      }, delayMs);
    } else if (toolName === 'ask_name') {
      const promptDelayMs = Number.isInteger(args.delayMs) && args.delayMs >= 0 ? args.delayMs : 60;
      record.timer = schedule(() => {
        if (isTerminal(record.status)) return;
        record.status = 'input_required';
        record.statusMessage = 'Waiting for user name';
        record.lastUpdatedAt = new Date().toISOString();
        record.inputRequests = {
          user_name: {
            method: 'elicitation/create',
            params: {
              mode: 'form',
              message: 'Please provide your name',
              requestedSchema: {
                type: 'object',
                properties: { name: { type: 'string' } },
                required: ['name'],
              },
            },
          },
        };
      }, promptDelayMs);
    } else if (toolName === 'fail_task') {
      const delayMs = Number.isInteger(args.delayMs) && args.delayMs >= 0 ? args.delayMs : 80;
      const code = Number.isInteger(args.code) ? args.code : -32603;
      const message = typeof args.message === 'string' ? args.message : 'Simulated task failure';
      record.timer = schedule(() => {
        if (isTerminal(record.status)) return;
        record.status = 'failed';
        record.statusMessage = `Task failed: ${message}`;
        record.lastUpdatedAt = new Date().toISOString();
        record.error = { code, message };
      }, delayMs);
    } else if (toolName === 'long_job') {
      const durationMs = Number.isInteger(args.durationMs) && args.durationMs >= 0 ? args.durationMs : 30_000;
      record.timer = schedule(() => {
        if (isTerminal(record.status)) return;
        record.status = 'completed';
        record.statusMessage = 'Long job finished';
        record.lastUpdatedAt = new Date().toISOString();
        record.result = {
          resultType: 'complete',
          content: [{ type: 'text', text: `finished:${args.label ?? 'default'}` }],
          isError: false,
        };
      }, durationMs);
    }

    return {
      resultType: 'task',
      taskId: record.taskId,
      status: record.status,
      statusMessage: record.statusMessage,
      createdAt: record.createdAt,
      lastUpdatedAt: record.lastUpdatedAt,
      ttlMs: record.ttlMs,
      pollIntervalMs: record.pollIntervalMs,
    };
  }

  function getTask(taskId) {
    const record = tasks.get(taskId);
    if (!record) {
      throw new ProtocolError(ProtocolErrorCode.InvalidParams, `Task not found: ${taskId}`);
    }
    return snapshot(record);
  }

  function updateTask(taskId, inputResponses, droppedKeys) {
    const record = tasks.get(taskId);
    if (!record) {
      throw new ProtocolError(ProtocolErrorCode.InvalidParams, `Task not found: ${taskId}`);
    }
    if (isTerminal(record.status)) {
      throw new ProtocolError(ProtocolErrorCode.InvalidParams, `Task is already terminal: ${record.status}`);
    }
    if (!isPlainObject(inputResponses) || (droppedKeys && droppedKeys.length > 0)) {
      throw new ProtocolError(ProtocolErrorCode.InvalidParams, 'Invalid inputResponses payload');
    }
    if (record.status !== 'input_required') {
      return {};
    }

    for (const [key, answer] of Object.entries(inputResponses)) {
      if (!Object.hasOwn(record.inputRequests, key)) continue;
      if (key === 'user_name') {
        if (!isPlainObject(answer) || !['accept', 'decline', 'cancel'].includes(answer.action)) {
          throw new ProtocolError(ProtocolErrorCode.InvalidParams, `Invalid elicitation response for key ${key}`);
        }
        if (answer.action === 'accept' && (!isPlainObject(answer.content) || typeof answer.content.name !== 'string')) {
          throw new ProtocolError(ProtocolErrorCode.InvalidParams, `Expected string content.name for key ${key}`);
        }
        delete record.inputRequests[key];
        record.answeredKeys.add(key);
        const prefix = typeof record.args.prefix === 'string' ? record.args.prefix : 'Hello';
        const replyText = answer.action === 'accept'
          ? `${prefix}, ${answer.content.name}!`
          : `elicit:${answer.action}`;
        record.status = 'working';
        record.statusMessage = 'Processing user input';
        record.lastUpdatedAt = new Date().toISOString();
        clearTaskTimer(record);
        record.timer = schedule(() => {
          if (isTerminal(record.status)) return;
          record.status = 'completed';
          record.statusMessage = 'Input processed';
          record.lastUpdatedAt = new Date().toISOString();
          record.result = {
            resultType: 'complete',
            content: [{ type: 'text', text: replyText }],
            isError: false,
          };
        }, 40);
      }
    }
    return {};
  }

  function cancelTask(taskId) {
    const record = tasks.get(taskId);
    if (!record) {
      throw new ProtocolError(ProtocolErrorCode.InvalidParams, `Task not found: ${taskId}`);
    }
    clearTaskTimer(record);
    if (!isTerminal(record.status)) {
      record.status = 'cancelled';
      record.statusMessage = 'Cancelled by client';
      record.inputRequests = {};
      record.lastUpdatedAt = new Date().toISOString();
    }
    return {};
  }

  function close() {
    for (const timer of timers) clearTimeout(timer);
    timers.clear();
  }

  return {
    tasks,
    requests,
    createTask,
    getTask,
    updateTask,
    cancelTask,
    close,
  };
}

function createTasksExtension(store) {
  return {
    id: TASK_EXTENSION_ID,
    setup(ctx) {
      ctx.capability({});

      ctx.use('tools/call', async (request, reqCtx, next) => {
        const name = request.params?.name;
        const args = isPlainObject(request.params?.arguments) ? request.params.arguments : {};
        const caps = reqCtx.mcpReq.envelope?.[CLIENT_CAPS_META_KEY];
        store.requests.push({
          method: 'tools/call',
          name,
          hasTasksCap: hasTasksCapability(reqCtx),
          clientCapabilities: caps,
        });
        if (!TASK_TOOLS.has(name)) {
          return next(request, reqCtx);
        }
        requireTasksCapability(reqCtx);
        return store.createTask(name, args);
      });

      ctx.setRequestHandler(
        'tasks/get',
        { params: z.object({ taskId: z.string() }) },
        (params, reqCtx) => {
          store.requests.push({
            method: 'tasks/get',
            taskId: params.taskId,
            hasTasksCap: hasTasksCapability(reqCtx),
            clientCapabilities: reqCtx.mcpReq.envelope?.[CLIENT_CAPS_META_KEY],
          });
          requireTasksCapability(reqCtx);
          return store.getTask(params.taskId);
        },
      );

      ctx.setRequestHandler(
        'tasks/update',
        { params: z.object({ taskId: z.string() }) },
        (params, reqCtx) => {
          store.requests.push({
            method: 'tasks/update',
            taskId: params.taskId,
            hasTasksCap: hasTasksCapability(reqCtx),
            clientCapabilities: reqCtx.mcpReq.envelope?.[CLIENT_CAPS_META_KEY],
            inputResponses: reqCtx.mcpReq.inputResponses,
            droppedInputResponseKeys: reqCtx.mcpReq.droppedInputResponseKeys,
          });
          requireTasksCapability(reqCtx);
          return store.updateTask(
            params.taskId,
            reqCtx.mcpReq.inputResponses,
            reqCtx.mcpReq.droppedInputResponseKeys,
          );
        },
      );

      ctx.setRequestHandler(
        'tasks/cancel',
        { params: z.object({ taskId: z.string() }) },
        (params, reqCtx) => {
          store.requests.push({
            method: 'tasks/cancel',
            taskId: params.taskId,
            hasTasksCap: hasTasksCapability(reqCtx),
            clientCapabilities: reqCtx.mcpReq.envelope?.[CLIENT_CAPS_META_KEY],
          });
          requireTasksCapability(reqCtx);
          return store.cancelTask(params.taskId);
        },
      );
    },
  };
}

export function createOfficialTaskServer(store = createOfficialTaskStore()) {
  const server = new McpServer(officialTaskServerInfo, {
    extensions: [createTasksExtension(store)],
  });

  server.registerTool(
    'slow_greet',
    {
      description: 'Greet asynchronously via an MCP task',
      inputSchema: z.object({
        name: z.string(),
        delayMs: z.number().int().min(0).max(5000).optional(),
      }),
    },
    ({ name }) => ({
      content: [{ type: 'text', text: `Hello, ${name}!` }],
    }),
  );

  server.registerTool(
    'ask_name',
    {
      description: 'Async task that elicits the user name mid-task',
      inputSchema: z.object({
        prefix: z.string().optional(),
        delayMs: z.number().int().min(0).max(5000).optional(),
      }),
    },
    () => ({
      content: [{ type: 'text', text: 'unreachable' }],
    }),
  );

  server.registerTool(
    'fail_task',
    {
      description: 'Async task that fails with a JSON-RPC protocol error',
      inputSchema: z.object({
        code: z.number().int().optional(),
        message: z.string().optional(),
        delayMs: z.number().int().min(0).max(5000).optional(),
      }),
    },
    () => ({
      content: [{ type: 'text', text: 'unreachable' }],
    }),
  );

  server.registerTool(
    'long_job',
    {
      description: 'Long-running async task intended for cancellation',
      inputSchema: z.object({
        label: z.string().optional(),
        durationMs: z.number().int().min(0).max(60000).optional(),
      }),
    },
    () => ({
      content: [{ type: 'text', text: 'unreachable' }],
    }),
  );

  server.registerTool(
    'echo_immediate',
    {
      description: 'Returns a synchronous CallToolResult even when tasks are negotiated',
      inputSchema: z.object({ text: z.string() }),
    },
    ({ text }) => ({
      content: [{ type: 'text', text }],
    }),
  );

  return server;
}

const isMain = process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1]);
if (isMain) {
  const store = createOfficialTaskStore();
  setTimeout(() => {
    store.close();
    process.exit(1);
  }, 15_000).unref();
  serveStdio(() => createOfficialTaskServer(store), { legacy: 'reject' });
}
