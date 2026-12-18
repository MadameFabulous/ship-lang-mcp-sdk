import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { text } from 'node:stream/consumers';
import test from 'node:test';
import { parseLines, validate, version } from './harness.mjs';
import { startShipHttpServer } from './http-harness.mjs';
import {
  sha256Base64Url,
  startFakeAuthServer,
  startFakeMcpServer,
  startTrapServer,
} from './fixtures/auth-http.mjs';

const CLIENT_ID = 'ship-test-client';
const TEST_OPTS = { timeout: 20000 };

async function runOAuthClient(t, args, onPrompt, { env, timeout = 8000 } = {}) {
  assert.ok(process.env.CLIENT, 'CLIENT env var must point to the Ship client binary');
  const proc = spawn(process.env.CLIENT, args, {
    stdio: ['pipe', 'pipe', 'pipe'],
    env: env ?? process.env,
    timeout,
  });
  proc.stdin.on('error', () => {});
  t.after(() => proc.kill('SIGKILL'));
  if (!onPrompt) proc.stdin.end();

  const prompts = [];
  const diagnostics = [];
  const rawStderr = [];
  const readErr = (async () => {
    for await (const line of createInterface({ input: proc.stderr })) {
      rawStderr.push(line);
      let msg;
      try { msg = JSON.parse(line); } catch {}
      if (msg && typeof msg === 'object' && !Array.isArray(msg) &&
          (typeof msg.authorizationUrl === 'string' || Array.isArray(msg.registrationIssuers))) {
        prompts.push(msg);
        if (!onPrompt) {
          proc.stdin.end();
        } else {
          const reply = await onPrompt(msg, prompts.length - 1);
          if (reply === null) proc.stdin.end();
          else if (typeof reply === 'string') proc.stdin.write(reply + '\n');
        }
      } else if (line) {
        diagnostics.push(line);
      }
    }
  })();

  const [[code, signal], stdout] = await Promise.all([
    once(proc, 'close'),
    text(proc.stdout),
    readErr,
  ]);
  assert.equal(signal, null, `Client terminated by ${signal}`);
  return { code, stdout, stderr: rawStderr.join('\n'), prompts, diagnostics };
}

function oauthArgs(issuer, redirectUri, url, call, clientId = CLIENT_ID) {
  return [
    '--oauth', issuer, clientId, redirectUri,
    ...(call ? ['--call', call.name, JSON.stringify(call.args)] : []),
    '--http', url,
  ];
}

function assertMcpStdout(stdout, expectedGreetText) {
  const lines = parseLines(stdout);
  assert.equal(lines.length, expectedGreetText !== undefined ? 3 : 2);
  const [discover, listed, called] = lines;
  validate('DiscoverResult', discover);
  validate('ListToolsResult', listed);
  assert.equal(discover.resultType, 'complete');
  assert.equal(listed.resultType, 'complete');
  assert.deepEqual(listed.tools.map(tool => tool.name), ['greet']);
  if (expectedGreetText !== undefined) {
    validate('CallToolResult', called);
    assert.equal(called.resultType, 'complete');
    assert.deepEqual(called.content, [{ type: 'text', text: expectedGreetText }]);
  }
  return { discover, listed, called };
}

function assertFailed(run, expectedStderr, label, servers = []) {
  assert.notEqual(run.code, 0, `Expected failure for: ${label}`);
  assert.ok(run.stderr.trim().length > 0, `Expected non-empty stderr for: ${label}`);
  assert.match(run.stderr, expectedStderr, `${label}: unexpected stderr ${JSON.stringify(run.stderr)}`);
  for (const srv of servers) {
    assert.deepEqual(srv.unexpectedErrors, [], `${label}: fixture threw unexpected error`);
  }
}

function assertNoBearer(requests, label) {
  for (const r of requests) {
    assert.equal(r.headers.authorization, undefined, `${label} must not send Authorization header (${r.path})`);
    assert.equal((r.query ?? '').includes('access_token'), false, `${label} must not send token in query`);
  }
}

function assertNoSecrets({ stdout, stderr }, secrets) {
  for (const secret of secrets) {
    if (!secret) continue;
    assert.equal(stdout.includes(secret), false, 'Secret leaked to stdout');
    assert.equal(stderr.includes(secret), false, 'Secret leaked to stderr');
  }
}

function assertAuthUrl(authUrl, { endpoint, clientId = CLIENT_ID, redirectUri, resource, scopes }) {
  const u = new URL(authUrl);
  assert.equal(`${u.origin}${u.pathname}`, endpoint);
  const q = u.searchParams;
  assert.equal(q.get('response_type'), 'code');
  assert.equal(q.get('client_id'), clientId);
  assert.equal(q.get('redirect_uri'), redirectUri);
  assert.equal(q.get('code_challenge_method'), 'S256');
  const codeChallenge = q.get('code_challenge');
  const state = q.get('state');
  assert.ok(codeChallenge && codeChallenge.length >= 43, 'Expected non-empty S256 code_challenge');
  assert.ok(state && state.length > 0, 'Expected non-empty state');
  assert.equal(q.get('resource'), resource);

  const rawScope = q.get('scope');
  const actualScopes = rawScope ? rawScope.trim().split(/\s+/).filter(Boolean) : [];
  assert.equal(actualScopes.includes('offline_access'), false, 'Client must not automatically add offline_access');
  if (scopes === null) {
    assert.equal(rawScope, null, `Expected omitted scope param, got ${JSON.stringify(rawScope)}`);
  } else if (scopes !== undefined) {
    assert.deepEqual(new Set(actualScopes), new Set(scopes));
  }
  return { state, codeChallenge, scopes: actualScopes };
}

