import assert from 'node:assert/strict';
import test from 'node:test';
import * as pairing from '../src/pairing.js';
import { once } from 'node:events';
import http from 'node:http';
import { WebSocket } from 'ws';
import { createCipheriv, createDecipheriv, createHmac, randomUUID } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import { PhoneHub } from '../src/hub.js';
import { MemoryOperationJournal } from '../src/operation-journal.js';
import { createRelayServer } from '../src/relay-server.js';
import { acceptDevice } from '../src/relay-session.js';
import { startRelay, relayTlsOptions } from '../src/relay-client.js';

const base = 'wss://relay.example/phonebridge',
  token = 'x'.repeat(43);
test('normalize international hostnames for the QR and room derivation', () => {
  const idn = pairing.relayProfile('wss://例子.example/phonebridge', token)!;
  const ascii = pairing.relayProfile('wss://xn--fsqu00a.example/phonebridge', token)!;
  assert.deepEqual(idn, ascii);
  assert.equal(idn.device, 'wss://xn--fsqu00a.example/phonebridge/device');
  for (const bad of ['１２７.０.０.１', '例子.example@host', 'bad\\\\example', '例子..example', '127.1', '例子．example']) {
    assert.throws(() => pairing.relayProfile('wss://' + bad + '/phonebridge', token));
  }
});

test('opt-in relay separates routing and QR keys from the local Hub token', () => {
  assert.equal(typeof pairing.relayProfile, 'function');
  assert.equal(pairing.relayProfile('', token), undefined);
  const p = pairing.relayProfile(base, token)!;
  assert.equal(p.device, base + '/device');
  assert.equal(p.desktop, base + '/desktop');
  assert.equal(pairing.relayProfile('wss://relay.example/', token)?.device, p.device);
  assert.match(p.secret, /^pbr1_[\w-]{43}$/);
  assert.ok(!pairing.pairingUri(p.device, p.secret).includes(token));
  assert.notEqual(p.secret, p.room);
  assert.notEqual(p.room, pairing.relayProfile(base + '2', token)!.room);
  for (const bad of [
    'ws://relay.example/app',
    'https://relay.example/app',
    base + '?x',
    base + '#x',
    base + '/device',
    'wss://u@relay.example/app',
    base + '/../app',
    base + '/%2f',
    base + '//',
    'wss://relay..example/app',
    'wss://-bad.example',
    'wss://relay.example-',
    'wss://127.1/app',
    'wss://' + 'x'.repeat(64) + '.example',
    'wss://0x7f000001/phonebridge',
  ]) {
    assert.throws(() => pairing.relayProfile(bad, token));
  }
});

test('relay forwards only an allowed pair under its prefix, disconnecting both on loss', async t => {
  const p = pairing.relayProfile(base, token)!;
  const server: http.Server = createRelayServer({ prefix: '/phonebridge', roomIds: [p.roomId] });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const address = server.address();
  assert.ok(address && typeof address !== 'string');
  const origin = 'http://127.0.0.1:' + address.port;
  const clients: WebSocket[] = [];
  t.after(() => {
    for (const ws of clients) ws.terminate();
    server.closeAllConnections();
    server.close();
  });
  const open = (suffix: string, room = p.room) => {
    const w = new WebSocket(origin.replace('http:', 'ws:') + suffix, {
      headers: { Authorization: 'Bearer ' + room },
    });
    clients.push(w);
    return w;
  };
  assert.equal((await fetch(origin + '/phonebridge/health')).status, 200);
  for (const path of ['/health', '/device', '/rpc', '/phonebridge/rpc', '/phonebridge/device']) {
    assert.equal((await fetch(origin + path)).status, 404);
  }
  await assert.rejects(once(open('/phonebridge/desktop', 'z'.repeat(43)), 'open'), /401/);
  await assert.rejects(once(open('/phonebridge/device'), 'open'), /503/);
  const desktop = open('/phonebridge/desktop');
  await once(desktop, 'open');
  const phone = open('/phonebridge/device');
  await once(phone, 'open');
  await assert.rejects(once(open('/phonebridge/device'), 'open'), /409/);
  phone.send('opaque');
  assert.equal((await once(desktop, 'message'))[0].toString(), 'opaque');
  desktop.send('reply');
  assert.equal((await once(phone, 'message'))[0].toString(), 'reply');
  phone.close();
  await once(desktop, 'close');
});

test('desktop verifies the Android proof, encrypts both directions and rejects replay', async () => {
  const secret = 'pbr1_' + 'A'.repeat(43);
  const hello = 'p1.AQEBAQEBAQEBAQEBAQEBAQ.yV33dDw0ilbhdSyPjG5FPKuU9pRSLsoUUO6QWJrlTV8';
  assert.throws(() => acceptDevice(secret, hello.slice(0, -1) + 'A'));
  const session = acceptDevice(secret, hello, Buffer.alloc(16, 2));
  assert.equal(session.proof, 'd1.AgICAgICAgICAgICAgICAg.JbQnYkaJJoXOZs3ZjLUa_8F5V_hWv0F1v9rlnVRIKmA');
  const frame = 'e1.Jgr4rXmgaUgf-eHdFOayLYLqqrN-UVXjau3lA84';
  assert.equal(session.open(frame), 'Mhello 你好');
  assert.throws(() => session.open(frame));
  assert.equal(session.seal('Mworld'), 'e1.91LqJX0IdGeCoeM9zlgLG2niwZkGEA');
  assert.equal(session.seal('C4004'), 'e1.6Qj5Lkhn_87M-EIhXDH6AfOAXcBk');
  assert.throws(() => acceptDevice(secret, hello).open(frame));
});

