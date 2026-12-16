import { Heartbeat } from './heartbeat.js';
import { randomBytes, randomUUID } from 'node:crypto';
import { WebSocket, WebSocketServer } from 'ws';
import { acceptDevice } from './relay-session.js';
import { openLocalHub, relayTlsOptions } from './relay-client.js';
import { desktopHeaders, type RelayProfile } from './pairing.js';
import { iosTextTimeoutMs, parseCommand, type Reply } from './protocol.js';
import { validateScreenshot } from './screenshot.js';

type PhoneOptions = {
  host: string;
  endpoint: string;
  token: string;
  deviceId: string;
  family?: 'iPhone' | 'iPad';
  cellular?: boolean;
  bundle: string;
  actions: boolean;
  relay?: RelayProfile;
  signal: AbortSignal;
  onConnected: () => void;
  onReconnecting?: () => void;
  onEnd: (code: string) => void;
};

// One runner, one selected application and one connection. Never retry an action or
// move a lease to a new runner. Management requests can arrive during a UI command.
export class IPhoneControl {
  private owner?: string;
  private expires = 0;
  private pending?: { id: string; method: string };
  constructor(
    private readonly actions: boolean,
    private readonly bundle: string
  ) {}
  get enteringText() {
    return this.pending?.method === 'set_text';
  }
  get controlling() {
    return !!this.owner;
  }
  expire(now: number) {
    if (!this.owner || now < this.expires) return false;
    this.owner = undefined;
    return true;
  }
  command(input: any, now: number): { reply: Reply } | { request: Record<string, unknown> } {
    const { id, ...body } = input;
    const { method, params, controlId } = parseCommand(body);
    const deny = (code: string, message: string) => ({ reply: { id, error: { code, message } } });
    const ok = (state: string) => ({ reply: { id, result: { state } } });
    this.expire(now);
    if (method === 'acquire_control') {
      if (this.pending || (this.owner && this.owner !== params.controlId))
        return deny('BUSY', 'Another task is using this device.');
      this.owner = params.controlId as string;
      this.expires = now + 60000;
      return ok('active');
    }
    if (method === 'release_control' || method === 'renew_control') {
      if (!this.owner || this.owner !== params.controlId) return deny('CONTROL_EXPIRED', 'Acquire a new task.');
      if (method === 'release_control') {
        this.owner = undefined;
        return ok('released');
      }
      this.expires = now + 60000;
      return ok('active');
    }
    if (controlId && this.owner !== controlId)
      return deny('CONTROL_EXPIRED', 'Observe again with a fresh task.');
    if (this.pending || (this.owner && this.owner !== controlId))
      return deny('BUSY', 'An iOS task is active.');
    if (
      !['state', 'screenshot', 'launch_app', 'tap', 'swipe', 'long_press', 'set_text', 'node_action'].includes(
        method
      ) ||
      (method === 'node_action' && !['click', 'long_click'].includes(String(params.action)))
    )
      return deny('UNSUPPORTED', 'Unavailable in the iOS adapter.');
    if (method !== 'state' && method !== 'screenshot') {
      if (!this.actions) return deny('READ_ONLY', 'Start a new iOS session with actions enabled.');
      if (!this.owner) return deny('CONTROL_REQUIRED', 'Acquire control of this iPhone first.');
      if (method === 'launch_app' && params.packageName !== this.bundle)
        return deny('APP_NOT_ALLOWED', 'Only the application selected on the Mac is permitted.');
    }
    if (this.owner) this.expires = now + 60000;
    this.pending = { id, method };
    // Keep the usual freshness check before tapping the field. The longer
    // deadline is only for the focused field. Reserve 10s for typing and reply.
    const timing = method === 'set_text'
      ? { focusDeadline: now + 12000, deadline: now + iosTextTimeoutMs - 10000 }
      : { deadline: now + 12000 };
    return { request: { id, method, params, scope: this.owner ?? '', ...timing } };
  }
  reply(message: Reply) {
    if (!this.pending || message?.id !== this.pending.id || !!message.result === !!message.error)
      throw new Error('Out of order iPhone reply.');
    if (message.result) {
      if (
        this.pending.method === 'state' &&
        (message.result.packageName !== this.bundle || !Array.isArray(message.result.nodes))
      )
        throw new Error('Unexpected iPhone target.');
      if (this.pending.method === 'screenshot') validateScreenshot(message.result);
    }
    this.pending = undefined;
    return message;
  }
}

/** The Mac speaks the standard device protocol to its own Hub. Only authenticated
 * encrypted envelopes leave it. The iPhone never opens a listening socket. */