test('OAuth 2.1 PKCE S256 flow: discovery, prompt/callback, token exchange, retry, subsequent calls, no browsing, no offline_access', TEST_OPTS, async t => {
  const cbTrap = await startTrapServer(t);
  const as = await startFakeAuthServer(t, {
    issuerPath: '/tenant',
    metadataOverrides: { scopes_supported: ['mcp:read', 'offline_access'] },
    expectedClientId: CLIENT_ID,
    expectedRedirectUri: cbTrap.callbackUrl,
  });
  const rs = await startFakeMcpServer(t, {
    version,
    authServer: as,
    prmMode: 'header',
    prmScopes: ['mcp:read'],
    challengeScope: 'mcp:read',
    requiredScopes: { 'server/discover': ['mcp:read'], 'tools/list': ['mcp:read'], 'tools/call': ['mcp:read'] },
  });

  let authInfo;
  const run = await runOAuthClient(
    t,
    oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url, { name: 'greet', args: { name: 'Ship' } }),
    msg => {
      authInfo = assertAuthUrl(msg.authorizationUrl, {
        endpoint: as.authorizationEndpoint,
        redirectUri: cbTrap.callbackUrl,
        resource: rs.url,
        scopes: ['mcp:read'],
      });
      return as.authorize(msg.authorizationUrl).callbackUrl;
    },
  );

  assert.equal(run.code, 0, run.stderr);
  assert.deepEqual(run.diagnostics, []);
  assert.equal(run.prompts.length, 1);
  assert.equal(as.authorizeHits, 0, 'Client must not browse authorization_endpoint');
  assert.equal(cbTrap.hits.length, 0, 'Client must not hit redirect_uri');
  assert.deepEqual(as.tokenErrors, []);

  assert.equal(rs.prmRequests.length, 1);
  assert.equal(rs.prmRequests[0].path, '/.well-known/oauth-protected-resource/mcp');
  assertNoBearer(rs.prmRequests, 'PRM');

  assert.deepEqual(as.metadataRequests.map(r => r.path), ['/.well-known/oauth-authorization-server/tenant']);
  assertNoBearer(as.metadataRequests, 'AS metadata');

  assert.equal(as.tokenRequests.length, 1);
  const tokReq = as.tokenRequests[0];
  assert.equal(tokReq.method, 'POST');
  assert.ok(tokReq.contentType.toLowerCase().startsWith('application/x-www-form-urlencoded'));
  assert.equal(tokReq.headers.authorization, undefined);
  assert.equal(tokReq.params.grant_type, 'authorization_code');
  assert.equal(tokReq.params.client_id, CLIENT_ID);
  assert.equal(tokReq.params.redirect_uri, cbTrap.callbackUrl);
  assert.equal(tokReq.params.resource, rs.url);
  assert.equal(sha256Base64Url(tokReq.params.code_verifier), authInfo.codeChallenge);

  const token = as.issuedAccessTokens[0];
  assert.equal(rs.mcpRequests.length, 4);
  assert.equal(rs.mcpRequests[0].rpcMethod, 'server/discover');
  assert.equal(rs.mcpRequests[0].authorization, undefined);
  for (const [i, method] of ['server/discover', 'tools/list', 'tools/call'].entries()) {
    const req = rs.mcpRequests[i + 1];
    assert.equal(req.rpcMethod, method);
    assert.equal(req.authorization, `Bearer ${token}`);
    assert.equal(req.query, '');
  }

  assertMcpStdout(run.stdout, 'Hello, Ship!');
  assertNoSecrets(run, as.secrets());
});

test('metadata fallbacks: PRM path->root (exact /mcp resource) and AS OAuth->OIDC insert->OIDC append + root issuer', TEST_OPTS, async t => {
  const cbTrap = await startTrapServer(t);

  // Case A: no resource_metadata or scope in 401 -> PRM path 404 then root 200 (exact /mcp resource, scopes_supported)
  //         + AS OAuth path-insert 404 then OIDC path-insert 200.
  {
    const as = await startFakeAuthServer(t, {
      issuerPath: '/tenant',
      discoveryMode: 'oidc-insert',
      metadataOverrides: { scopes_supported: ['mcp:read', 'offline_access'] },
    });
    const rs = await startFakeMcpServer(t, {
      version,
      authServer: as,
      prmMode: 'root-fallback',
      prmScopes: ['mcp:read'],
      requiredScopes: { 'server/discover': ['mcp:read'], 'tools/list': ['mcp:read'] },
    });

    const run = await runOAuthClient(t, oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url), msg => {
      assertAuthUrl(msg.authorizationUrl, {
        endpoint: as.authorizationEndpoint,
        redirectUri: cbTrap.callbackUrl,
        resource: rs.url,
        scopes: ['mcp:read'],
      });
      return as.authorize(msg.authorizationUrl).callbackUrl;
    });
    assert.equal(run.code, 0, run.stderr);
    assert.deepEqual(run.diagnostics, []);
    assert.deepEqual(rs.prmRequests.map(r => r.path), [
      '/.well-known/oauth-protected-resource/mcp',
      '/.well-known/oauth-protected-resource',
    ]);
    assertNoBearer(rs.prmRequests, 'PRM root fallback');
    assert.deepEqual(as.metadataRequests.map(r => r.path), [
      '/.well-known/oauth-authorization-server/tenant',
      '/.well-known/openid-configuration/tenant',
    ]);
    assertNoBearer(as.metadataRequests, 'AS OIDC insert fallback');
    assertMcpStdout(run.stdout);
    assertNoSecrets(run, as.secrets());
  }

  // Case B: PRM path-inserted fallback (no root probe), no scopes_supported -> scope omitted,
  //         AS falls through OAuth + OIDC insert to OIDC path-append (/tenant/.well-known/openid-configuration).
  {
    const as = await startFakeAuthServer(t, {
      issuerPath: '/tenant',
      discoveryMode: 'oidc-append',
    });
    const rs = await startFakeMcpServer(t, {
      version,
      authServer: as,
      prmMode: 'path-fallback',
    });

    const run = await runOAuthClient(t, oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url), msg => {
      assertAuthUrl(msg.authorizationUrl, {
        endpoint: as.authorizationEndpoint,
        redirectUri: cbTrap.callbackUrl,
        resource: rs.url,
        scopes: null,
      });
      return as.authorize(msg.authorizationUrl).callbackUrl;
    });
    assert.equal(run.code, 0, run.stderr);
    assert.deepEqual(rs.prmRequests.map(r => r.path), ['/.well-known/oauth-protected-resource/mcp']);
    assertNoBearer(rs.prmRequests, 'PRM path fallback');
    assert.deepEqual(as.metadataRequests.map(r => r.path), [
      '/.well-known/oauth-authorization-server/tenant',
      '/.well-known/openid-configuration/tenant',
      '/tenant/.well-known/openid-configuration',
    ]);
    assertNoBearer(as.metadataRequests, 'AS OIDC append fallback');
    assertMcpStdout(run.stdout);
  }

  // Case C: Root issuer (no path) falling back from OAuth to OIDC root metadata.
  {
    const as = await startFakeAuthServer(t, {
      issuerPath: '',
      discoveryMode: 'oidc-insert',
    });
    const rs = await startFakeMcpServer(t, {
      version,
      authServer: as,
      prmMode: 'header',
    });

    const run = await runOAuthClient(t, oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url), msg =>
      as.authorize(msg.authorizationUrl).callbackUrl);
    assert.equal(run.code, 0, run.stderr);
    assert.deepEqual(as.metadataRequests.map(r => r.path), [
      '/.well-known/oauth-authorization-server',
      '/.well-known/openid-configuration',
    ]);
    assertNoBearer(as.metadataRequests, 'Root issuer OIDC fallback');
    assertMcpStdout(run.stdout);
  }
});

