import test from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { randomBytes } from 'node:crypto';
import { cloudManager } from './deploy.mjs';
import { RelaySettings } from '../bridge/dist/relay-settings.js';
import { desktopHeaders } from '../bridge/dist/pairing.js';
const { Miniflare, convertV4MiniflareOptions } = createRequire(import.meta.url)('miniflare');
const key = () => randomBytes(32).toString('base64url');
const account = 'f'.repeat(32);
const ok = (result) => Response.json({ success: true, result });
const login = async () => ({ token: 'mock-oauth', dispose: async () => {} });

test('account onboarding, real Worker and SQLite, two users, replay and immediate revocation', async (t) => {
  const dir = await mkdtemp(join(tmpdir(), 'phonebridge-cf-test-'));
  let mf,
    base,
    logout = 0;
  t.after(async () => {
    await mf?.dispose();
    await rm(dir, { recursive: true, force: true });
  });
  const fetcher = async (url, options) => {
    assert.equal(options.redirect, 'error');
    if (url.startsWith('https://api.cloudflare.com/')) {
      assert.equal(options.headers.Authorization, 'Bearer mock-oauth');
      if (url.endsWith('/accounts?per_page=50')) return ok([{ id: account, name: 'Me' }]);
      if (url.endsWith('/workers/subdomain')) {
        if (!options.method) return Response.json({ errors: [{ code: 10007 }] }, { status: 404 });
        assert.equal(options.method, 'PUT');
        return ok(JSON.parse(options.body));
      }
      if (url.endsWith('/subdomain')) {
        assert.equal(JSON.parse(options.body).enabled, true);
        return ok({});
      }
      assert.equal(options.method, 'PUT');
      const metadata = JSON.parse(options.body.get('metadata'));
      const [rooms, limit, ...secrets] = metadata.bindings;
      assert.deepEqual(metadata.migrations.steps[0].new_sqlite_classes, [rooms.class_name]);
      mf = new Miniflare(
        convertV4MiniflareOptions({
          host: '127.0.0.1',
          port: 0,
          workers: [
            {
              name: 'test-relay',
              modules: true,
              compatibilityDate: metadata.compatibility_date,
              script: await options.body.get(metadata.main_module).text(),
              bindings: Object.fromEntries(secrets.map((v) => [v.name, v.text])),
              durableObjects: { ROOMS: { className: rooms.class_name, useSQLite: true } },
              ratelimits: { LIMIT: { namespace_id: limit.namespace_id, simple: limit.simple } },
            },
          ],
        })
      );
      await mf.ready;
      return ok({});
    }
    assert.ok(url.startsWith(base + '/'));
    return mf.dispatchFetch(url, options);
  };
  const setup = async (id, token = key()) => {
    const profiles = [];
    const file = join(dir, id + '.json');
    const relay = new RelaySettings(
      file,
      token,
      () => '',
      (profile) => {
        profiles.push(profile);
        return () => {};
      }
    );
    await relay.load();
    const manager = cloudManager(relay, token, {
      fetcher,
      login: async () => ({
        ...(await login()),
        dispose: async () => {
          logout++;
        },
      }),
    });
    t.after(() => {
      manager.close();
      relay.close();
    });
    return {
      relay,
      profiles,
      file,
      token,
      call: (action, body = {}) => manager.command({ action, ...body }),
    };
  };
  const owner = await setup('owner');
  assert.equal((await owner.call('login')).accounts.length, 1);
  await assert.rejects(owner.call('deploy', { account: 'wrong' }), /cloud-account/);
  const created = await owner.call('deploy', { account });
  base = created.base.replace(/^wss:/, 'https:');
  assert.equal(logout, 1);
  assert.equal(owner.relay.status.cloudRole, 'owner');
  assert.equal((await mf.dispatchFetch(base + '/health')).status, 200);
  await assert.rejects(owner.call('deploy', { account }), /cloud-active/);
  const { code } = await owner.call('invite');
  const guest = await setup('guest');
  await assert.rejects(guest.call('join', { code: code + '@localhost' }), /invite-invalid/);
  await guest.call('join', { code });
  for (const user of [owner, guest]) {
    const before = user.relay.status;
    user.relay.manage({ action: 'pause' });
    await assert.rejects(user.call('login'), /cloud-active/);
    await assert.rejects(user.call('join', { code }), /cloud-active/);
    user.relay.manage({ action: 'resume' });
    assert.deepEqual(user.relay.status, before);
    assert.deepEqual(user.profiles.at(-1), user.profiles[0]);
  }
  const other = await setup('other');
  await assert.rejects(other.call('join', { code }), /invite-invalid/);
  assert.equal(other.relay.status.state, 'off');
  assert.throws(() => guest.relay.manage({ action: 'add', name: 'extra' }));
  await assert.rejects(guest.call('invite'), /cloud-owner/);
  const saved = await readFile(guest.file, 'utf8');
  assert.ok(!saved.includes(code.split('.').at(-1)));
  const restored = await setup('guest', guest.token);
  assert.equal(restored.profiles[0].roomId, guest.profiles[0].roomId);
  const retry = await setup('retry', guest.token);
  await retry.call('join', { code });
  assert.equal(retry.profiles[0].roomId, guest.profiles[0].roomId);
  const joinWs = async (p, side = 'desktop', status = 101) => {
    const headers = side === 'desktop' ? desktopHeaders(p) : { Authorization: 'Bearer ' + p.room };
    const res = await mf.dispatchFetch(base + '/' + side, { headers: { ...headers, Upgrade: 'websocket' } });
    assert.equal(res.status, status);
    res.webSocket?.accept();
    return res.webSocket;
  };
  const a = owner.profiles[0],
    b = guest.profiles[0];
  assert.ok(!JSON.stringify(owner.relay.status).includes(a.owner));
  await joinWs({ ...a, owner: undefined }, 'desktop', 401);
  const [da, db] = await Promise.all([joinWs(a), joinWs(b)]);
  await joinWs(a, 'desktop', 409);
  const [pa, pb] = await Promise.all([joinWs(a, 'device'), joinWs(b, 'device')]);
  const receive = (ws, type = 'message') =>
    new Promise((resolve, reject) => {
      const origin = new Error(type + ' timeout');
      const timer = setTimeout(() => reject(origin), 3000);
      ws.addEventListener(
        type,
        (e) => {
          clearTimeout(timer);
          if (type === 'close') ws.close();
          resolve(e.data ?? e.code);
        },
        { once: true }
      );
    });
  const hello = () => 'p1.' + key().slice(0, 22) + '.' + key();
  const ah = hello(),
    bh = hello();
  const both = Promise.all([receive(da), receive(db)]);
  pa.send(ah);
  pb.send(bh);
  assert.deepEqual(await both, [ah, bh]);
  const pong = receive(pb);
  db.send(hello().replace('p1.', 'd1.'));
  await pong;
  const [item] = (await owner.call('list')).invites;
  assert.equal(item.online, true);
  const disconnected = Promise.all([receive(pb, 'close'), receive(db, 'close')]);
  await owner.call('revoke', { id: item.id });
  await disconnected;
  await joinWs(b, 'desktop', 401);
  await assert.rejects(other.call('join', { code }), /invite-invalid/);
  const stillOn = receive(da);
  pa.send('e1.' + key());
  assert.match(await stillOn, /^e1/);
  const next = await owner.call('invite');
  const [pending] = (await owner.call('list')).invites;
  assert.equal(pending.used, false);
  await owner.call('revoke', { id: pending.id });
  await assert.rejects(other.call('join', next), /invite-invalid/);
  const early = await owner.call('invite');
  await other.call('join', early);
  const waiting = await joinWs(other.profiles[0]);
  const ready = receive(waiting);
  waiting.send('r1.wait');
  assert.equal(await ready, 'r1.ready');
  const ended = receive(waiting, 'close');
  const [beforePair] = (await owner.call('list')).invites;
  await owner.call('revoke', { id: beforePair.id });
  // Exercise the inbound path even if the hibernating socket hasn't sent a frame yet.
  await joinWs(other.profiles[0], 'device', 503);
  if (waiting.readyState === 1) waiting.send(hello().replace('p1.', 'd1.'));
  await ended;
  await joinWs(other.profiles[0], 'desktop', 401);
  pa.close(1000);
  da.close(1000);
});