export async function openIPhoneSession(opts: PhoneOptions) {
  const secret = randomBytes(32).toString('base64url');
  // A reconnect can reuse the invitation only during this Xcode run. The
  // cipher, Hub socket, observed screen, pending command and lease never carry over.
  let port = 0;
  let deadline: NodeJS.Timeout | undefined, retry: NodeJS.Timeout | undefined;
  let finished = false;
  const session = new AbortController();
  function stop() {
    finished = true;
    clearTimeout(deadline);
    clearTimeout(retry);
    opts.signal.removeEventListener('abort', stop);
    session.abort();
  }
  function end(reason: string) {
    if (finished) return;
    stop();
    opts.onEnd(reason);
  }
  let authenticated = false;
  let delay = 300;
  function reconnect(reason: string) {
    if (finished) return;
    if (reason !== 'disconnected' || (!authenticated && !deadline)) return end(reason);
    if (!deadline) {
      deadline = setTimeout(() => end('disconnected'), 45000);
      opts.onReconnecting?.();
    }
    if (!finished && !retry) {
      retry = setTimeout(() => {
        retry = undefined;
        if (!finished) void connect().catch(() => reconnect('disconnected'));
      }, delay);
      delay = Math.min(4000, delay * 2);
    }
  }
  const connect = () => openLink({
    ...opts,
    signal: session.signal,
    onEnd: reconnect,
    onConnected: () => {
      authenticated = true;
      delay = 300;
      clearTimeout(deadline);
      deadline = undefined;
      opts.onConnected();
    },
  }, secret, port);
  opts.signal.throwIfAborted();
  opts.signal.addEventListener('abort', stop, { once: true });
  try {
    const invitation = await connect();
    if (!opts.relay) port = Number(new URL(invitation.PB_URL).port);
    return invitation;
  } catch (error) {
    end(opts.relay ? 'relay' : 'network');
    throw error;
  }
}