test('403 insufficient_scope step-up on tools/call computes scope union with fresh state and PKCE verifier', TEST_OPTS, async t => {
  const cbTrap = await startTrapServer(t);
  const as = await startFakeAuthServer(t, { issuerPath: '/tenant' });
  const rs = await startFakeMcpServer(t, {
    version,
    authServer: as,
    prmMode: 'header',
    challengeScope: 'mcp:read',
    requiredScopes: {
      'server/discover': ['mcp:read'],
      'tools/list': ['mcp:read'],
      'tools/call': ['mcp:write'],
    },
  });

  const seenAuth = [];
  const run = await runOAuthClient(
    t,
    oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url, { name: 'greet', args: { name: 'StepUp' } }),
    (msg, index) => {
      const expectedScopes = index === 0 ? ['mcp:read'] : ['mcp:read', 'mcp:write'];
      const info = assertAuthUrl(msg.authorizationUrl, {
        endpoint: as.authorizationEndpoint,
        redirectUri: cbTrap.callbackUrl,
        resource: rs.url,
        scopes: expectedScopes,
      });
      seenAuth.push(info);
      return as.authorize(msg.authorizationUrl).callbackUrl;
    },
  );

  assert.equal(run.code, 0, run.stderr);
  assert.deepEqual(run.diagnostics, []);
  assert.equal(run.prompts.length, 2);
  assert.equal(as.authorizeHits, 0);
  assert.deepEqual(as.tokenErrors, []);
  assertNoBearer(rs.prmRequests, 'Step-up PRM');
  assertNoBearer(as.metadataRequests, 'Step-up AS metadata');

  assert.notEqual(seenAuth[1].state, seenAuth[0].state, 'Step-up must use a fresh state');
  assert.notEqual(seenAuth[1].codeChallenge, seenAuth[0].codeChallenge, 'Step-up must use a fresh PKCE challenge');
  assert.equal(as.tokenRequests.length, 2);
  assert.notEqual(
    as.tokenRequests[1].params.code_verifier,
    as.tokenRequests[0].params.code_verifier,
    'Step-up must use a fresh PKCE verifier',
  );

  const [t1, t2] = as.issuedAccessTokens;
  assert.notEqual(t2, t1);
  const calls = rs.mcpRequests.filter(r => r.rpcMethod === 'tools/call');
  assert.equal(calls.length, 2);
  assert.equal(calls[0].authorization, `Bearer ${t1}`);
  assert.equal(calls[1].authorization, `Bearer ${t2}`);

  assertMcpStdout(run.stdout, 'Hello, StepUp!');
  assertNoSecrets(run, as.secrets());
});

test('401 invalid_token uses refresh_token grant without reprompting and retries with rotated access token', TEST_OPTS, async t => {
  const cbTrap = await startTrapServer(t);
  const as = await startFakeAuthServer(t, {
    issuerPath: '/tenant',
    issueRefreshToken: true,
    expectedClientId: CLIENT_ID,
  });

  let revokedOnce = false;
  const rs = await startFakeMcpServer(t, {
    version,
    authServer: as,
    prmMode: 'header',
    challengeScope: 'mcp:read',
    mcpHandler(entry) {
      if (entry.rpcMethod === 'tools/list' && entry.bearer && !revokedOnce) {
        revokedOnce = true;
        as.revokeToken(entry.bearer);
      }
      return false;
    },
  });

  const run = await runOAuthClient(
    t,
    oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url, { name: 'greet', args: { name: 'Refreshed' } }),
    msg => as.authorize(msg.authorizationUrl).callbackUrl,
  );

  assert.equal(run.code, 0, run.stderr);
  assert.deepEqual(run.diagnostics, []);
  assert.equal(run.prompts.length, 1, 'Refresh must not trigger a second interactive prompt');
  assert.deepEqual(as.tokenErrors, []);
  assertNoBearer(rs.prmRequests, 'Refresh PRM');
  assertNoBearer(as.metadataRequests, 'Refresh AS metadata');

  assert.equal(as.tokenRequests.length, 2);
  const [authReq, refreshReq] = as.tokenRequests;
  assert.equal(authReq.params.grant_type, 'authorization_code');
  assert.equal(refreshReq.params.grant_type, 'refresh_token');
  assert.equal(refreshReq.params.refresh_token, as.issuedRefreshTokens[0]);
  assert.equal(refreshReq.params.client_id, CLIENT_ID);
  assert.equal(refreshReq.params.resource, rs.url);
  assert.equal(refreshReq.headers.authorization, undefined);
  assert.ok(refreshReq.contentType.toLowerCase().startsWith('application/x-www-form-urlencoded'));

  const [t1, t2] = as.issuedAccessTokens;
  assert.notEqual(t2, t1);
  const listReqs = rs.mcpRequests.filter(r => r.rpcMethod === 'tools/list');
  assert.equal(listReqs.length, 2);
  assert.equal(listReqs[0].authorization, `Bearer ${t1}`);
  assert.equal(listReqs[1].authorization, `Bearer ${t2}`);
  const callReq = rs.mcpRequests.find(r => r.rpcMethod === 'tools/call');
  assert.equal(callReq.authorization, `Bearer ${t2}`);

  assertMcpStdout(run.stdout, 'Hello, Refreshed!');
  assertNoSecrets(run, as.secrets());
});

