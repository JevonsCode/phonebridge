import { createHash, randomUUID } from 'node:crypto';
import { mkdtemp, open, rm, unlink, type FileHandle } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { z } from 'zod';

export const LEGACY_FILE_BYTES = 50 * 1024 * 1024;
export const MAX_FILE_BYTES = 1024 ** 3;
export const fileMetadataSchema = z.object({
  name: z.string().min(1).max(180).refine(name => !/[\\/\x00-\x1f\x7f]/.test(name) && !['.', '..'].includes(name)),
  mimeType: z.string().max(100).regex(/^[a-z0-9][a-z0-9.+-]*\/[a-z0-9][a-z0-9.+-]*$/),
  size: z.number().int().min(1).max(MAX_FILE_BYTES),
}).strict();
export const fileOfferSchema = fileMetadataSchema.extend({ streamKey: z.string().uuid().optional(), id: z.string().uuid(), sha256: z.string().regex(/^[0-9a-f]{64}$/), expiresAt: z.number().int().min(0).optional() });
export type FileOffer = z.infer<typeof fileOfferSchema>;
type TransferState = 'uploading' | 'pending' | 'receiving' | 'interrupted' | 'saving' | 'received' | 'declined' | 'expired' | 'cancelled' | 'failed';
type Status = { location?: 'gallery' | 'downloads'; id: string; name: string; size: number; state: TransferState; expiresAt?: number; transferred?: number };
const live = new Set<TransferState>(['uploading','pending','receiving','interrupted','saving']);
const chunkSize = 16 * 1024;
const batchSize = 32 * chunkSize;
const identity = { id: z.string().uuid(), streamKey: z.string().uuid() };
const fileFrame = z.discriminatedUnion('type', [
  z.object({ type: z.literal('file_pull'), ...identity, offset: z.number().int().min(0).max(MAX_FILE_BYTES) }).strict(),
  z.object({ type: z.literal('file_commit'), ...identity }).strict(),
  z.object({ type: z.literal('file_receipt'), ...identity, state: z.enum(['received','declined','failed','cancelled']),
    location: z.enum(['gallery','downloads']).optional() }).strict(),
]);

// The pathname is never supplied by either peer. POSIX removes the directory
// entry immediately, so even a crashed Hub cannot leave a readable copy.
async function spool() {
  const dir = await mkdtemp(join(tmpdir(), 'phonebridge-'));
  const path = join(dir, 'data');
  let handle: FileHandle | undefined;
  const dispose = async () => {
    await handle?.close().catch(() => {});
    await rm(dir, { recursive:true, force:true }).catch(() => {});
  };
  try {
    handle = await open(path, 'wx+', 0o600);
    if (process.platform !== 'win32') await unlink(path);
    return { handle, dispose };
  } catch (e) { await dispose(); throw e; }
}

