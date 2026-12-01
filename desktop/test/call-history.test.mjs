import assert from 'node:assert/strict';
import test from 'node:test';
import { execFileSync } from 'node:child_process';
import { randomBytes, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
import WebSocket from '../../bridge/node_modules/ws/wrapper.mjs';
import { mkdtemp, realpath, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { FileOperationJournal } from '../../bridge/dist/operation-journal.js';
import { DesktopSupervisor } from '../../bridge/dist/supervisor.js';
import { createDashboard } from '../server.mjs';

test('new Windows journals belong to the actual user and reopen with a private ACL', { skip: process.platform !== 'win32' }, async t => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'phonebridge-history-owner-')));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const path = join(dir, 'operations.jsonl');
  const row = { version: 1, requestId: randomUUID(), time: new Date().toISOString(), method: 'state',
    params: {}, status: 'started', outcome: 'unknown' };
  // Calling the journal directly retains the native error if file creation, ACL setup or writing fails.
  await new FileOperationJournal({ path }).append(row);
  const probe = `
    $ErrorActionPreference = 'Stop'
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = [IO.File]::GetAccessControl([Console]::In.ReadToEnd())
    if ($acl.GetOwner([Security.Principal.SecurityIdentifier]) -ne $user) { throw 'New journal belongs to a different owner.' }
    if (-not $acl.AreAccessRulesProtected) { throw 'New journal inherits permissions.' }
  `;
  execFileSync('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', probe], { input: path, windowsHide: true, timeout: 10000 });
  const reopened = new FileOperationJournal({ path });
  assert.equal((await reopened.readPage()).operations[0].requestId, row.requestId);
  await reopened.append({ ...row, status: 'completed', outcome: 'device_reported_success', durationMs: 1 });
  assert.equal((await new FileOperationJournal({ path }).read()).operations[0].status, 'completed');
});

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
  const rejected = await result.json();
  assert.equal(rejected.error?.code, 'NO_DEVICE', 'Offline RPC should persist its rejection before returning NO_DEVICE');
  const historyResponse = await fetch(history);
  const { operations, error } = await historyResponse.json();
  assert.equal(historyResponse.status, 200, error);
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

  const auditUrl = dashboard.url + '/operation-history';
  const auditHeaders = { Origin: new URL(dashboard.url).origin, 'X-PhoneBridge-CSRF': dashboard.secret, 'Content-Type': 'application/json' };
  const audit = body => fetch(auditUrl, { method: 'POST', headers: auditHeaders, body: JSON.stringify(body) });
  const first = await (await audit({ pageSize: 1 })).json();
  assert.equal(first.total, 2);
  assert.equal(first.operations.length, 1);
  assert.equal(first.operations[0].method, 'state');
  assert.ok(first.operations[0].requestId && first.operations[0].connectionId && first.operations[0].startedAt);
  assert.ok(first.totalDurationMs >= 0);
  assert.equal(first.controlDurationMs, null);
  const filtered = await (await audit({ query: 'TEST.EXAMPLE', status: 'failed', method: 'commit_text', deviceId: 'test-phone' })).json();
  assert.equal(filtered.total, 1);
  assert.equal(filtered.operations[0].outcome, 'not_dispatched');
  assert.deepEqual(filtered.operations[0].auditParams, { packageName: 'test.example', textLength: 7 });
  assert.equal(JSON.stringify(filtered).includes(token), false);
  assert.equal(JSON.stringify(filtered).includes(dashboard.secret), false);
  assert.doesNotMatch(JSON.stringify(filtered), /PRIVATE|"params"/);
  for (const body of [{ page: 0 }, { pageSize: 101 }, { query: 'a'.repeat(121) }, { from: 'invalid' }, { from: '2026-01-01T00:00:00+99:99' }, { from: '2026-01-02T00:00:00Z', to: '2026-01-01T00:00:00Z' }, { status: 'ok' }, { method: 'unknown' }, { text: 'private' }, null]) {
    assert.equal((await audit(body)).status, 400);
  }
  assert.equal((await fetch(auditUrl, { method: 'POST', headers: auditHeaders, body: 'unsupported' })).status, 400);
  assert.equal((await audit({ query: 'a'.repeat(5000) })).status, 413);
  assert.equal((await fetch(auditUrl, { method: 'POST', headers: { ...auditHeaders, 'Content-Type': 'text/plain' }, body: '{}' })).status, 415);
  assert.equal((await fetch(auditUrl, { method: 'POST', body: '{}' })).status, 403);
  assert.equal((await fetch(auditUrl, { method: 'POST', headers: { ...auditHeaders, Origin: 'https://example.org' }, body: '{}' })).status, 403);
  assert.equal((await fetch(url + '/operation-history', { method: 'POST', body: '{}' })).status, 401);
  assert.equal((await fetch(url + '/operation-history', { method: 'POST', headers, body: '{"page":0}' })).status, 400);
});
