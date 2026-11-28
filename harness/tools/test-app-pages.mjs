// Checks for the app pages' scripts that keep asking harness for the inbox
// (the bar's apps/common/shell.js and apps/inbox/app.js), run with node:
//
//   node tools/test-app-pages.mjs
//
// Each script runs against a stand-in page: a document that can be hidden,
// a fetch that counts, and timers the check fires by hand.
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const here = (p) => fileURLToPath(new URL(p, import.meta.url));

let n = 0, failed = 0;
async function check(name, fn) {
  try { await fn(); n++; console.log('ok ' + n + ' ' + name); }
  catch (e) { failed++; console.log('FAIL ' + name + '\n  ' + (e && e.stack || e)); }
}
const eq = (a, b, msg) => { if (a !== b) throw new Error((msg || '') + ' expected ' + JSON.stringify(b) + ', got ' + JSON.stringify(a)); };

function node() {
  return { textContent: '', className: '', append() {}, addEventListener() {}, getAttribute: () => null };
}

// A page for one script: what it fetched, its timers, and a way to hide it.
// `hidden`: out of view from before the script runs.
function page(file, hidden = false) {
  const p = { fetched: [], timers: [], listeners: {}, hidden };
  const body = node();
  body.getAttribute = (k) => (k === 'data-api' ? '/shell/api/' : null);
  const document = {
    body,
    get hidden() { return p.hidden; },
    getElementById: () => node(),
    createElement: () => node(),
    addEventListener(kind, fn) { (p.listeners[kind] = p.listeners[kind] || []).push(fn); },
  };
  const ctx = {
    document,
    location: { search: '' },
    URLSearchParams,
    Date,
    JSON,
    fetch(url) {
      p.fetched.push(String(url));
      return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve({ items: [] }) });
    },
    setInterval(fn, ms) { p.timers.push({ fn, ms }); return p.timers.length; },
    clearInterval() {},
  };
  vm.runInNewContext(readFileSync(here(file), 'utf8'), ctx, { filename: file });
  p.tick = () => p.timers.forEach((t) => t.fn());
  p.show = (visible) => {
    p.hidden = !visible;
    (p.listeners.visibilitychange || []).forEach((fn) => fn());
  };
  return p;
}

for (const file of ['../src/apps/common/shell.js', '../src/apps/inbox/app.js']) {
  const name = file.split('/').slice(-2).join('/');

  await check(name + ': a page in view asks at once and on every tick', () => {
    const p = page(file);
    eq(p.fetched.length, 1, 'on load:');
    eq(p.timers.length, 1, 'timers:');
    p.tick();
    p.tick();
    eq(p.fetched.length, 3, 'after two ticks:');
  });

  await check(name + ': a hidden page does not ask', () => {
    const p = page(file);
    p.show(false);
    const before = p.fetched.length;
    p.tick();
    p.tick();
    p.tick();
    eq(p.fetched.length, before, 'while hidden:');
  });

  await check(name + ': a page that comes back into view asks at once', () => {
    const p = page(file);
    p.show(false);
    p.tick();
    const before = p.fetched.length;
    p.show(true);
    eq(p.fetched.length, before + 1, 'on coming back:');
    p.tick();
    eq(p.fetched.length, before + 2, 'on the next tick:');
  });

  await check(name + ': a page that loads hidden asks once it is in view', () => {
    const p = page(file, true);
    eq(p.fetched.length, 0, 'loaded hidden:');
    p.tick();
    eq(p.fetched.length, 0, 'ticked hidden:');
    p.show(true);
    eq(p.fetched.length, 1, 'shown:');
  });
}

console.log(failed ? failed + ' failed' : 'all ' + n + ' ok');
process.exit(failed ? 1 : 0);
