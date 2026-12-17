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
  assert.equal((await status()).relay.state, 'paused');
  const action = async body => (await fetch(dash.url + '/relay', {
    method: 'POST', body: JSON.stringify(body),
    headers: { Origin: new URL(dash.url).origin, 'X-PhoneBridge-CSRF': dash.secret, 'Content-Type': 'application/json' },
  })).status;
  assert.equal(await action({action:'resume'}), 200);
  assert.equal((await status()).qr, s.qr);
  assert.equal(await action({action:'pause'}), 200);
  assert.equal((await status()).qr, 'LAN');
  assert.equal(await action({action:'delete',roomId:s.relay.roomId}), 200);
  assert.equal((await status()).relay.state, 'off');
  assert.equal(await set(base), 200);
  assert.notEqual((await status()).relay.roomId, s.relay.roomId);
});

test('a second room has its own QR, survives restart and never rotates the original pairing', async t => {
  const temp = await mkdtemp(join(tmpdir(), 'JVS-A-multi-relay-'));
  const relayFile = join(temp, 'relay.json');
  const start = () => createDashboard({
    config: { hostAddress: '127.0.0.1', port: 1 }, token: 'j'.repeat(43),
    networks: () => [], qr: async () => 'LAN', relayFile,
    status: async () => ({ connected: false }),
  });
  let dash = await start();
  t.after(async () => { await dash.close(); await rm(temp, { recursive: true, force: true }); });
  const status = async () => (await fetch(dash.url + '/status')).json();
  const change = async body => (await fetch(dash.url + '/relay', {
    method: 'POST', body: JSON.stringify(body),
    headers: { Origin: new URL(dash.url).origin, 'X-PhoneBridge-CSRF': dash.secret, 'Content-Type': 'application/json' },
  })).status;
  const relayBaseUrl = 'wss://127.0.0.1:1/phonebridge';
  assert.equal(await change({ relayBaseUrl }), 200);
  const a = await status();
  assert.equal(await change({ action: 'add', name: 'Second' }), 200);
  const b = await status();
  assert.notEqual(b.qr, a.qr);
  assert.equal(b.relay.roomId, a.relay.roomId); // stable iPhone derivation
  const second = b.relay.pairingRoomId;
  assert.notEqual(second, a.relay.roomId);
  assert.equal(b.relay.rooms.length, 2);
  assert.equal(b.relay.rooms[1].name, 'Second');
  assert.doesNotMatch(JSON.stringify(b.relay), /generation|secret|pbr1_/);
  assert.equal(await change({ action: 'add', name: 'Second' }), 409);
  assert.equal(await change({ action: 'pair', roomId: 'f'.repeat(64) }), 409);
  await dash.close(); dash = await start();
  assert.equal((await status()).qr, b.qr);
  assert.equal(await change({ action: 'pair', roomId: a.relay.roomId }), 200);
  assert.equal((await status()).qr, a.qr);
  assert.equal(await change({ action: 'remove', roomId: second }), 200);
  assert.equal((await status()).relay.rooms.length, 1);
  assert.equal((await status()).qr, a.qr);
});

test('private relay management rejects cross-site writes, invalid invites and guest admin calls', async t => {
  const temp=await mkdtemp(join(tmpdir(),'JVS-A-relay-'));
  const dash=await createDashboard({
    config:{hostAddress:'127.0.0.1',port:1}, token:'t'.repeat(43),
    relayFile:join(temp,'relay.json'),networks:()=>[],qr:async()=>'LAN',status:async()=>({connected:false}),
  });
  t.after(async()=>{await dash.close();await rm(temp,{recursive:true,force:true});});
  const call=(body,origin=new URL(dash.url).origin)=>fetch(dash.url+'/relay-cloud',{
    method:'POST',headers:{Origin:origin,'X-PhoneBridge-CSRF':dash.secret,'Content-Type':'application/json'},body:JSON.stringify(body),
  });
  assert.equal((await call({action:'login'},'https://example.org')).status,403);
  assert.equal((await call({action:'invite'})).status,409);
  const response=await call({action:'join',code:'invalid-guest-code'});
  assert.equal(response.status,409);
  assert.deepEqual(await response.json(),{error:'invite-invalid'});
  const status=await (await fetch(dash.url+'/status')).json();
  assert.equal(status.relay.state,'off');
  assert.equal(status.qr,'LAN');
});
