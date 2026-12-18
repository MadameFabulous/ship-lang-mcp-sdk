// Conformance driver for the native Ship MCP client executable (.build/mcp-client).
// Drives the real client via CLI flags and interactive stdin/stderr prompts only.
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';

const cli = process.env.CLIENT ?? fileURLToPath(new URL('../../../.build/mcp-client', import.meta.url));
const scenario = process.env.MCP_CONFORMANCE_SCENARIO;
if (!scenario) throw Error('MCP_CONFORMANCE_SCENARIO is required');
const status = process.env.SHIP_CONFORMANCE_STATUS;
if (status) process.on('exit', code => writeFileSync(join(status, encodeURIComponent(scenario)), String(code)));

if (scenario.startsWith('auth/')) {
  await import('./auth-conformance.mjs');
} else {
  await runNonAuth(scenario);
}

function loopback(value) {
  const url = new URL(value);
  if (url.protocol !== 'http:' || !['localhost', '127.0.0.1', '[::1]'].includes(url.hostname)
    || !url.port || url.username || url.password) {
    throw Error('Only ephemeral loopback test servers are allowed');
  }
  return url;
}

async function runClient(args, { onPrompt } = {}) {
  const env = { ...process.env };
  delete env.MCP_CONFORMANCE_CONTEXT;
  const child = spawn(cli, args, { env, timeout: 10000, stdio: ['pipe', 'pipe', 'pipe'] });
  const closed = once(child, 'close');
  closed.catch(() => {});
  const stdoutLines = [];

  const readOut = (async () => {
    for await (const line of createInterface({ input: child.stdout })) {
      if (line.trim()) stdoutLines.push(line);
    }
  })();

  const readErr = (async () => {
    for await (const line of createInterface({ input: child.stderr })) {
      if (onPrompt && line.startsWith('{')) {
        let prompt;
        try {
          prompt = JSON.parse(line);
        } catch {
          console.error(line);
          continue;
        }
        const answer = await onPrompt(prompt);
        child.stdin.write(JSON.stringify(answer) + '\n');
      } else {
        console.error(line);
      }
    }
  })();

  try {
    await Promise.all([readOut, readErr]);
    const [code, signal] = await closed;
    const exitCode = code ?? (signal ? 1 : 0);
    return { exitCode, stdoutLines };
  } finally {
    if (child.exitCode === null) child.kill();
  }
}

async function mustRun(args, opts) {
  const result = await runClient(args, opts);
  if (result.exitCode !== 0) {
    throw Error(`mcp-client exited with code ${result.exitCode} for args: ${args.join(' ')}`);
  }
  return result;
}

function parseJsonLines(lines) {
  return lines.map(line => JSON.parse(line));
}

function sampleForSchema(schema) {
  const type = Array.isArray(schema?.type) ? schema.type.find(t => t !== 'null') ?? schema.type[0] : schema?.type;
  switch (type) {
    case 'string':
      return Array.isArray(schema.enum) && schema.enum.length > 0 ? schema.enum[0] : 'us-east1';
    case 'integer':
      return 1;
    case 'number':
      return 1;
    case 'boolean':
      return true;
    case 'array':
      return [sampleForSchema(schema.items ?? { type: 'string' })];
    case 'object': {
      const obj = {};
      const props = schema.properties ?? {};
      for (const req of schema.required ?? []) {
        obj[req] = sampleForSchema(props[req]);
      }
      return obj;
    }
    case 'null':
      return null;
    default:
      return 'sample';
  }
}

function answerInputPrompt(prompt) {
  if (prompt.method === 'elicitation/create') {
    if (prompt.params?.mode === 'url') return { action: 'accept' };
    const props = prompt.params?.requestedSchema?.properties ?? {};
    const content = {};
    for (const [key, prop] of Object.entries(props)) {
      content[key] = sampleForSchema(prop);
    }
    return { action: 'accept', content };
  }
  if (prompt.method === 'roots/list') {
    return { roots: [] };
  }
  throw Error(`Unsupported interactive input prompt method: ${prompt.method}`);
}

