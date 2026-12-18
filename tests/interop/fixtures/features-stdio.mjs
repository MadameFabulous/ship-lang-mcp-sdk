import path from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';
import { cacheBase, envelope, rpcError } from './catalog-scripted-http.mjs';

const fullCapabilities = {
  completions: {},
  tools: { listChanged: true },
  prompts: { listChanged: true },
  resources: { listChanged: true, subscribe: true },
};

export const fullDiscovery = { ...cacheBase, supportedVersions: ['2026-07-28'], capabilities: fullCapabilities };

export const subMeta = (id, extra = {}) => ({ 'io.modelcontextprotocol/subscriptionId': id, ...extra });
const wrongId = id => (typeof id === 'number' ? id + 99 : `${id}-wrong`);
const wrongTypeId = id => (typeof id === 'number' ? String(id) : 999);
export const notif = (method, params) => ({ jsonrpc: '2.0', method, params });
export const ack = (id, notifications, meta = subMeta(id)) =>
  notif('notifications/subscriptions/acknowledged', { _meta: meta, notifications });
export const graceful = (id, meta = subMeta(id), respId = id) =>
  envelope(respId, { resultType: 'complete', _meta: meta });

// Exercise the same malformed wire messages over both transports.
const complete = (id, completion) => envelope(id, { resultType: 'complete', completion });
export const badCompletions = {
  'rpc-32601': id => rpcError(id, -32601, 'Method not found'),
  'rpc-32602': id => rpcError(id, -32602, 'Invalid params'),
  'missing completion': id => complete(id),
  'non-string value': id => complete(id, { values: ['ok', 42] }),
  'over 100 values': id => complete(id, { values: Array(101).fill('v') }),
  'invalid total': id => complete(id, { values: ['a', 'b'], total: 1 }),
  'incorrect hasMore false': id => complete(id, { values: ['a'], total: 2, hasMore: false }),
  'incorrect hasMore true': id => complete(id, { values: ['a'], total: 1, hasMore: true }),
  'input_required': id => envelope(id, { resultType: 'input_required', inputRequests: [] }),
  'wrong id type': id => complete(wrongTypeId(id), { values: ['a'] }),
};

const tools = { toolsListChanged: true };
const toolEvent = (id, meta = subMeta(id)) => notif('notifications/tools/list_changed', { _meta: meta });
const updated = (id, uri) => notif('notifications/resources/updated', { _meta: subMeta(id), uri });
const ok = id => ack(id, tools);
export const badSubscriptions = {
  'before ack': id => [toolEvent(id), ok(id), graceful(id)],
  'premature result': id => [graceful(id)],
  'abrupt before ack': () => [],
  'abrupt after ack': id => [ok(id), toolEvent(id)],
  'duplicate ack': id => [ok(id), ok(id), graceful(id)],
  'unrequested ack': id => [ack(id, { promptsListChanged: true }), graceful(id)],
  'wrong ack id': id => [ack(id, tools, subMeta(wrongId(id))), graceful(id)],
  'wrong ack id type': id => [ack(id, tools, subMeta(wrongTypeId(id))), graceful(id)],
  'missing ack id': id => [ack(id, tools, {}), graceful(id)],
  'wrong event id': id => [ok(id), toolEvent(id, subMeta(wrongId(id))), graceful(id)],
  'wrong event id type': id => [ok(id), toolEvent(id, subMeta(wrongTypeId(id))), graceful(id)],
  'missing event id': id => [ok(id), toolEvent(id, {}), graceful(id)],
  'wrong result id': id => [ok(id), graceful(id, subMeta(id), wrongId(id))],
  'wrong result id type': id => [ok(id), graceful(id, subMeta(id), wrongTypeId(id))],
  'wrong result meta': id => [ok(id), graceful(id, subMeta(wrongId(id)))],
  'missing result meta': id => [ok(id), graceful(id, {})],
  'unrequested prompts': id => [ok(id), notif('notifications/prompts/list_changed', { _meta: subMeta(id) }), graceful(id)],
  'unrequested resources': id => [ok(id), notif('notifications/resources/list_changed', { _meta: subMeta(id) }), graceful(id)],
  'unrequested updates': id => [ok(id), updated(id, 'ship://docs/readme'), graceful(id)],
  'unrequested URI': id => [
    ack(id, { resourceSubscriptions: ['ship://docs/readme'] }), updated(id, 'ship://other/secret'), graceful(id),
  ],
  'rpc-32601': id => [rpcError(id, -32601, 'Subscriptions not supported')],
};

