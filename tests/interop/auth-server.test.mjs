import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { once } from 'node:events';
import { request as http } from 'node:http';
import { text } from 'node:stream/consumers';
import test from 'node:test';
import {
  Client,
  InsufficientScopeError,
  SdkHttpError,
  StreamableHTTPClientTransport,
  discoverOAuthProtectedResourceMetadata,
  extractWWWAuthenticateParams,
} from '@modelcontextprotocol/client';
import { capabilities, info, request, version } from './harness.mjs';
import { send, startShipHttpServer } from './http-harness.mjs';

const options = { timeout: 15000 };
const rpc = { timeout: 5000 };
const issuer = 'https://issuer.example/tenant';
const fullToken = 'test-full-token-9f3c7a';
const readToken = 'test-read-token-4b2e8d';
const wrongToken = 'test-wrong-token-000000';
const secrets = [fullToken, readToken, wrongToken];
const textUri = 'test://static-text';
const counterUri = 'test://template/greetings/data';

const discover = request(1, 'server/discover');
const listTools = request(2, 'tools/list');
const readCounterReq = request(3, 'resources/read', { uri: counterUri });
const greetCall = request(4, 'tools/call', { name: 'greet', arguments: { name: 'Ship' } });
const notification = { jsonrpc: '2.0', method: 'notifications/example' };

const bearer = token => ({ authorization: `Bearer ${token}` });
const mediaType = header => (header ?? '').split(';', 1)[0].trim().toLowerCase();
const scopeList = scope => (scope ?? '').trim().split(/\s+/).filter(Boolean);
const metadataUrlOf = url => `${new URL(url).origin}/.well-known/oauth-protected-resource/mcp`;
const boundedFetch = (input, init) => fetch(input, { ...init, signal: init?.signal ?? AbortSignal.timeout(3000) });

function assertNoTextSecrets(value) {
  for (const secret of secrets) {
    assert.equal(value.includes(secret), false, 'Response leaked token material');
  }
}

function assertNoSecrets(res) {
  assertNoTextSecrets(res.body ?? '');
  const headerValues = Object.values(res.headers).flat().filter(v => typeof v === 'string').join('\n');
  assertNoTextSecrets(headerValues);
}

function assertChallenge(res, { status, metadataUrl, requiredMetadata = false, error, scope }) {
  assert.equal(res.status, status);
  assertNoSecrets(res);
  const header = res.headers['www-authenticate'];
  assert.equal(typeof header, 'string', `Expected WWW-Authenticate header, got ${JSON.stringify(header)}`);
  assert.match(header, /^Bearer\s+/i);
  const parsed = extractWWWAuthenticateParams(
    new Response(null, { status: res.status, headers: { 'www-authenticate': header } }),
  );
  if (requiredMetadata) {
    assert.equal(parsed.resourceMetadataUrl?.href, metadataUrl);
  } else if (parsed.resourceMetadataUrl) {
    assert.equal(parsed.resourceMetadataUrl.href, metadataUrl);
  }
  if (error !== undefined) assert.equal(parsed.error, error);
  if (scope !== undefined) {
    assert.ok(scopeList(parsed.scope).includes(scope), `Expected scope ${scope} in ${JSON.stringify(header)}`);
  }
  return parsed;
}

async function rawRequest(url, { method = 'GET', headers = {}, body } = {}) {
  const req = http(url, { method, headers, signal: AbortSignal.timeout(3000) });
  const response = once(req, 'response');
  req.end(body);
  const [res] = await response;
  return { status: res.statusCode, headers: res.headers, body: await text(res) };
}

function createAuthClient(t, url, token, customFetch) {
  const client = new Client(
    { name: 'ship-auth-interop', version: '1' },
    { versionNegotiation: { mode: { pin: version } } },
  );
  const transport = new StreamableHTTPClientTransport(new URL(url), {
    ...(token !== undefined ? { requestInit: { headers: { Authorization: `Bearer ${token}` } } } : {}),
    ...(customFetch ? { fetch: customFetch } : {}),
  });
  t.after(() => client.close());
  return { client, connect: () => client.connect(transport, rpc) };
}

async function readCounterViaClient(client) {
  const { contents } = await client.readResource({ uri: counterUri }, rpc);
  assert.equal(contents.length, 1);
  return JSON.parse(contents[0].text).count;
}

async function readCounterViaWire(url, token) {
  const res = await send(url, readCounterReq, bearer(token));
  assert.equal(res.status, 200);
  return JSON.parse(JSON.parse(res.body).result.contents[0].text).count;
}