async function openLink(opts: PhoneOptions, secret: string, port: number) {
  const control = new IPhoneControl(opts.actions, opts.bundle);
  let listener: WebSocketServer | undefined, phone: WebSocket | undefined, hub: WebSocket | undefined;
  let closed = false;
  let remote: WebSocket | undefined;
  let gracefulStop: (() => void) | undefined;
  let interval: NodeJS.Timeout | undefined;
  const end = (reason: string) => {
    if (closed) return;
    closed = true;
    clearInterval(interval);
    hub?.terminate();
    if (reason === 'stopped' && gracefulStop && phone?.readyState === WebSocket.OPEN) {
      gracefulStop();
    } else {
      phone?.terminate();
    }
    if (remote !== phone) remote?.terminate();
    listener?.clients.forEach((socket) => { if (socket !== phone) socket.terminate(); });
    listener?.close();
    opts.signal.removeEventListener('abort', abort);
    if (!opts.signal.aborted) opts.onEnd(reason);
  };
  const abort = () => end('stopped');
  opts.signal.throwIfAborted();
  opts.signal.addEventListener('abort', abort, { once: true });
  const attach = (socket: WebSocket) => {
    socket.on('error', () => socket.terminate());
    if (closed || phone) return socket.terminate();
    let cipher: ReturnType<typeof acceptDevice> | undefined;
    // The relay desktop socket opens before Xcode builds and installs the runner.
    // The manager owns that startup deadline. LAN clients must prove themselves promptly.
    const timeout = opts.relay ? undefined : setTimeout(() => socket.terminate(), 8000);
    socket.on('close', () => {
      clearTimeout(timeout);
      if (socket === phone || opts.relay) end('disconnected');
    });
    const heartbeat = new Heartbeat();
    let probes = false;
    socket.on('pong', () => { if (!probes) heartbeat.received(); });
    const sendStatus = () => {
      if (hub?.readyState === WebSocket.OPEN)
        hub.send(
          JSON.stringify({
            type: 'status',
            readOnly: !opts.actions,
            controlling: control.controlling,
            controlOwnerName: control.controlling ? 'PhoneBridge' : '',
            waitingCount: 0,
          })
        );
    };
    socket.on('message', (data, binary) => {
      try {
        if (closed || (phone && socket !== phone)) return socket.terminate();
        if (binary) throw new Error('Expected text');
        if (!cipher) {
          if (!Buffer.isBuffer(data) || data.length > 128) return socket.terminate();
          cipher = acceptDevice(secret, data.toString());
          socket.send(cipher.proof);
          return;
        }
        const plain = cipher.open(data.toString());
        if (!plain.startsWith('M')) throw new Error('Unexpected frame');
        const response = JSON.parse(plain.slice(1));
        heartbeat.received();
        if (!phone) {
          if (response?.type !== 'ready' || response.version !== 1) return socket.terminate();
          clearTimeout(timeout);
          phone = socket;
          const channel = cipher;
          probes = response.probes === true;
          if (probes) gracefulStop = () => {
            socket.send(channel.seal('M{"type":"stop"}'), () => socket.close(1000));
            setTimeout(() => socket.terminate(), 1000).unref();
          };
          const local = (hub = openLocalHub(opts.endpoint, opts.token, !!opts.relay));
          local.on('error', () => end('hub'));
          local.on('close', (code) => end(code === 4003 || code === 4004 ? 'paused' : 'hub'));
          local.on('upgrade', (res) => {
            if (res.headers['x-phonebridge-protocol'] !== '2') end('hub');
          });
          local.on('open', () => {
            if (closed) return;
            local.send(
              JSON.stringify({
                type: 'hello',
                protocol: 2,
                deviceId: opts.deviceId,
                device: [opts.family === 'iPad' ? 'iPad' : 'iPhone', opts.cellular ? 'Cellular' : opts.relay ? 'Relay' : 'Wi-Fi'].join(' · '),
                readOnly: !opts.actions,
                capabilities: [
                  'ios',
                  'multi_device',
                  'control_lease',
                  'control_renew',
                  'state_v2',
                  'image_coordinates',
                  'selectors',
                  'element_actions',
                ],
              })
            );
            opts.onConnected();
            let beat = 0;
            interval = setInterval(() => {
              if (control.expire(Date.now())) sendStatus();
              if (++beat % 8 !== 0) return;
              if (socket.readyState !== WebSocket.OPEN) return end('disconnected');
              if (!heartbeat.canPing()) {
                // The XCTest actor cannot answer probes while typing. The
                // Hub's bounded RPC timer still closes a stalled session.
                if (control.enteringText) return;
                return end('disconnected');
              }
              if (probes) socket.send(channel.seal('M{"type":"ping"}'));
              else socket.ping();
            }, 1000);
          });
          local.on('message', (payload, isBinary) => {
            try {
              if (closed) return;
              if (isBinary || socket.readyState !== WebSocket.OPEN || socket.bufferedAmount > 131072)
                return end('disconnected');
              const active = control.controlling;
              const next = control.command(JSON.parse(payload.toString()), Date.now());
              if (active !== control.controlling) sendStatus();
              if ('reply' in next) local.send(JSON.stringify(next.reply));
              else socket.send(channel.seal('M' + JSON.stringify(next.request)));
            } catch {
              end('protocol');
            }
          });
        } else {
          if (probes && response?.type === 'pong') return;
          if (hub?.readyState !== WebSocket.OPEN || hub.bufferedAmount > 4194304) return end('hub');
          hub.send(JSON.stringify(control.reply(response)));
        }
      } catch {
        if (socket === phone || opts.relay) end('protocol');
        else socket.terminate();
      }
    });
  };
  try {
    if (opts.relay) {
      const link = remote = new WebSocket(opts.relay.desktop, {
        ...relayTlsOptions(),
        maxPayload: 6 * 1024 * 1024,
        handshakeTimeout: 8000,
        perMessageDeflate: false,
        headers: desktopHeaders(opts.relay),
      });
      await new Promise<void>((resolve, reject) => {
        link.on('error', () => reject(new Error('Relay unavailable.')));
        link.once('close', () => reject(new Error('Relay closed.')));
        link.once('open', () => {
          attach(link);
          resolve();
        });
      });
      opts.signal.throwIfAborted();
      return { PB_URL: opts.relay.device, PB_ROOM: opts.relay.room, PB_SESSION: secret };
    }
    const server = (listener = new WebSocketServer({
      host: opts.host,
      port,
      path: '/iphone',
      maxPayload: 6 * 1024 * 1024,
      perMessageDeflate: false,
      verifyClient: ({ req }: { req: import('node:http').IncomingMessage }) =>
        !req.headers.origin && !phone && !closed && server.clients.size < 4,
    }));
    server.on('connection', attach);
    await new Promise<void>((resolve, reject) => {
      server.once('listening', resolve);
      server.on('error', () => {
        reject(new Error('Wi-Fi listener unavailable'));
        if (phone) end('network');
      });
    });
    opts.signal.throwIfAborted();
    const address = server.address();
    if (!address || typeof address === 'string') throw new Error('Wi-Fi address unavailable.');
    return { PB_URL: 'ws://' + opts.host + ':' + address.port + '/iphone', PB_SESSION: secret };
  } catch (e) {
    end('disconnected');
    throw e;
  }
}
