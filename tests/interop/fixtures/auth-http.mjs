import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { createServer } from 'node:http';
import { text } from 'node:stream/consumers';
import { version as defaultVersion } from '../harness.mjs';

const CACHE_BASE = { resultType: 'complete', ttlMs: 0, cacheScope: 'private' };
const SERVER_INFO = { name: 'fake-auth-mcp', version: '1.0.0' };
const PKCE_RE = /^[A-Za-z0-9._~-]{43,128}$/;

export function sha256Base64Url(value) {
  return createHash('sha256').update(value, 'utf8').digest('base64url');
}

function sendJson(res, payload, status = 200, extraHeaders = {}) {
  res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', ...extraHeaders });
  res.end(JSON.stringify(payload));
}

function mergeDefined(base, overrides = {}) {
  const resolved = typeof overrides === 'function' ? overrides(base) : overrides;
  const out = { ...base };
  for (const [k, v] of Object.entries(resolved ?? {})) {
    if (v === undefined) delete out[k];
    else out[k] = v;
  }
  return out;
}

function parseScopes(value) {
  if (!value) return [];
  return String(value).trim().split(/\s+/).filter(Boolean);
}

function formatBearerChallenge(params) {
  const parts = [];
  for (const [k, v] of Object.entries(params)) {
    if (v !== undefined && v !== null) parts.push(`${k}="${String(v).replaceAll('\\', '\\\\').replaceAll('"', '\\"')}"`);
  }
  return parts.length ? `Bearer ${parts.join(', ')}` : 'Bearer';
}

