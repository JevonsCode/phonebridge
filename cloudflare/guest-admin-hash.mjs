// Offline provisioning helper. Never print the Hub secret or a reusable capability.
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { credentialPath, loadSavedToken } from '../bridge/dist/credentials.js';
import { guestAdmin } from './deploy.mjs';

try {
  const file = credentialPath();
  const relay = JSON.parse(await readFile(join(dirname(file), 'relay.json'), 'utf8'));
  if (relay.cloudRole) throw new Error();
  const { auth } = guestAdmin(await loadSavedToken(file), relay.relayBaseUrl);
  console.log(createHash('sha256').update(auth).digest('hex'));
} catch {
  console.error('Configure a standard self-hosted relay on this desktop before deriving its guest admin hash.');
  process.exitCode = 1;
}