test('discovery & metadata contract rejections: PRM origin, resource mismatch, exact issuer, missing S256, AS endpoint origins', TEST_OPTS, async t => {
  const trap = await startTrapServer(t);

  const cases = [
    {
      name: 'cross-origin PRM resource_metadata URL',
      expectedStderr: /OAuth endpoint must use its configured origin and omit access tokens/,
      setup: async () => {
        const as = await startFakeAuthServer(t);
        const rs = await startFakeMcpServer(t, { version, authServer: as, prmHeaderUrl: trap.url });
        return { as, rs, check: () => assert.equal(trap.hits.length, 0, 'Must not fetch cross-origin PRM') };
      },
    },
    {
      name: 'PRM resource mismatch',
      expectedStderr: /Protected resource metadata resource does not match requested MCP endpoint/,
      setup: async () => {
        const as = await startFakeAuthServer(t);
        const rs = await startFakeMcpServer(t, {
          version,
          authServer: as,
          prmOverrides: base => ({ resource: `${base.resource}/other` }),
        });
        return { as, rs, check: () => assert.equal(as.metadataRequests.length, 0) };
      },
    },
    {
      name: 'PRM authorization_servers trailing-slash mismatch against pinned issuer',
      expectedStderr: /Protected resource does not list the selected OAuth issuer/,
      setup: async () => {
        const as = await startFakeAuthServer(t);
        const rs = await startFakeMcpServer(t, { version, authServer: as, prmOverrides: { authorization_servers: [`${as.issuer}/`] } });
        return { as, rs, check: () => assert.equal(as.metadataRequests.length, 0) };
      },
    },
    {
      name: 'AS metadata issuer trailing-slash mismatch',
      expectedStderr: /Authorization server metadata issuer does not match expected issuer/,
      setup: async () => {
        const as = await startFakeAuthServer(t, {
          metadataOverrides: base => ({ issuer: `${base.issuer}/` }),
        });
        const rs = await startFakeMcpServer(t, { version, authServer: as });
        return { as, rs };
      },
    },
    {
      name: 'AS metadata omits code_challenge_methods_supported',
      expectedStderr: /Authorization server metadata missing code_challenge_methods_supported/,
      setup: async () => {
        const as = await startFakeAuthServer(t, { metadataOverrides: { code_challenge_methods_supported: undefined } });
        const rs = await startFakeMcpServer(t, { version, authServer: as });
        return { as, rs };
      },
    },
    {
      name: 'AS metadata lacks S256 (only plain)',
      expectedStderr: /Authorization server metadata must support S256 PKCE/,
      setup: async () => {
        const as = await startFakeAuthServer(t, { metadataOverrides: { code_challenge_methods_supported: ['plain'] } });
        const rs = await startFakeMcpServer(t, { version, authServer: as });
        return { as, rs };
      },
    },
    {
      name: 'AS authorization_endpoint different origin from issuer',
      expectedStderr: /OAuth endpoint must use its configured origin and omit access tokens/,
      setup: async () => {
        const as = await startFakeAuthServer(t, { metadataOverrides: { authorization_endpoint: `${trap.origin}/tenant/authorize` } });
        const rs = await startFakeMcpServer(t, { version, authServer: as });
        return { as, rs, check: () => assert.equal(trap.hits.length, 0) };
      },
    },
    {
      name: 'AS token_endpoint different origin from issuer',
      expectedStderr: /OAuth endpoint must use its configured origin and omit access tokens/,
      setup: async () => {
        const as = await startFakeAuthServer(t, { metadataOverrides: { token_endpoint: `${trap.origin}/tenant/token` } });
        const rs = await startFakeMcpServer(t, { version, authServer: as });
        return { as, rs, check: () => assert.equal(trap.hits.length, 0) };
      },
    },
  ];

  for (const c of cases) {
    const trapBefore = trap.hits.length;
    const { as, rs, check } = await c.setup();
    const run = await runOAuthClient(t, oauthArgs(as.issuer, trap.callbackUrl, rs.url));
    assertFailed(run, c.expectedStderr, c.name, [as, rs, trap]);
    assert.equal(run.prompts.length, 0, `Must not prompt for: ${c.name}`);
    assert.equal(as.tokenRequests.length, 0, `Must not call token endpoint for: ${c.name}`);
    assert.equal(trap.hits.length, trapBefore, `Must not contact trap origin for: ${c.name}`);
    if (check) check();
  }
});

test('callback validation: bad state, exact iss (RFC 9207) including error suppression, and absent iss when unsupported', TEST_OPTS, async t => {
  const cbTrap = await startTrapServer(t);

  const rejectCases = [
    {
      name: 'wrong state',
      issSupported: true,
      expectedStderr: /OAuth callback state mismatch/,
      overrides: () => ({ state: 'wrong-state-value' }),
    },
    {
      name: 'missing state',
      issSupported: true,
      expectedStderr: /OAuth callback missing state parameter/,
      overrides: () => ({ omitState: true }),
    },
    {
      name: 'iss trailing slash mismatch (supported=true)',
      issSupported: true,
      expectedStderr: /OAuth callback issuer mismatch/,
      overrides: as => ({ iss: `${as.issuer}/` }),
    },
    {
      name: 'iss uppercase scheme mismatch (supported=true)',
      issSupported: true,
      expectedStderr: /OAuth callback issuer mismatch/,
      overrides: as => ({ iss: as.issuer.replace('http://', 'HTTP://') }),
    },
    {
      name: 'missing iss when authorization_response_iss_parameter_supported=true',
      issSupported: true,
      expectedStderr: /OAuth callback missing required issuer parameter/,
      overrides: () => ({ omitIss: true }),
    },
    {
      name: 'mismatched iss on code callback even when authorization_response_iss_parameter_supported=false',
      issSupported: false,
      expectedStderr: /OAuth callback issuer mismatch/,
      overrides: as => ({ iss: `${as.issuer}/evil` }),
    },
    {
      name: 'mismatched iss on error callback when authorization_response_iss_parameter_supported=false + suppress error_description',
      issSupported: false,
      expectedStderr: /OAuth callback issuer mismatch/,
      overrides: as => ({
        iss: `${as.issuer}/evil`,
        error: 'access_denied',
        errorDescription: 'ATTACKER_SPOOFED_DESCRIPTION_999',
      }),
      extraCheck: run => {
        assert.equal(run.stderr.includes('ATTACKER_SPOOFED_DESCRIPTION_999'), false, 'Must not display error_description on iss mismatch');
      },
    },
  ];

  for (const c of rejectCases) {
    const as = await startFakeAuthServer(t, {
      metadataOverrides: { authorization_response_iss_parameter_supported: c.issSupported },
    });
    const rs = await startFakeMcpServer(t, { version, authServer: as });
    const run = await runOAuthClient(t, oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url), msg =>
      as.authorize(msg.authorizationUrl, c.overrides(as)).callbackUrl);
    assertFailed(run, c.expectedStderr, c.name, [as, rs, cbTrap]);
    assert.equal(run.prompts.length, 1, `Expected 1 prompt for: ${c.name}`);
    assert.equal(as.tokenRequests.length, 0, `Must not transmit code to token endpoint for: ${c.name}`);
    assertNoSecrets(run, as.secrets());
    if (c.extraCheck) c.extraCheck(run);
  }

  // RFC 9207 table row 4: authorization_response_iss_parameter_supported=false and absent iss -> proceed.
  {
    const as = await startFakeAuthServer(t, {
      metadataOverrides: { authorization_response_iss_parameter_supported: false },
    });
    const rs = await startFakeMcpServer(t, { version, authServer: as });
    const run = await runOAuthClient(t, oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url), msg =>
      as.authorize(msg.authorizationUrl, { omitIss: true }).callbackUrl);
    assert.equal(run.code, 0, run.stderr);
    assert.equal(as.tokenRequests.length, 1);
    assertMcpStdout(run.stdout);
  }
});

