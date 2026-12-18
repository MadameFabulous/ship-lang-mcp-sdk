// The upstream requirements command exits successfully on unscored extension failures.
// Inspect every scenario report and every client process in addition to its exit status.
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { closeSync, mkdirSync, mkdtempSync, openSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline';

process.umask(0o077); // OAuth traces include the runner's temporary credentials.
const revision = '2026-07-28';
const runner = resolve('tests/conformance/node_modules/.bin/conformance');
const root = mkdtempSync(resolve('.build/conformance-'));
console.log(`Conformance reports in ${root}`);

const denials = new Set([
  'auth/resource-mismatch', 'auth/metadata-issuer-mismatch', 'auth/scope-retry-limit',
  'auth/iss-supported-missing', 'auth/iss-wrong-issuer', 'auth/iss-unexpected', 'auth/iss-normalized'
]);

// Fail-closed allowlist of the only known upstream skipped checks for 2026-07-28.
const allowedSkips = new Set([
  'server-json:tasks-status-notifications:tasks-status-notifications:TasksStatusNotificationsScenario',
  'server-sse:tasks-status-notifications:tasks-status-notifications:TasksStatusNotificationsScenario',
  'client:http-standard-headers:sep-2243-client-includes-standard-headers:ClientMcpMethodHeader_initialize',
  'client:http-standard-headers:sep-2243-client-includes-standard-headers:ClientMcpMethodHeader_notifications_initialized',
]);

// Scenarios permitted to have 0 SUCCESS checks solely because the entire upstream scenario is skipped.
const allowedSkipOnlyScenarios = new Set([
  'server-json:tasks-status-notifications',
  'server-sse:tasks-status-notifications',
]);

// Scenarios where auth-conformance.mjs must prefetch PRM to discover the ephemeral issuer
// for --oauth / --oauth-grant pinning because the upstream runner omits context.issuer.
// We verify that mcp-client itself still fetches PRM after its first POST /mcp 401 so
// the adapter's prefetch can never mask a missing client PRM request.
const prefetchedPrmScenarios = new Set([
  'auth/basic-cimd',
  'auth/client-credentials-basic',
  'auth/client-credentials-jwt',
  'auth/enterprise-managed-authorization',
  'auth/wif-jwt-bearer',
]);

async function run(label, args, count) {
  const dir = join(root, label);
  const status = join(dir, 'status');
  const reports = join(dir, 'reports');
  mkdirSync(status, { recursive: true });
  mkdirSync(reports);
  const log = openSync(join(dir, 'runner.log'), 'w');
  let code;
  try {
    const child = spawn(runner, [...args, '--requirements', revision, '--timeout', '15000', '--output-dir', reports], {
      stdio: ['ignore', log, log], timeout: 180000, env: { ...process.env, SHIP_CONFORMANCE_STATUS: status }
    });
    [code] = await once(child, 'close');
  } finally {
    closeSync(log);
  }
  const files = readdirSync(reports, { recursive: true }).filter(name => name.endsWith('/checks.json'));
  const seenScenarios = new Set();
  let passed = 0;
  let skipped = 0;
  let failed = code !== 0 || files.length !== count;
  for (const file of files) {
    const scenario = file.replace(/^server-/, '').replace(/-\d{4}-\d\d-\d\dT.*$/, '');
    if (seenScenarios.has(scenario)) {
      console.error(`Duplicate scenario report for ${label}/${scenario}`);
      failed = true;
    }
    seenScenarios.add(scenario);
    const checks = JSON.parse(readFileSync(join(reports, file), 'utf8'));
    let scenarioPassed = 0;
    for (const check of checks) {
      if (check.status === 'SUCCESS') {
        passed++;
        scenarioPassed++;
      } else if (check.status === 'SKIPPED') {
        const skipKey = `${label}:${scenario}:${check.id}:${check.name}`;
        if (!allowedSkips.has(skipKey)) {
          console.error(`Unexpected SKIPPED ${label}/${scenario} — ${check.id} (${check.name}): ${check.description}`);
          failed = true;
        } else {
          skipped++;
          console.log(`Skipped ${scenario} — ${check.description}`);
        }
      } else if (check.status !== 'INFO') {
        console.error(`${check.status} ${scenario} — ${check.id}`);
        failed = true;
      }
    }
    if (!checks.some(check => check.status !== 'INFO')) {
      console.error(`No non-INFO checks in ${label}/${scenario}`);
      failed = true;
    }
    if (scenarioPassed === 0 && !allowedSkipOnlyScenarios.has(`${label}:${scenario}`)) {
      console.error(`Scenario ${label}/${scenario} had 0 SUCCESS checks`);
      failed = true;
    }
    if (label === 'client') {
      if (scenario.startsWith('auth/')) {
        const firstMcpPostIdx = checks.findIndex(
          check => check.id === 'incoming-request' && /^Received POST request for \/mcp\b/.test(check.description ?? ''),
        );
        if (prefetchedPrmScenarios.has(scenario)) {
          const clientRequestedPrm = firstMcpPostIdx !== -1 && checks
            .slice(firstMcpPostIdx + 1)
            .some(check => check.id === 'prm-pathbased-requested' && check.status === 'SUCCESS');
          if (!clientRequestedPrm) {
            console.error(`Client did not perform PRM discovery after POST /mcp in ${scenario}`);
            failed = true;
          }
        } else {
          const prePostChecks = firstMcpPostIdx === -1 ? checks : checks.slice(0, firstMcpPostIdx);
          if (prePostChecks.some(check => typeof check.id === 'string' && check.id.startsWith('prm-'))) {
            console.error(`Unexpected PRM request before POST /mcp in ${scenario}`);
            failed = true;
          }
        }
      }
      // A final decoder error can happen after all wire checks have already passed.
      let result;
      try { result = readFileSync(join(status, encodeURIComponent(scenario)), 'utf8'); } catch {}
      if (result !== (denials.has(scenario) ? '1' : '0')) {
        console.error(`Unexpected client exit for ${scenario} (${result ?? 'missing'})`);
        failed = true;
      }
    }
  }
  if (seenScenarios.size !== count) {
    console.error(`Expected ${count} distinct scenarios for ${label}, saw ${seenScenarios.size}`);
    failed = true;
  }
  console.log(`${label} — ${seenScenarios.size}/${count} scenarios, ${passed} passed checks, ${skipped} skipped`);
  if (failed) {
    console.error(`Check ${dir} for details (runner exit ${code})`);
    process.exitCode = 1;
  }
}

async function server(sse) {
  const child = spawn(process.env.SERVER ?? '.build/greeter', ['--conformance', '--http', '0', ...(sse ? ['--sse'] : [])],
    { stdio: ['ignore', 'pipe', 'inherit'] });
  const closed = once(child, 'close');
  const lines = createInterface({ input: child.stdout });
  const timer = setTimeout(() => child.kill(), 10000);
  try {
    const { value: url } = await lines[Symbol.asyncIterator]().next();
    clearTimeout(timer);
    if (!/^http:\/\/127\.0\.0\.1:\d+\/mcp$/.test(url)) throw Error('Greeter failed to start');
    await run(sse ? 'server-sse' : 'server-json', ['server', '--url', url], 50);
  } finally {
    clearTimeout(timer);
    lines.close();
    child.kill();
    await closed;
  }
}

try {
  await server(false);
  await server(true);
  await run('client', ['client', '--command', 'node tests/interop/fixtures/client-conformance.mjs'], 39);
} catch (err) {
  process.exitCode = 1;
  throw err;
} finally {
  if (process.exitCode) {
    console.error(`Preserved conformance reports in ${root}`);
  } else {
    rmSync(root, { recursive: true, force: true });
  }
}