test(
  'desktop connects an authenticated relay phone to the local Hub and drops it on disconnect',
  { timeout: 8000 },
  async t => {
    const profile = pairing.relayProfile(base, token)!;
    const server = createRelayServer({ roomIds: [profile.roomId] });
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    const addr = server.address();
    assert.ok(addr && typeof addr !== 'string');
    const loop = 'ws://127.0.0.1:' + addr.port + '/phonebridge/';
    const hub = new PhoneHub({ token, port: 0, journal: new MemoryOperationJournal() });
    const url = await hub.start();
    const headers = { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' };
    const online = async () => (await (await fetch(url + '/status', { headers })).json()).connected;
    let state = '';
    const stop = startRelay(
      { ...profile, desktop: loop + 'desktop' },
      token,
      () => url.replace('http:', 'ws:') + '/device',
      s => (state = s)
    );
    let phone: WebSocket | undefined;
    t.after(async () => {
      stop();
      phone?.terminate();
      server.closeAllConnections();
      server.close();
      await hub.close();
    });
    async function until(fn: () => boolean | Promise<boolean>) {
      for (let i = 0; i < 150; i++) {
        if (await fn()) return;
        await delay(15);
      }
      assert.fail('Expected state not reached: ' + state);
    }
    await until(() => state === 'waiting');
    phone = new WebSocket(loop + 'device', { headers: { Authorization: 'Bearer ' + profile.room } });
    await once(phone, 'open');
    const mac = (key: string | Buffer, value: string) => createHmac('sha256', key).update(value).digest();
    const nonce = 'AQEBAQEBAQEBAQEBAQEBAQ';
    phone.send('p1.' + nonce + '.' + mac(profile.secret, 'p1.' + nonce).toString('base64url'));
    const [tag, challenge, proof] = (await once(phone, 'message'))[0].toString().split('.');
    const root = mac(profile.secret, 'PhoneBridge relay v1\n' + nonce + '\n' + challenge);
    assert.equal(tag, 'd1');
    assert.equal(proof, mac(root, 'desktop').toString('base64url'));
    assert.equal(await online(), false);
    function send(value: object, seq: number) {
      const iv = Buffer.alloc(12);
      iv.writeUInt32BE(seq, 8);
      const c = createCipheriv('aes-256-gcm', mac(root, 'to-desktop'), iv);
      phone!.send(
        'e1.' +
          Buffer.concat([c.update('M' + JSON.stringify(value)), c.final(), c.getAuthTag()]).toString('base64url')
      );
    }
    send(
      {
        type: 'hello',
        protocol: 2,
        deviceId: randomUUID(),
        device: 'Relay test',
        readOnly: true,
        capabilities: [],
      },
      0
    );
    await until(online);
    const { devices } = await (await fetch(url + '/devices', { headers })).json();
    assert.equal(devices[0].viaRelay, true);
    const command = once(phone, 'message');
    const rpc = fetch(url + '/rpc', {
      method: 'POST',
      headers,
      body: JSON.stringify({ method: 'state', params: {} }),
    });
    const data = Buffer.from((await command)[0].toString().slice(3), 'base64url');
    const dec = createDecipheriv('aes-256-gcm', mac(root, 'to-device'), Buffer.alloc(12));
    dec.setAuthTag(data.subarray(-16));
    const request = JSON.parse(
      Buffer.concat([dec.update(data.subarray(0, -16)), dec.final()])
        .toString()
        .slice(1)
    );
    assert.equal(request.method, 'state');
    send({ id: request.id, result: { ok: true } }, 1);
    assert.equal((await rpc).status, 200);
    phone.close();
    await until(async () => !(await online()));
  }
);

test('relay TLS keeps both default and system trust and never follows redirects', () => {
  const opts = relayTlsOptions(source => (source === 'default' ? ['public', 'extra'] : ['private', 'public']));
  assert.equal(opts.rejectUnauthorized, true);
  assert.equal(opts.followRedirects, false);
  assert.deepEqual(opts.ca, ['public', 'extra', 'private']);
  assert.equal(
    relayTlsOptions(() => {
      throw new Error('unavailable');
    }).ca,
    undefined
  );
});

test('relay reports actionable HTTP states without forwarding its ticket to redirects', async t => {
  const requests: string[] = [];
  let response = 301;
  const server = http.createServer((req, res) => {
    requests.push(req.url!);
    res.writeHead(response, { Location: '/unexpected' }).end();
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  const address = server.address();
  assert.ok(address && typeof address !== 'string');
  t.after(() => {
    server.closeAllConnections();
    server.close();
  });
  const profile = {
    ...pairing.relayProfile(base, token)!,
    desktop: 'ws://127.0.0.1:' + address.port + '/test/desktop',
  };
  for (const [code, state] of [
    [301, 'redirect'],
    [404, 'route'],
    [401, 'denied'],
  ] as const) {
    response = code;
    let last = '';
    const stop = startRelay(
      profile,
      token,
      () => '',
      value => {
        last = value;
      }
    );
    try {
      for (let i = 0; i < 100 && last === 'connecting'; i++) await delay(10);
      assert.equal(last, state);
    } finally {
      stop();
    }
  }
  assert.deepEqual(requests, Array(3).fill('/test/desktop'));
});
