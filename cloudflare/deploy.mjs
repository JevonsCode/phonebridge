import { execFile } from 'node:child_process';
import { createHash, createHmac, randomBytes } from 'node:crypto';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { cloudKey } from '../bridge/dist/pairing.js';

const hash = (s) => createHash('sha256').update(s).digest('hex');
const random = () => randomBytes(10).toString('hex');
const endpoint = (host) => 'wss://' + host + '.workers.dev/phonebridge';
// A path-specific Worker keeps the existing relay and all pairing HMACs untouched.
// This capability is scoped to guests, never to the paired phones or the local Hub.
const publicHost = (host) =>
  host.length <= 253 &&
  /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/.test(host) &&
  !/\.(local|localhost|internal|lan|home|onion|arpa)$/.test(host);
const guestBase = (host) => 'wss://' + host + '/phonebridge-guests';
export function guestAdmin(token, base) {
  const host = /^wss:\/\/([^/]+)\/phonebridge$/.exec(base)?.[1];
  if (!host || !publicHost(host)) fail('cloud-custom');
  const address = guestBase(host);
  const auth = createHmac('sha256', token)
    .update('PhoneBridge guest admin v2\n' + address)
    .digest('base64url');
  return { address, host, auth };
}

const exec = promisify(execFile);
const cli = fileURLToPath(new URL('./node_modules/wrangler/wrangler-dist/cli.js', import.meta.url));

// Do not reuse a developer's CLI credentials or leave this flow logged in.
export async function authorize(signal) {
  const dir = await mkdtemp(join(tmpdir(), 'phonebridge-oauth-'));
  const env = {
    HOME: dir,
    USERPROFILE: dir,
    APPDATA: dir,
    LOCALAPPDATA: dir,
    XDG_CONFIG_HOME: dir,
    XDG_DATA_HOME: dir,
    XDG_CACHE_HOME: dir,
    WRANGLER_LOG_PATH: join(dir, 'logs'),
    WRANGLER_SEND_METRICS: 'false',
    WRANGLER_WRITE_LOGS: 'false',
    WRANGLER_HIDE_BANNER: 'true',
    CLOUDFLARE_AUTH_USE_KEYRING: 'false',
    NO_COLOR: '1',
  };
  for (const name of ['PATH', 'SystemRoot', 'ComSpec', 'TEMP', 'TMP', 'TMPDIR', 'LANG', 'PATHEXT']) {
    if (process.env[name]) env[name] = process.env[name];
  }
  const run = (args, timeout, signal) =>
    exec(process.execPath, [cli, ...args], {
      cwd: dir,
      env,
      timeout,
      signal,
      windowsHide: true,
      maxBuffer: 512000,
    });
  const dispose = async () => {
    await run(['logout'], 8000).catch(() => {});
    await rm(dir, { force: true, recursive: true, maxRetries: 3 });
  };
  // Loading Wrangler also resolves native dependencies before it can open OAuth.
  try {
    await run(['login', '--help'], 15000, signal);
  } catch {
    await rm(dir, { force: true, recursive: true, maxRetries: 3 });
    fail(signal?.aborted ? 'cloud-login' : 'cloud-runtime');
  }
  try {
    await run(
      ['login', '--browser=true', '--scopes', 'account:read', 'user:read', 'workers_scripts:write'],
      150000,
      signal
    );
    const { stdout } = await run(['auth', 'token', '--json'], 10000, signal);
    const result = JSON.parse(stdout);
    if (result.type !== 'oauth' || !result.token) throw new Error();
    return { token: result.token, dispose };
  } catch {
    await dispose();
    throw new Error('cloud-login');
  }
}

class CloudError extends Error {}
const fail = (message) => {
  throw new CloudError(message);
};

async function api(fetcher, token, path, options = {}) {
  const res = await fetcher('https://api.cloudflare.com/client/v4' + path, {
    redirect: 'error',
    signal: AbortSignal.timeout(18000),
    ...options,
    headers: { Authorization: 'Bearer ' + token, ...options.headers },
  });
  const data = await res.json();
  if (res.ok && data.success) return data.result;
  if (path.endsWith('/workers/subdomain') && !options.method && data.errors?.[0]?.code === 10007) return null;
  fail(res.status === 403 ? 'cloud-permission' : 'cloud-api');
}

function upload(token, base, source) {
  const body = new FormData();
  const metadata = {
    main_module: 'worker.mjs',
    compatibility_date: '2026-04-07',
    bindings: [
      { type: 'durable_object_namespace', name: 'ROOMS', class_name: 'Relay' },
      {
        type: 'ratelimit',
        name: 'LIMIT',
        namespace_id: String(randomBytes(4).readUInt32BE() >>> 1),
        simple: { limit: 60, period: 60 },
      },
      ...['admin', 'owner'].map((role) => ({
        type: 'plain_text',
        name: role.toUpperCase() + '_HASH',
        text: hash(cloudKey(token, base, role)),
      })),
    ],
    migrations: { new_tag: 'v1', steps: [{ new_sqlite_classes: ['Relay'] }] },
  };
  body.set('metadata', JSON.stringify(metadata));
  body.set('worker.mjs', new Blob([source], { type: 'application/javascript+module' }), 'worker.mjs');
  return body;
}

