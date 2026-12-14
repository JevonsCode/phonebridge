import { createCipheriv, createDecipheriv, createHmac, randomBytes, timingSafeEqual } from 'node:crypto';

const mac = (key: Buffer | string, label: string) => createHmac('sha256', key).update(label).digest();
const encode = (bytes: Buffer) => bytes.toString('base64url');
const nonce = (seq: bigint) => {
  const iv = Buffer.alloc(12);
  iv.writeBigUInt64BE(seq, 4);
  return iv;
};

/** Both peers contribute a fresh 128-bit nonce. Keys and counters are directional.
 * A new WebSocket must perform the handshake again; never retry an old command. */
export function acceptDevice(secret: string, hello: string, random = randomBytes(16)) {
  const match = /^p1\.([\w-]{22})\.([\w-]{43})$/.exec(hello);
  if (!match || !timingSafeEqual(Buffer.from(match[2]!), Buffer.from(encode(mac(secret, 'p1.' + match[1]))))) {
    throw new Error('Invalid device proof');
  }
  const challenge = encode(random);
  const root = mac(secret, 'PhoneBridge relay v1\n' + match[1] + '\n' + challenge);
  const inbound = mac(root, 'to-desktop'),
    outbound = mac(root, 'to-device');
  let received = 0n,
    sent = 0n;
  return {
    proof: 'd1.' + challenge + '.' + encode(mac(root, 'desktop')),
    seal(text: string) {
      const cipher = createCipheriv('aes-256-gcm', outbound, nonce(sent++));
      return 'e1.' + encode(Buffer.concat([cipher.update(text), cipher.final(), cipher.getAuthTag()]));
    },
    open(frame: string) {
      if (!frame.startsWith('e1.')) throw new Error('Expected sealed data');
      const bytes = Buffer.from(frame.slice(3), 'base64url');
      if (bytes.length < 17 || encode(bytes) !== frame.slice(3)) throw new Error('Invalid sealed data');
      const cipher = createDecipheriv('aes-256-gcm', inbound, nonce(received));
      cipher.setAuthTag(bytes.subarray(-16));
      const data = Buffer.concat([cipher.update(bytes.subarray(0, -16)), cipher.final()]);
      received++;
      return data.toString('utf8');
    },
  };
}
