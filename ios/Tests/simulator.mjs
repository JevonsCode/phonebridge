// Use a new Simulator and disposable test data. Never select a physical device.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { randomBytes, randomUUID } from 'node:crypto';
import { mkdtemp, mkdir, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as wait } from 'node:timers/promises';
import { AgentClient } from '../../bridge/dist/agent-client.js';
import { PhoneHub } from '../../bridge/dist/hub.js';
import { openIPhoneSession } from '../../bridge/dist/iphone-session.js';
import { MemoryOperationJournal } from '../../bridge/dist/operation-journal.js';
import { launchSpec } from '../../desktop/macos/iphone.mjs';

const xcrun = (...args) => {
  console.log('Starting', args[0], args[1]);
  return execFileSync('/usr/bin/xcrun', args, { encoding: 'utf8', timeout: 420000 }).trim();
};
const sim = (...args) => xcrun('simctl', ...args);
const family = process.argv[2] ?? 'iPhone';
assert(['iPhone', 'iPad'].includes(family));
const devices = JSON.parse(sim('list', 'devices', 'available', '-j')).devices;
const sdk = xcrun('--sdk', 'iphonesimulator', '--show-sdk-version');
const choices = Object.entries(devices).flatMap(([runtime, models]) => {
  const version = runtime.split('iOS-')[1]?.replaceAll('-', '.');
  if (!version || !/^\d+(?:\.\d+)*$/.test(version) || parseInt(version) < 17 || parseInt(version) > parseInt(sdk)) return [];
  return models.filter(m => m.deviceTypeIdentifier?.includes('.' + family + '-'))
    .map(m => ({ runtime, type: m.deviceTypeIdentifier, version }));
});
choices.sort((a, b) => b.version.localeCompare(a.version, 'en', { numeric: true }) ||
  Number(b.type.includes('mini')) - Number(a.type.includes('mini')));
