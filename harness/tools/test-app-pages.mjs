// Checks for the app pages' scripts that keep asking harness for the inbox
// (the bar's apps/common/shell.js and apps/inbox/app.js), run with node:
//
//   node tools/test-app-pages.mjs
//
// Each script runs against a stand-in page: a document that can be hidden,
// a small tree of elements (what the scripts build can be read back and
// pressed), a fetch that counts and answers what the check tells it to, and
// timers the check fires by hand.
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

// An element: its children, attributes and listeners, and the few
// properties and calls the two scripts use.
function node(doc, tag) {
  const e = {
    tagName: String(tag || 'div').toUpperCase(), className: '', children: [], parentNode: null, attrs: {}, listeners: {},
    hidden: false, disabled: false, value: '', open: false, text: '',
    get textContent() { return this.text + this.children.map((c) => c.textContent).join(''); },
    set textContent(v) { for (const c of this.children) c.parentNode = null; this.children = []; this.text = String(v); },
    classList: {
      add(c) { if (!this.contains(c)) e.className = (e.className + ' ' + c).trim(); },
      remove(c) { e.className = e.className.split(/\s+/).filter((x) => x && x !== c).join(' '); },
      contains(c) { return e.className.split(/\s+/).includes(c); },
      toggle(c, on) { if (on === undefined ? !this.contains(c) : on) this.add(c); else this.remove(c); },
    },
    setAttribute(k, v) { this.attrs[k] = String(v); },
    getAttribute(k) { return k in this.attrs ? this.attrs[k] : null; },
    append(...kids) { for (const k of kids) { if (k.parentNode) k.remove(); k.parentNode = this; this.children.push(k); } },
    remove() { const p = this.parentNode; if (p) p.children.splice(p.children.indexOf(this), 1); this.parentNode = null; if (doc.activeElement && this.contains(doc.activeElement)) doc.activeElement = null; },
    replaceWith(other) { const p = this.parentNode; if (other.parentNode) other.remove(); p.children[p.children.indexOf(this)] = other; other.parentNode = p; this.parentNode = null; },
    contains(other) { for (let x = other; x; x = x.parentNode) if (x === this) return true; return false; },
    get nextElementSibling() { const p = this.parentNode; return p ? p.children[p.children.indexOf(this) + 1] || null : null; },
    get previousElementSibling() { const p = this.parentNode; return p ? p.children[p.children.indexOf(this) - 1] || null : null; },
    addEventListener(kind, fn) { (this.listeners[kind] = this.listeners[kind] || []).push(fn); },
    fire(kind, ev = {}) { for (const fn of this.listeners[kind] || []) fn(ev); },
    click() { if (!this.disabled) this.fire('click'); },
    focus() { doc.activeElement = this; },
    // descendants by tag name or by one class (all the scripts ask for)
    querySelectorAll(sel) { const out = []; const walk = (x) => { for (const c of x.children) { if (sel[0] === '.' ? c.classList.contains(sel.slice(1)) : c.tagName === sel.toUpperCase()) out.push(c); walk(c); } }; walk(this); return out; },
    querySelector(sel) { return this.querySelectorAll(sel)[0] || null; },
  };
  return e;
}