async function runNonAuth(name) {
  const server = loopback(process.argv[2]);
  const context = JSON.parse(process.env.MCP_CONFORMANCE_CONTEXT ?? '{}');

  switch (name) {
    case 'tools_call': {
      await mustRun(['--call', 'add_numbers', JSON.stringify({ a: 2, b: 3 }), '--http', server.href]);
      return;
    }

    case 'request-metadata': {
      await mustRun(['--inputs', '--http', server.href]);
      return;
    }

    case 'sep-2322-client-request-state': {
      const listed = await mustRun(['--inputs', '--http', server.href], { onPrompt: answerInputPrompt });
      const pages = parseJsonLines(listed.stdoutLines);
      const tools = pages.flatMap(p => Array.isArray(p.tools) ? p.tools : []);
      if (tools.length === 0) throw Error('No tools returned by mcp-client');
      const calls = tools.flatMap(tool => ['--call', tool.name, JSON.stringify(sampleForSchema(tool.inputSchema))]);
      await mustRun(['--inputs', ...calls, '--http', server.href], { onPrompt: answerInputPrompt });
      return;
    }

    case 'http-standard-headers': {
      const listedTools = await mustRun(['--http', server.href]);
      const tools = parseJsonLines(listedTools.stdoutLines).flatMap(p => Array.isArray(p.tools) ? p.tools : []);
      if (tools.length === 0) throw Error('No tools returned by mcp-client');
      await mustRun(['--call', tools[0].name, JSON.stringify(sampleForSchema(tools[0].inputSchema)), '--http', server.href]);

      const listedResources = await mustRun(['--resources', '--http', server.href]);
      const resources = parseJsonLines(listedResources.stdoutLines).flatMap(p => Array.isArray(p.resources) ? p.resources : []);
      if (resources.length === 0) throw Error('No resources returned by mcp-client');
      await mustRun(['--read', resources[0].uri, '--http', server.href]);

      const listedPrompts = await mustRun(['--prompts', '--http', server.href]);
      const prompts = parseJsonLines(listedPrompts.stdoutLines).flatMap(p => Array.isArray(p.prompts) ? p.prompts : []);
      if (prompts.length === 0) throw Error('No prompts returned by mcp-client');
      await mustRun(['--prompt', prompts[0].name, '{}', '--http', server.href]);
      return;
    }

    case 'http-custom-headers': {
      const calls = context.toolCalls;
      if (!Array.isArray(calls) || calls.length === 0) {
        throw Error('Expected toolCalls in MCP_CONFORMANCE_CONTEXT for http-custom-headers');
      }
      await mustRun([...calls.flatMap(call => ['--call', call.name, JSON.stringify(call.arguments ?? {})]), '--http', server.href]);
      return;
    }

    case 'http-invalid-tool-headers': {
      const listed = await mustRun(['--http', server.href]);
      const tools = parseJsonLines(listed.stdoutLines).flatMap(p => Array.isArray(p.tools) ? p.tools : []);
      for (const tool of tools) {
        const args = sampleForSchema(tool.inputSchema);
        await mustRun(['--call', tool.name, JSON.stringify(args), '--http', server.href]);
      }
      return;
    }

    case 'json-schema-ref-no-deref': {
      await mustRun(['--http', server.href]);
      return;
    }

    case 'json-schema-2020-12-preservation': {
      const listed = await mustRun(['--http', server.href]);
      const tools = parseJsonLines(listed.stdoutLines).flatMap(p => Array.isArray(p.tools) ? p.tools : []);
      const focal = tools.find(t => t.name === 'json_schema_2020_12_tool');
      if (!focal) throw Error('Focal tool json_schema_2020_12_tool not found in mcp-client tools/list output');
      await mustRun(['--call', 'json_schema_echo', JSON.stringify({ schema: focal.inputSchema }), '--http', server.href]);
      return;
    }

    default:
      throw Error(`Unsupported client conformance scenario: ${name}`);
  }
}