assert(choices.length, 'No compatible iOS Simulator runtime. Install one in Xcode.');
const { type, runtime, version } = choices[0];
console.log('Testing', type.split('.').pop(), 'iOS', version);
const bundle = 'dev.phonebridge.SimulatorFixture';
const work = await mkdtemp(join(tmpdir(), 'JVS-A-PhoneBridge-Test-'));
const app = join(work, 'Fixture.app');
const token = randomBytes(32).toString('base64url');
const deviceId = randomUUID();
const cancel = new AbortController();
const hub = new PhoneHub({ token, port: 0, journal: new MemoryOperationJournal() });
let udid, client, runner, exited;
try {
  await mkdir(app);
  await writeFile(join(app, 'Info.plist'), `<?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
      <key>CFBundleIdentifier</key><string>${bundle}</string>
      <key>CFBundleExecutable</key><string>Fixture</string>
      <key>CFBundlePackageType</key><string>APPL</string>
      <key>CFBundleVersion</key><string>1</string>
      <key>CFBundleShortVersionString</key><string>1.0</string>
      <key>CFBundleName</key><string>Fixture</string>
      <key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
      <key>UILaunchScreen</key><dict/>
      <key>UIApplicationSceneManifest</key><dict>
        <key>UIApplicationSupportsMultipleScenes</key><false/>
        <key>UISceneConfigurations</key><dict/>
      </dict>
      <key>UIRequiresFullScreen</key><true/>
      <key>MinimumOSVersion</key><string>17.0</string>
    </dict></plist>`);
  xcrun('--sdk', 'iphonesimulator', 'swiftc', '-parse-as-library', '-target',
    (process.arch === 'arm64' ? 'arm64' : 'x86_64') + '-apple-ios17.0-simulator',
    'ios/Tests/Fixture.swift', '-o', join(app, 'Fixture'));
  execFileSync('/usr/bin/codesign', ['--force', '--sign', '-', app]);
  udid = sim('create', 'JVS-A-PhoneBridge-Test', type, runtime);
  sim('bootstatus', udid, '-b');
  sim('install', udid, app);
  sim('launch', udid, bundle);
  const url = await hub.start();
  client = new AgentClient(new URL(url), token, async () => undefined);
  const invitation = await openIPhoneSession({
    token, deviceId, family, bundle, actions: true, host: '127.0.0.1',
    endpoint: url.replace('http:', 'ws:') + '/device', signal: cancel.signal,
    onConnected: () => console.log('Encrypted test session ready'),
    onEnd: code => console.log('Session closed:', code),
  });
  const { flags, env } = launchSpec({ path: join(process.cwd(), 'ios'), work, phone: { udid },
    team: '', bundle, actions: true, invitation });
  if (process.env.DEVELOPER_DIR) env.DEVELOPER_DIR = process.env.DEVELOPER_DIR;
  flags[flags.indexOf('-destination') + 1] = 'platform=iOS Simulator,id=' + udid;
  console.log('Starting the UI test runner');
  runner = spawn('/usr/bin/xcodebuild', ['-quiet', ...flags], { env, stdio: 'inherit', timeout: 480000 });
  exited = new Promise(resolve => runner.once('close', resolve));
  const start = Date.now();
  while (!(await client.devices()).some(d => d.id === deviceId && d.connected)) {
    assert(runner.exitCode === null && !runner.signalCode && Date.now() - start < 360000, 'Runner did not connect');
    await wait(300);
  }
  const { taskHandle } = await client.acquire(deviceId);
  const command = async (method, params = {}) => {
    console.log('Requesting', method);
    const result = await client.command(method, params, { taskHandle });
    console.log('Completed', method);
    return result;
  };
  const state = () => command('state');
  const text = (s, id) => s.nodes.find(n => n.resourceId === id)?.text;
  await command('launch_app', { packageName: bundle });
  const first = await state();
  assert.equal(text(first, 'status'), 'Count 0');
  const shot = await command('screenshot');
  assert.equal(shot.mimeType, 'image/jpeg');
  assert(shot.data.length > 1000);
  await command('tap', { selector: { resourceId: 'increment' } });
  assert.equal(text(await state(), 'status'), 'Count 1');
  console.log('Screenshot and tap passed. Counter changed from 0 to 1.');
  // Device points and compressed image pixels differ on Retina displays.
  const image = await command('screenshot');
  const [left, top, right, bottom] = first.nodes.find(n => n.resourceId === 'increment').bounds;
  await command('tap', { screenshotId: image.screenshotId,
    imageX: Math.round((left + right) * image.width / (2 * image.screenWidth)),
    imageY: Math.round((top + bottom) * image.height / (2 * image.screenHeight)) });
  assert.equal(text(await state(), 'status'), 'Count 2');
  console.log('Scaled screenshot tap passed. Counter changed from 1 to 2.');
  const x = Math.round(first.screenWidth / 2);
  await command('swipe', { x1: x, x2: x, y1: Math.floor(first.screenHeight * 0.78),
    y2: Math.floor(first.screenHeight * 0.45), durationMs: 170 });
  const next = await state();
  assert.equal(text(next, 'status'), 'Swiped');
  console.log('Swipe changed the status label.');
  const entry = next.nodes.find(n => n.resourceId === 'entry');
  assert(entry?.editable, 'The text field must be visible and editable');
  try {
    await command('set_text', { nodeId: entry.id, text: 'bridge' });
  } catch (error) {
    // Observe once for diagnosis. Never retry a failed input.
    if (error.code === 'WINDOW_CHANGED') {
      const check = await state().catch(() => undefined);
      const value = check && text(check, 'entry');
      console.error('Fixture field after input:', value === 'bridge' ? 'complete'
        : value === '' ? 'empty' : value === undefined ? 'unavailable' : 'different');
    }
    throw error;
  }
  const edited = await state();
  assert.equal(text(edited, 'entry'), 'bridge');
  assert.equal(text(edited, 'status'), 'Swiped');
  assert.equal(edited.nodes.filter(n => n.resourceId === 'entry').length, 1);
  console.log('Text input and readback passed.');
  await assert.rejects(command('launch_app', { packageName: 'example.blocked' }), { code: 'APP_NOT_ALLOWED' });
  await client.release(taskHandle);
  console.log('Swipe, text input, app isolation and release passed.');
  cancel.abort();
  assert.equal(await exited, 0, 'XCTest failed');
} catch (error) {
  // Print the primary assertion before cleanup. The fixture has no user content.
  console.error('Simulator check failed:', error.code, error.message);
  throw error;
} finally {
  cancel.abort();
  if (runner && runner.exitCode === null) {
    runner.kill();
    await exited;
  }
  await client?.close();
  if (client) await hub.close();
  if (udid) {
    // xcodebuild can shut down the destination itself. Deleting a disposable
    // simulator also shuts it down, so no second shutdown request is needed.
    sim('delete', udid);
  }
  await rm(work, { force: true, recursive: true });
}
