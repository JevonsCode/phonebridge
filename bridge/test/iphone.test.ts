import test from 'node:test';
import assert from 'node:assert/strict';
import { createCipheriv, createHmac, randomBytes, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { spawn, execFileSync } from 'node:child_process';
import { setTimeout as wait } from 'node:timers/promises';
import { tmpdir } from 'node:os';
import { mkdtemp, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { WebSocket, WebSocketServer } from 'ws';
import { acceptDevice } from '../src/relay-session.js';
import { createRelayServer } from '../src/relay-server.js';
import { relayProfile } from '../src/pairing.js';
import { PhoneHub } from '../src/hub.js';
import { commandTimeoutMs } from '../src/protocol.js';
import { AgentClient } from '../src/agent-client.js';
import { MemoryOperationJournal } from '../src/operation-journal.js';
import { IPhoneControl, openIPhoneSession } from '../src/iphone-session.js';

const first = randomUUID(),
  foreign = randomUUID();
const acquire = { id: 'get', method: 'acquire_control', params: { controlId: first } };
const tap = { id: 'go', method: 'tap', params: { x: 1, y: 1 }, controlId: first };
const read = { id: 'view', method: 'state', params: {} };
test('iPhone stays read-only even after a lease and rejects unrelated control IDs', () => {
  const phone = new IPhoneControl(false, 'example.app');
  assert.equal(phone.command(acquire, 0).reply?.result?.state, 'active');
  assert.equal(phone.command(tap, 1).reply?.error?.code, 'READ_ONLY');
  assert.equal(phone.command({ ...tap, controlId: foreign }, 2).reply?.error?.code, 'CONTROL_EXPIRED');
  assert.equal(phone.command(read, 3).reply?.error?.code, 'BUSY');
  assert.equal(phone.command({ ...read, controlId: first }, 4).request?.method, 'state');
  assert.throws(() => phone.reply({ id: read.id, result: { packageName: 'another.app', nodes: [] } }));
});
test('iPhone actions require a live lease, declared app and matching reply; no replay', () => {
  const phone = new IPhoneControl(true, 'example.app');
  assert.equal(phone.command({ ...tap, controlId: undefined }, 0).reply?.error?.code, 'CONTROL_REQUIRED');
  phone.command(acquire, 100);
  assert.equal(
    phone.command({ ...tap, method: 'launch_app', params: { packageName: 'other.app' } }, 101).reply?.error
      ?.code,
    'APP_NOT_ALLOWED'
  );
  assert.equal(
    phone.command({ ...tap, method: 'global_action', params: { action: 'home' } }, 101).reply?.error?.code,
    'UNSUPPORTED'
  );
  assert.equal(phone.command(tap, 150).request?.scope, first);
  assert.equal(phone.command(tap, 151).reply?.error?.code, 'BUSY');
  assert.throws(() => phone.reply({ id: 'old', result: {} }));
  phone.reply({ id: 'go', result: { performed: true } });
  assert.throws(() => phone.reply({ id: 'go', result: {} }));
  assert.equal(phone.command(tap, 60150).reply?.error?.code, 'CONTROL_EXPIRED');
  phone.command(acquire, 70000);
  assert.equal(phone.command({ ...acquire, method: 'renew_control' }, 95000).reply?.result?.state, 'active');
  assert.equal(
    phone.command({ ...acquire, method: 'release_control' }, 140000).reply?.result?.state,
    'released'
  );
  assert.equal(phone.command(tap, 140001).reply?.error?.code, 'CONTROL_EXPIRED');
});
test('unauthenticated peers never reach the Hub, shutdown closes the temporary port', async (t) => {
  const cancel = new AbortController();
  t.after(() => cancel.abort());
  const invitation = await openIPhoneSession({
    host: '127.0.0.1',
    endpoint: 'ws://127.0.0.1:1/device',
    token: 'a'.repeat(43),
    deviceId: randomUUID(),
    bundle: 'example.app',
    actions: false,
    signal: cancel.signal,
    onEnd: () => assert.fail(),
    onConnected: () => assert.fail(),
  });
  const bad = new WebSocket(invitation.PB_URL);
  await once(bad, 'open');
  bad.send('p1.' + 'x'.repeat(22) + '.' + 'x'.repeat(43));
  await once(bad, 'close');
  cancel.abort();
  const rejected = new WebSocket(invitation.PB_URL);
  await once(rejected, 'error');
});
test(
  'Swift + Hub recover after losing a tap reply, discard the old lease and never replay',
  { skip: process.platform !== 'darwin', timeout: 60000 },
  async (t) => {
    const dir = await mkdtemp(join(tmpdir(), 'JVS-A-iphone-test-'));
    t.after(() => rm(dir, { recursive: true, force: true }));
    const bin = join(dir, 'wire');
    const ios = fileURLToPath(new URL('../../ios/', import.meta.url));
    execFileSync(
      '/usr/bin/xcrun',
      ['swiftc', join(ios, 'Runner/Channel.swift'), join(ios, 'Tests/Loopback.swift'), '-o', bin],
      { timeout: 42000 }
    );
    await t.test('WebSocket heartbeats continue while the UI actor is blocked', async (t) => {
      const server = new WebSocketServer({ host: '127.0.0.1', port: 0 });
      await once(server, 'listening');
      const address = server.address();
      assert(address && typeof address !== 'string');
      const secret = randomBytes(32).toString('base64url');
      const connected = once(server, 'connection');
      const child = spawn(bin, [], {
        env: { PB_SESSION: secret, PB_URL: 'ws://127.0.0.1:' + address.port },
        stdio: 'ignore',
      });
      t.after(() => {
        child.kill();
        server.clients.forEach(s => s.terminate());
        server.close();
      });
      const [socket] = (await connected) as [WebSocket];
      const receive = async () => String((await once(socket, 'message'))[0]);
      const cipher = acceptDevice(secret, await receive());
      socket.send(cipher.proof);
      assert.equal(JSON.parse(cipher.open(await receive()).slice(1)).type, 'ready');
      let pongs = 0;
      socket.on('pong', () => { pongs++; });
      const completed = receive();
      socket.send(cipher.seal('M{"method":"set_text","id":"test"}'));
      // The desktop may also send its encrypted probes during this command.
      socket.send(cipher.seal('M{"type":"ping"}'));
      const timer = setInterval(() => socket.ping(), 150);
      t.after(() => clearInterval(timer));
      const reply = JSON.parse(cipher.open(await completed).slice(1));
      assert.equal(reply.id, 'test');
      assert(reply.result.performed);
      assert(pongs >= 2, 'The relay must receive multiple pongs before the UI finishes');
    });
    const token = randomBytes(32).toString('base64url'),
      deviceId = randomUUID();
    const hub = new PhoneHub({ token, port: 0, timeoutMs: 3500, journal: new MemoryOperationJournal() });
    const url = await hub.start();
    const client = new AgentClient(new URL(url), token, async () => undefined);
    const controller = new AbortController();
    let interruptions = 0;
    const info = await openIPhoneSession({
      host: '127.0.0.1',
      endpoint: url.replace(/^http:/, 'ws:') + '/device',
      token,
      deviceId,
      bundle: 'example.app',
      actions: true,
      signal: controller.signal,
      onConnected: () => {},
      onReconnecting: () => { interruptions++; },
      onEnd: () => {},
    });
    const runner = spawn(bin, [], { env: { ...process.env, ...info }, stdio: 'ignore' });
    t.after(async () => {
      controller.abort();
      runner.kill();
      await client.close();
      await hub.close();
    });
    const online = async (connected: boolean) => {
      for (let i = 0; i < 300; i++) {
        if ((await client.devices()).some((d) => d.id === deviceId && d.connected) === connected) return;
        if (connected && runner.exitCode !== null) break;
        await wait(30);
      }
      assert.fail('Unexpected iPhone connection state (expected ' + connected + ').');
    };
    await online(true);
    const lease = await client.acquire(deviceId);
    const target = { taskHandle: lease.taskHandle as string };
    assert.equal((await client.command('state', {}, target)).packageName, 'example.app');
    await assert.rejects(client.command('launch_app', { packageName: 'another.app' }, target), {
      code: 'APP_NOT_ALLOWED',
    });
    assert.equal((await client.command('tap', { x: 25, y: 12 }, target)).performed, true);
    await client.release(target.taskHandle);
    await assert.rejects(client.command('tap', { x: 25, y: 12 }, { deviceId }), { code: 'CONTROL_REQUIRED' });
    const uncertain = { taskHandle: (await client.acquire(deviceId)).taskHandle as string };
    const before = (await client.devices()).find(d => d.id === deviceId)!.connectionId;
    await assert.rejects(client.command('tap', { x: 25, y: 13 }, uncertain), { code: 'DISCONNECTED' });
    await online(true);
    const after = (await client.devices()).find(d => d.id === deviceId)!.connectionId;
    assert.notEqual(after, before);
    assert.equal(interruptions, 1);
    await assert.rejects(client.command('tap', { x: 25, y: 12 }, uncertain));
    const fresh = { taskHandle: (await client.acquire(deviceId)).taskHandle as string };
    const state = await client.command('state', {}, fresh);
    assert.equal(state.observations, 1);
    assert.equal(state.actions, 2, 'An unacknowledged tap must not be replayed');
    await client.release(fresh.taskHandle);
    const exited = once(runner, 'exit');
    controller.abort();
    await online(false);
    assert.equal((await exited)[0], 0);
    assert.equal(interruptions, 1);
  }
);

test(
  'dedicated iPhone relay waits for Xcode, rejects replay and removes the device on disconnect',
  { timeout: 20000 },
  async (t) => {
    const token = randomBytes(32).toString('base64url'),
      deviceId = randomUUID();
    const profile = relayProfile('wss://relay.invalid/phonebridge', token, 'iphone-test')!;
    const relay = createRelayServer({ roomIds: [profile.roomId] });
    relay.listen(0, '127.0.0.1');
    await once(relay, 'listening');
    const address = relay.address();
    assert(address && typeof address !== 'string');
    // Only the isolated test uses cleartext loopback to stand in for a TLS terminator.
    const base = 'ws://127.0.0.1:' + address.port + profile.prefix;
    const hub = new PhoneHub({ token, port: 0, journal: new MemoryOperationJournal() });
    const url = await hub.start();
    const cancel = new AbortController();
    let connected = false,
      ended = false;
    let phone: WebSocket | undefined;
    t.after(async () => {
      cancel.abort();
      phone?.terminate();
      relay.closeAllConnections();
      relay.close();
      await hub.close();
    });
    const env = await openIPhoneSession({
      host: '127.0.0.1',
      endpoint: url.replace(/^http:/, 'ws:') + '/device',
      token,
      deviceId,
      bundle: 'example.app',
      actions: false,
      signal: cancel.signal,
      relay: { ...profile, desktop: base + '/desktop', device: base + '/device' },
      onConnected: () => {
        connected = true;
      },
      onEnd: () => {
        ended = true;
      },
    });
    assert(!JSON.stringify(env).includes(token));
    assert.notEqual(env.PB_SESSION, profile.secret);
    await wait(8300);
    assert(!ended);
    phone = new WebSocket(env.PB_URL, { headers: { Authorization: 'Bearer ' + env.PB_ROOM } });
    await once(phone, 'open');
    const mac = (key: Buffer | string, label: string) => createHmac('sha256', key).update(label).digest();
    const nonce = randomBytes(16).toString('base64url');
    phone.send('p1.' + nonce + '.' + mac(env.PB_SESSION, 'p1.' + nonce).toString('base64url'));
    const [, challenge, proof] = (await once(phone, 'message'))[0].toString().split('.');
    const root = mac(env.PB_SESSION, 'PhoneBridge relay v1\n' + nonce + '\n' + challenge);
    assert.equal(proof, mac(root, 'desktop').toString('base64url'));
    const aes = createCipheriv('aes-256-gcm', mac(root, 'to-desktop'), Buffer.alloc(12));
    const ready =
      'e1.' +
      Buffer.concat([aes.update('M{"type":"ready","version":1}'), aes.final(), aes.getAuthTag()]).toString(
        'base64url'
      );
    phone.send(ready);
    const client = new AgentClient(new URL(url), token, async () => undefined);
    const online = async () => (await client.devices()).some((d) => d.id === deviceId && d.connected);
    for (let i = 0; i < 50 && !(await online()); i++) await wait(20);
    assert.equal(await online(), true);
    assert(connected);
    phone.send(ready);
    for (let i = 0; i < 50 && (await online()); i++) await wait(20);
    assert.equal(await online(), false);
    assert(ended);
    await client.close();
  }
);

test('only iOS typing gets extra time for the keyboard, with a bounded action deadline', () => {
  assert.equal(commandTimeoutMs('tap', ['ios']), 15000);
  assert.equal(commandTimeoutMs('set_text', []), 15000);
  const budget = commandTimeoutMs('set_text', ['ios']);
  assert.equal(budget, 45000);
  const phone = new IPhoneControl(true, 'example.app');
  phone.command(acquire, 0);
  const request = { id: 'entry', method: 'set_text', params: { nodeId: 'row', text: 'hello' }, controlId: first };
  const next = phone.command(request, 1000);
  assert('request' in next);
  // The first iPad software keyboard can take over 23 seconds. Only allow
  // that extra time after the field was selected promptly.
  assert.equal(next.request.focusDeadline, 13000);
  assert.equal(next.request.deadline, 1000 + budget - 10000);
  assert(phone.enteringText);
  assert.equal(phone.command(tap, 33000).reply?.error?.code, 'BUSY');
  phone.reply({ id: 'entry', result: { performed: true } });
  assert(!phone.enteringText);
  assert.equal(phone.command(tap, 42000).request?.deadline, 54000);
});
