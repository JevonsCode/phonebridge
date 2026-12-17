import { randomBytes } from 'node:crypto';
import { readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import QRCode from 'qrcode';
import { z } from 'zod';
import { pairingUri, relayProfile, type RelayProfile } from './pairing.js';
import { startRelay, type RelayState } from './relay-client.js';

const label = z.string().trim().min(1).max(48).regex(/^[^\x00-\x1f\x7f]+$/u);
const roomId = z.string().regex(/^[a-f0-9]{64}$/);
const entry = z.object({
  generation: z.string().regex(/^[\w-]{32}$/),
  name: label.optional(),
  deviceId: z.string().uuid().optional(),
});
const savedSettings = entry.extend({
  relayBaseUrl: z.string().min(1).max(512),
  additionalRooms: z.array(entry).default([]),
  cloudRole: z.enum(['owner', 'guest']).optional(),
  pairingRoomId: roomId.optional(),
});
const actionSchema = z.union([
  z.object({ action: z.enum(['pause', 'resume']) }).strict(),
  z.object({ action: z.literal('delete'), roomId }).strict(),
  z.object({ action: z.literal('add'), name: label }).strict(),
  z.object({ action: z.enum(['pair', 'remove']), roomId }).strict(),
]);
type Room = {
  config: z.infer<typeof entry>;
  profile: RelayProfile;
  state: RelayState;
  stop?: () => void;
  qr?: Promise<string>;
};
const generation = () => randomBytes(24).toString('base64url');

/** Each room owns one independent connection. Changing the displayed QR never reconnects a phone. */
export class RelaySettings {
  private rooms: Room[] = [];
  private cloudRole?: 'owner' | 'guest';
  private pairing?: Room;
  private paused = false;
  private invalid = false;
  private closed = false;

  constructor(private file: string, private token: string, private local: () => string,
    private connect: typeof startRelay = startRelay) {}

  get status() {
    // Keep the original anchor stable for the independent iPhone session.
    const primary = this.rooms[0];
    return {
      ...(this.cloudRole ? { cloudRole: this.cloudRole } : {}),
      baseUrl: primary?.profile.base ?? '',
      roomId: primary?.profile.roomId,
      state: this.paused ? 'paused' : primary?.state ?? (this.invalid ? 'invalid' : 'off'),
      pairingRoomId: this.pairing?.profile.roomId,
      rooms: this.rooms.map(({ config, profile, state }) => ({
        roomId: profile.roomId, name: config.name, deviceId: config.deviceId, state: this.paused ? 'paused' : state,
      })),
    };
  }

  private room(base: string, config: Room['config'], role: 'guest' | 'owner' | null | undefined = this.cloudRole): Room {
    const profile = relayProfile(base, this.token, config.generation, role);
    if (!profile) throw new Error('Missing relay address.');
    return { config, profile, state: 'connecting' };
  }

  async load() {
    try {
      const raw = JSON.parse(readFileSync(this.file, 'utf8'));
      // Previous versions see an empty address and cannot silently resume on downgrade.
      const paused = raw.relayBaseUrl === '' && raw.pausedRelay !== undefined;
      if (raw.relayBaseUrl === '' && !paused) return;
      const { relayBaseUrl, additionalRooms, pairingRoomId, cloudRole, ...first } = savedSettings.parse(paused ? raw.pausedRelay : raw);
      const rooms = [first, ...additionalRooms].map(config => this.room(relayBaseUrl, config, cloudRole));
      const bound = rooms.flatMap(r => r.config.deviceId ? [r.config.deviceId] : []);
      if (new Set(rooms.map(r => r.profile.roomId)).size !== rooms.length ||
          new Set(bound).size !== bound.length) throw new Error('Duplicate room or device.');
      this.paused = paused;
      this.cloudRole = cloudRole;
      this.apply(rooms, rooms.find(r => r.profile.roomId === pairingRoomId) ?? rooms[0]);
    } catch (error: any) {
      if (error.code !== 'ENOENT') this.invalid = true;
    }
  }

  // Prepare a guest room locally. Never replace a paired relay when an asynchronous
  // authorization finishes after the operator changed the active settings.
  prepareCloud(base: string, role: 'owner' | 'guest', seed = generation()) {
    const first = this.room(base, { generation: seed }, role);
    return {
      id: first.profile.roomId,
      install: () => {
        if (this.closed || this.rooms.length || this.invalid) throw new Error('Relay settings changed.');
        this.save([first], first, role);
      },
    };
  }

  async change(value: string) {
    if (this.closed || typeof value !== 'string' || value.length > 512) throw new Error('Invalid relay settings.');
    // Older clients send an empty address for Disable. Only explicit deletion forgets rooms.
    if (!value.trim()) {
      if (this.rooms.length && !this.paused) this.manage({ action: 'pause' });
      return;
    }
    if (this.paused) throw new Error('Resume or delete the saved relay first.');
    let first: Room | undefined;
    try {
      if (value.trim()) first = this.room(value, { generation: generation() }, null);
    } catch {
      throw new Error('Use wss://host/phonebridge without credentials, query or fragment.');
    }
    if (first?.profile.base === this.rooms[0]?.profile.base && !this.invalid) return;
    this.save(first ? [first] : [], first, null);
  }

  manage(request: unknown) {
    const parsed = actionSchema.safeParse(request);
    const primary = this.rooms[0];
    if (this.closed || !primary || !parsed.success) throw new Error('Invalid relay room action.');
    const action = parsed.data;
    if (action.action === 'delete') {
      if (action.roomId !== primary.profile.roomId) throw new Error('Relay changed. Review the current rooms.');
      this.save([], undefined, null, false);
      return;
    }
    if (action.action === 'pause' || action.action === 'resume') {
      const paused = action.action === 'pause';
      if (paused === this.paused) return;
      // New objects fence callbacks from sockets that are still closing.
      const rooms = this.rooms.map(({ config, profile }) => this.room(profile.base, { ...config }));
      const pairing = rooms.find(r => r.profile.roomId === this.pairing?.profile.roomId);
      this.save(rooms, pairing ?? rooms[0], this.cloudRole ?? null, paused);
      return;
    }
    if (this.paused) throw new Error('Resume the relay before editing rooms.');
    if (action.action === 'add') {
      if (this.cloudRole === 'guest') throw new Error('An invitation covers one room.');
      if (this.rooms.some(r => r.config.name === action.name)) throw new Error('Room name already in use.');
      const next = this.room(primary.profile.base, { name: action.name, generation: generation() });
      this.save([...this.rooms, next], next);
      return;
    }
    if (!('roomId' in action)) throw new Error('Unknown relay action.');
    const room = this.rooms.find(r => r.profile.roomId === action.roomId);
    if (!room) throw new Error('Unknown relay room.');
    if (action.action === 'pair') {
      if (room !== this.pairing) this.save(this.rooms, room);
      return;
    }
    if (room === primary) throw new Error('Cannot remove the primary relay room.');
    this.save(this.rooms.filter(r => r !== room), room === this.pairing ? primary : this.pairing);
  }

  // Serialize each small, local read-modify-write, including simultaneous first handshakes.
  private save(rooms: Room[], pairing?: Room, role: 'owner' | 'guest' | null = this.cloudRole ?? null, paused = this.paused) {
    const [first, ...others] = rooms;
    const saved = first ? {
      relayBaseUrl: first.profile.base, ...first.config, ...(role ? { cloudRole: role } : {}),
      additionalRooms: others.map(r => r.config), pairingRoomId: pairing?.profile.roomId,
    } : { relayBaseUrl: '' };
    const persisted = paused ? { relayBaseUrl: '', pausedRelay: saved } : saved;
    const temp = this.file + '.' + randomBytes(8).toString('hex') + '.tmp';
    try {
      writeFileSync(temp, JSON.stringify(persisted), { mode: 0o600, flag: 'wx' });
      renameSync(temp, this.file);
    } catch {
      try { unlinkSync(temp); } catch { /* file may not have been created */ }
      throw new Error('Could not save relay settings.');
    }
    this.paused = paused;
    this.cloudRole = role ?? undefined;
    this.apply(rooms, pairing);
  }

  private bind(room: Room, id: string) {
    if (this.closed || this.paused || !this.rooms.includes(room)) return false;
    if (room.config.deviceId) return room.config.deviceId === id;
    if (this.rooms.some(r => r.config.deviceId === id)) return false;
    room.config.deviceId = id;
    try {
      this.save(this.rooms, this.pairing);
    } catch (error) {
      delete room.config.deviceId;
      throw error;
    }
    return true;
  }

  private apply(rooms: Room[], pairing?: Room) {
    for (const room of this.rooms) if (!rooms.includes(room)) room.stop?.();
    this.rooms = rooms;
    this.pairing = pairing;
    this.invalid = false;
    for (const room of rooms) {
      if (this.closed || this.paused || room.stop) continue;
      room.stop = this.connect(room.profile, this.token, this.local,
        state => { room.state = state; }, id => this.bind(room, id));
    }
  }

  qr() {
    if (this.paused || !this.pairing) return;
    const { device, secret } = this.pairing.profile;
    return this.pairing.qr ??= QRCode.toDataURL(pairingUri(device, secret), { width: 360, margin: 3 });
  }

  close() {
    this.closed = true;
    for (const room of this.rooms) room.stop?.();
  }
}
