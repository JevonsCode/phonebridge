import test from 'node:test';
import assert from 'node:assert/strict';
import { once, EventEmitter } from 'node:events';
import { PassThrough } from 'node:stream';
import { networkInterfaces } from 'node:os';
import { fileURLToPath } from 'node:url';
import { IPhoneManager, physicalPhones, launchSpec } from '../macos/iphone.mjs';
import { createDashboard } from '../server.mjs';

const token = 'X'.repeat(43);
const hw = {
  deviceType: 'iPhone',
  reality: 'physical',
  udid: '00008110-000A1234567890BC',
  marketingName: 'iPhone',
};
const link = { pairingState: 'paired', transportType: 'localNetwork' };
const input = {
  result: {
    devices: [
      { properties: { hardware: hw, connection: link, state: { developerModeStatus: 'enabled' } } },
      { properties: { hardware: { ...hw, reality: 'simulated' }, connection: link } },
    ],
  },
};
const real = physicalPhones(input, token)[0];
const opts = {
  action: 'start',
  team: 'ABCDEFGHIJ',
  bundle: 'com.example.TestApp',
  id: real.id,
  actions: false,
};

test('discovers only physical iPhones on Xcode 27 or earlier and scopes IDs to each Mac', () => {
  assert.equal(physicalPhones(input, token).length, 1);
  assert.equal(real.transport, 'wifi');
  const older = physicalPhones(
    {
      result: {
        devices: [{ hardwareProperties: hw, connectionProperties: { ...link, transportType: 'wired' } }],
      },
    },
    token
  );
  assert.equal(older[0].id, real.id);
  assert.equal(older[0].transport, 'usb');
  assert.notEqual(physicalPhones(input, 'different')[0].id, real.id);
});
test('runner receives only ephemeral settings, with no automatic provisioning', () => {
  const spec = launchSpec({
    path: 'a b',
    work: 'c',
    phone: real,
    team: opts.team,
    bundle: opts.bundle,
    actions: false,
    invitation: { PB_SESSION: 'one-time-secret', PB_URL: 'ws://127.0.0.1:5555/iphone' },
  });
  assert(!spec.flags.some((arg) => arg.includes('one-time-secret') || arg.includes('allowProvisioning')));
  assert.equal(spec.env.TEST_RUNNER_PB_SESSION, 'one-time-secret');
  assert.equal(spec.env.TEST_RUNNER_PB_ACTIONS, '0');
  assert(!('PHONEBRIDGE_TOKEN' in spec.env));
});
test('dashboard requires local consent, does not leak hardware IDs or secrets, denies unpaired devices', async (t) => {
  const manager = new IPhoneManager({ token, discover: async () => [{ ...real, paired: false }] });
  const dash = await createDashboard({
    config: { hostAddress: '127.0.0.1', port: 1 },
    token,
    iphoneFactory: () => manager,
    networks: () => [],
    qr: async () => 'safe',
    status: async () => ({ connected: false }),
  });
  t.after(() => dash.close());
  const call = async (body, allowed = true) =>
    (
      await fetch(dash.url + '/iphone', {
        method: 'POST',
        headers: allowed
          ? {
              Origin: new URL(dash.url).origin,
              'X-PhoneBridge-CSRF': dash.secret,
              'Content-Type': 'application/json',
            }
          : {},
        body: JSON.stringify(body),
      })
    ).status;
  assert.equal(await call({ action: 'scan' }, false), 403);
  assert.equal(await call({ action: 'scan' }), 200);
  const text = await (await fetch(dash.url + '/status')).text();
  assert(!text.includes(hw.udid));
  assert(!text.includes(token));
  assert.equal(JSON.parse(text).iphone.phones[0].id, real.id);
  for (const invalid of [
    { actions: 'true' },
    { team: '-bad-id' },
    { bundle: 'com.apple.springboard' },
    { bundle: '../app' },
    { id: 'missing' },
    { viaRelay: true },
  ]) {
    assert.equal(await call({ ...opts, ...invalid }), 409);
  }
  assert.equal(await call(opts), 200);
  assert.equal(manager.status.state, 'pairing');
  assert.equal(await call({ action: 'stop' }), 200);
  assert.equal(manager.status.state, 'idle');
});

