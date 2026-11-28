import test from 'node:test';
import assert from 'node:assert/strict';
import { upgradeBlocked } from '../macos/server.mjs';

test('an idle connected phone does not block replacing the background service', () => {
  assert.equal(upgradeBlocked(undefined), false);
  assert.equal(upgradeBlocked({ connected: false, devices: [] }), false);
  assert.equal(upgradeBlocked({ connected: true, devices: [{ connected: true, busy: false, controlling: false, waitingCount: 0 }] }), false);
  assert.equal(upgradeBlocked({ connected: true, devices: [{ connected: false, busy: true }, { connected: true, controlling: false }] }), false);
});

test('an AI task in control, in a queue or in flight postpones the upgrade', () => {
  assert.equal(upgradeBlocked({ connected: true, devices: [{ connected: true, controlling: true }] }), true);
  assert.equal(upgradeBlocked({ connected: true, devices: [{ connected: true, waitingCount: 2 }] }), true);
  assert.equal(upgradeBlocked({ connected: true, devices: [{ connected: true, busy: true }] }), true);
  // Hubs without per-device status fall back to their single busy flag.
  assert.equal(upgradeBlocked({ connected: true, busy: true }), true);
  assert.equal(upgradeBlocked({ connected: true, busy: false }), false);
});
