import { randomBytes } from 'node:crypto';
import { readFile, rename, unlink, writeFile } from 'node:fs/promises';
import QRCode from 'qrcode';
import { pairingUri, relayProfile, type RelayProfile } from './pairing.js';
import { startRelay, type RelayState } from './relay-client.js';

/** Owned by the desktop UI. Quitting or disabling drops both sides immediately. */
export class RelaySettings {
  private active?: RelayProfile;
  private state: RelayState | 'off' | 'invalid' = 'off';
  private stop?: () => void;
  private saving = false;
  private closed = false;

  constructor(private file: string, private token: string, private local: () => string) {}

  get status() {
    return { baseUrl: this.active?.base ?? '', roomId: this.active?.roomId, state: this.state };
  }

  async load() {
    try {
      const saved = JSON.parse(await readFile(this.file, 'utf8'));
      if (saved.relayBaseUrl === '') return;
      if (typeof saved.generation !== 'string' || !/^[\w-]{32}$/.test(saved.generation)) throw new Error();
      this.apply(relayProfile(saved.relayBaseUrl, this.token, saved.generation));
    } catch (error: any) {
      if (error.code !== 'ENOENT') this.state = 'invalid';
    }
  }

  async change(value: string) {
    if (this.closed || this.saving || typeof value !== 'string' || value.length > 512)
      throw new Error('Invalid or busy relay settings.');
    const generation = randomBytes(24).toString('base64url');
    let next: RelayProfile | undefined;
    try {
      next = relayProfile(value, this.token, generation);
    } catch {
      throw new Error('Use wss://host/phonebridge without credentials, query or fragment.');
    }
    if (next?.base === this.active?.base && this.state !== 'invalid') return;
    this.saving = true;
    const temporary = this.file + '.' + randomBytes(8).toString('hex') + '.tmp';
    try {
      await writeFile(
        temporary,
        JSON.stringify(next ? { relayBaseUrl: next.base, generation } : { relayBaseUrl: '' }),
        { mode: 0o600, flag: 'wx' }
      );
      await rename(temporary, this.file);
      this.apply(next);
    } catch {
      await unlink(temporary).catch(() => {});
      throw new Error('Could not save relay settings.');
    } finally {
      this.saving = false;
    }
  }

  private apply(profile?: RelayProfile) {
    this.stop?.();
    this.stop = undefined;
    this.active = profile;
    this.state = 'off';
    if (profile && !this.closed) {
      this.stop = startRelay(profile, this.token, this.local, state => {
        if (!this.closed) this.state = state;
      });
    }
  }

  qr() {
    if (!this.active) return;
    return QRCode.toDataURL(pairingUri(this.active.device, this.active.secret), { width: 360, margin: 3 });
  }

  close() {
    this.closed = true;
    this.stop?.();
  }
}