function writeJson(...messages) {
  if (messages.length) process.stdout.write(messages.map(m => JSON.stringify(m) + '\r\n').join(''));
}

async function runScripted(mode, submode) {
  const timers = [];
  const clearTimers = () => timers.forEach(clearTimeout);
  for await (const line of createInterface({ input: process.stdin })) {
    console.error('WIRE ' + line);
    const { id, method, params } = JSON.parse(line);
    if (method === 'notifications/cancelled') {
      clearTimers();
      continue;
    }

    if (method === 'server/discover') {
      const caps = mode === 'complete-no-cap' ? {} : fullCapabilities;
      writeJson(envelope(id, { ...fullDiscovery, capabilities: caps }));
      continue;
    }

    if (method === 'completion/complete') {
      if (mode === 'complete-stall') continue;
      if (mode === 'complete-no-cap') {
        writeJson(rpcError(id, -32601, 'Completions not supported'));
        continue;
      }
      if (mode === 'complete-ok') {
        const lang = params.context?.arguments?.language ?? 'none';
        writeJson(envelope(id, {
          resultType: 'complete',
          completion: { values: [`${lang}:${params.argument.value}-⚓`, 'flask'], total: 5, hasMore: true },
        }));
        continue;
      }
      if (mode === 'complete-bad') {
        writeJson(badCompletions[submode](id));
        continue;
      }
    }

    if (method === 'subscriptions/listen') {
      const filter = params.notifications;
      if (mode === 'sub-bad') {
        writeJson(...badSubscriptions[submode](id));
        if (submode.startsWith('abrupt')) {
          process.stdin.destroy();
          break;
        }
        continue;
      }
      if (mode === 'sub-graceful') {
        const note = toolEvent(id, subMeta(id, { 'example.com/note': 'Ship ⚓' }));
        const update = updated(id, 'ship://docs/readme');
        const events = {
          empty: [ack(id, filter)],
          partial: [ok(id), note],
          coalesced: [ack(id, filter), note, update],
          all: [ack(id, filter), note,
            notif('notifications/prompts/list_changed', { _meta: subMeta(id) }),
            notif('notifications/resources/list_changed', { _meta: subMeta(id) }), update],
        };
        writeJson(...events[submode], graceful(id));
        continue;
      }
      if (mode === 'sub-stream') {
        if (submode === 'stall-ack') continue;
        const change = seq => toolEvent(id, subMeta(id, { 'example.com/seq': seq }));
        if (submode === 'coalesced') writeJson(ack(id, filter), change(1), change(2), change(3));
        else writeJson(ack(id, filter));
        if (submode === 'paced') {
          for (let seq = 1; seq <= 5; seq++) timers.push(setTimeout(() => writeJson(change(seq)), seq * 25));
        }
        continue;
      }
    }

    writeJson(rpcError(id, -32601, `Unexpected method ${method}`));
  }

  clearTimers();
  console.error('EOF');
}

const isMain = process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1]);
if (isMain) {
  const mode = process.argv[2];
  setTimeout(() => process.exit(1), 10000).unref();
  if (mode === 'official') {
    // Scripted peers must reach discovery within the timeout they are testing.
    const { createOfficialFeaturesServer } = await import('./features-official.mjs');
    const { serveStdio } = await import('@modelcontextprotocol/server/stdio');
    serveStdio(createOfficialFeaturesServer, { legacy: 'reject' });
  } else {
    await runScripted(mode, process.argv[3]);
  }
}