test('bounded repeat attempts (401 loop, 403 insufficient_scope loop) and no credential leaks on errors', TEST_OPTS, async t => {
  const cbTrap = await startTrapServer(t);

  // Case A: Repeated 401 invalid_token on tools/list even after refresh_token rotation.
  {
    const as = await startFakeAuthServer(t, { issuerPath: '/tenant', issueRefreshToken: true });
    const rs = await startFakeMcpServer(t, {
      version,
      authServer: as,
      prmMode: 'header',
      mcpHandler(entry, res, { sendUnauthorized }) {
        if (entry.rpcMethod === 'tools/list') {
          sendUnauthorized(res, { error: 'invalid_token', error_description: 'Always invalid' });
          return true;
        }
        return false;
      },
    });
    const run = await runOAuthClient(t, oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url), (msg, idx) =>
      idx < 6 ? as.authorize(msg.authorizationUrl).callbackUrl : null);
    assertFailed(run, /Repeated HTTP 401 authorization challenge/, '401 invalid_token loop', [as, rs, cbTrap]);
    assert.ok(run.prompts.length >= 1 && run.prompts.length <= 3, `Expected bounded prompts (1..3), got ${run.prompts.length}`);
    assert.ok(as.tokenRequests.length >= 2 && as.tokenRequests.length <= 5, `Expected bounded token requests (2..5), got ${as.tokenRequests.length}`);
    assertNoSecrets(run, as.secrets());
  }

  // Case B: Repeated 403 insufficient_scope on tools/call even after step-up grants scope.
  {
    const as = await startFakeAuthServer(t, { issuerPath: '/tenant' });
    const rs = await startFakeMcpServer(t, {
      version,
      authServer: as,
      prmMode: 'header',
      challengeScope: 'mcp:read',
      mcpHandler(entry, res, { sendInsufficientScope }) {
        if (entry.rpcMethod === 'tools/call') {
          sendInsufficientScope(res, ['mcp:write'], 'Still insufficient');
          return true;
        }
        return false;
      },
    });
    const run = await runOAuthClient(
      t,
      oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url, { name: 'greet', args: { name: 'Loop' } }),
      (msg, idx) => (idx < 6 ? as.authorize(msg.authorizationUrl).callbackUrl : null),
    );
    assertFailed(run, /Repeated HTTP 403 authorization challenge|MCP resource rejected already granted scopes/, '403 insufficient_scope loop', [as, rs, cbTrap]);
    assert.ok(run.prompts.length >= 2 && run.prompts.length <= 4, `Expected bounded step-up prompts (2..4), got ${run.prompts.length}`);
    assert.ok(as.tokenRequests.length >= 2 && as.tokenRequests.length <= 4, `Expected bounded token requests (2..4), got ${as.tokenRequests.length}`);
    assertNoSecrets(run, as.secrets());
  }

  // Case C: Post-auth HTTP 500 error must not leak access_token, refresh_token, code, or code_verifier.
  {
    const as = await startFakeAuthServer(t, { issuerPath: '/tenant', issueRefreshToken: true });
    const rs = await startFakeMcpServer(t, {
      version,
      authServer: as,
      prmMode: 'header',
      mcpHandler(entry, res, { sendJson }) {
        if (entry.rpcMethod === 'tools/call') {
          sendJson(res, { error: 'backend_boom' }, 500);
          return true;
        }
        return false;
      },
    });
    const run = await runOAuthClient(
      t,
      oauthArgs(as.issuer, cbTrap.callbackUrl, rs.url, { name: 'greet', args: { name: 'Boom' } }),
      msg => as.authorize(msg.authorizationUrl).callbackUrl,
    );
    assertFailed(run, /MCP transport failed: Unexpected HTTP 500 response/, 'post-auth HTTP 500', [as, rs, cbTrap]);
    assert.equal(as.issuedAccessTokens.length, 1);
    assert.equal(as.issuedRefreshTokens.length, 1);
    assertNoSecrets(run, as.secrets());
  }
});

test('HTTP failures and no redirects on MCP, PRM, AS metadata, and token endpoints', TEST_OPTS, async t => {
  const trap = await startTrapServer(t);

  // 1. MCP endpoint 302 redirect -> never followed.
  {
    const as = await startFakeAuthServer(t);
    const rs = await startFakeMcpServer(t, {
      version,
      authServer: as,
      mcpHandler(_entry, res) {
        res.writeHead(302, { location: trap.url });
        res.end();
        return true;
      },
    });
    const run = await runOAuthClient(t, oauthArgs(as.issuer, trap.callbackUrl, rs.url));
    assertFailed(run, /MCP transport failed: Unexpected HTTP 302 response/, 'MCP endpoint 302 redirect', [as, rs, trap]);
    assert.equal(trap.hits.length, 0);
  }

  // 2. PRM endpoint 302 redirect -> never followed.
  {
    const as = await startFakeAuthServer(t);
    const rs = await startFakeMcpServer(t, { version, authServer: as, prmMode: 'redirect', redirectTarget: trap.url });
    const run = await runOAuthClient(t, oauthArgs(as.issuer, trap.callbackUrl, rs.url));
    assertFailed(run, /OAuth endpoint returned HTTP 302/, 'PRM endpoint 302 redirect', [as, rs, trap]);
    assert.equal(run.prompts.length, 0);
    assert.equal(trap.hits.length, 0);
  }

  // 3. AS metadata endpoints 302 redirect -> never followed.
  {
    const as = await startFakeAuthServer(t, { discoveryMode: 'redirect', redirectTarget: trap.url });
    const rs = await startFakeMcpServer(t, { version, authServer: as });
    const run = await runOAuthClient(t, oauthArgs(as.issuer, trap.callbackUrl, rs.url));
    assertFailed(run, /OAuth endpoint returned HTTP 302/, 'AS metadata 302 redirect', [as, rs, trap]);
    assert.equal(run.prompts.length, 0);
    assert.equal(trap.hits.length, 0);
  }

  // 4. Token endpoint 302 redirect -> never followed and no secret leak.
  {
    const as = await startFakeAuthServer(t, { tokenStatus: 302, redirectTarget: trap.url });
    const rs = await startFakeMcpServer(t, { version, authServer: as });
    const run = await runOAuthClient(t, oauthArgs(as.issuer, trap.callbackUrl, rs.url), msg =>
      as.authorize(msg.authorizationUrl).callbackUrl);
    assertFailed(run, /OAuth endpoint returned HTTP 302/, 'token endpoint 302 redirect', [as, rs, trap]);
    assert.equal(as.tokenRequests.length, 1);
    assert.equal(trap.hits.length, 0);
    assertNoSecrets(run, as.secrets());
  }

  // 5. Token endpoint 400 invalid_grant -> fails cleanly without leaking verifier/code.
  {
    const as = await startFakeAuthServer(t, { tokenStatus: 400, tokenBody: { error: 'invalid_grant' } });
    const rs = await startFakeMcpServer(t, { version, authServer: as });
    const run = await runOAuthClient(t, oauthArgs(as.issuer, trap.callbackUrl, rs.url), msg =>
      as.authorize(msg.authorizationUrl).callbackUrl);
    assertFailed(run, /OAuth endpoint returned HTTP 400/, 'token endpoint 400 invalid_grant', [as, rs, trap]);
    assert.equal(as.tokenRequests.length, 1);
    assertNoSecrets(run, as.secrets());
  }

  // 6. PRM endpoint 500 error -> fails cleanly before prompt.
  {
    const as = await startFakeAuthServer(t);
    const rs = await startFakeMcpServer(t, { version, authServer: as, prmMode: 'error', prmStatus: 500 });
    const run = await runOAuthClient(t, oauthArgs(as.issuer, trap.callbackUrl, rs.url));
    assertFailed(run, /OAuth endpoint returned HTTP 500/, 'PRM endpoint 500 error', [as, rs, trap]);
    assert.equal(run.prompts.length, 0);
  }
});

