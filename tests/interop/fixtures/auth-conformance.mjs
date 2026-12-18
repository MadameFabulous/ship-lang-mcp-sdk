// Test-only user agent for the July conformance runner's local OAuth scenarios.
// The native executable performs discovery, registration, PKCE and all token requests.
import { spawn } from 'node:child_process';
import { generateKeyPairSync } from 'node:crypto';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';

const scenario = process.env.MCP_CONFORMANCE_SCENARIO;
if (!scenario?.startsWith('auth/')) throw Error('Run this adapter from an OAuth conformance scenario');

function loopback(value) {
  const url = new URL(value);
  if (url.protocol !== 'http:' || !['localhost', '127.0.0.1', '[::1]'].includes(url.hostname)
    || !url.port || url.username || url.password) throw Error('Only ephemeral loopback test servers are allowed');
  return url;
}

const get = url => fetch(loopback(url), { redirect: 'manual', signal: AbortSignal.timeout(3000) });
const resource = loopback(process.argv[2]);
const context = JSON.parse(process.env.MCP_CONFORMANCE_CONTEXT ?? '{}');
const grant = {
  'auth/client-credentials-basic': 'client_secret_basic',
  'auth/client-credentials-jwt': 'private_key_jwt',
  'auth/enterprise-managed-authorization': 'enterprise',
  'auth/wif-jwt-bearer': 'workload',
}[scenario];
const issuerlessPinScenarios = new Set([
  'auth/basic-cimd',
  'auth/client-credentials-basic',
  'auth/client-credentials-jwt',
  'auth/enterprise-managed-authorization',
  'auth/wif-jwt-bearer',
]);
let issuer = context.issuer;
if (!issuer && issuerlessPinScenarios.has(scenario)) {
  // mcp-client intentionally pins the trusted issuer on the CLI for --oauth and --oauth-grant,
  // while these 5 upstream scenarios omit context.issuer. Discover only the ephemeral local
  // mock issuer here; tests/conformance/run.mjs independently enforces that mcp-client still
  // fetches PRM after its own POST /mcp 401 so this prefetch cannot mask missing client PRM.
  const prmUrl = new URL('/.well-known/oauth-protected-resource' + resource.pathname, resource);
  const metadata = await get(prmUrl);
  if (!metadata.ok) {
    throw Error(`Failed to discover local mock issuer from ${prmUrl} (HTTP ${metadata.status})`);
  }
  const doc = await metadata.json();
  if (!Array.isArray(doc?.authorization_servers) || typeof doc.authorization_servers[0] !== 'string') {
    throw Error(`Missing authorization_servers in PRM response from ${prmUrl}`);
  }
  issuer = doc.authorization_servers[0];
}
if (issuer) loopback(issuer);
const id = context.client_id ?? 'https://conformance-test.local/client-metadata.json';
const args = grant ? ['--oauth-grant', issuer, 'TEST_GRANT']
  : issuer ? ['--oauth', issuer, id] : ['--oauth-register'];
if (!grant) args.push('http://localhost:8787/callback');
const env = { ...process.env };
delete env.MCP_CONFORMANCE_CONTEXT;
if (grant) {
  const { client_id, client_secret, private_key_pem, valid_jwt, idp_client_id, idp_id_token, idp_issuer, idp_token_endpoint } = context;
  if (grant === 'enterprise') {
    loopback(idp_issuer);
    loopback(idp_token_endpoint);
  }
  env.TEST_GRANT = JSON.stringify({ type: grant, client_id, client_secret, private_key_pem,
    assertion: valid_jwt, idp_client_id, idp_id_token, idp_issuer, idp_token_endpoint });
} else if (context.client_secret) {
  args.push('--client-secret-env', 'client_secret_basic', 'TEST_CLIENT_SECRET');
  env.TEST_CLIENT_SECRET = context.client_secret;
}
if (scenario.startsWith('auth/dpop')) {
  const { privateKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  env.TEST_DPOP_KEY = privateKey.export({ type: 'pkcs8', format: 'pem' });
  args.push('--dpop-env', 'TEST_DPOP_KEY');
}
if (scenario.startsWith('auth/offline-access')) args.push('--offline-access');
if (['auth/scope-step-up', 'auth/scope-retry-limit'].includes(scenario)) args.push('--call', 'test', '{}');
args.push('--http', resource.href);

const cli = process.env.CLIENT ?? fileURLToPath(new URL('../../../.build/mcp-client', import.meta.url));
const child = spawn(cli, args, { env, timeout: 8000, stdio: ['pipe', 'ignore', 'pipe'] });
const closed = once(child, 'close');
try {
  for await (const line of createInterface({ input: child.stderr })) {
    if (!line.startsWith('{')) {
      console.error(line);
      continue;
    }
    const prompt = JSON.parse(line);
    if (prompt.registrationIssuers) {
      issuer = prompt.registrationIssuers[0];
      loopback(issuer);
      child.stdin.write(issuer + '\n');
      continue;
    }
    const url = loopback(prompt.authorizationUrl);
    if (url.origin !== loopback(issuer).origin) throw Error('Unexpected authorization origin');
    const response = await get(url);
    const redirect = response.headers.get('location');
    if (!redirect) throw Error('Expected a mock authorization redirect');
    child.stdin.write(redirect + '\n');
  }
  process.exitCode = (await closed)[0] ?? 1;
} finally {
  if (child.exitCode === null) child.kill();
}