async function startLoopback(t, handler) {
  const unexpectedErrors = [];
  const server = createServer((req, res) => {
    void Promise.resolve(handler(req, res)).catch(err => {
      unexpectedErrors.push(err);
      console.error(`Unexpected auth-http fixture error on ${req.method} ${req.url}:`, err);
      if (!res.headersSent) sendJson(res, { error: 'internal_fixture_error', detail: String(err?.message ?? err) }, 500);
      else if (!res.writableEnded) res.end();
    });
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  t.after(() => {
    server.close();
    server.closeAllConnections();
    assert.deepEqual(
      unexpectedErrors,
      [],
      `Unexpected fixture handler error(s): ${unexpectedErrors.map(err => err?.stack ?? String(err)).join('\n')}`,
    );
  });
  const { port } = server.address();
  return { port, origin: `http://127.0.0.1:${port}`, server, unexpectedErrors };
}

export async function startTrapServer(t) {
  const hits = [];
  const { origin, unexpectedErrors } = await startLoopback(t, async (req, res) => {
    const body = await text(req);
    hits.push({ method: req.method, url: req.url, headers: req.headers, body });
    res.writeHead(200, { 'content-type': 'text/plain; charset=utf-8' });
    res.end('trap');
  });
  return {
    origin,
    url: `${origin}/trap`,
    callbackUrl: `${origin}/callback`,
    hits,
    unexpectedErrors,
  };
}

export async function startFakeAuthServer(t, options = {}) {
  const {
    issuerPath = '/tenant',
    discoveryMode = 'oauth',
    registration,
    metadataOverrides = {},
    redirectTarget,
    issueRefreshToken = false,
    tokenStatus,
    tokenBody,
    tokenResponseOverrides = {},
    expectedClientId,
    expectedRedirectUri,
  } = options;

  const metadataRequests = [];
  const registrations = [];
  const authorizeRequests = [];
  const tokenRequests = [];
  const tokenErrors = [];
  const issuedAccessTokens = [];
  const issuedRefreshTokens = [];
  const issuedCodes = [];
  const receivedVerifiers = [];

  const pendingCodes = new Map();
  const accessTokens = new Map();
  const refreshTokens = new Map();
  let seq = 0;

  let origin = '';
  let issuer = '';
  let authorizationEndpoint = '';
  let tokenEndpoint = '';

  const oauthMetaPath = `/.well-known/oauth-authorization-server${issuerPath}`;
  const oidcInsertPath = `/.well-known/openid-configuration${issuerPath}`;
  const oidcAppendPath = issuerPath ? `${issuerPath}/.well-known/openid-configuration` : oidcInsertPath;
  const authPath = `${issuerPath}/authorize`;
  const tokenPath = `${issuerPath}/token`;

  const metadataDoc = () => mergeDefined({
    issuer,
    authorization_endpoint: authorizationEndpoint,
    token_endpoint: tokenEndpoint,
    ...(registration ? { registration_endpoint: issuer + '/register' } : {}),
    response_types_supported: ['code'],
    grant_types_supported: ['authorization_code', 'refresh_token'],
    code_challenge_methods_supported: ['S256'],
    token_endpoint_auth_methods_supported: ['none'],
    authorization_response_iss_parameter_supported: true,
  }, metadataOverrides);

  const mintTokens = ({ clientId, resource, scopes }) => {
    const n = ++seq;
    const accessToken = `ship_at_${n}_${randomBytes(8).toString('hex')}`;
    const scopeList = [...new Set(scopes)];
    const tokenRecord = {
      token: accessToken,
      clientId,
      resource,
      scopes: new Set(scopeList),
      active: true,
    };
    accessTokens.set(accessToken, tokenRecord);
    issuedAccessTokens.push(accessToken);

    let refreshToken;
    if (issueRefreshToken) {
      refreshToken = `ship_rt_${n}_${randomBytes(8).toString('hex')}`;
      refreshTokens.set(refreshToken, {
        refreshToken,
        clientId,
        resource,
        scopes: new Set(scopeList),
        used: false,
      });
      issuedRefreshTokens.push(refreshToken);
    }

    return mergeDefined({
      access_token: accessToken,
      token_type: 'Bearer',
      expires_in: 3600,
      ...(scopeList.length ? { scope: scopeList.join(' ') } : {}),
      ...(refreshToken ? { refresh_token: refreshToken } : {}),
    }, tokenResponseOverrides);
  };

  const failToken = (res, error, description) => {
    tokenErrors.push({ error, description });
    sendJson(res, { error, error_description: description }, 400);
  };

  const srv = await startLoopback(t, async (req, res) => {
    const parsed = new URL(req.url, origin);
    const { pathname } = parsed;

    if (pathname.includes('/.well-known/')) {
      metadataRequests.push({ method: req.method, path: pathname, query: parsed.search, headers: req.headers });
      if (discoveryMode === 'redirect') {
        res.writeHead(302, { location: redirectTarget });
        res.end();
        return;
      }
      const match =
        (discoveryMode === 'oauth' && pathname === oauthMetaPath) ||
        (discoveryMode === 'oidc-insert' && pathname === oidcInsertPath) ||
        (discoveryMode === 'oidc-append' && pathname === oidcAppendPath);
      if (req.method === 'GET' && match) {
        sendJson(res, metadataDoc(), 200);
      } else {
        sendJson(res, { error: 'not_found' }, 404);
      }
      return;
    }

    if (registration && pathname === issuerPath + '/register') {
      const body = JSON.parse(await text(req));
      registrations.push({ method: req.method, headers: req.headers, body });
      sendJson(res, { redirect_uris: body.redirect_uris, ...registration }, 201);
      return;
    }

    if (pathname === authPath) {
      authorizeRequests.push({ method: req.method, url: req.url, headers: req.headers });
      sendJson(res, { error: 'unexpected_direct_authorize_request' }, 400);
      return;
    }

    if (pathname === tokenPath) {
      const rawBody = await text(req);
      const contentType = String(req.headers['content-type'] ?? '');
      const search = new URLSearchParams(rawBody);
      const params = Object.fromEntries(search.entries());
      const entry = {
        method: req.method,
        path: pathname,
        query: parsed.search,
        headers: req.headers,
        contentType,
        rawBody,
        params,
      };
      tokenRequests.push(entry);
      if (params.code_verifier) receivedVerifiers.push(params.code_verifier);

      if (tokenStatus !== undefined) {
        if (tokenStatus >= 300 && tokenStatus < 400) {
          res.writeHead(tokenStatus, { location: redirectTarget });
          res.end();
        } else if (typeof tokenBody === 'string') {
          res.writeHead(tokenStatus, { 'content-type': 'text/plain; charset=utf-8' });
          res.end(tokenBody);
        } else {
          sendJson(res, tokenBody ?? { error: 'invalid_grant' }, tokenStatus);
        }
        return;
      }

      if (req.method !== 'POST') return failToken(res, 'invalid_request', 'Expected POST');
      if (!contentType.toLowerCase().startsWith('application/x-www-form-urlencoded')) {
        return failToken(res, 'invalid_request', `Expected application/x-www-form-urlencoded, got ${contentType}`);
      }
      if (req.headers.authorization !== undefined) {
        return failToken(res, 'invalid_client', 'Public client must not send Authorization header to token endpoint');
      }

      if (params.grant_type === 'authorization_code') {
        const grant = pendingCodes.get(params.code);
        if (!grant) return failToken(res, 'invalid_grant', 'Unknown or already used authorization code');
        pendingCodes.delete(params.code);

        if (!params.client_id || params.client_id !== grant.clientId) {
          return failToken(res, 'invalid_client', 'client_id mismatch');
        }
        if (expectedClientId && params.client_id !== expectedClientId) {
          return failToken(res, 'invalid_client', 'Unexpected client_id');
        }
        if (!params.redirect_uri || params.redirect_uri !== grant.redirectUri) {
          return failToken(res, 'invalid_grant', 'redirect_uri mismatch');
        }
        if (expectedRedirectUri && params.redirect_uri !== expectedRedirectUri) {
          return failToken(res, 'invalid_grant', 'Unexpected redirect_uri');
        }
        if (!params.resource || params.resource !== grant.resource) {
          return failToken(res, 'invalid_target', 'resource mismatch');
        }
        const verifier = params.code_verifier ?? '';
        if (!PKCE_RE.test(verifier)) {
          return failToken(res, 'invalid_grant', 'Invalid PKCE code_verifier format or length');
        }
        if (grant.codeChallengeMethod !== 'S256' || sha256Base64Url(verifier) !== grant.codeChallenge) {
          return failToken(res, 'invalid_grant', 'PKCE S256 verification failed');
        }
        sendJson(res, mintTokens({ clientId: grant.clientId, resource: grant.resource, scopes: grant.scopes }), 200);
        return;
      }

      if (params.grant_type === 'refresh_token') {
        const record = refreshTokens.get(params.refresh_token);
        if (!record || record.used) {
          return failToken(res, 'invalid_grant', 'Unknown or already rotated refresh_token');
        }
        if (!params.client_id || params.client_id !== record.clientId) {
          return failToken(res, 'invalid_client', 'client_id mismatch on refresh');
        }
        if (expectedClientId && params.client_id !== expectedClientId) {
          return failToken(res, 'invalid_client', 'Unexpected client_id on refresh');
        }
        if (!params.resource || params.resource !== record.resource) {
          return failToken(res, 'invalid_target', 'resource mismatch on refresh');
        }
        let scopes = [...record.scopes];
        if (params.scope) {
          const reqScopes = parseScopes(params.scope);
          if (reqScopes.some(s => !record.scopes.has(s))) {
            return failToken(res, 'invalid_scope', 'Refresh scope exceeds original grant');
          }
          scopes = reqScopes;
        }
        record.used = true;
        sendJson(res, mintTokens({ clientId: record.clientId, resource: record.resource, scopes }), 200);
        return;
      }

      failToken(res, 'unsupported_grant_type', `Unsupported grant_type: ${params.grant_type}`);
      return;
    }

    sendJson(res, { error: 'not_found' }, 404);
  });

  origin = srv.origin;
  issuer = `${origin}${issuerPath}`;
  authorizationEndpoint = `${issuer}/authorize`;
  tokenEndpoint = `${issuer}/token`;

  function authorize(authUrl, overrides = {}) {
    const parsed = new URL(authUrl);
    const params = Object.fromEntries(parsed.searchParams.entries());
    const callbackBase = new URL(overrides.redirectUri ?? params.redirect_uri);
    const state = overrides.omitState ? undefined : (overrides.state ?? params.state);
    const iss = overrides.omitIss ? undefined : (overrides.iss ?? issuer);

    let code;
    if (overrides.error) {
      callbackBase.searchParams.set('error', overrides.error);
      if (overrides.errorDescription) callbackBase.searchParams.set('error_description', overrides.errorDescription);
    } else {
      code = overrides.code ?? `ship_code_${++seq}_${randomBytes(6).toString('hex')}`;
      issuedCodes.push(code);
      pendingCodes.set(code, {
        clientId: params.client_id,
        redirectUri: params.redirect_uri,
        resource: params.resource,
        scopes: parseScopes(params.scope),
        codeChallenge: params.code_challenge,
        codeChallengeMethod: params.code_challenge_method,
        state: params.state,
      });
      callbackBase.searchParams.set('code', code);
    }
    if (state !== undefined) callbackBase.searchParams.set('state', state);
    if (iss !== undefined) callbackBase.searchParams.set('iss', iss);
    return { callbackUrl: callbackBase.toString(), code, params, url: parsed };
  }

  return {
    origin,
    issuer,
    authorizationEndpoint,
    tokenEndpoint,
    metadataRequests,
    registrations,
    authorizeRequests,
    tokenRequests,
    tokenErrors,
    issuedAccessTokens,
    issuedRefreshTokens,
    issuedCodes,
    receivedVerifiers,
    unexpectedErrors: srv.unexpectedErrors,
    get authorizeHits() { return authorizeRequests.length; },
    authorize,
    validateToken(token) {
      const rec = accessTokens.get(token);
      return rec && rec.active ? rec : null;
    },
    revokeToken(token) {
      const rec = accessTokens.get(token);
      if (rec) rec.active = false;
    },
    secrets() {
      return [...issuedAccessTokens, ...issuedRefreshTokens, ...issuedCodes, ...receivedVerifiers];
    },
  };
}

export async function startFakeMcpServer(t, options = {}) {
  const {
    mcpPath = '/mcp',
    version = defaultVersion,
    authServer,
    staticBearer,
    prmMode = 'header',
    prmHeaderUrl,
    prmScopes,
    prmOverrides = {},
    prmStatus = 500,
    redirectTarget,
    challengeScope,
    requiredScopes = {},
    mcpHandler,
  } = options;

  const prmRequests = [];
  const mcpRequests = [];
  let origin = '';
  let url = '';

  const prmPathInserted = `/.well-known/oauth-protected-resource${mcpPath}`;
  const prmPathRoot = '/.well-known/oauth-protected-resource';
  const advertisedPrmUrl = () => prmHeaderUrl ?? `${origin}${prmPathInserted}`;
  const includePrmInHeader = prmMode === 'header' || prmMode === 'redirect' || prmMode === 'error' || Boolean(prmHeaderUrl);

  const prmDoc = () => mergeDefined({
    resource: url,
    authorization_servers: authServer ? [authServer.issuer] : [],
    bearer_methods_supported: ['header'],
    ...(prmScopes ? { scopes_supported: prmScopes } : {}),
  }, prmOverrides);

  const sendUnauthorized = (res, extra = {}) => {
    const challenge = formatBearerChallenge({
      ...(includePrmInHeader ? { resource_metadata: advertisedPrmUrl() } : {}),
      ...extra,
    });
    sendJson(res, { error: extra.error ?? 'unauthorized' }, 401, { 'www-authenticate': challenge });
  };

  const sendInsufficientScope = (res, scopes, description = 'Additional scope required') => {
    const challenge = formatBearerChallenge({
      error: 'insufficient_scope',
      scope: Array.isArray(scopes) ? scopes.join(' ') : scopes,
      ...(includePrmInHeader ? { resource_metadata: advertisedPrmUrl() } : {}),
      error_description: description,
    });
    sendJson(res, { error: 'insufficient_scope' }, 403, { 'www-authenticate': challenge });
  };

  const sendMcpResult = (res, body) => {
    const { id, method, params } = body;
    if (method === 'server/discover') {
      sendJson(res, {
        jsonrpc: '2.0',
        id,
        result: {
          ...CACHE_BASE,
          supportedVersions: [version],
          capabilities: { tools: {} },
          _meta: { 'io.modelcontextprotocol/serverInfo': SERVER_INFO },
        },
      });
      return;
    }
    if (method === 'tools/list') {
      sendJson(res, {
        jsonrpc: '2.0',
        id,
        result: {
          ...CACHE_BASE,
          tools: [{
            name: 'greet',
            description: 'Greet someone by name',
            inputSchema: {
              type: 'object',
              properties: { name: { type: 'string' } },
              required: ['name'],
            },
          }],
        },
      });
      return;
    }
    if (method === 'tools/call') {
      if (params?.name === 'greet') {
        sendJson(res, {
          jsonrpc: '2.0',
          id,
          result: {
            ...CACHE_BASE,
            content: [{ type: 'text', text: `Hello, ${params.arguments?.name}!` }],
          },
        });
        return;
      }
      sendJson(res, { jsonrpc: '2.0', id, error: { code: -32602, message: `Unknown tool: ${params?.name}` } });
      return;
    }
    sendJson(res, { jsonrpc: '2.0', id, error: { code: -32601, message: `Method not found: ${method}` } });
  };

  const srv = await startLoopback(t, async (req, res) => {
    const parsed = new URL(req.url, origin);
    const { pathname } = parsed;

    if (pathname.startsWith('/.well-known/oauth-protected-resource')) {
      prmRequests.push({ method: req.method, path: pathname, query: parsed.search, headers: req.headers });
      if (prmMode === 'redirect') {
        res.writeHead(302, { location: redirectTarget });
        res.end();
        return;
      }
      if (prmMode === 'error') {
        sendJson(res, { error: 'prm_unavailable' }, prmStatus);
        return;
      }
      const okPath =
        (prmMode === 'root-fallback' && pathname === prmPathRoot) ||
        ((prmMode === 'header' || prmMode === 'path-fallback') && pathname === prmPathInserted);
      if (req.method === 'GET' && okPath) {
        sendJson(res, prmDoc(), 200);
      } else {
        sendJson(res, { error: 'not_found' }, 404);
      }
      return;
    }

    if (pathname === mcpPath && req.method === 'POST') {
      const rawBody = await text(req);
      let body;
      try { body = JSON.parse(rawBody); } catch { body = null; }
      const authorization = req.headers.authorization;
      const bearerMatch = typeof authorization === 'string' ? /^Bearer\s+(.+)$/.exec(authorization) : null;
      const bearer = bearerMatch ? bearerMatch[1] : null;
      const entry = {
        method: req.method,
        url: req.url,
        path: pathname,
        query: parsed.search,
        headers: req.headers,
        authorization,
        bearer,
        rpcMethod: body?.method,
        body,
      };
      mcpRequests.push(entry);

      const helpers = { sendUnauthorized, sendInsufficientScope, sendMcpResult, sendJson };
      if (mcpHandler && await mcpHandler(entry, res, helpers)) return;

      if (staticBearer !== undefined) {
        if (bearer !== staticBearer) {
          sendUnauthorized(res, bearer ? { error: 'invalid_token' } : {});
          return;
        }
        sendMcpResult(res, body);
        return;
      }

      if (authServer) {
        if (!bearer) {
          sendUnauthorized(res, challengeScope ? { scope: challengeScope } : {});
          return;
        }
        const tokenRecord = authServer.validateToken(bearer);
        if (!tokenRecord || tokenRecord.resource !== url) {
          sendUnauthorized(res, { error: 'invalid_token', error_description: 'Access token invalid or expired' });
          return;
        }
        const needed = requiredScopes[body?.method] ?? [];
        const missing = needed.filter(s => !tokenRecord.scopes.has(s));
        if (missing.length > 0) {
          sendInsufficientScope(res, needed);
          return;
        }
      }

      sendMcpResult(res, body);
      return;
    }

    sendJson(res, { error: 'not_found' }, 404);
  });

  origin = srv.origin;
  url = `${origin}${mcpPath}`;

  return {
    origin,
    url,
    prmRequests,
    mcpRequests,
    unexpectedErrors: srv.unexpectedErrors,
  };
}