test('CLI alternative --bearer-env NAME --http URL: sends Bearer, rejects missing/empty env, does not prompt or leak on 401', TEST_OPTS, async t => {
  const secret = `ship_static_bearer_${randomBytes(8).toString('hex')}`;
  const rs = await startFakeMcpServer(t, { version, staticBearer: secret });

  // 1. Success without --call
  {
    const run = await runOAuthClient(
      t,
      ['--bearer-env', 'SHIP_TEST_BEARER', '--http', rs.url],
      undefined,
      { env: { ...process.env, SHIP_TEST_BEARER: secret } },
    );
    assert.equal(run.code, 0, run.stderr);
    assert.equal(run.stderr, '');
    assertMcpStdout(run.stdout);
    assert.equal(rs.prmRequests.length, 0);
    assert.equal(rs.mcpRequests.length, 2);
    for (const r of rs.mcpRequests) {
      assert.equal(r.authorization, `Bearer ${secret}`);
      assert.equal(r.query, '');
    }
    assertNoSecrets(run, [secret]);
  }

  // 2. Success with --call
  {
    const before = rs.mcpRequests.length;
    const run = await runOAuthClient(
      t,
      ['--bearer-env', 'SHIP_TEST_BEARER', '--call', 'greet', JSON.stringify({ name: 'Env' }), '--http', rs.url],
      undefined,
      { env: { ...process.env, SHIP_TEST_BEARER: secret } },
    );
    assert.equal(run.code, 0, run.stderr);
    assert.equal(run.stderr, '');
    assertMcpStdout(run.stdout, 'Hello, Env!');
    const added = rs.mcpRequests.slice(before);
    assert.deepEqual(added.map(r => r.rpcMethod), ['server/discover', 'tools/list', 'tools/call']);
    for (const r of added) assert.equal(r.authorization, `Bearer ${secret}`);
    assertNoSecrets(run, [secret]);
  }

  // 3. Unset or empty env var fails cleanly without contacting server
  for (const [envVal, expectedStderr] of [
    [undefined, /Set the environment variable specified by --bearer-env/],
    ['', /Expected a valid Bearer token in the environment/],
  ]) {
    const before = rs.mcpRequests.length;
    const env = { ...process.env };
    if (envVal === undefined) delete env.SHIP_TEST_BEARER;
    else env.SHIP_TEST_BEARER = envVal;
    const run = await runOAuthClient(t, ['--bearer-env', 'SHIP_TEST_BEARER', '--http', rs.url], undefined, { env });
    assertFailed(run, expectedStderr, `bearer env ${JSON.stringify(envVal)}`, [rs]);
    assert.equal(rs.mcpRequests.length, before, 'Must fail before sending MCP requests when bearer env is missing/empty');
  }

  // 4. 401 with --bearer-env fails cleanly without interactive OAuth prompt, PRM fetch, or secret leak
  {
    const wrong = `ship_wrong_bearer_${randomBytes(8).toString('hex')}`;
    const run = await runOAuthClient(
      t,
      ['--bearer-env', 'SHIP_TEST_BEARER', '--http', rs.url],
      undefined,
      { env: { ...process.env, SHIP_TEST_BEARER: wrong } },
    );
    assertFailed(run, /MCP transport failed: HTTP 401 authorization failed/, '401 with --bearer-env', [rs]);
    assert.equal(run.prompts.length, 0);
    assert.equal(rs.prmRequests.length, 0);
    assertNoSecrets(run, [wrong, secret]);
  }
});

test('native client and protected greeter step up once across pages and SSE tool events', TEST_OPTS, async t => {
  const read = randomBytes(32).toString('hex');
  const write = randomBytes(32).toString('hex');
  const as = await startFakeAuthServer(t, {
    tokenResponseOverrides: ({ scope }) => ({ access_token: parseScope(scope).includes('mcp:call') ? write : read }),
  });
  const { url } = await startShipHttpServer(t, ['--auth', as.issuer, '--page-size', '1', '--events', '--http', '0'], {
    MCP_ACCESS_TOKEN: write, MCP_READ_TOKEN: read,
  });
  const scopes = [];
  const run = await runOAuthClient(t, [
    '--progress', ...oauthArgs(as.issuer, 'http://localhost:8090/callback', url, { name: 'greet', args: { name: 'Ship' } }),
  ], msg => {
    const { params, callbackUrl } = as.authorize(msg.authorizationUrl);
    scopes.push(parseScope(params.scope));
    return callbackUrl;
  });
  assert.equal(run.code, 0, run.stderr);
  assert.deepEqual(scopes, [['mcp:read'], ['mcp:read', 'mcp:call']]);
  const results = parseLines(run.stdout);
  assert.equal(results.length, 6);
  assert.equal(results.at(-1).content[0].text, 'Hello, Ship!');
  assert.deepEqual(run.diagnostics.map(line => JSON.parse(line).params.progress), [0, 1]);
  assertNoSecrets(run, [read, write, ...as.secrets()]);
});