test('protected resource metadata is public, matches endpoint, and enforces Host/Origin before metadata or auth', options, async t => {
  const { url } = await startShipHttpServer(t, ['--auth', issuer, '--http', '0'], {
    MCP_ACCESS_TOKEN: fullToken,
    MCP_READ_TOKEN: readToken,
  });
  const { origin } = new URL(url);
  const metadataUrl = metadataUrlOf(url);
  const expectedMetadata = {
    resource: url,
    authorization_servers: [issuer],
    scopes_supported: ['mcp:read', 'mcp:call'],
    bearer_methods_supported: ['header'],
  };

  const rawMeta = await rawRequest(metadataUrl);
  assert.equal(rawMeta.status, 200);
  assert.equal(mediaType(rawMeta.headers['content-type']), 'application/json');
  assertNoSecrets(rawMeta);
  assert.deepEqual(JSON.parse(rawMeta.body), expectedMetadata);

  const discovered = await discoverOAuthProtectedResourceMetadata(url, { protocolVersion: version }, boundedFetch);
  assert.deepEqual(discovered, expectedMetadata);

  const sameOriginMeta = await rawRequest(metadataUrl, { headers: { origin } });
  assert.equal(sameOriginMeta.status, 200);

  const badAuthorityOrOrigin = [
    { origin: 'null' },
    { origin: origin + '.example' },
    { origin: [origin, origin] },
    { host: 'other.example' },
  ];
  for (const bad of badAuthorityOrOrigin) {
    const metaRes = await rawRequest(metadataUrl, { headers: bad });
    assert.equal(metaRes.status, 403, `Expected 403 on metadata for ${JSON.stringify(bad)}`);
    assert.equal(metaRes.headers['www-authenticate'], undefined);
    assertNoSecrets(metaRes);

    for (const [target, extra] of [
      [url, {}],
      [url, bearer(wrongToken)],
      [url, { authorization: 'Basic dXNlcjpwYXNz' }],
      [`${url}?access_token=${encodeURIComponent(fullToken)}`, {}],
    ]) {
      const postRes = await send(target, discover, { ...extra, ...bad });
      assert.equal(postRes.status, 403, `Expected 403 before auth for ${JSON.stringify(bad)}`);
      assert.equal(postRes.headers['www-authenticate'], undefined);
      assertNoSecrets(postRes);
    }
  }

  const sameOriginPost = await send(url, discover, { ...bearer(readToken), origin });
  assert.equal(sameOriginPost.status, 200);
});

test('POST /mcp requires Bearer auth on every request, runs before malformed body, and leaks no secrets', options, async t => {
  const { url } = await startShipHttpServer(t, ['--auth', issuer, '--http', '0'], {
    MCP_ACCESS_TOKEN: fullToken,
    MCP_READ_TOKEN: readToken,
  });
  const metadataUrl = metadataUrlOf(url);

  for (const msg of [discover, listTools, greetCall, notification]) {
    const missing = await send(url, msg);
    assertChallenge(missing, { status: 401, metadataUrl, requiredMetadata: true, scope: 'mcp:read' });
  }

  for (const msg of [discover, greetCall]) {
    const invalid = await send(url, msg, bearer(wrongToken));
    assertChallenge(invalid, { status: 401, metadataUrl, error: 'invalid_token' });
  }

  for (const authorization of [
    'Basic dXNlcjpwYXNz',
    'Bearer',
    'Bearer   ',
    'Bearer bad token',
    `Bearer ${fullToken} extra`,
    [`Bearer ${fullToken}`, `Bearer ${readToken}`],
    [`Bearer ${fullToken}`, `Bearer ${fullToken}`],
  ]) {
    const malformed = await send(url, greetCall, { authorization });
    assert.equal(malformed.status, 400, `Expected 400 for ${JSON.stringify(authorization)}`);
    assertNoSecrets(malformed);
  }

  for (const [target, headers] of [
    [`${url}?access_token=${encodeURIComponent(fullToken)}`, {}],
    [`${url}?access_token=${encodeURIComponent(fullToken)}`, bearer(fullToken)],
    [`${url}?foo=1&access_token=${encodeURIComponent(readToken)}`, bearer(fullToken)],
  ]) {
    const queryTok = await send(target, greetCall, headers);
    assert.equal(queryTok.status, 400, `Expected 400 for query access_token on ${target}`);
    assertNoSecrets(queryTok);
  }

  const postHeaders = {
    'content-type': 'application/json; charset=utf-8',
    accept: 'application/json, text/event-stream',
    'mcp-protocol-version': version,
    'mcp-method': 'server/discover',
  };
  const missingMalformed = await rawRequest(url, { method: 'POST', headers: postHeaders, body: '{not-json' });
  assertChallenge(missingMalformed, { status: 401, metadataUrl, requiredMetadata: true, scope: 'mcp:read' });

  const invalidMalformed = await rawRequest(url, {
    method: 'POST', headers: { ...postHeaders, ...bearer(wrongToken) }, body: '{not-json',
  });
  assertChallenge(invalidMalformed, { status: 401, metadataUrl, error: 'invalid_token' });

  const badHeaderMalformed = await rawRequest(url, {
    method: 'POST', headers: { ...postHeaders, authorization: 'Basic dXNlcjpwYXNz' }, body: '{not-json',
  });
  assert.equal(badHeaderMalformed.status, 400);
  assert.equal(badHeaderMalformed.body.includes('-32700'), false);
  assertNoSecrets(badHeaderMalformed);

  const authedMalformed = await rawRequest(url, {
    method: 'POST', headers: { ...postHeaders, ...bearer(readToken) }, body: '{not-json',
  });
  assert.equal(authedMalformed.status, 400);
  assert.equal(JSON.parse(authedMalformed.body).error.code, -32700);

  const authedNote = await send(url, notification, bearer(readToken));
  assert.equal(authedNote.status, 202);
  assert.equal(await readCounterViaWire(url, readToken), 0, 'Denied greet calls must not dispatch');
});

