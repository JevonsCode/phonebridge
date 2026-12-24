import { Heartbeat, heartbeatMs } from './heartbeat.js';
import { networkInterfaces } from 'node:os';
import tls from 'node:tls';
import { WebSocket } from 'ws';
import { desktopHeaders, type RelayProfile } from './pairing.js';
import { hello2Schema } from './protocol.js';
import { acceptDevice } from './relay-session.js';

export type RelayState =
  | 'connecting'
  | 'waiting'
  | 'connected'
  | 'denied'
  | 'unavailable'
  | 'certificate'
  | 'redirect'
  | 'wrong-device'
  | 'storage'
  | 'route';

// Scope OS trust to this WSS client. Never change the Hub's or other clients' TLS settings.
export function relayTlsOptions(read: (source: 'default' | 'system') => string[] = tls.getCACertificates) {
  let ca: string[] | undefined;
  try {
    const roots = [...new Set([...read('default'), ...read('system')])];
    if (roots.length) ca = roots;
  } catch {
    // Earlier Node 22 builds do not expose the OS trust store. Use the normal TLS defaults.
  }
  return { ca, rejectUnauthorized: true, followRedirects: false };
}

export function openLocalHub(endpoint: string, token: string, viaRelay = false) {
  // Recheck after network changes. A captured pairing key cannot choose a destination.
  const url = new URL(endpoint);
  if (
    url.protocol !== 'ws:' ||
    url.pathname !== '/device' ||
    url.search ||
    url.hash ||
    url.username ||
    url.password ||
    !Object.values(networkInterfaces())
      .flat()
      .some(i => i?.address === url.hostname && i.family === 'IPv4')
  ) {
    throw new Error('Local Hub unavailable');
  }
  return new WebSocket(endpoint, {
    localAddress: url.hostname,
    handshakeTimeout: 5000,
    headers: { Authorization: 'Bearer ' + token, ...(viaRelay ? { 'X-PhoneBridge-Transport': 'relay' } : {}) },
    followRedirects: false,
    perMessageDeflate: false,
    maxPayload: 32768,
  });
}

/** A connection belongs to one phone for its entire lifetime. Nothing is queued across retries. */
export function startRelay(
  profile: RelayProfile,
  token: string,
  hubEndpoint: () => string,
  report: (state: RelayState) => void,
  bind?: (deviceId: string) => boolean
): () => void {
  let stopped = false;
  let retry: NodeJS.Timeout | undefined;
  let cancel: (() => void) | undefined;
  let delay = 1000;

  const tlsOptions = relayTlsOptions();
  const connect = () => {
    if (stopped) return;
    report('connecting');
    let problem: RelayState = 'unavailable';
    const heartbeat = new Heartbeat();
    let identified = false;
    let awaitingAdmission = profile.guest;
    let hub: WebSocket | undefined;
    let session: ReturnType<typeof acceptDevice> | undefined;
    const link = new WebSocket(profile.desktop, {
      handshakeTimeout: 8000,
      maxPayload: 6 * 1024 * 1024,
      ...tlsOptions,
      perMessageDeflate: false,
      headers: desktopHeaders(profile),
    });
    const beat = setInterval(() => {
      if (!heartbeat.canPing()) return link.terminate();
      if (link.readyState === WebSocket.OPEN) link.ping();
    }, heartbeatMs);
    beat.unref();
    link.on('pong', () => {
      heartbeat.received();
    });
    cancel = () => {
      clearInterval(beat);
      hub?.terminate();
      link.terminate();
    };
    link.on('error', (error: NodeJS.ErrnoException) => {
      if (/CERT|UNABLE_TO_VERIFY_LEAF_SIGNATURE|UNABLE_TO_GET_ISSUER/.test(error.code ?? ''))
        problem = 'certificate';
      link.terminate();
    });
    link.on('unexpected-response', (_req, res) => {
      const status = res.statusCode ?? 0;
      if (status === 401 || status === 403) problem = 'denied';
      else if (status >= 300 && status < 400) problem = 'redirect';
      else if (status === 404) problem = 'route';
      res.destroy();
      link.terminate();
    });
    link.on('open', () => {
      if (stopped) return;
      if (awaitingAdmission) link.send('r1.wait');
      else report('waiting');
    });
    link.on('close', () => {
      clearInterval(beat);
      hub?.terminate();
      if (stopped) return;
      report(problem);
      if (profile.guest && problem === 'denied') return;
      retry = setTimeout(connect, problem === 'unavailable' ? delay : 30000);
      retry.unref();
      delay = Math.min(delay * 2, 30000);
    });
    link.on('message', (data, binary) => {
      if (binary || stopped) return link.terminate();
      try {
        heartbeat.received();
        if (awaitingAdmission && data.toString() === 'r1.ready') {
          awaitingAdmission = false;
          if (!session) report('waiting');
          return;
        }
        if (session) {
          if (hub?.readyState !== WebSocket.OPEN || hub.bufferedAmount > 4 * 1024 * 1024) return link.terminate();
          const plain = session.open(data.toString());
          if (!plain.startsWith('M')) return link.terminate();
          if (!identified && bind) {
            const hello = hello2Schema.parse(JSON.parse(plain.slice(1)));
            try {
              if (!bind(hello.deviceId)) {
                problem = 'wrong-device';
                return link.terminate();
              }
            } catch {
              problem = 'storage';
              return link.terminate();
            }
            identified = true;
          }
          hub.send(plain.slice(1));
          delay = 1000;
          report('connected');
          return;
        }
        if (!Buffer.isBuffer(data) || data.length > 128) return link.terminate();
        const channel = (session = acceptDevice(profile.secret, data.toString()));
        const local = (hub = openLocalHub(hubEndpoint(), token, true));
        local.on('upgrade', response => {
          if (response.headers['x-phonebridge-protocol'] !== '2') link.terminate();
        });
        local.on('open', () => {
          if (link.readyState !== WebSocket.OPEN || stopped) return local.terminate();
          link.send(channel.proof);
        });
        local.on('message', (payload, isBinary) => {
          if (isBinary || link.readyState !== WebSocket.OPEN || link.bufferedAmount > 2 * 1024 * 1024)
            return local.terminate();
          link.send(channel.seal('M' + payload.toString()));
        });
        local.on('error', () => link.terminate());
        local.on('close', (code, reason) => {
          if (link.readyState !== WebSocket.OPEN) return;
          if (
            code === 4003 ||
            code === 4004 ||
            (code === 1008 && reason.toString() !== 'Device already connected')
          ) {
            link.send(channel.seal('C' + code));
          }
          link.close(1000);
        });
      } catch {
        link.terminate();
      }
    });
  };
  connect();
  return () => {
    stopped = true;
    clearTimeout(retry);
    cancel?.();
  };
}