async function publish(fetcher, access, account, token) {
  const prefix = '/accounts/' + account + '/workers';
  const call = (path, options) => api(fetcher, access, prefix + path, options);
  const write = (method, data) => ({
    method,
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(data),
  });
  let sub = await call('/subdomain');
  if (sub === null) sub = await call('/subdomain', write('PUT', { subdomain: 'pb-' + random() }));
  if (!/^[a-z0-9-]{1,63}$/.test(sub?.subdomain || '')) fail('cloud-domain');
  const name = 'pb-' + random();
  const base = endpoint(name + '.' + sub.subdomain);
  const source = await readFile(new URL('./worker.mjs', import.meta.url));
  const path = '/scripts/' + name;
  await call(path, { method: 'PUT', headers: { 'If-None-Match': '*' }, body: upload(token, base, source) });
  try {
    await call(path + '/subdomain', write('POST', { enabled: true, previews_enabled: false }));
  } catch {
    // Only roll back the new, uniquely named script whose creation just succeeded.
    await call(path, { method: 'DELETE' }).catch(() => {});
    fail('cloud-domain');
  }
  return base;
}

async function request(fetcher, base, op, auth, id = hash('list')) {
  const res = await fetcher(base.replace(/^wss:/, 'https:') + '/' + op, {
    method: 'POST',
    redirect: 'error',
    signal: AbortSignal.timeout(12000),
    headers: { Authorization: 'Bearer ' + auth, 'Content-Type': 'application/json' },
    body: JSON.stringify({ id }),
  });
  if (res.status === 403) fail(op === 'redeem' ? 'invite-invalid' : 'cloud-owner');
  if (res.status === 429 || res.status === 409) fail('cloud-limit');
  if (!res.ok) fail('cloud-unavailable');
  const result = await res.json();
  if (result?.ok !== true) fail('cloud-unavailable');
  return result;
}

// One short-lived browser authorization per dashboard. Dashboard status never
// includes Cloudflare credentials, invite codes or administrator capabilities.
export function cloudManager(relay, token, { fetcher = fetch, login = authorize } = {}) {
  let session,
    timer,
    pending,
    closed = false,
    busy = false;
  async function clear() {
    clearTimeout(timer);
    const previous = session;
    session = undefined;
    await previous?.dispose().catch(() => {});
  }
  async function command({ action, account, code, id, address }) {
    const { baseUrl, cloudRole, state } = relay.status;
    if (action === 'cancel') {
      await clear();
      return {};
    }
    if (['login', 'deploy', 'join', 'restore'].includes(action) && state !== 'off') fail('cloud-active');
    if (action === 'login') {
      await clear();
      pending = new AbortController();
      try {
        session = await login(pending.signal);
        const data = await api(fetcher, session.token, '/accounts?per_page=50');
        if (closed || !Array.isArray(data) || !data.length) fail('cloud-account');
        session.accounts = data
          .filter((a) => /^[a-f0-9]{32}$/.test(a.id))
          .map(({ id, name }) => ({ id, name }));
        if (!session.accounts.length) fail('cloud-account');
        timer = setTimeout(clear, 180000);
        timer.unref();
        return { accounts: session.accounts };
      } catch (err) {
        await clear();
        fail(err instanceof CloudError ? err.message : 'cloud-login');
      } finally {
        pending = undefined;
      }
    }
    if (action === 'deploy') {
      if (!session?.accounts.some((a) => a.id === account)) fail('cloud-account');
      clearTimeout(timer);
      try {
        const base = await publish(fetcher, session.token, account, token);
        relay.prepareCloud(base, 'owner').install();
        return { base };
      } finally {
        await clear();
      }
    }
    if (action === 'join') {
      const parts =
        typeof code === 'string' &&
        /^PB1\.(pb-[0-9a-f]{20}\.[a-z0-9-]{1,63})\.([\w-]{43})$/.exec(code.trim());
      const custom = typeof code === 'string' && /^PB2\.([a-z0-9.-]{3,253})\.([\w-]{43})$/.exec(code.trim());
      if (!parts && (!custom || !publicHost(custom[1]))) fail('invite-invalid');
      const base = parts ? endpoint(parts[1]) : guestBase(custom[1]);
      const secret = (parts || custom)[2];
      const seed = createHmac('sha256', token)
        .update('PhoneBridge invite v1\n' + secret)
        .digest('base64url')
        .slice(0, 32);
      const room = relay.prepareCloud(base, 'guest', seed);
      await request(fetcher, base, 'redeem', secret, room.id);
      room.install();
      return { base };
    }
    if (action === 'restore') {
      const auth = cloudKey(token, address, 'admin');
      await request(fetcher, address, 'list', auth);
      relay.prepareCloud(address, 'owner').install();
      return {};
    }
    if (cloudRole === 'guest' || !baseUrl || state === 'off') fail('cloud-owner');
    const custom = cloudRole !== 'owner' ? guestAdmin(token, baseUrl) : null;
    const managementBase = custom?.address ?? baseUrl;
    const auth = custom?.auth ?? cloudKey(token, baseUrl, 'admin');
    const manage = async (id) => {
      try {
        return await request(fetcher, managementBase, action, auth, id);
      } catch (e) {
        if (custom && e.message === 'cloud-unavailable') fail('cloud-custom');
        throw e;
      }
    };
    if (action === 'invite') {
      const key = randomBytes(32).toString('base64url');
      await manage(hash(key));
      return {
        id: hash(key),
        code: custom
          ? 'PB2.' + custom.host + '.' + key
          : 'PB1.' + new URL(baseUrl).hostname.slice(0, -'.workers.dev'.length) + '.' + key,
      };
    }
    if (action === 'list' || (action === 'revoke' && typeof id === 'string' && /^[a-f0-9]{64}$/.test(id))) {
      return manage(id);
    }
    fail('cloud-invalid');
  }
  return {
    get busy() {
      return busy;
    },
    async command(body) {
      if (closed || busy) fail('cloud-active');
      busy = true;
      try {
        return await command(body);
      } catch (error) {
        if (error instanceof CloudError) throw error;
        fail('cloud-unavailable');
      } finally {
        busy = false;
      }
    },
    close() {
      closed = true;
      pending?.abort();
      void clear();
    },
  };
}
