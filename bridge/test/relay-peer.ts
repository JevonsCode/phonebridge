import { createHmac, createCipheriv, createDecipheriv, randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
import assert from 'node:assert/strict';
import { WebSocket } from 'ws';
import { relayTlsOptions } from '../src/relay-client.js';
import type { RelayProfile } from '../src/pairing.js';

export async function until(check: () => boolean | Promise<boolean>, timeout = 8000) {
  const end = Date.now() + timeout;
  do {
    if (await check()) return;
    await delay(25);
  } while (Date.now() < end);
  throw new Error('Timeout waiting for expected state');
}

// Counterpart to the Android transport. The simulated phone only echoes a label.
export async function relayPeer(profile: RelayProfile, deviceId: string, label: string, streaming = false) {
  const mac = (key: string | Buffer, value: string) => createHmac('sha256', key).update(value).digest();
  const iv = (seq: number) => { const b = Buffer.alloc(12); b.writeUInt32BE(seq, 8); return b; };
  const ws = new WebSocket(profile.device, {
    ...relayTlsOptions(), handshakeTimeout: 9000, perMessageDeflate: false,
    headers: { Authorization: 'Bearer ' + profile.room },
  });
  const offers: Record<string,any>[] = [];
  const frames: Record<string, any>[] = [];
  const events: string[] = [];
  try {
    await once(ws, 'open');
    const nonce = randomBytes(16).toString('base64url');
    const response = once(ws, 'message', {signal: AbortSignal.timeout(9000)});
    ws.send('p1.' + nonce + '.' + mac(profile.secret, 'p1.' + nonce).toString('base64url'));
    const [tag, challenge, proof] = (await response)[0].toString().split('.');
    const root = mac(profile.secret, 'PhoneBridge relay v1\n' + nonce + '\n' + challenge);
    assert.equal(tag, 'd1');
    assert.equal(proof, mac(root, 'desktop').toString('base64url'));
    let tx = 0, rx = 0;
    const send = (data: object) => {
      const c = createCipheriv('aes-256-gcm', mac(root, 'to-desktop'), iv(tx++));
      ws.send('e1.' + Buffer.concat([c.update('M' + JSON.stringify(data)), c.final(), c.getAuthTag()]).toString('base64url'));
    };
    ws.on('message', raw => {
      const data = Buffer.from(raw.toString().slice(3), 'base64url');
      const dec = createDecipheriv('aes-256-gcm', mac(root, 'to-device'), iv(rx++));
      dec.setAuthTag(data.subarray(-16));
      const frame = Buffer.concat([dec.update(data.subarray(0, -16)), dec.final()]).toString();
      if (!frame.startsWith('M')) return;
      const request = JSON.parse(frame.slice(1));
      if (request.type?.startsWith('file_')) { frames.push(request); return; }
      if (request.method === 'file_offer') offers.push(request.params);
      events.push(request.method);
      send({ id: request.id, result: { phone: label } });
    });
    send({type: 'hello', protocol: 2, device: label, deviceId, readOnly: false, capabilities: streaming ? ['control_lease', 'file_stream_v2'] : ['control_lease']});
    return { ws, events, frames, offers, send };
  } catch (err) {
    ws.terminate(); throw err;
  }
}
