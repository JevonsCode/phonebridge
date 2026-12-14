import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { createDashboard } from '../server.mjs';

test('settings use a private relay profile and QR without rewriting LAN or disclosing pairing secrets', async t => {
  const temp = await mkdtemp(join(tmpdir(), 'JVS-A-relay-'));
  const config = { hostAddress: '127.0.0.1', port: 1 },
    token = 'h'.repeat(43);
  const relayFile = join(temp, 'relay.json');
  const start = () =>
    createDashboard({
      config,
      token,
      relayFile,
      networks: () => [],
      qr: async () => 'LAN',
      status: async () => ({ connected: false }),
    });
  let dash = await start();
  t.after(async () => {
    await dash.close();
    await rm(temp, { recursive: true, force: true });
  });
  const status = async () => (await fetch(dash.url + '/status')).json();
  const set = async (relayBaseUrl, authorized = true) =>
    (
      await fetch(dash.url + '/relay', {
        method: 'POST',
        headers: authorized
          ? {
              Origin: new URL(dash.url).origin,
              'X-PhoneBridge-CSRF': dash.secret,
              'Content-Type': 'application/json',
            }
          : {},
        body: JSON.stringify({ relayBaseUrl }),
      })
    ).status;
  assert.equal((await status()).qr, 'LAN');
  const base = 'wss://127.0.0.1:1/phonebridge';
  assert.equal(await set(base, false), 403);
  assert.equal(await set(base), 200);
  const s = await status();
  assert.equal(s.relay.baseUrl, base);
  assert.match(s.relay.roomId, /^[a-f0-9]{64}$/);
  assert.match(s.qr, /^data:image\/png;base64,/);
  assert.equal(s.port, 1);
  const saved = await readFile(relayFile, 'utf8');
  assert.ok(!saved.includes(token) && !saved.includes('pbr1_'));
  assert.equal(await set('ws://example.invalid/test'), 409);
  assert.equal(await readFile(relayFile, 'utf8'), saved);
  await dash.close();
  dash = await start();
  assert.equal((await status()).relay.roomId, s.relay.roomId);
  assert.equal(await set(''), 200);
  assert.equal((await status()).qr, 'LAN');
  assert.equal(await set(base), 200);
  assert.notEqual((await status()).relay.roomId, s.relay.roomId);
});