function parseScope(scope) {
  return scope?.split(' ') ?? [];
}

test('a changed authorization server stops a refresh before credentials are reused', TEST_OPTS, async t => {
  const as = await startFakeAuthServer(t, { issueRefreshToken: true });
  const other = await startTrapServer(t);
  let moved = false;
  const rs = await startFakeMcpServer(t, {
    authServer: as,
    prmOverrides: () => moved ? { authorization_servers: [other.origin] } : {},
    mcpHandler(entry, res, { sendUnauthorized }) {
      if (entry.rpcMethod !== 'tools/list') return false;
      moved = true;
      sendUnauthorized(res, { error: 'invalid_token' });
      return true;
    },
  });
  const run = await runOAuthClient(t, oauthArgs(as.issuer, other.callbackUrl, rs.url),
    msg => as.authorize(msg.authorizationUrl).callbackUrl);
  assertFailed(run, /Protected resource does not list the selected OAuth issuer/, 'changed authorization server', [as, rs, other]);
  assert.equal(run.prompts.length, 1);
  assert.equal(rs.prmRequests.length, 2);
  assertNoBearer(rs.prmRequests, 'issuer change');
  assert.equal(as.tokenRequests.length, 1);
  assert.equal(other.hits.length, 0);
  assertNoSecrets(run, as.secrets());
});

test('client ID metadata support and offline access require the corresponding issuer capabilities', TEST_OPTS, async t => {
  const redirect = 'http://localhost:8090/callback';
  const id = 'https://client.example/oauth/metadata.json';
  for (const [cimd, offline, optIn] of [[false, true, true], [true, true, true], [true, true, false], [true, false, true]]) {
    const as = await startFakeAuthServer(t, {
      expectedClientId: id,
      metadataOverrides: {
        client_id_metadata_document_supported: cimd,
        scopes_supported: offline ? ['read', 'offline_access'] : ['read'],
      },
    });
    const rs = await startFakeMcpServer(t, { authServer: as, challengeScope: 'read offline_access' });
    const args = oauthArgs(as.issuer, redirect, rs.url, undefined, id);
    if (optIn) args.splice(4, 0, '--offline-access');
    const run = await runOAuthClient(t, args, msg => as.authorize(msg.authorizationUrl).callbackUrl);
    if (cimd) {
      assert.equal(run.code, 0, run.stderr);
      const q = new URL(run.prompts[0].authorizationUrl).searchParams;
      assert.equal(q.get('client_id'), id);
      assert.equal(q.get('scope'), offline && optIn ? 'read offline_access' : 'read');
    } else {
      assertFailed(run, /Issuer does not support client ID metadata documents/, 'client ID metadata unsupported', [as, rs]);
      assert.equal(run.prompts.length, 0);
      assert.equal(as.tokenRequests.length, 0);
    }
    assertNoSecrets(run, as.secrets());
  }
});

test('confidential client credentials go only to the pinned token endpoint using the registered method', TEST_OPTS, async t => {
  for (const method of ['client_secret_basic', 'client_secret_post']) {
    const secret = randomBytes(24).toString('hex');
    const token = randomBytes(24).toString('hex');
    const as = await startFakeAuthServer(t, {
      metadataOverrides: { token_endpoint_auth_methods_supported: [method] },
      tokenStatus: 200,
      tokenBody: { access_token: token, token_type: 'Bearer' },
    });
    const rs = await startFakeMcpServer(t, { authServer: as, staticBearer: token });
    const args = oauthArgs(as.issuer, 'http://localhost:8090/callback', rs.url);
    args.splice(4, 0, '--client-secret-env', method, 'SHIP_TEST_SECRET');
    const run = await runOAuthClient(t, args, msg => as.authorize(msg.authorizationUrl).callbackUrl, {
      env: { ...process.env, SHIP_TEST_SECRET: secret },
    });
    assert.equal(run.code, 0, run.stderr);
    const [request] = as.tokenRequests;
    const basic = 'Basic ' + Buffer.from(CLIENT_ID + ':' + secret).toString('base64');
    if (method === 'client_secret_basic') {
      assert.equal(request.headers.authorization, basic);
      assert.equal(request.params.client_secret, undefined);
    } else {
      assert.equal(request.headers.authorization, undefined);
      assert.equal(request.params.client_secret, secret);
    }
    assertNoBearer(as.metadataRequests, 'authorization server');
    assertNoBearer(rs.prmRequests, 'resource server');
    assertNoSecrets(run, [secret, basic, token, ...as.secrets()]);
    assert.equal(JSON.stringify(rs.mcpRequests).includes(secret), false);
  }
});

test('dynamic registration requires approval for each issuer and replaces old credentials on migration', TEST_OPTS, async t => {
  const redirect = 'http://localhost:8090/callback';
  const first = await startFakeAuthServer(t, { registration: { client_id: 'first' }, issueRefreshToken: true });
  const second = await startFakeAuthServer(t, { registration: { client_id: 'second' } });
  let active = first;
  const rs = await startFakeMcpServer(t, {
    authServer: first,
    prmOverrides: () => ({ authorization_servers: [active.issuer] }),
    mcpHandler(entry, res, { sendUnauthorized, sendMcpResult }) {
      if (entry.rpcMethod !== 'tools/list') return false;
      active = second;
      if (second.validateToken(entry.bearer)) sendMcpResult(res, entry.body);
      else sendUnauthorized(res);
      return true;
    },
  });
  const args = ['--oauth-register', redirect, '--http', rs.url];
  const denied = await runOAuthClient(t, args, () => second.issuer);
  assertFailed(denied, /Protected resource does not list the selected OAuth issuer/, 'registration issuer mismatch', [first, second, rs]);
  assert.equal(first.metadataRequests.length + second.metadataRequests.length, 0);
  const approvals = [];
  const run = await runOAuthClient(t, args, msg => {
    if (msg.registrationIssuers) {
      assert.equal(msg.resource, rs.url);
      assert.deepEqual(msg.registrationIssuers, [active.issuer]);
      approvals.push(active.issuer);
      return active.issuer;
    }
    return active.authorize(msg.authorizationUrl).callbackUrl;
  });
  assert.equal(run.code, 0, run.stderr);
  assert.deepEqual(approvals, [first.issuer, second.issuer]);
  assertMcpStdout(run.stdout);
  for (const [as, id] of [[first, 'first'], [second, 'second']]) {
    assert.equal(as.registrations.length, 1);
    const [{ method, headers, body }] = as.registrations;
    assert.equal(method, 'POST');
    assert.equal(headers.authorization, undefined);
    assert.equal(body.application_type, 'native');
    assert.deepEqual(body.redirect_uris, [redirect]);
    assert.deepEqual(body.grant_types, ['authorization_code', 'refresh_token']);
    assert.equal(body.token_endpoint_auth_method, 'none');
    assert.equal(as.tokenRequests.length, 1);
    assert.equal(as.tokenRequests[0].params.client_id, id);
    assert.equal(as.tokenRequests[0].params.grant_type, 'authorization_code');
  }
  assertNoSecrets(run, [...first.secrets(), ...second.secrets()]);
});

