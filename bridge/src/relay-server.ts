import { Heartbeat, heartbeatMs } from './heartbeat.js';
import http from 'node:http';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';
import { WebSocket, WebSocketServer } from 'ws';

type Room = { desktop: WebSocket; device?: WebSocket };
const maxFrame = 6 * 1024 * 1024; // A sealed 4 MiB Hub response in base64.

/** Single replica behind a TLS terminator. No Hub, files, management endpoints or arbitrary upstreams. */
export function createRelayServer({ prefix = '/phonebridge', roomIds }: { prefix?: string; roomIds: string[] }) {
  if (!/^\/[a-zA-Z0-9_-]{1,64}$/.test(prefix) || !roomIds.length || roomIds.some(id => !/^[0-9a-f]{64}$/.test(id)))
    throw new Error('Set a path prefix and allowed relay room IDs.');
  const allowed = new Set(roomIds);
  const rooms = new Map<string, Room>();
  const wss = new WebSocketServer({ noServer: true, maxPayload: maxFrame, perMessageDeflate: false });
  const server = http.createServer((req, res) => {
    req.resume();
    if ((req.method === 'GET' || req.method === 'HEAD') && req.url === prefix + '/health') {
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' }).end('{"ok":true}');
    } else res.writeHead(404).end();
  });
  server.headersTimeout = 5000;
  server.requestTimeout = 10000;
  server.on('upgrade', (req, socket, head) => {
    const reject = (code: number) =>
      socket.end(
        'HTTP/1.1 ' + code + ' ' + http.STATUS_CODES[code] + '\r\nConnection: close\r\nContent-Length: 0\r\n\r\n'
      );
    const desktop = req.url === prefix + '/desktop';
    if (
      req.method !== 'GET' ||
      (!desktop && req.url !== prefix + '/device') ||
      req.headers.origin ||
      req.headers['sec-websocket-protocol']
    )
      return reject(404);
    const ticket = /^Bearer ([\w-]{43})$/.exec(req.headers.authorization ?? '')?.[1];
    const id = ticket && createHash('sha256').update(ticket).digest('hex');
    if (!id || !allowed.has(id)) return reject(401);
    const current = rooms.get(id);
    if (!desktop && current?.desktop.readyState !== WebSocket.OPEN) return reject(503);
    if ((desktop && current) || current?.device) return reject(409);
    wss.handleUpgrade(req, socket, head, ws => {
      const room: Room = current ?? { desktop: ws };
      if (desktop) rooms.set(id, room);
      else room.device = ws;
      const heartbeat = new Heartbeat();
      const timer = setInterval(() => {
        if (!heartbeat.canPing()) return ws.terminate();
        if (ws.readyState === WebSocket.OPEN) ws.ping();
      }, heartbeatMs);
      timer.unref();
      ws.on('pong', () => {
        heartbeat.received();
      });
      ws.on('error', () => ws.terminate());
      ws.on('message', (data, binary) => {
        const peer = desktop ? room.device : room.desktop;
        if (binary || peer?.readyState !== WebSocket.OPEN || peer.bufferedAmount > maxFrame) {
          ws.terminate();
          return;
        }
        heartbeat.received();
        peer.send(data, { binary: false });
      });
      ws.on('close', () => {
        clearInterval(timer);
        if (rooms.get(id) !== room) return;
        rooms.delete(id);
        const peer = desktop ? room.device : room.desktop;
        peer?.close(1012, 'Peer disconnected');
      });
    });
  });
  server.on('close', () => {
    for (const client of wss.clients) client.terminate();
    wss.close();
  });
  return server;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const server = createRelayServer({
    prefix: process.env.PHONEBRIDGE_RELAY_PREFIX,
    roomIds: (process.env.PHONEBRIDGE_RELAY_ROOMS ?? '').split(',').map(s => s.trim()),
  });
  server.listen(Number(process.env.PORT ?? 8080), process.env.HOST ?? '127.0.0.1');
}
