import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { createServer } from 'node:http';
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

const launchTimeoutMs = 180_000;

// A build that succeeds can still fail to open: dyld aborts an app that needs a
// symbol the older iOS does not have. Only a real launch on that iOS shows it.
// The application reports back over loopback once JavaScript has started Crumb.
export async function startReadySignal() {
  let settle;
  const received = new Promise((resolve) => (settle = resolve));
  const server = createServer((request, response) => {
    const url = new URL(request.url, 'http://localhost');
    response.end();
    if (url.pathname === '/crumb') settle(url.searchParams.get('result'));
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  return {
    url: `http://localhost:${server.address().port}/crumb`,
    received,
    close() {
      server.closeAllConnections();
      server.close();
    },
  };
}

export function findRuntime(version) {
  const { runtimes } = JSON.parse(
    simctl(['list', 'runtimes', 'available', '--json'])
  );
  const runtime = runtimes.find(
    (candidate) =>
      candidate.platform === 'iOS' &&
      (candidate.version === version ||
        candidate.version.startsWith(`${version}.`))
  );
  assert.ok(
    runtime,
    `No iOS ${version} simulator runtime. Install it with: xcodebuild -downloadPlatform iOS -buildVersion ${version}`
  );
  return runtime;
}

export async function verifyLaunch({ app, bundleId, runtime, signal }) {
  const deviceType = runtime.supportedDeviceTypes.find(
    (candidate) => candidate.productFamily === 'iPhone'
  );
  assert.ok(deviceType, `No iPhone simulator supports iOS ${runtime.version}`);
  // A simulator of its own, so a developer's simulators are never touched.
  const device = simctl([
    'create',
    'Crumb launch check',
    deviceType.identifier,
    runtime.identifier,
  ]).trim();
  let timer;
  try {
    simctl(['bootstatus', device, '-b']);
    simctl(['install', device, app]);
    const launchedAt = Date.now();
    simctl(['launch', device, bundleId]);
    const result = await Promise.race([
      signal.received,
      new Promise((resolve) => {
        timer = setTimeout(() => resolve('timeout'), launchTimeoutMs);
      }),
    ]);
    assert.equal(
      result,
      'started',
      `The app did not start Crumb on iOS ${runtime.version} (${result}).${crashReason(app, launchedAt)}`
    );
    console.log(
      `The packed app opened on iOS ${runtime.version} (${deviceType.name}) and started Crumb.`
    );
  } finally {
    clearTimeout(timer);
    simctl(['delete', device]);
  }
}

function simctl(args) {
  return execFileSync('xcrun', ['simctl', ...args], {
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'inherit'],
  });
}

// macOS writes a simulator app's crash report next to the user's own.
function crashReason(app, since) {
  const directory = join(homedir(), 'Library/Logs/DiagnosticReports');
  const name = app
    .split('/')
    .at(-1)
    .replace(/\.app$/, '');
  try {
    const report = readdirSync(directory)
      .filter((file) => file.startsWith(`${name}-`) && file.endsWith('.ips'))
      .map((file) => join(directory, file))
      .find((file) => statSync(file).mtimeMs >= since);
    if (!report) return ' No crash report was found.';
    const body = readFileSync(report, 'utf8');
    const { termination } = JSON.parse(body.slice(body.indexOf('\n')));
    return ` Crash: ${[termination?.indicator, ...(termination?.reasons ?? [])].join(' ')}`;
  } catch (error) {
    return ` The crash report could not be read: ${error.message}`;
  }
}
