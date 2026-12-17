// A private relay per deployment. The owner and guest capabilities are distinct
// from the end-to-end pairing secrets. Only their digests reach SQLite.
const hash = async (text) =>
  Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text))), (n) =>
    n.toString(16).padStart(2, '0')
  ).join('');
const json = (value, status = 200) => Response.json(value, { status, headers: { 'Cache-Control': 'no-store' } });
const fail = (status) => json({ ok: false }, status);
const digest = /^[a-f0-9]{64}$/;
const key = /^[A-Za-z0-9_-]{43}$/;
const ttl = 86400000;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    // A guest-only deployment must never accept the original rooms or owner sockets.
    const guests = env.GUEST_HOST !== undefined;
    if (guests && (url.host !== env.GUEST_HOST || !url.pathname.startsWith('/phonebridge-guests/'))) return fail(404);
    const path = guests ? url.pathname.replace('/phonebridge-guests/', '/phonebridge/') : url.pathname;
    const route = /^\/phonebridge\/(health|desktop|device|invite|redeem|list|revoke)$/.exec(path)?.[1];
    const h = request.headers;
    if (!route || url.search || !['https:', 'wss:'].includes(url.protocol) || h.has('Origin')) return fail(404);
    if (route === 'health' && ['GET', 'HEAD'].includes(request.method)) return json({ ok: true });
    if (!(await env.LIMIT.limit({ key: h.get('CF-Connecting-IP') || 'local' })).success) return fail(429);
    const auth = /^Bearer ([\w-]{43})$/.exec(h.get('Authorization') || '')?.[1];
    if (!auth) return fail(401);
    const id = await hash(auth);
    const room = env.ROOMS.get(env.ROOMS.idFromName('private-v1'));
    if (route === 'desktop' || route === 'device') {
      if (
        request.method !== 'GET' ||
        h.get('Upgrade')?.toLowerCase() !== 'websocket' ||
        h.has('Sec-WebSocket-Protocol')
      )
        return fail(400);
      const proof = h.get('X-PhoneBridge-Owner') || '';
      const owner = !guests && route === 'desktop' && key.test(proof) && (await hash(proof)) === env.OWNER_HASH;
      return room.fetch('https://internal/' + route, {
        headers: { Upgrade: 'websocket', room: id, owner: owner ? '1' : '0' },
      });
    }
    if (
      request.method !== 'POST' ||
      h.get('Content-Type') !== 'application/json' ||
      !/^\d{1,4}$/.test(h.get('Content-Length') || '') ||
      Number(h.get('Content-Length')) > 512
    )
      return fail(400);
    if (route !== 'redeem' && id !== env.ADMIN_HASH) return fail(403);
    const data = await request.json().catch(() => null);
    if (!data || typeof data.id !== 'string' || !digest.test(data.id)) return fail(400);
    return room.fetch('https://internal/' + route, { method: 'POST', headers: { id: data.id, auth: id } });
  },
};

export class Relay {
  constructor(ctx) {
    this.ctx = ctx;
    this.sql = ctx.storage.sql;
    this.sql.exec('CREATE TABLE IF NOT EXISTS invites (id TEXT PRIMARY KEY, expires INTEGER, room TEXT UNIQUE)');
  }

  active(room, side) {
    return this.ctx
      .getWebSockets(room + side)
      .find((ws) => ws.readyState === 1 && !ws.deserializeAttachment()?.revoked);
  }

