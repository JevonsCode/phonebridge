import { createHmac } from 'node:crypto';
import { execFile, spawn } from 'node:child_process';
import { cp, mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { openIPhoneSession } from '../../bridge/dist/iphone-session.js';
import { relayProfile } from '../../bridge/dist/pairing.js';
import { validateHubUrl, privateIPv4Range } from '../../bridge/dist/hub-url.js';

const execute = promisify(execFile);
const idFor = (token, udid) => {
  const id = createHmac('sha256', token)
    .update('PhoneBridge iPhone v1\n' + udid)
    .digest('hex');
  return [
    id.slice(0, 8),
    id.slice(8, 12),
    '4' + id.slice(13, 16),
    '8' + id.slice(17, 20),
    id.slice(20, 32),
  ].join('-');
};

// Xcode 27 added properties.*. Keep compatibility with the Xcode 15/16/26 schema.
// Only a local pseudonym, not a raw UDID, leaves this module for the dashboard.
export function physicalPhones(data, token) {
  const phones = [];
  for (const device of data?.result?.devices ?? []) {
    const hw = device.properties?.hardware ?? device.hardwareProperties;
    const link = device.properties?.connection ?? device.connectionProperties;
    // Xcode can omit reality and marketingName before pairing. Only accept
    // hardware-style IDs over USB in that case. Simulators have UUIDs.
    const wiredHardware = hw?.reality == null && link?.transportType === 'wired' &&
      hw?.platform === 'iOS' && /^[a-f0-9]{8}-[a-f0-9]{16}$/i.test(hw?.udid ?? '');
    if (
      (hw?.reality !== 'physical' && !wiredHardware) ||
      !['iPhone', 'iPad'].includes(hw.deviceType) ||
      !link ||
      !/^[A-Fa-f0-9-]{16,64}$/.test(hw.udid ?? '')
    )
      continue;
    const key = idFor(token, hw.udid);
    const transport =
      link.transportType === 'wired'
        ? 'usb'
        : ['wireless', 'localNetwork', 'network'].includes(link.transportType)
          ? 'wifi'
          : 'unknown';
    const model = typeof hw.marketingName === 'string' ? hw.marketingName.slice(0, 45) : hw.deviceType;
    const paired = link.pairingState === 'paired';
    const developerMode =
      device.deviceProperties?.developerModeStatus ?? device.properties?.state?.developerModeStatus;
    phones.push({
      udid: hw.udid,
      id: key,
      family: hw.deviceType,
      label: model + ' · ' + key.slice(-4),
      transport,
      paired,
      developerMode:
        developerMode === 'disabled' ? 'disabled' : developerMode === 'enabled' ? 'enabled' : 'unknown',
    });
  }
  return phones;
}
export async function listPhones(token) {
  const { stdout } = await execute(
    '/usr/bin/xcrun',
    ['devicectl', 'list', 'devices', '--timeout', '8', '--quiet', '--json-output', '/dev/stdout'],
    { timeout: 11000, maxBuffer: 8 * 1024 * 1024 }
  );
  return physicalPhones(JSON.parse(stdout), token);
}
export function launchSpec({ path, work, phone, team, bundle, actions, invitation, cellular = false }) {
  const flags = [
    '-project',
    join(path, 'PhoneBridge.xcodeproj'),
    '-scheme',
    'PhoneBridgeUITests',
    '-derivedDataPath',
    join(work, 'Build'),
    '-destination',
    'platform=iOS,id=' + phone.udid,
    '-destination-timeout',
    '25',
    '-parallel-testing-enabled',
    'NO',
    '-disableAutomaticPackageResolution',
    '-test-timeouts-enabled',
    'NO',
    '-only-testing:PhoneBridgeUITests/PhoneBridgeTests/testWirelessSession',
    'DEVELOPMENT_TEAM=' + team,
    'test',
  ];
  const env = { PATH: '/usr/bin:/bin:/usr/sbin:/sbin', LANG: 'en_US.UTF-8' };
  for (const name of ['HOME', 'USER', 'LOGNAME', 'TMPDIR'])
    if (process.env[name]) env[name] = process.env[name];
  for (const [k, v] of Object.entries({ ...invitation, PB_CELLULAR: cellular ? '1' : '0', PB_APP: bundle, PB_ACTIONS: actions ? '1' : '0' }))
    if (typeof v === 'string') env['TEST_RUNNER_' + k] = v;
  return { flags, env };
}
const validBundle = (name) =>
  typeof name === 'string' &&
  name.length <= 200 &&
  /^[a-zA-Z0-9][a-zA-Z0-9-]*(?:\.[a-zA-Z0-9][a-zA-Z0-9-]*)+$/.test(name) &&
  !/^com\.apple\.(springboard|coreauthui|preboard|usernotificationsui|securityagent)$/i.test(name);
export class IPhoneManager {
  #current;
  #state = 'idle';
  #phones = [];
  #closed = false;
  #scan = 0;
  constructor({ root, token, endpoint, relay, discover = listPhones, open = openIPhoneSession, run = spawn }) {
    Object.assign(this, { root, token, endpoint, relay, discover, open, run });
  }
  profile() {
    const value = this.relay?.();
    return value?.baseUrl && value.state !== 'paused' && value.roomId
      ? relayProfile(value.baseUrl, this.token, 'iphone-' + value.roomId, value.cloudRole)
      : undefined;
  }
  get status() {
    const current = this.#current;
    return {
      state: this.#state,
      phones: this.#phones.map(({ udid, ...phone }) => phone),
      ...(current
        ? { deviceId: current.id, bundle: current.bundle, actions: current.actions, viaRelay: current.viaRelay, cellular: current.cellular }
        : {}),
      relayRoomId: this.profile()?.roomId,
    };
  }
  async command(body) {
    if (this.#closed || !body || typeof body !== 'object') throw new Error('Invalid iPhone request.');
    if (body.action === 'stop') {
      this.stop();
      return;
    }
    if (this.#current) throw new Error('Stop the current iPhone session first.');
    if (body.action === 'scan') {
      const scan = ++this.#scan;
      this.#state = 'scanning';
      const phones = await this.discover(this.token).catch(() => undefined);
      if (scan !== this.#scan || this.#closed) return;
      this.#phones = phones ?? [];
      this.#state = phones ? 'scanned' : 'xcode';
      return;
    }
    const { id, bundle, team, actions, viaRelay = false, cellular = false } = body;
    if (
      body.action !== 'start' ||
      typeof actions !== 'boolean' ||
      typeof viaRelay !== 'boolean' ||
      typeof cellular !== 'boolean' ||
      (cellular && !viaRelay) ||
      !validBundle(bundle) ||
      typeof team !== 'string' ||
      !/^[A-Z0-9]{10}$/.test(team) ||
      !this.#phones.some((phone) => phone.id === id)
    )
      throw new Error('Select a paired iPhone or iPad and enter a valid team and app identifier.');
    const profile = viaRelay ? this.profile() : undefined;
    if (viaRelay && (!profile || profile.roomId !== body.roomId))
      throw new Error('Review the current iOS relay room.');
    ++this.#scan;
    const s = (this.#current = { id, bundle, actions, viaRelay, cellular, cancel: new AbortController() });
    const fail = (reason) => {
      if (this.#current === s) this.stop(reason);
    };
    this.#state = 'starting';
    s.timer = setTimeout(() => fail('timeout'), 150000);
    try {
      const phone = (await this.discover(this.token)).find((p) => p.id === id);
      if (s.cancel.signal.aborted) return;
      if (!phone?.paired) return fail('pairing');
      if (phone.developerMode === 'disabled') return fail('developer');
      const { hostAddress, port } = this.endpoint();
      if (!privateIPv4Range(hostAddress) || !Number.isInteger(port)) return fail('network');
      validateHubUrl(new URL('http://' + hostAddress + ':' + port));
      const work = await mkdtemp(join(tmpdir(), 'JVS-A-PhoneBridge-'));
      try {
        // Build a private copy. Xcode writes workspace state and test reports.
        const path = join(work, 'ios');
        await cp(join(this.root, 'ios'), path, {
          recursive: true,
          filter: (file) => !/(^|\/)(xcuserdata|build|DerivedData|project\.xcworkspace)$/.test(file),
        });
        if (s.cancel.signal.aborted) return;
        const invitation = await this.open({
          host: hostAddress,
          endpoint: 'ws://' + hostAddress + ':' + port + '/device',
          token: this.token,
          deviceId: phone.id,
          family: phone.family,
          cellular,
          bundle,
          actions,
          relay: profile,
          signal: s.cancel.signal,
          onEnd: fail,
          onReconnecting: () => {
            if (this.#current === s) this.#state = 'reconnecting';
          },
          onConnected: () => {
            if (this.#current === s) {
              const resumed = this.#state === 'reconnecting';
              this.#state = 'connected';
              if (resumed) return; // Recovery cannot extend the one-hour limit.
              clearTimeout(s.timer);
              s.timer = setTimeout(() => fail('expired'), 60 * 60 * 1000);
            }
          },
        });
        if (s.cancel.signal.aborted) return;
        const { flags, env } = launchSpec({ path, work, phone, team, bundle, actions, invitation, cellular });
        const child = (s.child = this.run('/usr/bin/xcodebuild', flags, {
          cwd: work,
          env,
          stdio: ['ignore', 'pipe', 'pipe'],
        }));
        let reason = 'runner';
        // Test output may contain user data. Only propagate a fixed diagnostic code.
        const classify = (chunk) => {
          if (this.#current !== s) return;
          const line = chunk.toString();
          if (
            /signing|provisioning profile|development team|no profiles for|no accounts|certificate/i.test(line)
          )
            reason = 'signing';
          else if (/developer mode/i.test(line)) reason = 'developer';
          else if (
            /locked|unpair|not paired|destination matching|unavailable device|trust this computer/i.test(line)
          )
            reason = 'pairing';
          if (
            /Test Suite .* started|Test Case .*started|Testing started/.test(line) &&
            this.#state === 'starting'
          ) {
            this.#state = 'waiting';
            reason = 'network';
          }
        };
        child.stdout.on('data', classify);
        child.stderr.on('data', classify);
        child.on('error', () => fail('xcode'));
        child.on('close', () => {
          clearTimeout(s.kill);
          s.child = undefined;
          fail(['connected', 'reconnecting'].includes(this.#state) ? 'disconnected' : reason);
          void rm(work, { recursive: true, force: true }).catch(() => {});
        });
      } finally {
        if (!s.child) await rm(work, { recursive: true, force: true }).catch(() => {});
      }
    } catch {
      fail('runner');
    }
  }
  stop(reason = 'idle') {
    ++this.#scan;
    const s = this.#current;
    this.#current = undefined;
    this.#state = reason;
    if (!s) return;
    clearTimeout(s.timer);
    s.cancel.abort();
    if (s.child) {
      s.child.kill('SIGTERM');
      s.kill = setTimeout(() => s.child?.kill('SIGKILL'), 4000);
      s.kill.unref();
    }
  }
  close() {
    this.#closed = true;
    this.stop();
  }
}