// A page for one script: what it fetched, its timers, and a way to hide it.
// `hidden`: out of view from before the script runs. `answer(url, opts)`
// says what harness answers: a body, or { status, body }, or it throws (the
// connection is gone). With `held` set, a POST waits until release().
function page(file, hidden = false, answer = () => ({ items: [] })) {
  const p = { fetched: [], posted: [], timers: [], timeouts: [], listeners: {}, hidden, answer, held: false, waiting: [] };
  // the page's clock: the real one, put forward by later()
  p.ahead = 0;
  p.later = (ms) => { p.ahead += ms; };
  class Clock extends Date { static now() { return Date.now() + p.ahead; } }
  const byId = {};
  const document = {
    activeElement: null,
    get hidden() { return p.hidden; },
    getElementById: (id) => (byId[id] = byId[id] || node(document, 'div')),
    createElement: (tag) => node(document, tag),
    createTextNode: (t) => { const x = node(document, '#text'); x.text = String(t); return x; },
    querySelector: (sel) => (sel === 'header' ? document.getElementById('header') : null),
    addEventListener(kind, fn) { (p.listeners[kind] = p.listeners[kind] || []).push(fn); },
  };
  document.body = node(document, 'body');
  document.body.setAttribute('data-api', '/shell/api/');
  p.document = document;
  p.el = (id) => document.getElementById(id);
  const respond = (url, opts) => {
    let got;
    try { got = p.answer(String(url), opts || {}); } catch (e) { return Promise.reject(e); }
    const status = got && got.status ? got.status : 200;
    const text = JSON.stringify(got && got.status ? got.body : got);
    return Promise.resolve({ ok: status >= 200 && status < 300, status, json: () => Promise.resolve(JSON.parse(text)), text: () => Promise.resolve(text) });
  };
  const ctx = {
    document,
    location: { search: '' },
    URLSearchParams,
    Date: Clock,
    JSON,
    fetch(url, opts) {
      p.fetched.push(String(url));
      if (opts && opts.method === 'POST') {
        p.posted.push(JSON.parse(opts.body));
        if (p.held) return new Promise((ok) => p.waiting.push(() => ok(respond(url, opts))));
      }
      return respond(url, opts);
    },
    setInterval(fn, ms) { p.timers.push({ fn, ms }); return p.timers.length; },
    clearInterval() {},
    setTimeout(fn, ms) { p.timeouts.push({ fn, ms }); return p.timeouts.length; },
    clearTimeout(id) { if (id > 0 && p.timeouts[id - 1]) p.timeouts[id - 1].fn = null; },
  };
  vm.runInNewContext(readFileSync(here(file), 'utf8'), ctx, { filename: file });
  p.tick = () => p.timers.forEach((t) => t.fn());
  p.show = (visible) => {
    p.hidden = !visible;
    (p.listeners.visibilitychange || []).forEach((fn) => fn());
  };
  // what the page's promises lead to, done
  p.settle = async () => { for (let i = 0; i < 8; i++) await new Promise((r) => setImmediate(r)); };
  // every one-off timer that is waiting now, fired; one set meanwhile waits
  // for the next call (the list keeps its length: a timer's id is its place in it)
  p.elapse = async () => { for (const t of p.timeouts.slice()) { const fn = t.fn; t.fn = null; if (fn) fn(); } await p.settle(); };
  p.release = async () => { for (const go of p.waiting.splice(0)) go(); await p.settle(); };
  return p;
}

const SHELL = '../src/apps/common/shell.js', INBOX = '../src/apps/inbox/app.js';