test('failed auth, unexpected API errors and stale credentials fail closed', async () => {
  const relay = { status: { state: 'off' } };
  const manager = cloudManager(relay, key(), {
    login,
    fetcher: async () => {
      throw Error('mock-oauth');
    },
  });
  await assert.rejects(manager.command({ action: 'login' }), /^Error: cloud-login$/);
  await assert.rejects(manager.command({ action: 'deploy', account }), /cloud-account/);
  manager.close();
});

test('existing subdomain stays untouched and publish failure leaves local pairing off', async () => {
  let disposed = false;
  const history = [];
  const manager = cloudManager({ status: { state: 'off' } }, key(), {
    login: async () => ({
      token: 'mock',
      dispose: async () => {
        disposed = true;
      },
    }),
    fetcher: async (url, options) => {
      const path = new URL(url).pathname;
      const method = options.method || 'GET';
      history.push({ path, method });
      if (path.endsWith('/accounts')) return ok([{ id: account, name: 'Personal' }]);
      if (path.endsWith('/workers/subdomain')) return ok({ subdomain: 'existing' });
      if (method === 'POST') return Response.json({ success: false }, { status: 403 });
      return ok({});
    },
  });
  await manager.command({ action: 'login' });
  await assert.rejects(manager.command({ action: 'deploy', account }), /cloud-domain/);
  assert.equal(disposed, true);
  assert.deepEqual(
    history.map((h) => h.method),
    ['GET', 'GET', 'PUT', 'POST', 'DELETE']
  );
  assert.equal(history[2].path, history[4].path);
  assert.match(history[4].path, /\/scripts\/pb-[0-9a-f]{20}$/);
  manager.close();
});