for (const [label, serverArgs, expectedMediaType] of [
  ['JSON', ['--auth', issuer, '--http', '0'], 'application/json'],
  ['SSE', ['--auth', issuer, '--http', '0', '--sse'], 'text/event-stream'],
]) {
  test(`official TS client and wire checks enforce mcp:read and mcp:call without dispatching denied calls (${label})`, options, async t => {
    const { url } = await startShipHttpServer(t, serverArgs, {
      MCP_ACCESS_TOKEN: fullToken,
      MCP_READ_TOKEN: readToken,
    });
    const { origin } = new URL(url);
    const metadataUrl = metadataUrlOf(url);

    for (const [token, expected] of [
      [undefined, { status: 401, metadataUrl, requiredMetadata: true, scope: 'mcp:read' }],
      [wrongToken, { status: 401, metadataUrl, error: 'invalid_token' }],
    ]) {
      const seen = [];
      const spyFetch = async (input, init) => {
        const res = await fetch(input, init);
        const body = res.ok ? '' : await res.clone().text();
        seen.push({ status: res.status, headers: Object.fromEntries(res.headers.entries()), body });
        return res;
      };
      const unauth = createAuthClient(t, url, token, spyFetch);
      try {
        await assert.rejects(unauth.connect, err => {
          assert.ok(err instanceof SdkHttpError, `Expected SdkHttpError, got ${err}`);
          assert.equal(err.status, 401);
          assertNoTextSecrets(err.message);
          assertNoTextSecrets(err.data?.text ?? '');
          return true;
        });
      } finally {
        await unauth.client.close();
      }
      assert.equal(seen.length, 1);
      assertChallenge(seen[0], expected);
    }

    const read = createAuthClient(t, url, readToken);
    try {
      await read.connect();
      assert.deepEqual(read.client.getServerVersion(), info);
      assert.deepEqual(read.client.getServerCapabilities(), capabilities);

      const tools = await read.client.listTools(undefined, rpc);
      assert.deepEqual(tools.tools.map(item => item.name), ['greet', 'add']);
      const resources = await read.client.listResources(undefined, rpc);
      assert.ok(resources.resources.some(item => item.uri === textUri));
      const templates = await read.client.listResourceTemplates(undefined, rpc);
      assert.ok(templates.resourceTemplates.some(item => item.uriTemplate === 'test://template/{id}/data'));
      const prompts = await read.client.listPrompts(undefined, rpc);
      assert.ok(prompts.prompts.length > 0);
      const staticText = await read.client.readResource({ uri: textUri }, rpc);
      assert.equal(staticText.contents[0].text, 'This is the content of the static text resource.');
      assert.equal(await readCounterViaClient(read.client), 0);

      await assert.rejects(
        read.client.callTool({ name: 'greet', arguments: { name: 'Denied' } }, rpc),
        err => {
          assert.ok(err instanceof InsufficientScopeError, `Expected InsufficientScopeError, got ${err}`);
          assert.ok(scopeList(err.requiredScope).includes('mcp:call'), `Expected mcp:call in ${err.requiredScope}`);
          if (err.resourceMetadataUrl) assert.equal(err.resourceMetadataUrl.href, metadataUrl);
          assertNoTextSecrets(err.message);
          assertNoTextSecrets(err.errorDescription ?? '');
          return true;
        },
      );

      const wireDenied = await send(url, greetCall, bearer(readToken));
      assertChallenge(wireDenied, { status: 403, metadataUrl, error: 'insufficient_scope', scope: 'mcp:call' });

      const originDenied = await send(url, greetCall, { ...bearer(fullToken), origin: origin + '.example' });
      assert.equal(originDenied.status, 403);
      assert.equal(originDenied.headers['www-authenticate'], undefined);
      assertNoSecrets(originDenied);

      assert.equal(await readCounterViaClient(read.client), 0, 'Denied calls must not increment counter');

      const observed = [];
      const fullFetch = async (input, init) => {
        const reqHeaders = new Headers(init?.headers);
        const res = await fetch(input, init);
        observed.push({
          method: reqHeaders.get('mcp-method'),
          authorization: reqHeaders.get('authorization'),
          status: res.status,
          mediaType: mediaType(res.headers.get('content-type')),
        });
        return res;
      };
      const full = createAuthClient(t, url, fullToken, fullFetch);
      try {
        await full.connect();
        await full.client.listTools(undefined, rpc);
        const greeting = await full.client.callTool({ name: 'greet', arguments: { name: 'Ship' } }, rpc);
        assert.notEqual(greeting.isError, true);
        assert.deepEqual(greeting.content, [{ type: 'text', text: 'Hello, Ship!' }]);
      } finally {
        await full.client.close();
      }

      const greetExchange = observed.find(entry => entry.method === 'tools/call');
      assert.ok(greetExchange, 'Expected tools/call exchange');
      assert.equal(greetExchange.status, 200);
      assert.equal(greetExchange.mediaType, expectedMediaType);
      assert.ok(observed.every(entry => entry.authorization === `Bearer ${fullToken}`));

      assert.equal(await readCounterViaClient(read.client), 1);

      await assert.rejects(
        read.client.callTool({ name: 'greet', arguments: { name: 'StillDenied' } }, rpc),
        err => err instanceof InsufficientScopeError && scopeList(err.requiredScope).includes('mcp:call'),
      );
      assert.equal(await readCounterViaClient(read.client), 1);
    } finally {
      await read.client.close();
    }
  });
}

