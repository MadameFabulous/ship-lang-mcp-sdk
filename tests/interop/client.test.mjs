import assert from 'node:assert/strict';
import test from 'node:test';
import { Client, ProtocolError, UnsupportedProtocolVersionError } from '@modelcontextprotocol/client';
import { StdioClientTransport } from '@modelcontextprotocol/client/stdio';
import { capabilities, info, version } from './harness.mjs';

const options = { timeout: 5000 };

function createClient(t, pin) {
  const client = new Client(
    { name: 'ship-interop', version: '1' },
    pin ? { versionNegotiation: { mode: { pin } } } : {},
  );
  const transport = new StdioClientTransport({ command: process.env.SERVER });
  t.after(() => client.close());
  return { client, connect: () => client.connect(transport, options) };
}

test('official client discovers, lists, calls and reports tool failures', options, async t => {
  const { client, connect } = createClient(t, version);
  await connect();
  assert.equal(client.getProtocolEra(), 'modern');
  assert.equal(client.getNegotiatedProtocolVersion(), version);
  assert.deepEqual(client.getServerVersion(), info);
  assert.deepEqual(client.getServerCapabilities(), capabilities);
  assert.deepEqual(client.getDiscoverResult().supportedVersions, [version]);

  const listed = await client.listTools(undefined, options);
  assert.deepEqual(listed.tools.map(tool => tool.name), ['greet', 'add']);
  const call = (name, args) => client.callTool({ name, arguments: args }, options);
  for (const name of ['Ship', 'Ship ⚓\nNext\t"quoted" \\ slash']) {
    const result = await call('greet', { name });
    assert.deepEqual(result.content, [{ type: 'text', text: `Hello, ${name}!` }]);
  }
  const sum = await call('add', { a: 19, b: 23 });
  assert.deepEqual(sum.structuredContent, { sum: 42 });
  assert.deepEqual(JSON.parse(sum.content[0].text), sum.structuredContent);
  assert.equal((await call('greet', { name: 42 })).isError, true);
  assert.equal((await call('add', { a: '19', b: 23 })).isError, true);
  await assert.rejects(call('unknown', {}), { code: -32602 });
});

test('default legacy negotiation names the supported revision', options, async t => {
  const { connect } = createClient(t);
  await assert.rejects(connect, err =>
    err instanceof ProtocolError && err.code === -32601 && err.message.includes(version));
});

test('unsupported modern pin fails with version negotiation data', options, async t => {
  const { connect } = createClient(t, '2099-01-01');
  await assert.rejects(connect, err => {
    assert.ok(err instanceof UnsupportedProtocolVersionError);
    assert.equal(err.code, -32022);
    assert.deepEqual(err.data, { requested: '2099-01-01', supported: [version] });
    return true;
  });
});