  fetch(request) {
    const op = new URL(request.url).pathname.slice(1);
    const h = request.headers;
    if (op === 'device' || op === 'desktop') {
      const room = h.get('room');
      if (
        op === 'desktop' &&
        h.get('owner') !== '1' &&
        !this.sql.exec('SELECT 1 FROM invites WHERE room=?', room).toArray().length
      )
        return fail(401);
      const desktop = this.active(room, 'desktop');
      if (op === 'device' && !desktop) return fail(503);
      if (this.active(room, op) || (op === 'desktop' && this.active(room, 'device'))) return fail(409);
      const session = desktop?.deserializeAttachment().session || crypto.randomUUID();
      const pair = new WebSocketPair();
      this.ctx.acceptWebSocket(pair[1], [room, room + op]);
      pair[1].serializeAttachment({ room, session, side: op, hello: false });
      return new Response(null, { status: 101, webSocket: pair[0] });
    }
    const id = h.get('id');
    const now = Date.now();
    if (op === 'invite') {
      this.sql.exec('DELETE FROM invites WHERE room IS NULL AND expires<=?', now);
      if (this.sql.exec('SELECT COUNT(*) AS n FROM invites').one().n >= 32) return fail(409);
      this.sql.exec('INSERT OR IGNORE INTO invites(id,expires) VALUES(?,?)', id, now + ttl);
      return json({ ok: true });
    }
    if (op === 'redeem') {
      // One atomic redemption. A lost response can only be retried for the same room.
      const rows = this.sql
        .exec(
          'UPDATE OR IGNORE invites SET room=? WHERE id=? AND ((room IS NULL AND expires>?) OR room=?) RETURNING id',
          id,
          h.get('auth'),
          now,
          id
        )
        .toArray();
      return rows.length ? json({ ok: true }) : fail(403);
    }
    if (op === 'revoke') {
      const removed = this.sql.exec('DELETE FROM invites WHERE id=? RETURNING room', id).toArray()[0];
      if (removed?.room) {
        for (const ws of this.ctx.getWebSockets(removed.room)) {
          const state = ws.deserializeAttachment();
          // Invalidate even a half-open socket before the close handshake completes.
          ws.serializeAttachment({ ...state, revoked: true });
          this.close(ws);
        }
      }
      return json({ ok: true });
    }
    if (op === 'list') {
      const items = this.sql
        .exec('SELECT * FROM invites WHERE expires>? OR room IS NOT NULL ORDER BY expires DESC', now)
        .toArray();
      return json({
        ok: true,
        invites: items.map(({ id, expires, room }) => ({
          id,
          expires,
          used: !!room,
          online: !!room && !!this.active(room, 'device'),
        })),
      });
    }
    return fail(404);
  }

  peer(state) {
    const other = this.active(state.room, state.side === 'desktop' ? 'device' : 'desktop');
    if (other?.deserializeAttachment().session === state.session) return other;
  }

  close(ws) {
    if (ws?.readyState === 1) {
      try {
        ws.close(4012, 'Session ended');
      } catch {}
    }
  }

  webSocketClose(ws) {
    this.close(this.peer(ws.deserializeAttachment()));
    this.close(ws);
  }
  webSocketError(ws) {
    this.webSocketClose(ws);
  }
  webSocketMessage(ws, msg) {
    const state = ws.deserializeAttachment();
    // A guest desktop can sit idle for a long time before a phone scans.
    // Confirm admission on the data channel so it can observe revocation while waiting.
    if (state.side === 'desktop' && !state.revoked && !state.ready && !state.hello && msg === 'r1.wait') {
      ws.serializeAttachment({ ...state, ready: true });
      ws.send('r1.ready');
      return;
    }
    const peer = this.peer(state);
    if (state.revoked || !peer || ws.readyState !== 1 || typeof msg !== 'string' || msg.length > 6291456)
      return this.webSocketClose(ws);
    if (!state.hello) {
      const prefix = state.side === 'desktop' ? 'd1.' : 'p1.';
      if (!msg.startsWith(prefix) || !/^[pd]1\.[\w-]{22}\.[\w-]{43}$/.test(msg)) return this.webSocketClose(ws);
      state.hello = true;
      ws.serializeAttachment(state);
    } else if (!msg.startsWith('e1.') || msg.length < 26) return this.webSocketClose(ws);
    try {
      peer.send(msg);
    } catch {
      this.webSocketClose(ws);
    }
  }
}