test('registration rejects an unrelated endpoint, a changed redirect and unsupported auth methods', TEST_OPTS, async t => {
  const trap = await startTrapServer(t);
  for (const [label, registration, metadataOverrides, posts, expectedStderr] of [
    ['unrelated registration endpoint', { client_id: 'client' }, { registration_endpoint: trap.url }, 0, /OAuth endpoint must use its configured origin and omit access tokens/],
    ['changed redirect_uris', { client_id: 'client', redirect_uris: ['https://other.example/callback'] }, {}, 1, /Registered redirect does not match the requested redirect/],
    ['changed token auth method', { client_id: 'client', token_endpoint_auth_method: 'client_secret_post' }, {}, 1, /Registration changed the requested token authentication method/],
    ['unsupported auth methods', { client_id: 'client' }, { token_endpoint_auth_methods_supported: ['private_key_jwt'] }, 0, /No supported token authentication method for registration/],
    ['registration error payload', { error: 'invalid_redirect_uri', error_description: 'redacted-marker' }, {}, 1, /OAuth client registration was rejected/],
  ]) {
    const as = await startFakeAuthServer(t, { registration, metadataOverrides });
    const rs = await startFakeMcpServer(t, { authServer: as });
    const run = await runOAuthClient(t, ['--oauth-register', trap.callbackUrl, '--http', rs.url], () => as.issuer);
    assertFailed(run, expectedStderr, label, [as, rs, trap]);
    assert.equal(run.prompts.length, 1);
    assert.equal(as.registrations.length, posts);
    assert.equal(as.tokenRequests.length, 0);
    assert.equal(trap.hits.length, 0);
    assertNoSecrets(run, ['redacted-marker']);
  }
});

test('HTTP credentials reject unsafe options before making a connection or starting a subprocess', TEST_OPTS, async t => {
  const trap = await startTrapServer(t);
  const token = randomBytes(32).toString('hex');
  const bearer = ['--bearer-env', 'SHIP_TEST_TOKEN'];
  for (const [label, args, expectedStderr] of [
    ['access_token in query', [...bearer, '--http', trap.url + '?access%5Ftoken=x'], /MCP URLs must omit access_token and use valid query encoding/],
    ['fragment in endpoint URL', [...bearer, '--http', trap.url + '#fragment'], /Remove the fragment from the MCP endpoint URL/],
    ['userinfo in endpoint URL', [...bearer, '--http', trap.url.replace('http://', 'http://user@')], /URL userinfo is not allowed/],
    ['both --bearer-env and --oauth', [...bearer, ...oauthArgs(trap.origin, trap.callbackUrl, trap.url)], /Use --bearer-env NAME or --oauth ISSUER CLIENT_ID REDIRECT_URI before OAuth options/],
    ['non-loopback HTTP redirect URI', ['--oauth-register', 'http://example.com/callback', '--http', trap.url], /Unsafe OAuth endpoint/],
    ['missing --client-secret-env var', ['--oauth', trap.origin, 'id', trap.callbackUrl, '--client-secret-env', 'client_secret_basic', 'SHIP_MISSING', '--http', trap.url], /Set the environment variable specified by --client-secret-env/],
    ['--bearer-env with stdio command', [...bearer, process.execPath, '-e', 'process.exit(0)'], /Authorization options require --http/],
  ]) {
    const env = { ...process.env, SHIP_TEST_TOKEN: token };
    delete env.SHIP_MISSING;
    const run = await runOAuthClient(t, args, undefined, { env });
    assertFailed(run, expectedStderr, label, [trap]);
    assert.equal(run.prompts.length, 0);
    assertNoSecrets(run, [token]);
  }
  assert.equal(trap.hits.length, 0);
});

test('an expired grant is refreshed before sending the next MCP request', TEST_OPTS, async t => {
  const as = await startFakeAuthServer(t, {
    issueRefreshToken: true,
    tokenResponseOverrides: { expires_in: 1 },
  });
  const rs = await startFakeMcpServer(t, {
    authServer: as,
    async mcpHandler(entry) {
      if (entry.rpcMethod === 'server/discover' && entry.bearer) {
        await new Promise(resolve => setTimeout(resolve, 1100));
      }
      return false;
    },
  });
  const run = await runOAuthClient(t, oauthArgs(as.issuer, 'http://localhost:8090/callback', rs.url),
    msg => as.authorize(msg.authorizationUrl).callbackUrl);
  assert.equal(run.code, 0, run.stderr);
  assert.equal(run.prompts.length, 1);
  assert.deepEqual(as.tokenRequests.map(r => r.params.grant_type), ['authorization_code', 'refresh_token']);
  assert.deepEqual(rs.mcpRequests.map(r => r.bearer), [null, ...as.issuedAccessTokens]);
  assertNoSecrets(run, as.secrets());
});

test('one buffered stdin preserves a second line for MCP input after the OAuth redirect', TEST_OPTS, async t => {
  const token = randomBytes(32).toString('hex');
  const as = await startFakeAuthServer(t, { tokenResponseOverrides: { access_token: token } });
  const { url } = await startShipHttpServer(t, ['--auth', as.issuer, '--inputs', '--http', '0'], {
    MCP_ACCESS_TOKEN: token, MCP_READ_TOKEN: undefined,
  });
  const roots = { roots: [{ uri: 'file:///workspace' }] };
  const run = await runOAuthClient(t, [
    '--inputs', '--oauth', as.issuer, CLIENT_ID, 'http://localhost:8090/callback', '--read', 'test://inputs/roots', '--http', url,
  ], msg => as.authorize(msg.authorizationUrl).callbackUrl + '\n' + JSON.stringify(roots));
  assert.equal(run.code, 0, run.stderr);
  assert.equal(run.prompts.length, 1);
  assert.equal(JSON.parse(run.diagnostics[0]).method, 'roots/list');
  assert.deepEqual(JSON.parse(parseLines(run.stdout).at(-1).contents[0].text), roots);
  assertNoSecrets(run, [token, ...as.secrets()]);
});