test('an existing private relay blocks accidental deploy and redemption before network access', async () => {
  let calls = 0;
  const hit = async () => {
    calls++;
  };
  const manager = cloudManager({ status: { state: 'waiting' } }, key(), { login: hit, fetcher: hit });
  for (const action of ['login', 'deploy', 'restore', 'join']) {
    await assert.rejects(manager.command({ action }), /cloud-active/);
  }
  assert.equal(calls, 0);
  manager.close();
});

test('unused code expires at 24 hours and already redeemed rooms remain independent', async (t) => {
  const { DatabaseSync } = await import('node:sqlite');
  const { Relay } = await import('./worker.mjs');
  const db = new DatabaseSync(':memory:');
  t.after(() => db.close());
  const relay = new Relay({
    storage: {
      sql: {
        exec(sql, ...args) {
          const rows = db.prepare(sql).all(...args);
          return { one: () => rows[0], toArray: () => rows };
        },
      },
    },
    getWebSockets: () => [],
  });
  const call = (action, id, auth = '') =>
    relay.fetch(new Request('https://internal/' + action, { headers: { id, auth } }));
  let now = 100000000;
  t.mock.method(Date, 'now', () => now);
  call('invite', 'unused');
  call('invite', 'active');
  now += 86400000 - 1;
  assert.equal(call('redeem', 'original', 'active').status, 200);
  now++;
  assert.equal(call('redeem', 'later', 'unused').status, 403);
  assert.equal(call('redeem', 'original', 'active').status, 200);
  assert.equal(call('redeem', 'different', 'active').status, 403);
  const { invites } = await call('list', '').json();
  assert.deepEqual(
    invites.map((item) => item.id),
    ['active']
  );
});