/** One selected snapshot per phone. Only old direct clients use the in-memory HTTP path. */
export class FileTransferSlot {
  private bytes?: Buffer;
  private disk?: Awaited<ReturnType<typeof spool>>;
  private key?: string;
  private sent = 0;
  private reading = false;
  private current?: Status;
  private revision = 0;
  private expires = 0;
  private timer?: NodeJS.Timeout;
  private readonly now: () => number;
  private readonly maxBytes: number;
  private readonly ttlMs: number;
  constructor(options: { maxBytes?: number; ttlMs?: number; now?: () => number } = {}) {
    this.now = options.now ?? Date.now;
    this.maxBytes = options.maxBytes ?? MAX_FILE_BYTES;
    this.ttlMs = options.ttlMs ?? 10 * 60 * 1000;
  }
  get streaming() { return this.key !== undefined; }
  private touch() {
    this.expires = this.now() + this.ttlMs;
    if (this.timer) this.timer.refresh();
    else { this.timer = setTimeout(() => this.clear('expired'), this.ttlMs); this.timer.unref(); }
  }
  private expire() {
    if (this.expires && this.now() >= this.expires) this.clear('expired');
  }
  status(): Status | undefined {
    this.expire();
    return this.current ? { ...this.current, ...(this.expires ? { expiresAt: this.expires } : {}) } : undefined;
  }
  async upload(raw: unknown, source: AsyncIterable<Uint8Array>, stream = false): Promise<FileOffer> {
    const metadata = fileMetadataSchema.parse(raw);
    if (metadata.size > this.maxBytes || (!stream && metadata.size > LEGACY_FILE_BYTES)) throw new Error('File exceeds the size limit.');
    this.expire();
    if (this.current && live.has(this.current.state)) throw new Error('A file is already awaiting the phone.');
    const revision = ++this.revision;
    const id = randomUUID();
    this.key = stream ? randomUUID() : undefined;
    this.sent = 0;
    this.current = { id, name: metadata.name, size: metadata.size, state: 'uploading' };
    let size = 0;
    const chunks: Buffer[] = [];
    const hash = createHash('sha256');
    const check = () => { if (revision !== this.revision) throw new Error('The file transfer was cancelled.'); };
    try {
      if (stream) {
        const disk = await spool();
        if (revision !== this.revision) { await disk.dispose(); check(); }
        this.disk = disk;
      }
      for await (const chunk of source) {
        check();
        size += chunk.length;
        if (size > metadata.size) throw new Error('File exceeds its declared size.');
        hash.update(chunk);
        if (this.disk) {
          await this.disk.handle.writeFile(chunk);
          check();
          this.current.transferred = size;
        } else chunks.push(Buffer.from(chunk));
      }
      check();
      if (size !== metadata.size) throw new Error('File size changed during transfer.');
      if (stream) this.current.transferred = 0;
      else this.bytes = Buffer.concat(chunks, size);
      this.current.state = 'pending';
      this.touch();
      return { ...metadata, id, sha256: hash.digest('hex'), expiresAt: this.expires, ...(this.key ? {streamKey:this.key} : {}) };
    } catch (error) {
      if (revision === this.revision) this.clear('failed');
      throw error;
    }
  }
  disconnect() {
    if (this.disk && this.current?.state === 'receiving') {
      this.current.state = 'interrupted';
      this.touch();
      ++this.revision;
      this.reading = false;
    } else if (this.current?.state !== 'saving' && this.current?.state !== 'interrupted') this.clear();
  }
  cancel(id: string) {
    const status = this.status();
    if (!this.streaming || status?.id !== id || !live.has(status.state) || status.state === 'saving') return false;
    this.clear();
    return true;
  }
  async streamFrame(raw: unknown, send: (frame: object) => void): Promise<void> {
    const frame = fileFrame.parse(raw);
    const { id } = frame;
    const status = this.status();
    const error = () => send({type:'file_error',id});
    if (!status || id !== status.id || this.key !== frame.streamKey) return error();
    if (frame.type === 'file_receipt') {
      const { state, location } = frame;
      const ack = () => send({type:'file_ack',id,state});
      if (status.state === state && status.location === location) return ack();
      if (!['pending','receiving','interrupted','saving'].includes(status.state)) return error();
      if (state === 'received' ? (!location || status.state !== 'saving') : !!location) return error();
      if (status.state === 'saving' && state !== 'received' && state !== 'failed') return error();
      this.clear(state);
      if (location) this.current!.location = location;
      return ack();
    }
    if (status.state === 'cancelled') return send({ type:'file_cancel', id });
    if (frame.type === 'file_commit' && status.state === 'saving') return send({type:'file_ready',id});
    if (!this.disk || this.reading || !['pending','receiving','interrupted'].includes(status.state)) return error();
    if (frame.type === 'file_commit') {
      if (this.sent !== status.size) return error();
      this.current!.state = 'saving';
      this.current!.transferred = status.size;
      this.touch();
      return send({type:'file_ready',id});
    }
    const { offset } = frame;
    // A reconnect can resume inside the last batch, never skip unserved bytes.
    if (offset >= status.size || offset > this.sent || offset < (status.transferred ?? 0) || offset % chunkSize !== 0) return error();
    this.touch();
    this.current!.state = 'receiving';
    this.current!.transferred = offset;
    const revision = this.revision;
    this.reading = true;
    try {
      const block = Buffer.allocUnsafe(Math.min(batchSize,status.size - offset));
      let read = 0;
      while (read < block.length) {
        const { bytesRead } = await this.disk.handle.read(block,read,block.length-read,offset+read);
        if (revision !== this.revision) return;
        if (!bytesRead) throw new Error('Short file snapshot.');
        read += bytesRead;
      }
      for (let at = 0; at < read; at += chunkSize) {
        if (revision !== this.revision) return;
        const part = block.subarray(at, at + chunkSize);
        this.sent = offset + at + part.length;
        send({type:'file_chunk',id,offset:offset+at,data:part.toString('base64')});
      }
    } catch {
      if (this.revision === revision) { this.clear('failed'); error(); }
    } finally { if (revision === this.revision) this.reading = false; }
  }
  download(id: string): Buffer {
    this.expire();
    if (!this.bytes || this.current?.id !== id || !['pending','receiving'].includes(this.current.state)) throw new Error('File is no longer available.');
    this.current.state = 'receiving';
    return this.bytes;
  }
  finish(id: string, state: 'received' | 'declined'): void {
    this.expire();
    if (this.streaming) throw new Error('Requires the paired channel.');
    if (this.current?.id === id && this.current.state === state) return;
    if (this.current?.id !== id || !['pending', 'receiving'].includes(this.current.state)) throw new Error('File is no longer available.');
    if (state === 'received' && this.current.state !== 'receiving') throw new Error('File has not been downloaded.');
    this.clear(state);
  }
  clear(state: TransferState = 'cancelled'): void {
    ++this.revision;
    this.reading = false;
    clearTimeout(this.timer); this.timer = undefined;
    this.bytes = undefined; this.expires = 0;
    void this.disk?.dispose(); this.disk = undefined;
    if (this.current && live.has(this.current.state)) this.current = { ...this.current, state };
  }
}
