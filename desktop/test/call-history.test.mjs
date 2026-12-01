import assert from 'node:assert/strict';
import test from 'node:test';
import { randomBytes, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
import WebSocket from '../../bridge/node_modules/ws/wrapper.mjs';
import { mkdtemp, realpath, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { DesktopSupervisor } from '../../bridge/dist/supervisor.js';
import { createDashboard } from '../server.mjs';

test('desktop reads persisted calls from the authenticated supervisor without input or session details', async t => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'phonebridge-history-')));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const token = randomBytes(32).toString('base64url');
  const supervisor = new DesktopSupervisor({ token, port: 0, discovery: false,
    phoneDirectoryPath: join(dir, 'phones.json'), logFile: join(dir, 'operations.jsonl') });
  const url = await supervisor.start();
  t.after(() => supervisor.close());
  const dashboard = await createDashboard({ config: { hostAddress: '127.0.0.1', port: Number(new URL(url).port) }, token });
  t.after(() => dashboard.close());
  const history = dashboard.url + '/operations';
  assert.deepEqual(await (await fetch(history)).json(), { operations: [] });
  const result = await fetch(url + '/rpc', { method: 'POST',
    headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ method: 'commit_text', params: { packageName: 'test.example', text: 'PRIVATE' }, deviceId: 'test-phone' }) });
  assert.equal(result.ok, false);
  const { operations } = await (await fetch(history)).json();
  assert.equal(operations.length, 1);
  assert.deepEqual(Object.keys(operations[0]).sort(), ['deviceId', 'durationMs', 'errorCode', 'method', 'status', 'time']);
  assert.equal(operations[0].method, 'commit_text');
  assert.equal(operations[0].status, 'failed');
  assert.equal(operations[0].deviceId, 'test-phone');
  const headers = { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' };
  const phone = new WebSocket(url.replace('http', 'ws') + '/device', { headers });
  t.after(() => phone.terminate());
  await once(phone, 'open');
  const id = randomUUID();
  phone.send(JSON.stringify({ type: 'hello', protocol: 2, deviceId: id, registrationId: randomUUID(), device: 'Fixture phone', readOnly: true, capabilities: [] }));
  const deadline = Date.now() + 5000;
  while (!(await (await fetch(url + '/status', { headers })).json()).connected) {
    assert.ok(Date.now() < deadline, 'Fixture phone did not connect');
    await delay(10);
  }
  phone.on('message', bytes => {
    const command = JSON.parse(bytes.toString());
    if (command.method === 'state') phone.send(JSON.stringify({ id: command.id, result: {} }));
  });
  const read = await fetch(url + '/rpc', { method: 'POST', headers, body: JSON.stringify({ method: 'state', params: {}, deviceId: id }) });
  assert.equal(read.status, 200);
  const refreshed = await (await fetch(history)).json();
  assert.deepEqual(refreshed.operations.map(row => [row.method, row.status, row.deviceId]),
    [['state', 'completed', id], ['commit_text', 'failed', 'test-phone']]);
  assert.equal((await fetch(history, { headers: { Origin: 'https://example.org' } })).status, 403);
});