test('custom guest route issues isolated invites without touching either existing room', async (t) => {
  const { guestAdmin } = await import('./deploy.mjs');
  const { createHash } = await import('node:crypto');
  const dir = await mkdtemp(join(tmpdir(), 'phonebridge-guest-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const token = key();
  const base = 'wss://relay.example/phonebridge';
  const { auth, host, address } = guestAdmin(token, base);
  const url = address.replace('wss:', 'https:');
  const mf = new Miniflare(
    convertV4MiniflareOptions({
      host: '127.0.0.1',
      port: 0,
      workers: [
        {
          name: 'test-guest',
          modules: true,
          compatibilityDate: '2026-04-07',
          script: await readFile(new URL('./worker.mjs', import.meta.url), 'utf8'),
          bindings: { GUEST_HOST: host, ADMIN_HASH: createHash('sha256').update(auth).digest('hex') },
          durableObjects: { ROOMS: { className: 'Relay', useSQLite: true } },
          ratelimits: { LIMIT: { namespace_id: '2', simple: { limit: 60, period: 60 } } },
        },
      ],
    })
  );
  t.after(() => mf.dispose());
  const fetcher = async (target, options) => {
    assert.ok(target.startsWith(url + '/'));
    return mf.dispatchFetch(target, options);
  };
  const connections = [];
  function setup(name, secret = key()) {
    const settings = new RelaySettings(
      join(dir, name),
      secret,
      () => '',
      (profile) => {
        connections.push(profile);
        return () => connections.splice(connections.indexOf(profile), 1);
      }
    );
    const manager = cloudManager(settings, secret, { fetcher });
    t.after(() => {
      manager.close();
      settings.close();
    });
    return { settings, call: (action, inputs = {}) => manager.command({ action, ...inputs }) };
  }
  const owner = setup('owner', token);
  await owner.settings.change(base);
  owner.settings.manage({ action: 'add', name: 'two' });
  const previous = await readFile(join(dir, 'owner'));
  const originals = connections.slice();
  assert.equal(originals.length, 2);
  assert.equal((await mf.dispatchFetch('https://relay.example/phonebridge/health')).status, 404);
  assert.equal((await mf.dispatchFetch('https://other.example/phonebridge-guests/health')).status, 404);
  const stranger = setup('other');
  await stranger.settings.change(base);
  await assert.rejects(stranger.call('list'), /cloud-owner/);
  const guest = setup('guest');
  for (const target of [
    '127.0.0.1',
    'localhost',
    'x.local',
    'user@host.example',
    'host.example/path',
    'relay.example:123',
  ]) {
    await assert.rejects(guest.call('join', { code: 'PB2.' + target + '.' + key() }), /invite-invalid/);
  }
  const { code, id } = await owner.call('invite');
  assert.ok(code.startsWith('PB2.relay.example.'));
  await guest.call('join', { code });
  assert.equal(guest.settings.status.baseUrl, address);
  await assert.rejects(setup('replay').call('join', { code }), /invite-invalid/);
  await assert.rejects(guest.call('invite'), /cloud-owner/);
  const ws = (profile) =>
    mf.dispatchFetch(url + '/desktop', { headers: { Upgrade: 'websocket', ...desktopHeaders(profile) } });
  assert.equal((await ws(originals[0])).status, 401);
  const profile = connections.at(-1);
  const response = await ws(profile);
  assert.equal(response.status, 101);
  response.webSocket.accept();
  assert.equal((await owner.call('list')).invites[0].used, true);
  await owner.call('revoke', { id });
  assert.equal((await ws(profile)).status, 401);
  assert.deepEqual((await owner.call('list')).invites, []);
  assert.deepEqual(await readFile(join(dir, 'owner')), previous);
  assert.ok(originals.every((p, i) => connections[i] === p));
});
