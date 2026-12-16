import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { runInNewContext } from 'node:vm';

test('the web dashboard leaves an unchanged QR alone and honors reduced motion on replacement', async () => {
  const code = await readFile(new URL('../dashboard.js', import.meta.url), 'utf8');
  let value = 'data:image/png;base64,AA==', polling, reduce = false;
  const writes = [], animations = [];
  const qr = {
    getAttribute: name => name === 'src' ? writes.at(-1) : null,
    set src(data) { writes.push(data); },
    animate: (...args) => animations.push(args),
  };
  const node = { replaceChildren() {} };
  const document = {
    documentElement: { lang:'en' }, body: { dataset: { base:'/session/test' } },
    getElementById: id => id === 'qr' ? qr : node,
  };
  runInNewContext(code, {
    document, matchMedia: () => ({ matches: reduce }),
    fetch: async () => ({ ok:true, json: async () => ({ qr:value, networks:[] }) }),
    setInterval: fn => { polling=fn; },
  });
  await new Promise(resolve => setImmediate(resolve));
  await polling(); await polling();
  assert.deepEqual(writes, [value]); assert.equal(animations.length, 0);
  value = 'data:image/png;base64,CA=='; await polling();
  assert.equal(writes.length, 2); assert.equal(animations.length, 1);
  reduce = true; value = 'data:image/png;base64,BA=='; await polling();
  assert.equal(writes.length, 3); assert.equal(animations.length, 1);
});