test('MCP_READ_TOKEN is optional when only MCP_ACCESS_TOKEN is configured', options, async t => {
  const { url } = await startShipHttpServer(t, ['--auth', issuer, '--http', '0'], {
    MCP_ACCESS_TOKEN: fullToken,
    MCP_READ_TOKEN: undefined,
  });
  const metadataUrl = metadataUrlOf(url);

  const rejected = await send(url, discover, bearer(readToken));
  assertChallenge(rejected, { status: 401, metadataUrl, error: 'invalid_token' });

  const full = createAuthClient(t, url, fullToken);
  try {
    await full.connect();
    const greeting = await full.client.callTool({ name: 'greet', arguments: { name: 'Solo' } }, rpc);
    assert.deepEqual(greeting.content, [{ type: 'text', text: 'Hello, Solo!' }]);
    assert.equal(await readCounterViaClient(full.client), 1);
  } finally {
    await full.client.close();
  }
});

test('greeter refuses missing, malformed or ambiguous credentials before advertising a URL', options, () => {
  for (const [access, read, args] of [
    [undefined, undefined, ['--auth', issuer, '--http', '0']],
    ['bad token', undefined, ['--auth', issuer, '--http', '0']],
    [fullToken, fullToken, ['--auth', issuer, '--http', '0']],
    [fullToken, 'bad token', ['--auth', issuer, '--http', '0']],
    [fullToken, undefined, ['--auth', 'https://issuer.example/tenant?query', '--http', '0']],
    [fullToken, undefined, ['--auth', issuer]],
  ]) {
    const env = { ...process.env, MCP_ACCESS_TOKEN: access, MCP_READ_TOKEN: read };
    const result = spawnSync(process.env.SERVER, args, { env, timeout: 2000, encoding: 'utf8' });
    assert.equal(result.status, 1);
    assert.equal(result.stdout, '');
    assert.ok(result.stderr.trim());
    assertNoTextSecrets(result.stderr);
    assert.equal(result.stderr.includes('bad token'), false);
  }
});