const local = Object.values(networkInterfaces())
  .flat()
  .find((n) => n?.family === 'IPv4' && /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(n.address))?.address;
test(
  'manager stops the child and channel, clears previous permissions and isolates relay rooms',
  { skip: !local },
  async (t) => {
    let session, child;
    const manager = new IPhoneManager({
      root: fileURLToPath(new URL('../../', import.meta.url)),
      token,
      discover: async () => [real],
      endpoint: () => ({ hostAddress: local, port: 8767 }),
      relay: () => ({ baseUrl: 'wss://relay.example/phonebridge', roomId: 'b'.repeat(64) }),
      open: async (options) => {
        session = options;
        return { PB_SESSION: 'one-time-secret', PB_URL: 'ws://127.0.0.1/iphone' };
      },
      run: (_path, _argv, { env }) => {
        assert.equal(env.TEST_RUNNER_PB_CELLULAR, session.relay ? '1' : '0');
        child = Object.assign(new EventEmitter(), {
          stdout: new PassThrough(),
          stderr: new PassThrough(),
          kill: (signal) => {
            child.signal = signal;
            queueMicrotask(() => child.emit('close', 1));
          },
        });
        return child;
      },
    });
    t.after(() => manager.close());
    await manager.command({ action: 'scan' });
    const roomId = manager.status.relayRoomId;
    assert.notEqual(roomId, 'b'.repeat(64));
    await assert.rejects(manager.command({ ...opts, cellular: true }));
    await manager.command({ ...opts, viaRelay: true, roomId, cellular: true });
    assert.equal(manager.status.cellular, true);
    assert.equal(session.actions, false);
    assert.equal(session.relay.roomId, roomId);
    session.onConnected();
    assert.equal(manager.status.state, 'connected');
    session.onReconnecting();
    assert.equal(manager.status.state, 'reconnecting');
    await assert.rejects(manager.command(opts));
    session.onConnected();
    assert.equal(manager.status.state, 'connected');
    await assert.rejects(manager.command(opts));
    const close = once(child, 'close');
    manager.stop();
    await close;
    assert(session.signal.aborted);
    assert.equal(child.signal, 'SIGTERM');
    assert.equal(manager.status.state, 'idle');
    await manager.command({ ...opts, actions: true });
    assert.equal(session.actions, true);
    child.stderr.write('No profiles for app were found. signing failed');
    child.emit('close', 1);
    assert.equal(manager.status.state, 'signing');
    assert(!JSON.stringify(manager.status).includes('one-time-secret'));
  }
);

test('Xcode can show an unpaired wired iPad without a reality field, never a simulator', async () => {
  const hardware = { deviceType: 'iPad', platform: 'iOS', productType: 'iPad14,1', udid: hw.udid };
  const connection = { transportType: 'wired', pairingState: 'unpaired' };
  const devices = [
    { properties: { hardware, connection } },
    { properties: { hardware: { ...hardware, reality: 'simulated' }, connection } },
    { properties: { hardware: { ...hardware, deviceType: 'Mac' }, connection } },
    { properties: { hardware: { ...hardware, udid: 'ABCDEF00-0000-1111-2222-000011112222' }, connection } },
  ];
  const phones = physicalPhones({ result: { devices } }, token);
  assert.equal(phones.length, 1);
  assert.match(phones[0].label, /^iPad/);
  assert.equal(phones[0].paired, false);
  const manager = new IPhoneManager({ token, discover: async () => phones });
  await manager.command({ action: 'scan' });
  await manager.command({ ...opts, id: phones[0].id });
  assert.equal(manager.status.state, 'pairing');
  assert(!JSON.stringify(manager.status).includes(hw.udid));
  manager.close();
});
