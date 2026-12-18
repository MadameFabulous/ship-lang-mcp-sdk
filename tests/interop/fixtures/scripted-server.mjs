// Report received frames on stderr so the test can validate the actual client traffic.
import { createInterface } from 'node:readline';

const mode = process.argv[2];
const cache = { resultType: 'complete', ttlMs: 0, cacheScope: 'private' };
const discovery = { ...cache, supportedVersions: ['2026-07-28'], capabilities: { tools: {} } };
const tool = { name: 'echo', inputSchema: { type: 'object' } };

if (mode === 'stubborn') {
  console.error('PID', process.pid);
  process.on('SIGTERM', () => console.error('TERM'));
  // Keep the child alive after EOF. A fallback timer limits the test if cleanup fails.
  setTimeout(() => {
    console.error('fallback');
    process.exit(1);
  }, 4000);
}

for await (const line of createInterface({ input: process.stdin })) {
  console.error(line);
  const { id, method, params } = JSON.parse(line);
  if (method === 'notifications/cancelled') continue;
  if (mode === 'stall') {
    process.stdout.write('{"jsonrpc":');
    continue;
  }

  let result;
  if (method === 'server/discover') {
    result = discovery;
    if (mode === 'wrong-version') result.supportedVersions = ['2025-11-25'];
    if (mode === 'no-tools' || mode === 'stubborn') result.capabilities = {};
  } else if (method === 'tools/list') {
    result = { ...cache, tools: [tool] };
    if (mode === 'loop' || !('cursor' in params)) result = { ...cache, tools: [], nextCursor: '' };
  } else if (method === 'tools/call') {
    result = { resultType: 'complete', content: [{ type: 'text', text: params.arguments.text }] };
  }

  const frame = JSON.stringify({ jsonrpc: '2.0', id: mode === 'mismatch' ? String(id) : id, result });
  if (mode === 'truncated') {
    process.stdout.end(frame);
    process.stdin.destroy();
    break;
  }
  const notification = JSON.stringify({ jsonrpc: '2.0', method: 'notifications/custom' });
  process.stdout.write(notification + '\n' + frame + '\r\n');
}
console.error('EOF');