for (const file of [SHELL, INBOX]) {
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

// ---- the bar: what it keeps, what an answer does, what it says ----

const approval = (id, extra = {}) => ({ id, kind: 'approval', by: 'owner', status: 'open', title: 'Run it? ' + id, body: 'Run it? ' + id + '\nAll of it.', choices: [{ key: 'once', label: 'Allow once' }, { key: 'deny', label: 'Deny' }], text: 'none', ...extra });
// the bar with `items`, and its rows' parts
async function bar(items, answer, fresh = false) {
  const state = { items };
  const p = page(SHELL, false, (url, opts) => (opts.method === 'POST' ? answer(JSON.parse(opts.body)) : { items: state.items }));
  await p.settle();
  // past the half second after the first drawing, in which no press is taken (`fresh`: still in it)
  if (!fresh) p.later(600);
  p.state = state;
  p.rows = () => p.el('bar').children;
  p.parts = (row) => ({ buttons: row.querySelectorAll('button'), input: row.querySelector('input'), note: row.querySelector('.note'), more: row.querySelector('details'), head: row.querySelector('.head') });
  p.poll = async () => { p.tick(); await p.settle(); };
  return p;
}

await check('shell.js: an item that is as it was keeps its box, with what was typed and opened in it', async () => {
  const p = await bar([approval(11, { text: 'reason' }), approval(12)], () => ({ took: 'taken', said: '' }));
  eq(p.rows().length, 2, 'rows:');
  const first = p.rows()[0], parts = p.parts(first);
  parts.input.value = 'wait for the corrected invoice';
  parts.input.focus();
  parts.more.open = true;
  p.state.items = [...p.state.items, approval(13)];
  await p.poll();
  await p.poll();
  eq(p.rows().length, 3, 'rows after a third item:');
  eq(p.rows()[0] === first, true, 'the first box is the same element:');
  eq(parts.input.value, 'wait for the corrected invoice', 'the field:');
  eq(p.document.activeElement === parts.input, true, 'the focus is still in the field:');
  eq(parts.more.open, true, '"All of it" still open:');
  // the item itself changes: a new box in its place, with what was in the old one
  p.state.items = [approval(11, { text: 'reason', count: 2 }), approval(12), approval(13)];
  await p.poll();
  const again = p.parts(p.rows()[0]);
  eq(p.rows()[0] === first, false, 'a changed item gets a new box:');
  eq(again.input.value, 'wait for the corrected invoice', 'the new box\'s field:');
  eq(again.more.open, true, 'the new box\'s "All of it":');
  eq(p.document.activeElement === again.input, true, 'the focus in the new box\'s field:');
});

await check('shell.js: an item is headed in words, its field has a label, its first choice is marked', async () => {
  const p = await bar([approval(11, { text: 'reason', by: 'schedule:month-end' })], () => ({ took: 'taken', said: '' }));
  const parts = p.parts(p.rows()[0]);
  eq(parts.head.textContent, 'Approval · started by schedule month-end', 'head:');
  eq(parts.input.getAttribute('aria-label'), 'Deny, and say why', 'label:');
  eq(parts.buttons[0].className, 'first', 'first choice:');
});

await check('shell.js: an item\'s buttons are off while its answer is on its way; a second press sends nothing', async () => {
  const p = await bar([approval(11), approval(12)], () => ({ took: 'taken', said: '' }));
  const [a, b] = p.rows();
  p.held = true;
  p.parts(a).buttons[0].click();
  eq(p.posted.length, 1, 'POSTs:');
  eq(p.parts(a).buttons.every((x) => x.disabled), true, 'the item\'s buttons off:');
  eq(p.parts(b).buttons.some((x) => x.disabled), false, 'the other item\'s buttons on:');
  p.parts(a).buttons[0].click();
  p.parts(a).buttons[1].click();
  eq(p.posted.length, 1, 'POSTs after two more presses:');
  // harness's list no longer has it: its box stays until the answer is back
  p.state.items = [approval(12)];
  await p.poll();
  eq(p.rows().length, 2, 'rows while the answer is out:');
  await p.release();
  eq(p.parts(a).note.textContent, 'Answered: Allow once.', 'the row says:');
  eq(p.parts(a).note.hidden, false, 'the line shows:');
  eq(p.rows()[0] === a, true, 'the answered row is still there:');
  eq(p.parts(a).buttons.every((x) => x.disabled), true, 'its buttons stay off:');
  await p.poll();
  eq(p.rows().length, 2, 'rows while the line is read:');
  await p.elapse();
  eq(p.rows().length, 1, 'rows after its time:');
  eq(p.rows()[0] === b, true, 'the other row is untouched:');
  // just moved up: a press in the half second after is not taken
  p.held = false;
  p.parts(b).buttons[0].click();
  eq(p.posted.length, 1, 'POSTs after a press on a row that just moved:');
  eq(p.el('bar').classList.contains('settling'), true, 'the bar shows it:');
});

await check('shell.js: no press is taken in the half second after an item is first drawn, added or made again', async () => {
  const p = await bar([approval(11)], () => ({ took: 'failed', said: 'It is still open.' }), true);
  // the first drawing: held, and not shown (nothing was there to aim at)
  p.parts(p.rows()[0]).buttons[0].click();
  eq(p.posted.length, 0, 'POSTs in the first half second:');
  eq(p.el('bar').classList.contains('settling'), false, 'the first drawing does not dim the bar:');
  p.later(600);
  // a second item comes: held again, and the bar shows it
  p.state.items = [approval(11), approval(12)];
  await p.poll();
  eq(p.rows().length, 2, 'rows:');
  p.parts(p.rows()[1]).buttons[0].click();
  p.parts(p.rows()[0]).buttons[0].click();
  eq(p.posted.length, 0, 'POSTs right after an item was added:');
  eq(p.el('bar').classList.contains('settling'), true, 'the bar shows the hold:');
  p.later(600);
  // an item changes and its box is made again: held again
  const was = p.rows()[0];
  p.state.items = [approval(11, { count: 2 }), approval(12)];
  await p.poll();
  eq(p.rows()[0] === was, false, 'the changed item has a new box:');
  p.parts(p.rows()[0]).buttons[0].click();
  eq(p.posted.length, 0, 'POSTs right after an item was made again:');
  p.later(600);
  p.parts(p.rows()[0]).buttons[0].click();
  eq(p.posted.length, 1, 'POSTs after the half second:');
});

await check('shell.js: a refusal\'s sentence stays in the row and the buttons work again', async () => {
  const p = await bar([approval(11)], () => ({ took: 'failed', said: 'It is still open.' }));
  const row = p.rows()[0], parts = p.parts(row);
  parts.buttons[1].click();
  await p.settle();
  eq(parts.note.textContent, 'It is still open.', 'the row says:');
  eq(parts.note.className, 'note bad', 'as a refusal:');
  eq(parts.buttons.some((x) => x.disabled), false, 'buttons on again:');
  await p.elapse();
  await p.poll();
  eq(p.rows()[0] === row, true, 'the row is still there:');
  eq(parts.note.textContent, 'It is still open.', 'and still says so:');
});

await check('shell.js: an answer that does not get through is said, and what was typed stays', async () => {
  const p = await bar([approval(11, { text: 'answer', choices: [] })], () => { throw new Error('gone'); });
  const parts = p.parts(p.rows()[0]);
  parts.input.value = 'the blue one';
  parts.input.fire('keydown', { key: 'Enter' });
  eq(p.posted.length, 1, 'Enter sends:');
  eq(p.posted[0].text, 'the blue one', 'its text:');
  await p.settle();
  eq(parts.note.textContent, "The answer didn't reach harness.", 'the row says:');
  eq(parts.input.value, 'the blue one', 'the field keeps:');
  eq(parts.input.disabled, false, 'the field is on again:');
  // nothing typed: nothing sent, the focus in the field
  parts.input.value = '  ';
  parts.buttons[0].click();
  eq(p.posted.length, 1, 'an empty field sends nothing:');
  eq(p.document.activeElement === parts.input, true, 'the focus goes to the field:');
});

await check('shell.js: a read that fails leaves the items; from the second in a row the header says so, until harness answers', async () => {
  let mode = 'ok';
  const p = await bar([approval(11), approval(12)], () => ({ took: 'taken', said: '' }));
  const read = p.answer;
  p.answer = (url, opts) => { if (mode === 'down') throw new Error('gone'); if (mode === 'error') return { status: 500, body: { error: 'OutOfMemory' } }; return read(url, opts); };
  const lost = () => p.el('header').querySelector('.lost');
  mode = 'down';
  await p.poll();
  eq(p.rows().length, 2, 'rows after one miss:');
  eq(lost(), null, 'nothing said after one miss:');
  await p.poll();
  eq(p.rows().length, 2, 'rows after two misses:');
  eq(lost().textContent, "harness isn't answering.", 'the header says:');
  mode = 'error';
  await p.poll();
  eq(p.rows().length, 2, 'rows after an error:');
  eq(lost().textContent, 'OutOfMemory', 'in harness\'s words:');
  mode = 'ok';
  await p.poll();
  eq(lost().hidden, true, 'gone when harness answers:');
  eq(p.rows().length, 2, 'rows:');
});

// ---- the Inbox app: drawn again only when the list changed ----

const item = (id, status, extra = {}) => ({ id, kind: 'approval', by: 'schedule:bills', status, conversation: 'main', created: '2026-12-20T19:34:28Z', title: 'Pay it? ' + id, body: 'Pay it? ' + id + '\nAll of it.', choices: [{ key: 'allow', label: 'Pay' }, { key: 'deny', label: 'Not yet' }], answer: null, count: 1, ...extra });
async function inbox(items) {
  const state = { items, down: false };
  const p = page(INBOX, false, () => { if (state.down) throw new Error('gone'); return { items: state.items }; });
  await p.settle();
  p.state = state;
  p.poll = async () => { p.tick(); await p.settle(); };
  return p;
}

await check('inbox/app.js: the list is drawn again only when harness\'s answer differs, and an opened "All of it" stays open', async () => {
  const p = await inbox([item(11, 'open'), item(12, 'open')]);
  const list = p.el('open').children[0];
  eq(p.el('open').children.length, 1, 'one list of open items:');
  eq(list.children.length, 2, 'rows:');
  eq(p.el('state').textContent, '2 open items', 'the count:');
  const more = list.querySelector('details');
  more.open = true;
  await p.poll();
  await p.poll();
  eq(p.el('open').children[0] === list, true, 'the same list after two reloads:');
  p.state.items = [item(11, 'open'), item(12, 'open'), item(13, 'open')];
  await p.poll();
  eq(p.el('open').children[0] === list, false, 'a new list when an item arrived:');
  eq(p.el('open').children[0].children.length, 3, 'rows:');
  eq(p.el('open').children[0].querySelector('details').open, true, 'the opened one is still open:');
});

await check('inbox/app.js: closed items say how they ended in words, under a heading that shows only when there are some', async () => {
  const p = await inbox([item(11, 'open')]);
  eq(p.el('closedTitle').hidden, true, 'no heading over nothing:');
  p.state.items = [item(9, 'answered', { answer: { key: 'deny', text: 'wait for the invoice', at: '2026-12-21T06:24:28Z', via: 'terminal' } }), item(10, 'void'), item(11, 'open')];
  await p.poll();
  eq(p.el('closedTitle').hidden, false, 'the heading shows:');
  const text = p.el('closed').textContent;
  for (const want of ['Cancelled (1)', 'Answered (1)', 'Answered: Not yet ("wait for the invoice")', 'in the terminal', 'started by schedule bills']) if (!text.includes(want)) throw new Error('the closed items lack ' + JSON.stringify(want) + ' in ' + JSON.stringify(text));
  for (const raw of ['[9]', '2026-12-2', 'schedule:bills', 'via terminal', 'void']) if (text.includes(raw)) throw new Error('the closed items show the raw ' + JSON.stringify(raw) + ' in ' + JSON.stringify(text));
});

await check('inbox/app.js: a read that fails keeps the list and says so from the second miss; the line goes when harness answers', async () => {
  const p = await inbox([item(11, 'open')]);
  const list = p.el('open').children[0];
  p.state.down = true;
  await p.poll();
  eq(p.el('lost').hidden, true, 'nothing said after one miss:');
  await p.poll();
  eq(p.el('lost').hidden, false, 'said after two:');
  eq(p.el('lost').textContent, "harness isn't answering.", 'the line:');
  eq(p.el('open').children[0] === list, true, 'the list stays:');
  p.state.down = false;
  await p.poll();
  eq(p.el('lost').hidden, true, 'gone when harness answers:');
  // a first read that fails is said at once, and "Loading…" goes
  const q = page(INBOX, false, () => { throw new Error('gone'); });
  await q.settle();
  eq(q.el('lost').textContent, "harness isn't answering.", 'a first read that fails:');
  eq(q.el('state').textContent, '', 'no "Loading…" left:');
});

console.log(failed ? failed + ' failed' : 'all ' + n + ' ok');
process.exit(failed ? 1 : 0);
