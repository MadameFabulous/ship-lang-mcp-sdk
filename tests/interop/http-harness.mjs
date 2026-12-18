import { version } from './harness.mjs';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { request as http } from 'node:http';
import { createInterface } from 'node:readline';
import { text } from 'node:stream/consumers';

export async function startShipHttpServer(t, args = ['--http', '0'], env) {
  const merged = env ? { ...process.env, ...env } : undefined;
  if (merged) for (const key in env) if (env[key] === undefined) delete merged[key];
  const proc = spawn(process.env.SERVER, args, {
    stdio: ['ignore', 'pipe', 'inherit'],
    ...(merged ? { env: merged } : {}),
  });
  const closed = once(proc, 'close');
  t.after(async () => {
    proc.kill();
    const killer = setTimeout(() => proc.kill('SIGKILL'), 1000);
    try { await closed; } finally { clearTimeout(killer); }
  });
  const output = createInterface({ input: proc.stdout });
  let url;
  try {
    [url] = await Promise.race([
      once(output, 'line', { signal: AbortSignal.timeout(5000) }),
      closed.then(([code]) => { throw Error('HTTP server exited before startup, code ' + code); }),
    ]);
  } finally {
    output.close();
    proc.stdout.resume();
  }
  assert.match(url, /^http:\/\/127\.0\.0\.1:[1-9]\d*\/mcp$/);
  return { url };
}

export async function runHttpClient(t, url, call, flags = []) {
  const args = [
    ...flags,
    ...(call ? ['--call', call.name, JSON.stringify(call.args)] : []),
    '--http', url,
  ];
  return runClient(t, args);
}

export async function runClient(t, args, env = {}) {
  const proc = spawn(process.env.CLIENT, args, {
    stdio: ['ignore', 'pipe', 'pipe'], timeout: 5000, env: { ...process.env, ...env },
  });
  t.after(() => proc.kill('SIGKILL'));
  const [[code, signal], stdout, stderr] = await Promise.all([
    once(proc, 'close'), text(proc.stdout), text(proc.stderr),
  ]);
  assert.equal(signal, null, 'Client terminated by ' + signal);
  return { code, signal, stdout, stderr };
}

export async function send(url, message, override = {}, method = 'POST') {
  const headers = {
    'content-type': 'application/json; charset=utf-8',
    accept: 'application/json, text/event-stream',
    'mcp-protocol-version': version,
    'mcp-method': message.method,
    'mcp-name': message.method === 'resources/read' ? message.params.uri : message.params?.name,
    ...override,
  };
  for (const name in headers) if (headers[name] === undefined) delete headers[name];
  const req = http(url, { method, headers, signal: AbortSignal.timeout(3000) });
  const response = once(req, 'response');
  req.end(method === 'POST' ? JSON.stringify(message) : undefined);
  const [res] = await response;
  return { status: res.statusCode, headers: res.headers, body: await text(res) };
}
