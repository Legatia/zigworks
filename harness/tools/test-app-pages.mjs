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
    style: { setProperty(k, v) { this[k] = v; } }, scrollTop: 0, offsetHeight: 0, getBoundingClientRect() { return doc.placeOf ? doc.placeOf(this) : doc.place; },
    get firstChild() { return this.children[0] || null; },
    get lastChild() { return this.children[this.children.length - 1] || null; },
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
    prepend(...kids) { const at = this.children[0] || null; for (const k of kids) this.insertBefore(k, at); },
    insertBefore(k, ref) { if (k.parentNode) k.remove(); k.parentNode = this; const i = ref ? this.children.indexOf(ref) : -1; if (i < 0) this.children.push(k); else this.children.splice(i, 0, k); return k; },
    removeAttribute(k) { delete this.attrs[k]; },
    // its texts as nodes, for what parts them (paths()): one set by textContent becomes a node when it is asked for, and normalize() joins them again
    get nodeType() { return this.tagName === '#TEXT' ? 3 : 1; },
    get data() { return this.text; },
    get childNodes() { if (this.text && this.nodeType === 1) { const x = node(doc, '#text'); x.text = this.text; x.parentNode = this; this.text = ''; this.children.unshift(x); } return this.children; },
    removeChild(k) { k.remove(); return k; },
    normalize() {
      const all = [];
      for (const c of this.children) { const last = all[all.length - 1]; if (c.nodeType === 3 && last && last.nodeType === 3) last.text += c.text; else if (c.nodeType !== 3 || c.text) all.push(c); }
      if (all.length === 1 && all[0].nodeType === 3) this.text = all.pop().text;
      this.children = all;
    },
    replaceWith(other) { const p = this.parentNode; if (other.parentNode) other.remove(); p.children[p.children.indexOf(this)] = other; other.parentNode = p; this.parentNode = null; },
    contains(other) { for (let x = other; x; x = x.parentNode) if (x === this) return true; return false; },
    get nextElementSibling() { const p = this.parentNode; return p ? p.children[p.children.indexOf(this) + 1] || null : null; },
    get previousElementSibling() { const p = this.parentNode; return p ? p.children[p.children.indexOf(this) - 1] || null : null; },
    addEventListener(kind, fn) { (this.listeners[kind] = this.listeners[kind] || []).push(fn); },
    fire(kind, ev = {}) { for (const fn of this.listeners[kind] || []) fn({ target: this, currentTarget: this, ...ev }); },
    click() { if (!this.disabled) this.fire('click'); },
    // (`scrolled`: what the page scrolled to, in turn: a focus that may scroll does too)
    focus(o) { doc.activeElement = this; if (!(o && o.preventScroll)) doc.scrolled.push(this); },
    scrollIntoView() { doc.scrolled.push(this); },
    // descendants by tag name or by one class (all the scripts ask for), a tag
    // also as "li:hover" (doc.hovered: what the pointer is over)
    querySelectorAll(sel) { const out = [], over = sel.endsWith(':hover'), tag = sel.replace(':hover', '').toUpperCase(); const walk = (x) => { for (const c of x.children) { if (sel[0] === '.' ? c.classList.contains(sel.slice(1)) : c.tagName === tag && (!over || c.contains(doc.hovered))) out.push(c); walk(c); } }; walk(this); return out; },
    querySelector(sel) { return this.querySelectorAll(sel)[0] || null; },
    // one of the tag names, or all of the classes of ".a.b"; the focus shows once a key was used (doc.keyboard)
    matches(sel) { return sel.split(', ').some((one) => one === ':focus-visible' ? doc.activeElement === this && !!doc.keyboard : one[0] === '.' ? one.slice(1).split('.').every((c) => this.classList.contains(c)) : one.toUpperCase() === this.tagName); },
    // itself or the first around it that matches
    closest(sel) { for (let x = this; x; x = x.parentNode) if (x.matches(sel)) return x; return null; },
  };
  return e;
}

// A page for one script: what it fetched, its timers, and a way to hide it.
// `hidden`: out of view from before the script runs. `answer(url, opts)`
// says what harness answers: a body, or { status, body }, or it throws (the
// connection is gone). With `held` set, a POST waits until release().
// `search`: the page's address after its "?". `more`: what else the script
// finds (`window`, `sessionStorage`), `frame`, the app in the bar's page,
// `code`, the script itself where it is no file of its own, and `ready(p)`,
// what is on the page before the script runs. (`p.serves`: the version of its
// files harness says it has, in the head of every answer.)
function page(file, hidden = false, answer = () => ({ items: [] }), search = '', { code = '', frame = null, ready = null, ...more } = {}) {
  const p = { fetched: [], posted: [], timers: [], timeouts: [], frames: [], asked: 0, drawn: [], still: false, listeners: {}, hidden, answer, held: false, waiting: [] };
  p.draw = (f) => { p.drawn.push(f); try { f.fn(); } finally { p.drawn.pop(); } };
  // the page's clock: the real one, put forward by later()
  p.ahead = 0;
  p.later = (ms) => { p.ahead += ms; };
  // a press on what has stood there for a while (rows that were just drawn take none)
  p.press = (e) => { p.later(600); e.click(); };
  class Clock extends Date { static now() { return Date.now() + p.ahead; } }
  const byId = {};
  const document = {
    activeElement: null,
    hovered: null,
    scrolled: [],
    // where every element is that a check gives no place of its own
    // (`placeOf(e)`: a check that lays the page out itself)
    place: { top: 0, bottom: 0, left: 0, right: 0 },
    get hidden() { return p.hidden; },
    // `elsewhere`: the keyboard is in another part of the window
    hasFocus: () => !p.elsewhere,
    getElementById: (id) => (byId[id] = byId[id] || node(document, 'div')),
    createElement: (tag) => node(document, tag),
    createTextNode: (t) => { const x = node(document, '#text'); x.text = String(t); return x; },
    // the texts in an element, and the place of a letter of one: in the first
    // or the last 20 px of the element it stands in; a text of more than two
    // lines has them one under the other
    createTreeWalker(e) {
      const all = [];
      const walk = (x) => { if (x.text) all.push({ data: x.text, of: x.tagName === '#TEXT' ? x.parentNode : x }); x.children.forEach(walk); };
      walk(e);
      return { currentNode: null, nextNode() { this.currentNode = all.shift() || null; return this.currentNode; } };
    },
    createRange: () => ({
      setStart(t, at) { this.t = t; this.at = at; },
      setEnd() {},
      getBoundingClientRect() {
        const r = this.t.of.getBoundingClientRect(), rows = this.t.data.split('\n').length;
        if (rows > 2) { const top = r.top + (this.t.data.slice(0, this.at).split('\n').length - 1) * (r.bottom - r.top) / rows; return { ...r, top, bottom: top + 20 }; }
        return this.at ? { ...r, top: Math.max(r.top, r.bottom - 20) } : { ...r, bottom: Math.min(r.bottom, r.top + 20) };
      },
    }),
    querySelector: (sel) => (sel === 'header' ? document.getElementById('header') : sel === 'body > .under > iframe' ? frame : null),
    // (what harness wrote into the page: nothing here)
    querySelectorAll: () => [],
    addEventListener(kind, fn) { (p.listeners[kind] = p.listeners[kind] || []).push(fn); },
    // what is under the pointer: what the check put there (p.point)
    elementFromPoint: () => p.pointed || null,
  };
  p.point = (e, kind = 'mouse', type = 'pointermove') => { p.pointed = e; (p.listeners[type] || []).forEach((fn) => fn({ pointerType: kind, clientX: 1, clientY: 1 })); };
  document.documentElement = node(document, 'html');
  document.documentElement.setAttribute('data-theme', 'system');
  document.body = node(document, 'body');
  document.body.setAttribute('data-api', '/shell/api/');
  document.getElementById('under').append(document.getElementById('bar'));
  p.document = document;
  p.el = (id) => document.getElementById(id);
  const respond = (url, opts) => {
    let got;
    try { got = p.answer(String(url), opts || {}); } catch (e) { return Promise.reject(e); }
    const status = got && got.status ? got.status : 200;
    // (a plain line, as harness sends one, isn't JSON)
    const body = got && got.status ? got.body : got, text = typeof body === 'string' ? body : JSON.stringify(body);
    return Promise.resolve({ never: !!(got && got.never), headers: { get: (k) => (k === 'x-harness-built' && p.serves) || null }, ok: status >= 200 && status < 300, status, json: () => Promise.resolve(JSON.parse(text)), text: () => Promise.resolve(text) });
  };
  const ctx = {
    document,
    location: { search },
    URLSearchParams,
    Date: Clock,
    JSON,
    fetch(url, opts) {
      p.fetched.push(String(url));
      if (opts && opts.method === 'POST') {
        p.posted.push(JSON.parse(opts.body));
        if (p.held) return new Promise((ok) => p.waiting.push(() => ok(respond(url, opts))));
      }
      const got = respond(url, opts);
      // (`never`: an answer that never comes; the page can give it up)
      return got.then((r) => (r.never ? new Promise((ok, no) => { if (opts && opts.signal) opts.signal.addEventListener('abort', () => no(new Error('given up'))); }) : r));
    },
    AbortController,
    setInterval(fn, ms) { p.timers.push({ fn, ms }); return p.timers.length; },
    clearInterval() {},
    // (each frame is drawn at once; none in a hidden window, nor while a check
    // holds them back, and what asks for the next one in its own frame waits
    // for it: p.frame(). That one has the number of the frame it was asked for
    // in: the page gets the number only after the frame was drawn.)
    requestAnimationFrame(fn) {
      const own = p.drawn.find((f) => f.fn === fn);
      const f = { id: own ? own.id : ++p.asked, fn };
      if (p.hidden || p.still || own) p.frames.push(f);
      else p.draw(f);
      return f.id;
    },
    cancelAnimationFrame(id) { p.frames = p.frames.filter((f) => f.id !== id); },
    setTimeout(fn, ms) { p.timeouts.push({ fn, ms }); return p.timeouts.length; },
    clearTimeout(id) { if (id > 0 && p.timeouts[id - 1]) p.timeouts[id - 1].fn = null; },
    // (a browser's page has a window. The apps' pages are given one where it matters: alone, they are in no frame)
    ...(file === SHELL ? { window: windowOf() } : {}),
    ...more,
  };
  p.location = ctx.location;
  if (ready) ready(p);
  // (bidi.js stands before every one of them, as in the pages)
  vm.createContext(ctx);
  vm.runInContext(readFileSync(here('../src/apps/common/bidi.js'), 'utf8'), ctx, { filename: 'bidi.js' });
  vm.runInContext(code || readFileSync(here(file), 'utf8'), ctx, { filename: file });
  p.tick = () => p.timers.forEach((t) => t.fn());
  p.show = (visible) => {
    p.hidden = !visible;
    (p.listeners.visibilitychange || []).forEach((fn) => fn());
    if (visible && !p.still) p.frame();
  };
  // the frame that was held back
  p.frame = () => p.frames.splice(0).forEach(p.draw);
  // what the page's promises lead to, done
  p.settle = async () => { for (let i = 0; i < 8; i++) await new Promise((r) => setImmediate(r)); };
  // every one-off timer that is waiting now, fired; one set meanwhile waits
  // for the next call (the list keeps its length: a timer's id is its place in it)
  p.elapse = async () => { for (const t of p.timeouts.slice()) { const fn = t.fn; t.fn = null; if (fn) fn(); } await p.settle(); };
  p.release = async () => { for (const go of p.waiting.splice(0)) go(); await p.settle(); };
  return p;
}

// a window that keeps its listeners, and a tab's own storage
function windowOf(more = {}) {
  const w = { listeners: {}, innerWidth: 1280, innerHeight: 800, scrollY: 0, addEventListener(kind, fn) { (this.listeners[kind] = this.listeners[kind] || []).push(fn); }, fire(kind, ev = {}) { (this.listeners[kind] || []).forEach((fn) => fn(ev)); }, ...more };
  return w;
}
function storage() {
  const kept = {};
  return { kept, getItem: (k) => (k in kept ? kept[k] : null), setItem(k, v) { kept[k] = String(v); }, removeItem(k) { delete kept[k]; } };
}

const SHELL = '../src/apps/common/shell.js', INBOX = '../src/apps/inbox/app.js';
const STYLE = readFileSync(here('../src/apps/common/style.css'), 'utf8');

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

// ---- "Needs you" on harness's pages: what it keeps, what an answer does, what it says ----

const approval = (id, extra = {}) => ({ id, kind: 'approval', by: 'owner', status: 'open', title: 'Run it? ' + id, body: 'Run it? ' + id + '\nAll of it.', choices: [{ key: 'once', label: 'Allow once' }, { key: 'deny', label: 'Deny' }], text: 'none', ...extra });
// how harness says an item closed, in its list of those closed last
const ended = (it, said = 'Answered elsewhere.') => ({ id: it.id, created: it.created, said });
// the list with `items`, and its boxes' parts
async function bar(items, answer, fresh = false, { state: first = {}, ...more } = {}) {
  const state = { items, conversations: [], ...first };
  // (all of the list is in view, but for what a check puts somewhere else)
  const p = page(SHELL, false, (url, opts) => (opts.method === 'POST' ? answer(JSON.parse(opts.body)) : { items: state.items, closed: state.closed || [], utc_offset: 60, conversations: state.conversations, ...('live' in state ? { live: state.live } : {}), ...('alerts' in state ? { alerts: state.alerts } : {}), ...('theme' in state ? { theme: state.theme } : {}) }), '', { window: windowOf({ innerWidth: 390 }), ...more });
  p.document.place = { top: 0, bottom: 44, left: 0, right: 0 };
  p.el('bar').getBoundingClientRect = () => ({ top: 0, bottom: 800, left: 0, right: 0 });
  await p.settle();
  // past the half second after the first drawing, in which no press is taken (`fresh`: still in it)
  if (!fresh) p.later(600);
  p.state = state;
  p.rows = () => p.el('bar').querySelector('.list').children;
  p.parts = (row) => ({ buttons: row.querySelector('.choices') ? row.querySelector('.choices').querySelectorAll('button') : [], input: row.querySelector('input'), note: row.querySelector('.note'), text: row.querySelector('.text'), more: row.querySelectorAll('.link').find((x) => !x.classList.contains('away')) || null, away: row.querySelector('.away'), meta: row.querySelector('.meta'), title: row.querySelector('.title') });
  p.toggle = () => p.el('header').querySelector('.needs');
  // the list opened and closed again: its items' texts were in view
  p.seen = () => { const on = p.document.activeElement; p.toggle().click(); p.toggle().click(); p.document.activeElement = on; p.later(600); };
  if (!fresh) p.seen();
  p.off = (b) => b.getAttribute('aria-disabled') === 'true';
  p.poll = async () => { p.tick(); await p.settle(); };
  return p;
}

await check('shell.js: the list is closed until its control is pressed; the control says how many are open, and Escape closes it', async () => {
  const p = await bar([approval(11), approval(12, { urgent: true })], () => ({ took: 'taken', said: '' }));
  const t = p.toggle();
  eq(p.el('bar').hidden, true, 'closed at first:');
  eq(t.getAttribute('aria-expanded'), 'false', 'aria-expanded:');
  eq(t.textContent, 'UrgentNeeds you2', 'the control reads:');
  eq(t.querySelector('.urg').hidden, false, '"Urgent" in words:');
  eq(t.getAttribute('aria-label'), 'Urgent Needs you: 2 open items, 1 urgent', 'its name, which starts with the words on it:');
  eq(p.rows().length, 2, 'the boxes are kept while it is closed:');
  // a new item never opens it
  p.state.items = [...p.state.items, approval(13)];
  await p.poll();
  eq(p.el('bar').hidden, true, 'still closed after a new item:');
  eq(t.querySelector('.count').textContent, '3', 'the count:');
  t.click();
  eq(p.el('bar').hidden, false, 'open after a press:');
  eq(t.getAttribute('aria-expanded'), 'true', 'aria-expanded:');
  // just opened: its answers take no press for half a second
  p.parts(p.rows()[0]).buttons[0].click();
  eq(p.posted.length, 0, 'POSTs right after it opened:');
  eq(p.el('bar').classList.contains('settling'), true, 'the list shows the hold:');
  p.parts(p.rows()[0]).buttons[0].focus();
  (p.listeners.keydown || []).forEach((fn) => fn({ key: 'Escape', target: p.document.activeElement }));
  eq(p.el('bar').hidden, true, 'closed by Escape:');
  eq(p.document.activeElement === t, true, 'the focus goes back to the control:');
  // nothing open: the control stays, without a count, and the list says so
  p.state.items = [];
  await p.poll();
  eq(t.querySelector('.count').textContent, '', 'no count:');
  eq(t.querySelector('.urg').hidden, true, 'no "Urgent":');
  eq(t.getAttribute('aria-label'), 'Needs you: no open items', 'its name:');
  eq(p.el('bar').querySelector('.empty').hidden, false, '"Nothing needs you." shows:');
  eq(p.el('bar').querySelector('.empty').textContent, 'Nothing needs you.', 'the line:');
});

await check('shell.js: urgent items come first, then the oldest; a new one is put in at its place and the others keep their boxes', async () => {
  const p = await bar([approval(11), approval(12), approval(9, { urgent: true })], () => ({ took: 'taken', said: '' }));
  const ids = () => p.rows().map((r) => p.parts(r).title.textContent);
  eq(ids().join(' | '), 'Run it? 9 | Run it? 11 | Run it? 12', 'order:');
  const [u, a, b] = p.rows();
  p.state.items = [approval(11), approval(12), approval(9, { urgent: true }), approval(13, { urgent: true }), approval(10)];
  await p.poll();
  eq(ids().join(' | '), 'Run it? 9 | Run it? 13 | Run it? 10 | Run it? 11 | Run it? 12', 'order after two more:');
  eq(p.rows()[0] === u && p.rows()[3] === a && p.rows()[4] === b, true, 'the boxes that were there are the same elements:');
  eq(p.parts(p.rows()[1]).meta.textContent, 'Urgent · Approval · started by you', 'an urgent one says so in words:');
});

await check('shell.js: an item that is as it was keeps its box, with what was typed in it', async () => {
  const p = await bar([approval(11, { text: 'reason' }), approval(12)], () => ({ took: 'taken', said: '' }));
  eq(p.rows().length, 2, 'rows:');
  p.toggle().click();
  const first = p.rows()[0], parts = p.parts(first);
  parts.input.value = 'wait for the corrected invoice';
  parts.input.focus();
  p.state.items = [...p.state.items, approval(13)];
  await p.poll();
  await p.poll();
  eq(p.rows().length, 3, 'rows after a third item:');
  eq(p.rows()[0] === first, true, 'the first box is the same element:');
  eq(parts.input.value, 'wait for the corrected invoice', 'the field:');
  eq(p.document.activeElement === parts.input, true, 'the focus is still in the field:');
  // the item itself changes: a new box in its place, with what was in the old one
  p.state.items = [approval(11, { text: 'reason', count: 2 }), approval(12), approval(13)];
  await p.poll();
  const again = p.parts(p.rows()[0]);
  eq(p.rows()[0] === first, false, 'a changed item gets a new box:');
  eq(again.input.value, 'wait for the corrected invoice', 'the new box\'s field:');
  eq(p.document.activeElement === again.input, true, 'the focus in the new box\'s field:');
});

// The list as it is drawn: 600 px of it in view, each box's title, text,
// answers and line at the place it is given (from the list's top).
function drawnAt(p, places) {
  const list = p.el('bar');
  Object.assign(list, { clientHeight: 600, scrollHeight: 5000 });
  list.getBoundingClientRect = () => ({ top: 0, bottom: 600, left: 0, right: 0 });
  places.forEach(([title, text, row], i) => {
    const box = p.rows()[i], put = (e, [top, bottom]) => { e.getBoundingClientRect = () => ({ top: top - list.scrollTop, bottom: bottom - list.scrollTop, left: 0, right: 0 }); };
    put(box.querySelector('.title'), title);
    box.querySelectorAll('.text').forEach((t, j) => put(t.children[0], text[j]));
    const choices = box.querySelector('.choices');
    [choices, ...choices.querySelectorAll('button')].forEach((e) => put(e, row));
  });
  p.scroll = (to) => { list.scrollTop = to; list.fire('scroll'); };
}

await check('shell.js: a text is read by what the reader scrolls over, not by what the page goes over to bring an answer into view', async () => {
  const long = (id) => approval(id, { body: Array.from({ length: 100 }, (_, i) => 'Line ' + (i + 1) + ' of it.').join('\n') });
  const p = await bar([long(21)], () => ({ took: 'open', said: 'Not now.' }), true);
  drawnAt(p, [[[0, 20], [[20, 2020]], [2040, 2070]]]);
  p.toggle().click();
  p.later(600);
  const [a] = p.rows(), list = p.el('bar'), once = p.parts(a).buttons[0], all = a.querySelector('.all');
  const off = () => p.off(once);
  eq(off(), true, 'its first 27 lines in view:');
  // a press on the answer where it is, out of view: the page brings it there
  once.scrollIntoView = () => { list.scrollTop = 1500; };
  once.click();
  p.scroll(1500);
  p.later(600);
  eq(off() + ' ' + p.posted.length, 'true 0', 'its first and its last line were in view, those between them weren\'t:');
  once.click();
  eq(p.posted.length + ' ' + p.parts(a).note.textContent, "0 Its text isn't in view.", 'a press on it in view:');
  eq(all.hidden, false, '"Show all" is there:');
  // to the first line left out, and by the reader's own strokes over the rest
  all.click();
  eq(list.scrollTop, 548, '"Show all" goes to line 28:');
  p.scroll(list.scrollTop);
  eq(off(), true, 'the lines after it too:');
  p.scroll(1000);
  p.scroll(1500);
  eq(off() + ' ' + all.hidden, 'false true', 'and the rest:');
  p.later(600);
  once.click();
  await p.settle();
  eq(p.posted.length, 1, 'POSTs:');
});

await check('shell.js: at the foot of the list an answer looks ready where a press on it is taken, and only there; the letters under the fade aren\'t read', async () => {
  // the list is 600 px high and fades over its last 40: of an answer 44 px high, half is in sight down to 22 px over the middle of the fade
  const at = async (top) => {
    const p = await bar([approval(31), approval(32)], () => ({ took: 'open', said: 'Not now.' }), true);
    drawnAt(p, [[[0, 20], [[20, 1000]], [1040, 1084]], [[1500, 1520], [[1520, 1540]], [1560, 1604]]]);
    p.toggle().click();
    p.later(600);
    for (const y of [200, 400, 500, 560]) p.scroll(y);
    p.later(600);
    const [once, deny] = p.parts(p.rows()[0]).buttons;
    p.scroll(1040 - top);
    p.later(600);
    const look = [once, deny].map((x) => (p.off(x) ? 'off' : x.classList.contains('far') ? 'far' : 'ready')).join(' ');
    p.document.scrolled = [];
    once.click();
    await p.settle();
    return look + ', ' + (p.posted.length ? 'sent' : p.parts(p.rows()[0]).note.textContent + (p.document.scrolled[0] === once ? ' Brought into view.' : ''));
  };
  for (const top of [400, 516, 536, 556, 558]) eq(await at(top), 'ready ready, sent', 'its head at ' + top + ' of 600:');
  for (const top of [559, 570, 590]) eq(await at(top), "far ready, The answer wasn't in view. Brought into view.", 'its head at ' + top + ' of 600:');
  // one that is on its way is no more to be pressed, wherever it stands; nor is anything in a closed list
  {
    const p = await bar([approval(31), approval(32)], () => ({ took: 'open', said: 'Not now.' }), true);
    drawnAt(p, [[[0, 20], [[20, 1000]], [1040, 1084]], [[1500, 1520], [[1520, 1540]], [1560, 1604]]]);
    p.toggle().click();
    p.later(600);
    for (const y of [200, 400, 500, 640]) p.scroll(y);
    p.later(600);
    const once = p.parts(p.rows()[0]).buttons[0], look = () => (once.classList.contains('far') ? 'far' : 'not');
    p.scroll(450);
    eq(look(), 'far', 'at the foot:');
    p.scroll(640);
    p.held = true;
    once.click();
    eq(p.posted.length, 1, 'sent:');
    p.scroll(450);
    eq(look(), 'not', 'at the foot, while it is on its way:');
    p.held = false;
    await p.release();
    p.later(600);
    p.scroll(640);
    p.scroll(450);
    eq(look(), 'far', 'taken back, it is again:');
    p.toggle().click();
    p.scroll(450);
    eq(look(), 'not', 'in the closed list:');
  }
  // the last line of its text: under the fade, wherever in it, it isn't read
  const read = async (y) => {
    const p = await bar([approval(33), approval(34)], () => ({ took: 'open', said: 'Not now.' }), true);
    drawnAt(p, [[[0, 20], [[20, 1000]], [1010, 1054]], [[1500, 1520], [[1520, 1540]], [1560, 1604]]]);
    p.toggle().click();
    p.later(600);
    for (const v of [100, 200, 300, y]) p.scroll(v);
    p.later(600);
    return p.off(p.parts(p.rows()[0]).buttons[0]) ? 'not read' : 'read';
  };
  eq([await read(405), await read(425), await read(436), await read(441)].join(', '), 'not read, not read, not read, read', 'its last line 5, 25, 36 and 41 px over the foot:');
});

await check('shell.js: what allows something is taken once the first and the last line of each text were in view, and while it is in view itself', async () => {
  const items = () => [approval(11, { draft: 'Dear Mr Nowak,\nno.' }), approval(12, { choices: [...approval(12).choices, { key: 'cancel', label: 'Cancel it' }] })];
  const p = await bar(items(), () => ({ took: 'open', said: 'Not now.' }), true);
  const places = [[[0, 20], [[20, 1020], [1040, 1340]], [1400, 1430]], [[1500, 1520], [[1520, 3520]], [3600, 3630]]];
  drawnAt(p, places);
  p.toggle().click();
  p.later(600);
  const [a, b] = p.rows();
  const as = (row) => p.parts(row).buttons.map((x) => (p.off(x) ? 'off' : 'on') + (x.getAttribute('title') ? ' ' + x.getAttribute('title') : '')).join(', ');
  const UNREAD = "off Its text isn't in view";
  eq(as(a), UNREAD + ', on', 'its text not read, "Allow once" and "Deny":');
  eq(a.querySelectorAll('.text').some((x) => x.classList.contains('all') || x.classList.contains('more')), false, 'a fold:');
  const all = (row) => row.querySelector('.all');
  eq(all(a).textContent + ' ' + all(a).hidden, 'Show all true', 'no "Show all" while none of its answers is in view:');
  // a key or a script presses it where it is, out of view
  p.document.scrolled = [];
  p.parts(a).buttons[0].click();
  eq(p.posted.length + ' ' + p.parts(a).note.textContent, "0 Its text isn't in view.", 'a press on it:');
  eq(p.document.scrolled[0] === p.parts(a).buttons[0], true, 'it is brought into view:');
  // on to the end of the draft: read, and held as a new row is
  p.scroll(900);
  eq(as(a), 'on, on', 'the last line of the draft in view, and the first one of it (the body\'s last too):');
  eq(p.parts(a).note.textContent, '', 'the sentence is gone:');
  p.later(450);
  p.parts(a).buttons[0].click();
  eq(p.posted.length, 0, 'POSTs in the half second after it was read:');
  p.later(100);
  p.parts(a).buttons[0].click();
  await p.settle();
  eq(p.posted.length, 1, 'and then:');
  // the end of the other one, jumped to: "Show all" is there, to its first line and then it is read
  p.scroll(3100);
  eq(as(b), UNREAD + ', on, on', 'jumped over its first line, "Allow once", "Deny" and "Cancel it":');
  eq(all(b).hidden, false, '"Show all" is there:');
  p.later(600);
  all(b).click();
  eq(p.el('bar').scrollTop, 1488, 'it goes to the first line not read:');
  p.scroll(p.el('bar').scrollTop);
  eq(as(b) + ' ' + all(b).hidden, 'on, on, on true', 'read, and "Show all" is gone:');
  // read, but out of view: nothing is sent, it is brought there, and held
  p.later(600);
  p.document.scrolled = [];
  p.parts(b).buttons[0].click();
  eq(p.posted.length + ' ' + p.parts(b).note.textContent, '1 The answer wasn\'t in view.', 'a press on an answer out of view:');
  eq(p.document.scrolled[0] === p.parts(b).buttons[0], true, 'it is brought into view:');
  p.scroll(3100);
  p.later(450);
  p.parts(b).buttons[0].click();
  eq(p.posted.length, 1, 'POSTs in the half second after that:');
  p.later(100);
  p.parts(b).buttons[0].click();
  await p.settle();
  eq(p.posted.length, 2, 'and then:');
  // the same texts drawn again stay read; another draft is to be read anew
  p.scroll(0);
  const again = items();
  again[0].count = 2;
  p.state.items = again;
  await p.poll();
  eq(p.rows()[0] === a, false, 'a changed item has a new box:');
  eq(as(p.rows()[0]), 'on, on', 'its texts as they were:');
  again[0].draft = 'Dear Mr Nowak,\nyes.';
  p.state.items = again.map((x) => ({ ...x }));
  // (drawn where the old ones were: out of view)
  p.document.place = { top: 900, bottom: 944, left: 0, right: 0 };
  await p.poll();
  eq(as(p.rows()[0]), UNREAD + ', on', 'another draft:');
  // "Deny" was live all the time
  p.later(600);
  p.parts(p.rows()[0]).buttons[1].click();
  eq(p.posted[2].key, 'deny', '"Deny" answers unread:');
});

await check('shell.js: a page out of view reads nothing, a closed list neither; a held key presses once, one with Command nothing', async () => {
  const p = await bar([approval(11)], () => ({ took: 'taken', said: '' }), true);
  const off = () => p.off(p.parts(p.rows()[0]).buttons[0]);
  eq(off(), true, 'the list closed:');
  p.hidden = true;
  p.toggle().click();
  eq(off(), true, 'the page out of view:');
  p.show(true);
  eq(off(), false, 'both in view:');
  const stopped = (ev, kind = 'keydown') => { let n = 0; p.el('bar').fire(kind, { ...ev, preventDefault() { n += 1; }, stopPropagation() { n += 1; } }); return n; };
  eq([stopped({ key: 'Enter', repeat: true }), stopped({ key: 'Enter', repeat: false }), stopped({ key: 'a', repeat: true })].join(' '), '2 0 0', 'Enter held, Enter, a letter held:');
  const [target] = p.parts(p.rows()[0]).buttons, input = p.document.createElement('input');
  eq([{ target }, { target, repeat: true }, { target, metaKey: true }, { target: input, repeat: true }].map((ev) => stopped({ key: ' ', ...ev })).join(' '), '0 2 2 0', 'Space on an answer, held, with Command, held in the field:');
  eq(stopped({ key: ' ', target }, 'keyup'), 1, 'its end alone:');
});

// The floating window (desk/float.js) with one item, laid out by hand: lines
// of `cols` letters, 20 px each; the title, the text and the draft stand one
// under the other in a box `high` px tall that scrolls. `own`: the texts that
// scroll in themselves, by name, and how tall they are.
async function floating(it, { cols = 20, high = 200, own = {} } = {}) {
  const at = { cols, high }, state = { seq: 1, items: [it], conversations: [], settings: {}, personality: {} };
  let part = null;
  const nameOf = (e) => (e.dataset && e.dataset.k) || '';
  // which line of `words` the letter `i` stands on: a line ends at its break, or with its `cols`th letter
  const lineOf = (words, i) => words.slice(0, i).split('\n').reduce((n, l, j, all) => n + (j < all.length - 1 ? Math.max(1, Math.ceil(l.length / at.cols)) : Math.floor(l.length / at.cols)), 0);
  const tall = (e) => (e === part ? part.children.reduce((n, k) => n + k.offsetHeight, 0) : ['title', 'body', 'draft'].includes(nameOf(e)) ? 20 * (lineOf(e.textContent, e.textContent.length - 1) + 1) : e.id === 'need' ? 800 : 0);
  const shown = (e) => (e === part ? Math.min(at.high, tall(e)) : Math.min(own[nameOf(e)] || Infinity, tall(e)));
  const top = (e) => (e.parentNode === part && part ? part.children.slice(0, part.children.indexOf(e)).reduce((n, k) => n + k.offsetHeight, 0) - part.scrollTop : 0);
  const box = (y, height) => ({ top: y, bottom: y + height, left: 0, right: 200, width: 200, height });
  const more = (e) => {
    const find = e.querySelectorAll, append = e.append;
    Object.defineProperties(e, {
      offsetHeight: { get: () => shown(e) }, clientHeight: { get: () => shown(e) }, scrollHeight: { get: () => tall(e) },
      tabIndex: { get: () => Number(e.attrs.tabindex ?? -1), set: (v) => e.setAttribute('tabindex', v) },
    });
    return Object.assign(e, {
      dataset: {}, clientTop: 0, offsetTop: 0, isConnected: true,
      hasAttribute: (k) => k in e.attrs,
      append: (...kids) => append.apply(e, kids.filter((k) => k !== '').map((k) => (typeof k === 'string' ? p.document.createTextNode(k) : k))),
      getBoundingClientRect: () => box(top(e), shown(e) || 20),
      // ".a b", "[data-k=…] b", ".a ~ .b" (the page asks for that only where nothing else is a ".b")
      querySelectorAll(sel) {
        let of = [e];
        for (const one of sel.replace(/^.* ~ /, '').split(' ')) {
          const k = /^\[data-k="(.*)"\]$/.exec(one), all = (x) => x.children.flatMap((c) => [c, ...all(c)]);
          of = of.flatMap((x) => (k ? all(x).filter((c) => nameOf(c) === k[1]) : find.call(x, one)));
        }
        return of;
      },
    });
  };
  const win = windowOf(), listeners = {};
  let p;
  const ready = (q) => {
    p = q;
    const { createElement, getElementById } = p.document, known = new Set();
    p.document.createElement = (tag) => more(createElement(tag));
    p.document.getElementById = (id) => { const e = getElementById(id); if (!known.has(id)) { known.add(id); more(e).id = id; } return e; };
    p.document.querySelector = (sel) => p.document.getElementById(sel);
    more(p.document.body).getBoundingClientRect = () => box(0, 300);
    p.document.documentElement.dataset = {};
    Object.defineProperty(p.document, 'visibilityState', { get: () => (p.hidden ? 'hidden' : 'visible') });
    // (a text's nodes know how many letters stand before them in it)
    const { createTreeWalker } = p.document;
    p.document.createTreeWalker = (e) => { const w = createTreeWalker(e), next = w.nextNode; let n = 0; w.nextNode = function () { const t = next.call(this); if (t) { Object.assign(t, { in: e, before: n }); n += t.data.length; } return t; }; return w; };
    p.document.createRange = () => ({
      setStart(t, i) { this.t = t; this.i = i; },
      setEnd() {},
      // (a line's break itself takes no room)
      getBoundingClientRect() { const { t, i } = this; return box(top(t.in) + 20 * lineOf(t.in.textContent, t.before + i) - t.in.scrollTop, t.data[i] === '\n' ? 0 : 20); },
    });
  };
  const code = readFileSync(here('../src/desk/float.js'), 'utf8').replace(/^import .*$/m, '');
  page('../src/desk/float.js', false, (url) => (/\/state$/.test(url) ? state : /\/answer$/.test(url) ? { took: 'open', said: 'Not now.' } : { status: 200, never: true, body: {} }), '', {
    code, ready, window: win, innerWidth: 200, innerHeight: 800, NodeFilter: { SHOW_TEXT: 4 }, TextEncoder,
    performance: { now: () => Date.now() + p.ahead }, addEventListener(kind, fn) { (listeners[kind] = listeners[kind] || []).push(fn); },
  });
  await p.settle();
  part = p.el('need').querySelector('.scroll');
  // (what stood here before the box was known had no room)
  p.el('need').fire('scroll');
  p.part = part;
  p.text = (k) => p.el('need').querySelectorAll('[data-k="' + k + '"]')[0];
  p.end = () => tall(part) - at.high;
  // the owner's scroll, in one go; of one of the texts in itself
  p.roll = (to, e = part) => { e.scrollTop = to; e.fire('scroll'); };
  // another width: the lines break elsewhere, and the browser puts the box somewhere
  p.wide = (n, to) => { at.cols = n; part.scrollTop = to; win.fire('resize'); };
  const once = () => p.el('need').querySelectorAll('.allows')[0];
  // what a press on "Allow once" comes to, half a second later
  p.allow = async () => { p.later(600); const n = p.posted.length; once().fire('click', { type: 'click' }); await p.settle(); return p.posted.length > n ? 'sent' : p.el('need').querySelector('.choices ~ .said').textContent; };
  return p;
}

const UNSEEN = "Its text isn't in view.";
const numbered = (n, w) => Array.from({ length: n }, (_, i) => w + ' ' + (i + 1) + ' of ' + n + '.').join('\n');

await check('float.js: what another width of the window brought into view is not what was read', async () => {
  const p = await floating(approval(11, { title: 'Run it?', body: Array.from({ length: 200 }, (_, i) => 'word' + (i + 1)).join(' ') }));
  eq(await p.allow(), UNSEEN, 'its first lines in view:');
  p.roll(400);
  // half as many lines: the same place of the box is further down in the text
  p.wide(40, 400);
  p.roll(p.end());
  eq(await p.allow(), UNSEEN, 'the first and the last line in view, some between them never:');
  p.roll(300);
  p.roll(0);
  eq(await p.allow(), 'sent', 'and the owner scrolled back over them:');
});

await check('float.js: read is what the owner scrolled over between the first line in view and the last', async () => {
  const p = await floating(approval(12, { title: 'Run it?', body: numbered(60, 'Line') }));
  eq(await p.allow(), UNSEEN, 'its first lines in view:');
  p.roll(p.end());
  eq(await p.allow(), 'sent', 'to its end in one go:');
});

await check('float.js: a text carried past in one go was not read, nor one whose first or last line was', async () => {
  const both = approval(13, { title: 'Send it?', body: numbered(12, 'Text'), draft: numbered(12, 'Draft') });
  // the title and nine lines of the text; then the end of the draft: the text's last lines and the draft's first went by
  let p = await floating(both);
  p.roll(p.end());
  eq(await p.allow(), UNSEEN, 'from the top to the end of the draft in one go:');
  p.roll(140);
  eq(await p.allow(), 'sent', 'and back to where the two meet:');
  // a low box: the title alone, then the end of the draft: the text was never in view
  p = await floating({ ...both, title: 'Send it to them all?' }, { high: 40, cols: 10 });
  p.roll(p.end());
  p.roll(0);
  eq(await p.allow(), UNSEEN, 'down and up again, a text wholly past each time:');
  for (let y = 0; y <= p.end(); y += 20) p.roll(y);
  eq(await p.allow(), 'sent', 'line by line:');
});

await check('float.js: every text can become read, however it stands', async () => {
  const last = async (it, how, go) => { const p = await floating(approval(14, { title: 'Run it?', ...it }), how); const was = await p.allow(); await go(p); return was + ' ' + (await p.allow()); };
  const step = (e) => (p) => { const x = e ? p.text(e) : p.part; for (let y = 0; y <= x.scrollHeight; y += 20) p.roll(Math.min(y, x.scrollHeight - x.clientHeight), x); };
  eq(await last({ body: numbered(30, 'Line') }, { high: 400, own: { body: 160 } }, step('body')), UNSEEN + ' sent', 'one that scrolls in itself:');
  eq(await last({ body: numbered(30, 'Line') }, { high: 400, own: { body: 160 } }, (p) => p.roll(440, p.text('body'))), UNSEEN + ' sent', 'the same, to its end in one go:');
  eq(await last({ body: numbered(30, 'Line') }, { high: 60 }, step()), UNSEEN + ' sent', 'one taller than the box:');
  eq(await last({ body: numbered(3, 'Line') }, { high: 40 }, step()), UNSEEN + ' sent', 'in a box of two lines, the lower one faded:');
  eq(await last({ body: 'x', draft: 'y' }, { high: 40 }, step()), UNSEEN + ' sent', 'of one letter:');
  eq(await last({ body: '\u200b\n\u2800' }, { high: 40 }, step()), UNSEEN + ' sent', 'with no letter:');
  eq(await last({ body: '\n\n  x\n\n' }, { high: 40 }, step()), UNSEEN + ' sent', 'with blank lines round it:');
});

await check('shell.js: an item says what it is in words, its text once, its field has a label, no choice stands out', async () => {
  const p = await bar([approval(11, { text: 'reason', by: 'schedule:month-end', conversation: 'work', draft: 'Dear Mr Nowak,' }), approval(12, { conversation: 'main', body: 'Run it? 12' })], () => ({ took: 'taken', said: '' }));
  p.state.conversations = [{ name: 'work', title: 'Work' }, { name: 'main', title: 'Main' }];
  await p.poll();
  const parts = p.parts(p.rows()[0]);
  eq(parts.meta.textContent, 'Approval · started by the schedule “month-end” · in Work', 'what it is:');
  eq(parts.title.textContent, 'Run it? 11', 'title:');
  eq(parts.text.querySelector('.body').textContent, 'All of it.', 'the text does not repeat the title:');
  const texts = p.rows()[0].querySelectorAll('.text');
  eq(texts.length, 2, 'the text and the draft fold each on its own:');
  eq(texts[1].querySelector('.draft').textContent, 'Dear Mr Nowak,', 'the draft is in the box:');
  eq(parts.input.getAttribute('aria-label'), 'Deny, and say why', 'label:');
  eq(parts.buttons.some((b) => b.classList.contains('first')), false, 'one of its choices stands out:');
  const plain = p.parts(p.rows()[1]);
  eq(plain.meta.textContent, 'Approval · started by you', 'main is not said:');
  eq(plain.text, null, 'a body that is the title is not said twice:');
});

// the codes marked in an element, in order
const marks = (e) => e.querySelectorAll('.spelled').map((c) => c.textContent).join(' ');

await check("shell.js: a code in an item's words is marked, typed or not; a name and harness's reasons are spelled out; read whole, the words are the same", async () => {
  const words = { title: 'Pay \\u{202E}001?', body: 'Pay \\u{202E}001?\n\n\nIt says \\x{FF}<b>\\u{E0041}</b>, \\u{} and u{41}.', draft: 'Dear\\u{200B} Anna', choices: [{ key: 'y', label: 'Pay\\u{202E}' }, { key: 'n', label: 'No' }] };
  const p = await bar([approval(11, { ...words, by: 'trigger:se\u202ensor', conversation: 'wo' })], () => ({ took: 'refused', said: 'Not for \u202eanna.' }));
  p.state.conversations = [{ name: 'wo', title: 'Wo\u200brk' }];
  await p.poll();
  p.later(600);
  const row = p.rows()[0], parts = p.parts(row);
  eq(parts.title.textContent + ' = ' + marks(parts.title), 'Pay \\u{202E}001? = \\u{202E}', 'title:');
  // (the title's own line goes, and the blank lines after it)
  const body = parts.text.querySelector('.body');
  eq(body.textContent + ' = ' + marks(body), 'It says \\x{FF}<b>\\u{E0041}</b>, \\u{} and u{41}. = \\x{FF} \\u{E0041}', 'text:');
  const draft = row.querySelector('.draft');
  eq(draft.textContent + ' = ' + marks(draft), 'Dear\\u{200B} Anna = \\u{200B}', 'draft:');
  eq(parts.buttons.map((b) => b.textContent + '=' + marks(b)).join(' | '), 'Pay\\u{202E}=\\u{202E} | No=', 'answers:');
  eq(parts.meta.textContent.replace(/\u00a0/g, ' ') + ' = ' + marks(parts.meta), 'Approval · started by the trigger “se\\u{202E}nsor” · in Wo\\u{200B}rk = \\u{202E} \\u{200B}', 'what it is:');
  parts.buttons[0].click();
  await p.settle();
  eq(parts.note.textContent + ' = ' + marks(parts.note), 'Not for \\u{202E}anna. = \\u{202E}', 'a refusal:');
});

await check('shell.js: a private item is titled by its size, as the Inbox titles it', async () => {
  const p = await bar([approval(11, { title: { bytes: 412, hmac: 'aa' }, body: { bytes: 412, hmac: 'aa' }, draft: { bytes: 96, hmac: 'bb' } }), approval(12, { title: '', body: '' })], () => ({ took: 'taken', said: '' }));
  const parts = p.parts(p.rows()[0]);
  eq(parts.title.textContent, 'Private, 412 bytes', 'title:');
  eq(parts.text.querySelector('.body'), null, 'its text, the same private words, is not said twice:');
  eq(parts.text.querySelector('.draft').textContent, 'Private, 96 bytes', 'a private draft is said by its size:');
  eq(p.parts(p.rows()[1]).title.textContent, 'Approval', 'an item with no title is titled by its kind:');
});

await check('shell.js: while an answer is on its way the pressed button stays lit and the others go off; a second press sends nothing', async () => {
  const p = await bar([approval(11), approval(12)], () => ({ took: 'taken', said: '' }));
  p.toggle().click();
  p.later(600);
  const [a, b] = p.rows();
  p.held = true;
  p.parts(a).buttons[0].focus();
  p.parts(a).buttons[0].click();
  eq(p.posted.length, 1, 'POSTs:');
  eq(p.parts(a).buttons.every((x) => p.off(x)), true, 'the item\'s buttons off:');
  eq(p.parts(a).buttons.some((x) => x.disabled), false, 'by aria-disabled, so the focus can stay:');
  eq(p.document.activeElement === p.parts(a).buttons[0], true, 'the focus stays on the pressed button:');
  eq(p.parts(a).buttons[0].classList.contains('pressed'), true, 'the pressed one is marked:');
  eq(p.parts(a).buttons[1].classList.contains('pressed'), false, 'the other is not:');
  eq(p.parts(b).buttons.some((x) => p.off(x)), false, 'the other item\'s buttons on:');
  p.parts(a).buttons[0].click();
  p.parts(a).buttons[1].click();
  eq(p.posted.length, 1, 'POSTs after two more presses:');
  // harness's list no longer has it: its box stays until the answer is back
  p.state.items = [approval(12)];
  await p.poll();
  eq(p.rows().length, 2, 'rows while the answer is out:');
  await p.release();
  eq(p.parts(a).note.textContent, 'Answered: Allow once.', 'the box says:');
  eq(p.rows()[0] === a, true, 'the answered box is still there:');
  eq(p.parts(a).buttons.every((x) => p.off(x)), true, 'its buttons stay off:');
  await p.poll();
  eq(p.rows().length, 2, 'rows while the line is read:');
  await p.elapse();
  eq(p.rows().length, 1, 'rows after its time:');
  eq(p.rows()[0] === b, true, 'the other box is untouched:');
  eq(p.document.activeElement === b, true, 'the focus goes to the next item\'s box, not to a button:');
  // just moved up: a press in the half second after is not taken
  p.held = false;
  p.parts(b).buttons[0].click();
  eq(p.posted.length, 1, 'POSTs after a press on a box that just moved:');
  eq(p.el('bar').classList.contains('settling'), true, 'the list shows it:');
});

await check('shell.js: answers the window\'s new size moved are held, whatever the page is told before its "resize"', async () => {
  // (the list stands at the window's right)
  const at = async (way, wide = 1000) => {
    const win = windowOf({ innerWidth: 700 });
    const p = await bar([approval(11), approval(12)], () => ({ took: 'taken', said: '' }), false, { window: win });
    p.document.placeOf = () => ({ top: 0, bottom: 44, left: win.innerWidth - 300, right: win.innerWidth });
    p.el('bar').getBoundingClientRect = () => ({ top: 0, bottom: 800, left: win.innerWidth - 300, right: win.innerWidth });
    p.toggle().click();
    p.later(600);
    p.frame();
    const press = () => { p.parts(p.rows()[0]).buttons[0].click(); return p.posted.length; };
    const tell = (kind, ev) => (p.listeners[kind] || []).forEach((fn) => fn({ preventDefault() {}, stopPropagation() {}, target: p.parts(p.rows()[1]).buttons[1], ...ev }));
    // the window is wider, and no frame has shown it yet
    p.still = true;
    win.innerWidth = wide;
    await way({ p, win, tell });
    const said = [press()];
    // (the time before that frame doesn't count)
    p.later(3000);
    said.push(press());
    win.fire('resize');
    p.frame();
    p.later(400);
    said.push(press());
    p.later(200);
    said.push(press());
    return said.join(' ');
  };
  const ways = {
    'the Tab key': ({ tell }) => tell('keydown', { key: 'Tab' }),
    'a letter': ({ tell }) => tell('beforeinput', {}),
    'the focus': ({ tell }) => tell('focusin', {}),
    'the list, as it was': ({ p }) => p.poll(),
    'a new item in the list': ({ p }) => { p.state.items = [approval(11), approval(12), approval(13)]; return p.poll(); },
    'an item gone from the list': ({ p }) => { p.state.items = [approval(11)]; return p.poll(); },
    'a scroll': ({ p }) => { p.el('bar').scrollTop = 1; p.el('bar').fire('scroll'); },
    'the press itself': () => {},
    'its "resize"': ({ win }) => win.fire('resize'),
  };
  for (const [name, way] of Object.entries(ways)) eq(await at(way), '0 0 0 1', name + ', POSTs at once, before a frame, 400 ms and 600 ms after it:');
  // as wide as it was: nothing moved, nothing is held
  for (const name of ['the Tab key', 'a letter', 'the list, as it was', 'the press itself']) eq(await at(ways[name], 700), '1 1 1 1', name + ' at the same size:');
});

await check('shell.js: the room that kept an answer under the pointer goes with the pointer; only a focus that shows keeps it', async () => {
  for (const seen of [false, true]) {
    const p = await bar([approval(11), approval(12)], () => ({ took: 'taken', said: '' }));
    const list = p.el('bar').querySelector('.list');
    const [a, b] = p.rows();
    // each box 100 px, the first under the room above them
    const top = () => list.children.indexOf(b) * 100 + (parseFloat(list.style.marginTop) || 0);
    for (const e of [b, ...p.parts(b).buttons]) e.getBoundingClientRect = () => ({ top: top(), bottom: top() + 100, left: 0, right: 0 });
    p.document.keyboard = seen;
    p.parts(a).buttons[0].focus();
    p.parts(a).buttons[0].click();
    await p.settle();
    p.point(p.parts(b).buttons[1]);
    await p.elapse();
    eq(p.rows().length, 1, 'rows after its time:');
    eq(p.document.activeElement === b, true, 'the focus is on the next box:');
    eq(top(), 100, 'the answer under the pointer is where it was:');
    p.point(p.el('header'));
    await p.elapse();
    await p.elapse();
    eq(top(), seen ? 100 : 0, 'the pointer gone, the box is at (the focus ' + (seen ? 'shows' : 'does not show') + '):');
  }
});

await check('shell.js: an item closed under the pointer stays there when the one above it goes too', async () => {
  const p = await bar([approval(11), approval(12), approval(13)], () => ({ took: 'taken', said: '' }));
  const list = p.el('bar').querySelector('.list');
  const [, b, c] = p.rows();
  const top = () => list.children.indexOf(b) * 100 + (parseFloat(list.style.marginTop) || 0);
  for (const e of [b, ...p.parts(b).buttons]) e.getBoundingClientRect = () => ({ top: top(), bottom: top() + 100, left: 0, right: 0 });
  p.point(p.parts(b).buttons[1]);
  p.state.items = [approval(11), approval(13)];
  await p.poll();
  eq(b.classList.contains('gone'), true, 'it is closed and still there:');
  // where its answers were is its line now: the pointer is on the box
  p.point(b);
  p.state.items = [approval(13)];
  await p.poll();
  eq(p.rows().length, 2, 'rows after the one above went:');
  eq(top(), 100, 'it is where it was:');
  p.point(p.el('header'));
  await p.elapse();
  await p.elapse();
  eq(p.rows().length === 1 && p.rows()[0] === c, true, 'the pointer gone, only the open one is left:');
  eq(list.style.marginTop || '', '', 'the room above it:');
});

await check('shell.js: a slow answer says it is on its way, in the line that is always there', async () => {
  const p = await bar([approval(11)], () => ({ took: 'taken', said: '' }));
  const parts = p.parts(p.rows()[0]);
  eq(parts.note.textContent, '', 'the line is there, empty:');
  eq(parts.note.getAttribute('role'), 'status', 'its role:');
  p.held = true;
  parts.buttons[0].click();
  await p.elapse();
  eq(parts.note.textContent, 'Sending…', 'after a moment:');
  await p.release();
  eq(parts.note.textContent, 'Answered: Allow once.', 'then what came of it:');
});

await check('shell.js: no press is taken in the half second after an item is first drawn, added or made again', async () => {
  const p = await bar([approval(11)], () => ({ took: 'failed', said: 'It is still open.' }), true);
  // the first drawing: held, and not shown (nothing was there to aim at)
  p.parts(p.rows()[0]).buttons[0].click();
  eq(p.posted.length, 0, 'POSTs in the first half second:');
  eq(p.el('bar').classList.contains('settling'), false, 'the first drawing does not dim the list:');
  p.later(600);
  // a second item comes: held again, and the list shows it
  p.toggle().click();
  p.later(600);
  p.state.items = [approval(11), approval(12)];
  await p.poll();
  eq(p.rows().length, 2, 'rows:');
  p.parts(p.rows()[1]).buttons[0].click();
  p.parts(p.rows()[0]).buttons[0].click();
  eq(p.posted.length, 0, 'POSTs right after an item was added:');
  eq(p.el('bar').classList.contains('settling'), true, 'the list shows the hold:');
  // the hold's look ends with it, by the next frame where the timer is late
  p.later(400);
  p.frame();
  eq(p.el('bar').classList.contains('settling'), true, 'the hold is shown to its end:');
  p.later(200);
  p.frame();
  eq(p.el('bar').classList.contains('settling'), false, 'no timer came, and the list still shows the hold:');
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

await check('shell.js: a refusal\'s sentence stays in the box, the buttons work again and the focus stays where it was', async () => {
  const p = await bar([approval(11)], () => ({ took: 'failed', said: 'It is still open.' }));
  const row = p.rows()[0], parts = p.parts(row);
  parts.buttons[1].focus();
  parts.buttons[1].click();
  await p.settle();
  eq(parts.note.textContent, 'It is still open.', 'the box says:');
  eq(parts.note.className, 'note bad', 'as a refusal:');
  eq(parts.buttons.some((x) => p.off(x)), false, 'buttons on again:');
  eq(p.document.activeElement === parts.buttons[1], true, 'the focus is still on the pressed button:');
  await p.elapse();
  await p.poll();
  eq(p.rows()[0] === row, true, 'the box is still there:');
  eq(parts.note.textContent, 'It is still open.', 'and still says so:');
});

await check('shell.js: a refusal on an item that is closed stays until it is dismissed; then the focus goes to the next box', async () => {
  const p = await bar([approval(11), approval(12)], () => ({ took: 'closed', said: 'Already answered: allowed once, 14:03.' }));
  const [a, b] = p.rows();
  const answers = p.parts(a).buttons;
  answers[0].focus();
  answers[0].click();
  p.state.items = [approval(12)];
  await p.settle();
  eq(p.parts(a).note.textContent, 'Already answered: allowed once, 14:03.', 'the box says:');
  eq(a.classList.contains('gone'), true, 'it is marked as closed:');
  eq(a.querySelector('.choices'), null, 'its answers are put away:');
  eq(a.querySelector('.ended').textContent, 'Already answered: allowed once, 14:03.', 'in their place, what harness said:');
  eq(a.querySelectorAll('.note').length, 1, 'and the way to put it away where the line under them was:');
  const away = p.parts(a).away;
  eq(away.textContent, 'Dismiss', 'the way to put it away:');
  eq(p.document.activeElement === away, true, 'the focus is on it:');
  // a key still held down does not dismiss it unread
  away.click();
  eq(p.rows().length, 2, 'a press in its first half second is not taken:');
  // it stays, however long, and through every poll
  await p.elapse();
  await p.poll();
  await p.poll();
  eq(p.rows().length, 2, 'still there after its old six seconds and two polls:');
  eq(p.rows()[0] === a, true, 'the same box:');
  // a press already on its way to one of its answers does nothing now
  answers[1].click();
  eq(p.posted.length, 1, 'no second POST for a closed item:');
  p.later(600);
  away.click();
  eq(p.rows().length, 1, 'gone after Dismiss:');
  eq(p.rows()[0] === b, true, 'the other box is untouched:');
  eq(p.document.activeElement === b, true, 'the focus goes to the next item\'s box:');
  // the last one put away: the focus goes to the list, which says nothing is left
  p.answer = (url, opts) => (opts.method === 'POST' ? { took: 'unknown', said: 'There is no such item.' } : { items: [] });
  p.later(600);
  p.parts(b).buttons[0].focus();
  p.parts(b).buttons[0].click();
  await p.settle();
  p.later(600);
  p.parts(b).away.click();
  eq(p.rows().length, 0, 'no boxes left:');
  eq(p.document.activeElement === p.el('bar'), true, 'the focus is on the list:');
  eq(p.el('bar').querySelector('.empty').hidden, false, 'which says nothing needs you:');
});

await check('shell.js: the page moves the focus: unseen it scrolls nothing, with its ring it is brought into view and the answers that moved are held', async () => {
  for (const seen of [false, true]) {
    const p = await bar([approval(11), approval(12)], () => ({ took: 'closed', said: 'Already answered: allowed once, 14:03.' }));
    const [a, b] = p.rows();
    // (what is brought into view moves the second item's answers by 40 px)
    for (const e of [p.parts(b).note.previousElementSibling]) e.getBoundingClientRect = () => ({ top: 200 - 40 * p.document.scrolled.length, bottom: 244 - 40 * p.document.scrolled.length, left: 0, right: 0 });
    p.document.keyboard = seen;
    p.parts(a).buttons[0].focus({ preventScroll: true });
    p.parts(a).buttons[0].click();
    await p.settle();
    const away = p.parts(a).away;
    eq(p.document.activeElement === away, true, 'the focus is on "Dismiss":');
    eq(p.document.scrolled.length, seen ? 1 : 0, 'the page scrolled to it (the focus ' + (seen ? 'shows' : 'does not show') + '):');
    p.parts(b).buttons[0].click();
    eq(p.posted.length, seen ? 1 : 2, 'POSTs after a press on the other item:');
    p.later(600);
    p.parts(b).buttons[0].click();
    eq(p.posted.length, 2, 'and after half a second:');
  }
});

await check('shell.js: the second press of a double click answers no item but the one the first was on', async () => {
  const p = await bar([approval(11), approval(12)], () => ({ took: 'refused', said: '' }));
  const [a, b] = p.rows().map((r) => p.parts(r).buttons[0]);
  const press = (on, detail) => { p.later(20); p.listeners.mousedown.forEach((fn) => fn({ detail, target: on })); on.fire('click', { detail }); };
  press(a, 1);
  await p.settle();
  press(b, 2);
  press(b, 3);
  eq(p.posted.map((x) => x.id).join(' '), '11', 'answered:');
  press(b, 1);
  await p.settle();
  press(b, 2);
  await p.settle();
  eq(p.posted.map((x) => x.id).join(' '), '11 12 12', 'a first press on it, and its own second:');
  // first pressed where no item is
  p.listeners.mousedown.forEach((fn) => fn({ detail: 1, target: p.toggle() }));
  press(a, 2);
  eq(p.posted.length, 3, 'POSTs after a double click that began elsewhere:');
  // a key's click carries no count
  a.fire('click', { detail: 0 });
  eq(p.posted.length, 4, 'POSTs with the keyboard:');
});

await check('shell.js: a press the answers moved under is told so in its item\'s line, one begun after that is not', async () => {
  const p = await bar([approval(11)], () => ({ took: 'refused', said: '' }));
  const on = p.parts(p.rows()[0]).buttons[0];
  const press = async (between) => {
    p.listeners.pointerdown.forEach((fn) => fn({ type: 'pointerdown', button: 0, target: on }));
    p.later(20);
    await between();
    p.later(20);
    p.listeners.pointerup.forEach((fn) => fn({ type: 'pointerup', button: 0, target: on }));
    on.fire('click', { detail: 1 });
  };
  const more = async () => { p.state.items = [...p.state.items, approval(12 + p.state.items.length)]; await p.poll(); };
  p.toggle().click();
  p.later(600);
  await press(more);
  const line = () => p.rows()[0].querySelector('.note').textContent;
  eq(line() + ' ' + p.posted.length, 'The answers moved. Press again. 0', 'its line, POSTs:');
  p.later(600);
  await press(async () => {});
  await p.settle();
  eq(line() + ' ' + p.posted.length, 'It is still open. 1', 'pressed again:');
  await more();
  p.later(100);
  await press(async () => p.later(900));
  eq(line() + ' ' + p.posted.length, 'It is still open. 1', 'begun in the half second after a move:');
});

await check("shell.js: an answer harness refuses with an error says harness's own sentence", async () => {
  const p = await bar([approval(11)], () => ({ status: 500, body: { error: 'The disk is full' } }));
  const parts = p.parts(p.rows()[0]);
  parts.buttons[0].click();
  await p.settle();
  eq(parts.note.textContent, 'Not answered: The disk is full.', 'the box says:');
});

await check('shell.js: an answer that does not get through is said, what was typed stays and so does the focus', async () => {
  const p = await bar([approval(11, { text: 'answer', choices: [] })], () => { throw new Error('gone'); });
  const parts = p.parts(p.rows()[0]);
  parts.input.value = 'the blue one';
  parts.input.focus();
  parts.input.fire('keydown', { key: 'Enter' });
  eq(p.posted.length, 1, 'Enter sends:');
  eq(p.posted[0].text, 'the blue one', 'its text:');
  eq(parts.input.readOnly, true, 'the field is read-only meanwhile:');
  eq(parts.input.disabled, false, 'not disabled: the focus stays in it:');
  await p.settle();
  eq(parts.note.textContent, "The answer didn't reach harness.", 'the box says:');
  eq(parts.input.value, 'the blue one', 'the field keeps:');
  eq(parts.input.readOnly, false, 'the field is on again:');
  eq(p.document.activeElement === parts.input, true, 'the focus is still in the field:');
  // nothing typed: nothing sent, the focus in the field
  parts.input.value = '  ';
  parts.buttons[0].click();
  eq(p.posted.length, 1, 'an empty field sends nothing:');
  eq(p.document.activeElement === parts.input, true, 'the focus goes to the field:');
});

await check('shell.js: while the field holds text only "Send" answers; an empty field turns the others on again', async () => {
  const p = await bar([approval(11, { text: 'draft' })], () => ({ took: 'taken', said: '' }));
  const row = p.rows()[0], parts = p.parts(row);
  const [yes, no, send] = parts.buttons;
  eq(send.textContent, 'Send', 'the third button:');
  parts.input.value = 'My own words';
  parts.input.fire('input');
  eq(row.classList.contains('worded'), true, 'the box shows it:');
  eq(p.off(yes) && p.off(no), true, 'the other answers off:');
  eq(p.off(send), false, '"Send" on:');
  yes.click();
  no.click();
  eq(p.posted.length, 0, 'POSTs after a press on each of them:');
  eq(parts.note.textContent, 'Send your words, or clear the field to use the other answers.', 'the box says why:');
  parts.input.value = '';
  parts.input.fire('input');
  eq(p.off(yes) || p.off(no), false, 'the field cleared, they are on:');
  eq(parts.note.textContent, '', 'and the sentence is gone:');
  parts.input.value = 'My own words';
  parts.input.fire('input');
  send.click();
  eq(p.posted.length, 1, 'POSTs after "Send":');
  eq(p.posted[0].key, '', 'its key:');
  eq(p.posted[0].text, 'My own words', 'its text:');
});

await check('shell.js: a box with typed words, or the focus, stays when its item is closed elsewhere, until it is dismissed', async () => {
  const p = await bar([approval(11, { text: 'reason' }), approval(12, { expires: '2020-01-01T00:00:00Z' }), approval(13)], () => ({ took: 'taken', said: '' }));
  const [a, b] = p.rows();
  p.parts(a).input.value = 'wait for the invoice';
  p.parts(b).buttons[0].focus();
  p.state.closed = [ended(p.state.items[1], 'No answer in time; not allowed.'), ended(p.state.items[0])];
  p.state.items = [];
  await p.poll();
  eq(p.rows().length, 2, 'the box nobody is in goes, the two others stay:');
  eq(p.parts(a).input.value, 'wait for the invoice', 'the words:');
  eq(p.parts(a).input.readOnly, true, 'to read and copy:');
  eq(p.parts(a).buttons.every((x) => p.off(x)), true, 'its answers off:');
  eq(p.parts(a).note.textContent, 'Answered elsewhere.Dismiss', 'it says:');
  eq(p.parts(b).note.textContent, 'No answer in time; not allowed.Dismiss', 'and one past its time:');
  eq(p.document.activeElement === p.parts(b).buttons[0], true, 'the focus is where it was:');
  eq(p.toggle().querySelector('.count').textContent, '', 'they count as open no more:');
  p.later(600);
  p.parts(a).buttons[0].click();
  eq(p.posted.length, 0, 'a press on an answer sends nothing:');
  await p.poll();
  eq(p.rows()[0] === a, true, 'it stays through every poll:');
  p.parts(a).away.click();
  eq(p.rows().length, 1, 'gone after Dismiss:');
});

await check("shell.js: an item closed elsewhere stays, its answers off, while the mouse or the pen rests on them; when the pointer has left it goes, and the next item's answers are held for half a second", async () => {
  for (const kind of ['mouse', 'pen']) {
    const p = await bar([approval(11), approval(12)], () => ({ took: 'taken', said: '' }));
    const a = p.rows()[0], deny = p.parts(a).buttons[1];
    p.point(deny, kind);
    p.state.closed = [ended(approval(11))];
    p.state.items = [approval(12)];
    await p.poll();
    eq(p.rows().length + ' ' + (p.rows()[0] === a), '2 true', kind + ': the box stays where it is:');
    eq(p.parts(a).note.textContent, 'Answered elsewhere.Dismiss', 'it says:');
    eq(p.parts(a).buttons.every((x) => p.off(x)), true, 'its answers off:');
    eq(p.toggle().querySelector('.count').textContent, '1', 'it counts as open no more:');
    p.later(5000);
    deny.click();
    eq(p.posted.length, 0, 'a press on it sends nothing, however late:');
    // it stays while the pointer is anywhere on it, through every poll
    p.point(p.parts(a).title, kind);
    await p.poll();
    eq(p.rows()[0] === a, true, 'it stays:');
    // the pointer leaves: gone at once, and what takes its place takes no press for half a second
    p.point(p.el('header'), kind);
    eq(p.rows().length + ' ' + (p.rows()[0] === a), '1 false', 'gone when the pointer has left:');
    p.parts(p.rows()[0]).buttons[1].click();
    p.later(450);
    p.parts(p.rows()[0]).buttons[1].click();
    eq(p.posted.length, 0, 'POSTs in the half second after:');
    p.later(100);
    p.parts(p.rows()[0]).buttons[1].click();
    eq(p.posted.length, 1, 'and then:');
  }
  // past its time
  const e = await bar([approval(11, { expires: '2020-01-01T00:00:00Z' }), approval(12)], () => ({ took: 'taken', said: '' }));
  e.point(e.parts(e.rows()[0]).buttons[0]);
  e.state.closed = [ended(approval(11), 'No answer in time; not allowed.')];
  e.state.items = [approval(12)];
  await e.poll();
  eq(e.parts(e.rows()[0]).note.textContent, 'No answer in time; not allowed.Dismiss', 'one past its time:');
  // with the focus in it by the time the pointer leaves, it is put away with "Dismiss"
  e.parts(e.rows()[0]).away.focus();
  e.point(e.el('header'));
  eq(e.rows().length, 2, 'with the focus in it it stays:');
  e.later(600);
  e.parts(e.rows()[0]).away.click();
  eq(e.rows().length, 1, 'until "Dismiss":');
  // a finger that was lifted is no pointer
  const f = await bar([approval(11), approval(12)], () => ({ took: 'taken', said: '' }));
  f.point(f.parts(f.rows()[0]).buttons[0], 'touch');
  f.state.items = [approval(12)];
  await f.poll();
  eq(f.rows().length, 1, 'after a touch it goes at once:');
  f.parts(f.rows()[0]).buttons[0].click();
  eq(f.posted.length, 0, 'and the next item takes no press yet:');
  // the owner's own answer brings the next item at once, under the same half second
  const o = await bar([approval(11), approval(12)], () => ({ took: 'taken', said: '' }));
  o.point(o.parts(o.rows()[0]).buttons[0]);
  o.state.items = [approval(12)];
  o.parts(o.rows()[0]).buttons[0].click();
  await o.settle();
  await o.poll();
  await o.elapse();
  eq(o.posted.length + ' ' + o.rows().length, '1 1', "the owner's own answer, the pointer still there:");
  o.parts(o.rows()[0]).buttons[0].click();
  eq(o.posted.length, 1, 'the next item takes no press yet:');
  // another item under the same number, made later: it is not the one the pointer, the focus or the words were on
  for (const on of ['pointer', 'focus', 'words']) {
    const s = await bar([approval(11, { created: '2026-12-20T08:00:00Z', text: 'reason' })], () => ({ took: 'taken', said: '' }));
    const was = s.rows()[0];
    s.toggle().click();
    s.later(600);
    if (on === 'pointer') s.point(s.parts(was).buttons[0]);
    if (on === 'focus') s.parts(was).buttons[0].focus();
    if (on === 'words') s.parts(was).input.value = 'the blue one';
    s.state.closed = [ended(s.state.items[0], 'Withdrawn: a newer one took its place.')];
    s.state.items = [approval(11, { created: '2026-12-21T08:00:00Z', text: 'reason', title: 'Another one?' })];
    await s.poll();
    eq(s.rows().length + ' ' + s.rows().filter((x) => x === was).length, '2 1', on + ': the box that was there stays, the other item has its own:');
    eq(s.parts(was).note.textContent, 'Withdrawn: a newer one took its place.Dismiss', on + ': it says:');
    const other = s.rows().filter((x) => x !== was)[0];
    eq(other.contains(s.document.activeElement) + ' ' + JSON.stringify(s.parts(other).input.value || ''), 'false ""', on + ': the other one has neither the focus nor the words:');
    s.parts(other).buttons[0].click();
    s.later(450);
    s.parts(other).buttons[0].click();
    eq(s.posted.length, 0, on + ': POSTs in its first half second:');
    s.later(100);
    s.parts(other).buttons[0].click();
    eq(s.posted.length, 1, on + ': and then:');
    // harness refuses an answer whose item is not the one the page showed
    eq(s.posted[0].id + ' ' + s.posted[0].created, '11 2026-12-21T08:00:00Z', on + ': the answer names the item and when it was made:');
  }
  // no reply came to the owner's answer: whether it was that one that closed it isn't known
  const u = await bar([approval(11), approval(12)], () => { throw new TypeError('no connection'); });
  u.point(u.parts(u.rows()[0]).buttons[0]);
  u.parts(u.rows()[0]).buttons[0].click();
  await u.settle();
  u.state.closed = [ended(approval(11))];
  u.state.items = [approval(12)];
  await u.poll();
  eq(u.parts(u.rows()[0]).note.textContent, 'It is closed.Dismiss', 'after an answer without a reply:');
});

await check('shell.js: a box whose item closed says how only as harness recorded it, for that very item, and else that it is closed', async () => {
  const made = '2026-12-20T08:00:00Z';
  const says = async (closed, { extra = {}, unsure = false } = {}) => {
    const p = await bar([approval(11, { created: made, ...extra })], () => { throw new TypeError('no connection'); });
    const box = p.rows()[0];
    p.point(p.parts(box).buttons[0]);
    if (unsure) p.parts(box).buttons[0].click();
    await p.settle();
    p.state.closed = closed;
    p.state.items = [];
    await p.poll();
    return p.parts(box).note.textContent;
  };
  const it = { id: 11, created: made };
  eq(await says([ended(it, 'Withdrawn: its run stopped.')]), 'Withdrawn: its run stopped.Dismiss', 'one harness withdrew:');
  eq(await says([ended(it, 'Withdrawn: its run stopped.')], { unsure: true }), 'Withdrawn: its run stopped.Dismiss', 'also after an answer without a reply:');
  eq(await says([]), 'It is closed.Dismiss', 'one it does not name:');
  eq(await says([], { extra: { expires: '2020-01-01T00:00:00Z' } }), 'It is closed.Dismiss', "past its time by the page's clock alone:");
  eq(await says([ended({ id: 11, created: '2026-12-19T08:00:00Z' }), ended({ id: 12, created: made })]), 'It is closed.Dismiss', 'only others are named, one under its number:');
});

await check("shell.js: a live session is said before \"Needs you\" and leads to the desk; it goes when harness says so, or when its time is over", async () => {
  const p = await bar([], () => ({ took: 'taken', said: '' }));
  const live = () => p.el('header').querySelector('.live');
  eq(live(), null, 'an older harness says nothing of it, and neither does the page:');
  p.state.live = null;
  await p.poll();
  eq(live(), null, 'none:');
  // (harness's time: an hour before midnight, one hour east of UTC)
  const day = Math.floor(Date.now() / 86400000) + 1, until = day * 86400 + 23 * 3600 + 120;
  p.state.live = { desk: 'mine', app: 'Safari', conv: 'main', until, dry: false, paused: false, last: '' };
  await p.poll();
  eq(live().textContent, 'Live session: Safari until 00:02', 'the words, in harness\'s time:');
  eq(live().tagName + ' ' + live().getAttribute('href'), 'A /desk', 'a link to the desk:');
  eq(live().nextElementSibling === p.toggle(), true, 'before "Needs you":');
  eq(live().title + ' | ' + live().getAttribute('aria-label'), 'Live session: Safari until 00:02 | Live session: Safari until 00:02', 'its name, whole:');
  const was = live(), part = live().children[0];
  await p.poll();
  eq(live() === was && live().children[0] === part, true, 'the same answer draws nothing again:');
  p.state.live = { ...p.state.live, app: 'Mail\u202Exe', paused: true, dry: true };
  await p.poll();
  eq(live().textContent, 'Live session: Mail\\u{202E}xe until 00:02, paused, dry run', "paused, a dry run, and a name's hidden character:");
  eq(marks(live()), '\\u{202E}', 'marked:');
  eq(live() === was, true, 'the link is the same one:');
  // the line that says harness isn't answering comes before it
  const read = p.answer;
  p.answer = () => { throw new Error('gone'); };
  await p.poll();
  await p.poll();
  eq(p.el('header').querySelector('.lost').nextElementSibling === live(), true, 'the words stay while harness is gone, the line before them:');
  p.answer = read;
  // gone with the focus on it: the focus goes to "Needs you"
  live().focus();
  p.state.live = null;
  await p.poll();
  eq(live(), null, 'over:');
  eq(p.document.activeElement === p.toggle(), true, 'the focus:');
  // its time is over, with no answer from harness yet
  p.state.live = { desk: 'mine', app: 'Safari', conv: 'main', until, dry: false, paused: false, last: '' };
  await p.poll();
  p.later(3 * 86400000);
  await p.elapse();
  eq(live(), null, 'past its time:');
  await p.poll();
  eq(live(), null, 'and an old answer does not bring it back:');
});

await check('shell.js: an item whose field goes keeps what was typed; a new item is said to a screen reader', async () => {
  const p = await bar([approval(11, { text: 'reason' })], () => ({ took: 'taken', said: '' }));
  const said = () => p.document.getElementById('under').querySelector('.sr').textContent;
  eq(said(), '', 'nothing is said of the first drawing:');
  p.parts(p.rows()[0]).input.value = 'wait for the invoice';
  p.state.items = [approval(11)];
  await p.poll();
  eq(p.parts(p.rows()[0]).input.value, 'wait for the invoice', 'the words are still there:');
  eq(p.parts(p.rows()[0]).input.readOnly, true, 'to read and copy:');
  eq(p.parts(p.rows()[0]).buttons.some((x) => p.off(x)), false, 'its answers are on:');
  p.state.items = [approval(11), approval(12, { urgent: true })];
  await p.poll();
  eq(said(), 'Needs you: 2 open items, 1 urgent', 'a new item:');
});

await check('shell.js: a read that fails leaves the items; from the second in a row the page says so, and takes no answer, until harness answers', async () => {
  let mode = 'ok';
  const p = await bar([approval(11), approval(12)], () => ({ took: 'taken', said: '' }));
  const read = p.answer;
  p.answer = (url, opts) => { if (mode === 'down') throw new Error('gone'); if (mode === 'error') return { status: 500, body: { error: 'OutOfMemory' } }; if (mode === 'old' && url.startsWith('/desk/api/')) return { status: 401, body: { error: 'signed out' } }; if (mode === 'old') return { status: 404, body: 'This link is from an earlier start of harness. Ask for the app again.' }; return read(url, opts); };
  const lost = () => p.el('header').querySelector('.lost');
  mode = 'down';
  await p.poll();
  eq(p.rows().length, 2, 'rows after one miss:');
  eq(lost(), null, 'nothing said after one miss:');
  await p.poll();
  eq(p.rows().length, 2, 'rows after two misses:');
  eq(lost().textContent, "harness isn't answering. Trying again…", 'the page says:');
  eq(lost().getAttribute('role'), 'status', 'as a status:');
  eq(p.el('bar').classList.contains('off'), true, 'the answers are shown as off:');
  p.parts(p.rows()[0]).buttons[0].click();
  eq(p.posted.length, 0, 'a press while harness isn\'t answering sends nothing:');
  eq(p.parts(p.rows()[0]).buttons.every((x) => p.off(x)), true, 'they read as off:');
  eq(p.parts(p.rows()[0]).note.textContent, "harness isn't answering.", 'and a press says why in the box:');
  mode = 'error';
  await p.poll();
  eq(p.rows().length, 2, 'rows after an error:');
  eq(lost().textContent, 'OutOfMemory. Trying again…', 'in harness\'s words, as a sentence:');
  mode = 'ok';
  await p.poll();
  eq(lost().hidden, true, 'gone when harness answers:');
  eq(p.el('bar').classList.contains('off'), false, 'the answers are on again:');
  eq(p.parts(p.rows()[0]).buttons.some((x) => p.off(x)), false, 'each of them:');
  p.parts(p.rows()[0]).buttons[0].click();
  eq(p.posted.length, 0, 'a press in the half second after they came on is not taken:');
  await p.elapse();
  eq(p.parts(p.rows()[0]).note.textContent, '', 'what the box said of it is over:');
  eq(p.rows().length, 2, 'rows:');
  // harness started again: this page's link is an old one, and asking again would not help
  mode = 'old';
  await p.poll();
  eq(lost().textContent, 'This link is from an earlier start of harness. Ask for the app again.', 'an old start\'s page says so at once, without "Trying again":');
  // an app opened from the desk was opened by no link: the desk's own sentence
  mode = 'ok';
  await p.poll();
  p.location.pathname = '/desk/apps/log';
  mode = 'old';
  await p.poll();
  eq(lost().textContent, 'Signed out. Open the desk from the Gweyn Harness app.', 'an app of the desk says that the session is over:');
});

// ---- the Inbox app: drawn again only when the list changed ----

// (the apps join a line's facts with " ·" and a no-break space: the dot stays with what follows)
const plain = (s) => String(s).replace(/\u00a0/g, ' ');
const item = (id, status, extra = {}) => ({ id, kind: 'approval', by: 'schedule:bills', status, conversation: 'main', created: '2026-12-20T19:34:28Z', title: 'Pay it? ' + id, body: 'Pay it? ' + id + '\nThe invoice is 184.20 PLN.', choices: [{ key: 'allow', label: 'Pay' }, { key: 'deny', label: 'Not yet' }], answer: null, count: 1, ...extra });
// what a link of an earlier start is answered with, whatever is asked
const OLD_LINK = { status: 404, body: 'This link is from an earlier start of harness. Ask for the app again.' };
async function inbox(items, more = {}, search = '', ctx = {}) {
  const state = { items, down: false, error: '', ...more };
  const p = page(INBOX, false, (asked) => {
    if (state.old && !asked.startsWith('/a/')) return OLD_LINK;
    if (state.down) throw new Error('gone');
    if (state.failing) return { status: 500, body: { error: 'OutOfMemory' } };
    if (state.error) return { status: 403, body: { error: state.error } };
    return { items: state.items, ...(state.offset == null ? {} : { utc_offset: state.offset, utc_changes: state.changes }), ...(state.conversations ? { conversations: state.conversations } : {}), ...('alerts' in state ? { alerts: state.alerts } : {}) };
  }, search, ctx);
  await p.settle();
  p.state = state;
  p.poll = async () => { p.tick(); await p.settle(); };
  return p;
}

await check('inbox/app.js: the list is drawn again only when harness\'s answer differs, and a text opened with "Show all" stays open, with the focus', async () => {
  const p = await inbox([item(11, 'open'), item(12, 'open')]);
  const list = p.el('open').children[0];
  eq(p.el('open').children.length, 1, 'one list of open items:');
  eq(list.children.length, 2, 'rows:');
  eq(p.el('state').textContent, '2 open items', 'the count:');
  // the text without the title's own line; "Show all" in the desk's words
  eq(list.querySelector('pre').textContent, 'The invoice is 184.20 PLN.', 'the text says the title once:');
  const more = list.querySelector('.more');
  eq(more.textContent, 'Show all', 'the link:');
  eq(more.getAttribute('aria-expanded'), 'false', 'folded:');
  more.click();
  more.focus();
  eq(more.textContent, 'Show less', 'opened:');
  await p.poll();
  await p.poll();
  eq(p.el('open').children[0] === list, true, 'the same list after two reloads:');
  p.state.items = [item(11, 'open'), item(12, 'open'), item(13, 'open')];
  await p.poll();
  eq(list.children.length, 3, 'rows when an item arrived:');
  eq(list.children[0].querySelector('.more') === more, true, 'a row that says the same is the same element, so a selection in it stays:');
  eq(more.getAttribute('aria-expanded'), 'true', 'the opened one is still open:');
  eq(p.document.activeElement === more, true, 'the focus is still on it:');
  // the item itself changes: its row is drawn anew, open as it was, the focus on its link
  p.state.items = [item(11, 'open', { count: 2 }), item(12, 'open'), item(13, 'open')];
  const second = list.children[1];
  await p.poll();
  const again = list.children[0].querySelector('.more');
  eq(again === more, false, 'a changed item gets a new row:');
  eq(again.getAttribute('aria-expanded') + ' ' + again.textContent, 'true Show less', 'open too:');
  eq(p.document.activeElement === again, true, 'the focus is on it again:');
  // one leaves the list: the others are the same rows
  p.state.items = [item(11, 'answered', { answer: { key: 'allow', text: null, at: '2026-12-21T06:20:00Z', via: 'bar' } }), item(12, 'open'), item(13, 'open')];
  await p.poll();
  eq(list.children.length + ' ' + (list.children[0] === second), '2 true', 'the rows left:');
  // nothing waits: a sentence, with its stop
  p.state.items = [];
  await p.poll();
  eq(p.el('state').textContent, 'No open items.', 'none:');
});

await check('inbox/app.js: an item is told in words: urgent, its starter, its conversation by title, harness\'s time, where it is answered', async () => {
  const now = new Date();
  // (harness lists the oldest first; the urgent one is put first here, as under Needs you)
  const p = await inbox([item(10, 'open', { title: { bytes: 412 }, body: { bytes: 900 } }), item(11, 'open', { urgent: true, conversation: 'house-search', created: now.toISOString() })], { offset: 120, conversations: [{ name: 'main', title: 'Main' }, { name: 'house-search', title: 'House search' }] });
  const rows = p.el('open').children[0].children;
  // today's time is the clock alone, in harness's zone (two hours east of UTC here)
  const there = new Date(now.getTime() + 120 * 60000);
  const clock = String(there.getUTCHours()).padStart(2, '0') + ':' + String(there.getUTCMinutes()).padStart(2, '0');
  eq(plain(rows[0].querySelector('.meta').textContent), 'Urgent · Approval · started by the schedule “bills” · in House search · ' + clock, 'the urgent item\'s line:');
  eq(rows[0].className, 'urgent', 'and its row is marked:');
  // another day: with the day; main's conversation is not said; a private text by its size
  eq(plain(rows[1].querySelector('.meta').textContent), 'Approval · started by the schedule “bills” · 20 Dec 21:34', 'the other item\'s line:');
  eq(rows[1].querySelector('.title').textContent, 'Private, 412 bytes', 'a private title:');
  eq(rows[1].querySelector('pre'), null, 'a private text is not drawn:');
  for (const row of rows) eq(row.children[row.children.length - 1].textContent, 'Answer it under Needs you, above.', 'where it is answered:');
  // what is asked comes first, its facts after its texts; a closed item has them under its title
  const q = await inbox([item(11, 'answered', { answer: { key: 'allow', text: null, at: '2026-12-21T06:20:00Z', via: 'bar' } }), item(12, 'open', { draft: 'Dear Mr Nowak,' })], { offset: 0 });
  const parts = (li) => li.children.map((c) => c.className).join(' | ');
  eq(parts(q.el('open').children[0].children[0]), 'title | body clamp | link more | draft clamp | link more | meta end | meta', 'an open item, from the top:');
  eq(parts(q.el('closed').querySelector('li')), 'title | meta | body clamp | link more | meta end', 'a closed one:');
});

await check('inbox/app.js: the item a link asks for is said when it is not there; 8 rows are as many here as in the style sheet', async () => {
  const p = await inbox([item(11, 'open')], {}, '?view=item-999');
  eq(p.el('missing').hidden + ' ' + p.el('missing').textContent, "false Item 999 isn't in the Inbox.", 'not there:');
  p.state.items = [item(11, 'open'), item(999, 'open')];
  await p.poll();
  eq(p.el('missing').hidden + ' ' + p.el('missing').textContent, 'true ', 'there now:');
  const q = await inbox([item(11, 'open')], {}, '?view=item-11');
  eq(q.el('missing').hidden, true, 'one that is there:');
  const eight = /var EIGHT = (\d+);/.exec(readFileSync(here(INBOX), 'utf8'))[1];
  eq(eight, /\.clamp \{[^}]*max-height: (\d+)px/.exec(STYLE)[1], 'the height of 8 rows:');
});

await check("inbox/app.js: a code in an item's words is marked, typed or not; a name and the owner's own answer are spelled out", async () => {
  const p = await inbox([item(12, 'open', { title: 'Pay \\u{202E}?', body: 'It says \\x{FF}', draft: 'a\\u{200B}b', by: 'trigger:se\u202ensor' }), item(13, 'answered', { answer: { key: null, text: 'Fri\u200bday', at: '2026-12-21T06:20:00Z', via: 'terminal' } })]);
  const li = p.el('open').children[0].children[0], done = p.el('closed').querySelector('.end');
  eq(['.title', '.body', '.draft', '.meta'].map((c) => marks(li.querySelector(c))).join(' | '), '\\u{202E} | \\x{FF} | \\u{200B} | \\u{202E}', 'their marks:');
  eq(['.title', '.body', '.draft'].map((c) => li.querySelector(c).textContent).join(' | '), 'Pay \\u{202E}? | It says \\x{FF} | a\\u{200B}b', 'read whole:');
  eq(marks(done) + ' ' + done.textContent.includes('“Fri\\u{200B}day”'), '\\u{200B} true', "the owner's answer:");
});

await check('inbox/app.js: closed items say how they ended in words, in a fixed order of groups, under a heading that shows only when there are some', async () => {
  const p = await inbox([item(11, 'open')]);
  eq(p.el('closedTitle').hidden, true, 'no heading over nothing:');
  p.state.items = [
    item(6, 'answered', { kind: 'question', choices: [], answer: { key: null, text: 'Family', at: '2026-12-21T06:20:00Z', via: 'telegram' } }),
    item(4, 'answered', { kind: 'question', choices: [], answer: { key: 'text', text: 'the blue one', at: '2026-12-21T06:10:00Z', via: 'bar' } }),
    item(5, 'answered', { kind: 'question', choices: [], answer: { key: 'text', text: '(withheld)', at: '2026-12-21T06:15:00Z', via: 'bar' } }),
    item(7, 'answered', { answer: { key: 'deny', text: 'wait for the invoice', at: '2026-12-21T06:24:28Z', via: 'terminal' } }),
    item(8, 'answered', { answer: { key: 'allow', text: { bytes: 64 }, at: '2026-12-21T06:25:28Z', via: 'bar' } }),
    item(9, 'expired', { expires: '2026-12-21T07:00:00Z', answer: { key: null, text: null, at: '2026-12-21T07:00:00Z', via: 'harness' } }),
    item(10, 'void', { answer: { key: null, text: 'harness restarted', at: '2026-12-21T08:00:00Z', via: 'harness' } }),
    item(11, 'open'),
  ];
  p.state.offset = 0;
  await p.poll();
  eq(p.el('closedTitle').hidden, false, 'the heading shows:');
  eq(p.el('closed').querySelectorAll('h3').map((h) => h.textContent).join(', '), 'Answered (5), Expired (1), Cancelled (1)', 'the groups, in their order:');
  const text = plain(p.el('closed').textContent);
  for (const want of ['Answered: “Family” · 21 Dec 06:20 · in Telegram', 'Answered: “the blue one” · 21 Dec 06:10', 'Answered: (withheld) · 21 Dec 06:15 · from the desk', 'Answered: Not yet (“wait for the invoice”) · 21 Dec 06:24 · in the terminal', 'Answered: Pay · Private, 64 bytes · 21 Dec 06:25 · from the desk', 'Expired · 21 Dec 07:00', 'Cancelled: harness restarted · 21 Dec 08:00', 'started by the schedule “bills”']) if (!text.includes(want)) throw new Error('the closed items lack ' + JSON.stringify(want) + ' in ' + JSON.stringify(text));
  for (const raw of ['[9]', '2026-12-2', 'schedule:bills', 'via terminal', 'void', 'in main', 'in the bar', 'by harness', '"wait', 'Answer it under']) if (text.includes(raw)) throw new Error('the closed items show ' + JSON.stringify(raw) + ' in ' + JSON.stringify(text));
});

await check('inbox/app.js: at harness\'s midnight the times take their date, with harness gone too', async () => {
  const answered = () => approval(3, { status: 'answered', answer: { key: 'once', at: new Date(Date.now()).toISOString(), via: 'bar' } });
  for (const how of ['down', 'failing', 'there']) {
    const p = await inbox([answered()], { offset: 0 });
    const end = () => p.el('closed').textContent;
    const before = end();
    if (/\d [A-Z][a-z]{2} \d\d:\d\d/.test(before) || !/\d\d:\d\d/.test(before)) throw new Error('today\'s time: ' + before);
    p.state[how] = true;
    await p.poll();
    eq(end(), before, how + ', the same day:');
    p.ahead += 24 * 3600 * 1000;
    await p.poll();
    // (no-break spaces: a date is never parted)
    eq(/\d\u00a0[A-Z][a-z]{2}\u00a0\d\d:\d\d/.test(end()), true, how + ', the next day (' + end() + '):');
  }
});

await check('inbox/app.js: harness gone is the header\'s to say; an answer that says no is said here from the second in a row, and goes when harness answers', async () => {
  const p = await inbox([item(11, 'open')]);
  const list = p.el('open').children[0];
  // gone: the header of harness's page says it; this page keeps what it read and adds nothing
  p.state.down = true;
  await p.poll();
  await p.poll();
  await p.poll();
  eq(p.el('lost').hidden, true, 'nothing said here while harness is gone:');
  eq(p.el('open').children[0] === list, true, 'the list stays:');
  // harness answers that this app may not read it
  p.state.down = false;
  p.state.error = 'refused by the gate: deny app_read * inbox';
  await p.poll();
  eq(p.el('lost').hidden, true, 'nothing said after one refusal:');
  await p.poll();
  eq(p.el('lost').hidden, false, 'said after two:');
  eq(p.el('lost').textContent, "The items didn't load. Refused by the gate: deny app_read * inbox. Trying again…", 'the line, one colon and its stop:');
  eq(p.document.body.classList.contains('lost'), true, 'the page makes room at its foot:');
  eq(p.el('open').children[0] === list, true, 'the list stays:');
  p.state.error = '';
  await p.poll();
  eq(p.el('lost').hidden, true, 'gone when harness answers:');
  eq(p.document.body.classList.contains('lost'), false, 'and its room:');
  // harness could not answer (a 5xx): the header reads the same list and says so; nothing is said twice here
  p.state.failing = true;
  await p.poll();
  await p.poll();
  await p.poll();
  eq(p.el('lost').hidden, true, 'nothing said here while harness answers with an error:');
  eq(p.el('open').children[0] === list, true, 'the list stays:');
  p.state.failing = false;
  await p.poll();
  // a first read that is refused is said at once, in the count's own line (nothing is there to lie over)
  let refuse = true;
  const q = page(INBOX, false, () => (refuse ? { status: 403, body: { error: 'not listed in reads' } } : { items: [item(11, 'open')] }));
  await q.settle();
  eq(q.el('state').textContent, "The items didn't load: not listed in reads. Trying again…", 'a first read that is refused:');
  eq(q.el('state').className, 'state bad', 'as a failure:');
  eq(q.el('lost').textContent, '', 'and not twice:');
  refuse = false;
  q.tick();
  await q.settle();
  eq(q.el('state').textContent + ' | ' + q.el('state').className, '1 open item | state', 'then the count, when harness answers:');
  // a first read that harness could not answer: said, for there is nothing else to see
  let broken = true;
  const o = page(INBOX, false, () => (broken ? { status: 500, body: { error: 'OutOfMemory' } } : { items: [item(11, 'open')] }));
  await o.settle();
  eq(o.el('lost').textContent + '|' + o.el('state').textContent, "|The items didn't load: OutOfMemory. Trying again…", 'a first read answered with an error:');
  const words = o.el('state').children[0];
  o.tick();
  await o.settle();
  eq(o.el('state').children[0] === words, true, 'the same words are not written again:');
  broken = false;
  o.tick();
  await o.settle();
  eq(o.el('state').textContent + ' | ' + o.el('state').className, '1 open item | state', 'then the count, when harness answers:');
  // a first read with harness gone: said as Files says it, for there is nothing else to see
  let gone = true;
  const g = page(INBOX, false, () => { if (gone) throw new Error('gone'); return { items: [item(11, 'open')] }; });
  await g.settle();
  eq(g.el('lost').textContent + '|' + g.el('state').textContent, "|The items didn't load: harness isn't answering. Trying again…", 'a first read with harness gone:');
  eq(g.el('state').className, 'state bad', 'as a failure:');
  await g.elapse();
  eq(g.el('state').textContent, "The items didn't load: harness isn't answering. Trying again…", 'and "Loading…" does not take its place:');
  gone = false;
  g.tick();
  await g.settle();
  eq(g.el('state').textContent + ' | ' + g.el('state').className, '1 open item | state', 'then the count, when harness answers:');
});

// what the desk says of urgent alerts nobody is on, and how one is answered
const ALERT = '1 urgent alert open. Answer it in Telegram, or under Needs you when it asks.', ALERTS = '2 urgent alerts open. Answer them in Telegram, or under Needs you when they ask.';

await check('shell.js: an urgent alert nobody is on is "Urgent" on the control with no item, and the list says the desk\'s sentence; a changed count alone is drawn', async () => {
  const p = await bar([], () => ({ took: 'taken', said: '' }), false, { state: { alerts: 0 } });
  const t = p.toggle(), empty = p.el('bar').querySelector('.empty');
  eq(t.querySelector('.urg').hidden + ' ' + empty.textContent, 'true Nothing needs you.', 'none open:');
  p.state.alerts = 1;
  await p.poll();
  eq(t.querySelector('.urg').hidden, false, '"Urgent" in words:');
  eq(t.classList.contains('urgent'), true, 'and in its colour:');
  eq(t.querySelector('.count').textContent, '', 'no item is counted:');
  eq(t.getAttribute('aria-label'), 'Urgent Needs you: no open items, 1 urgent alert open', 'its name:');
  eq(empty.textContent, ALERT, 'the list:');
  eq(p.el('bar').hidden, true, 'it opens nothing:');
  p.state.alerts = 2;
  await p.poll();
  eq(empty.textContent, ALERTS, 'two:');
  // with an item the list shows the item, and the control stays urgent though the item is not
  p.state.items = [approval(11)];
  await p.poll();
  eq(empty.hidden + ' ' + t.querySelector('.urg').hidden + ' ' + t.getAttribute('aria-label'), 'true false Urgent Needs you: 1 open item, 2 urgent alerts open', 'with an item:');
  p.state.items = [];
  p.state.alerts = 0;
  await p.poll();
  eq(t.querySelector('.urg').hidden + ' ' + empty.textContent, 'true Nothing needs you.', 'someone is on it:');
});

await check('shell.js: words typed in an item\'s field go with the tab under the desk\'s key and come back in the same item\'s field, and only there', async () => {
  const tab = storage();
  const typedIn = { it: approval(9, { created: 90 }), words: 'for the desk', said: '', sent: false };
  tab.setItem('desk.unsent', JSON.stringify({ drafts: [['main', 'Main', { text: 'a draft' }]], lost: [], items: [typedIn] }));
  const at = async (items, answer = () => ({ took: 'taken', said: '' })) => { const w = windowOf(); const p = await bar(items, answer, false, { window: w, sessionStorage: tab }); p.window = w; return p; };
  const kept = () => JSON.parse(tab.getItem('desk.unsent'));
  const p = await at([approval(11, { text: 'reason', created: 5 }), approval(12, { text: 'reason', created: 6 })]);
  p.parts(p.rows()[0]).input.value = 'not that one';
  eq(kept().items.length, 1, 'nothing of it is stored while the page is open:');
  p.window.fire('pagehide');
  eq(JSON.stringify(kept().items.map((w) => [w.it.id, w.it.created, w.words, w.said, w.sent])), '[[9,90,"for the desk","",false],[11,5,"not that one","",false]]', 'as the page is left, beside the desk\'s:');
  eq(kept().drafts.length, 1, 'the desk\'s draft stays:');
  // the next page: in its field again, nothing sent; what is not for an item here stays for the desk
  const q = await at([approval(11, { text: 'reason', created: 5 }), approval(12, { text: 'reason', created: 6 })]);
  eq(q.parts(q.rows()[0]).input.value + '|' + q.parts(q.rows()[1]).input.value, 'not that one|', 'the fields:');
  eq(q.posted.length, 0, 'nothing is sent:');
  eq(kept().items.map((w) => w.it.id).join(), '9', 'taken out from under the key:');
  // sent: nothing is unsent
  q.rows()[0].querySelectorAll('button').find((b) => b.textContent === 'Send').click();
  await q.settle();
  eq(q.posted.length, 1, 'sent by its button:');
  q.window.fire('pagehide');
  eq(kept().items.map((w) => w.it.id).join(), '9', 'words that were sent are gone:');
  // another item under the same number, made later, does not get them
  const r = await at([approval(12, { text: 'reason', created: 6 })]);
  r.parts(r.rows()[0]).input.value = 'the older one';
  r.window.fire('pagehide');
  const u = await at([approval(12, { text: 'reason', created: 7 })]);
  eq(u.parts(u.rows()[0]).input.value, '', 'another item with its number:');
  // the browser shows the kept page again (Back): what is under the key now is what stands there
  tab.removeItem('desk.unsent');
  r.window.fire('pageshow', { persisted: true });
  eq(r.parts(r.rows()[0]).input.value, '', 'sent from the desk meanwhile:');
  // storage that takes nothing: the page goes on
  const full = { getItem: () => { throw new Error('none'); }, setItem: () => { throw new Error('none'); }, removeItem: () => { throw new Error('none'); } };
  const w = windowOf();
  const v = await bar([approval(12, { text: 'reason', created: 6 })], () => ({ took: 'taken', said: '' }), false, { window: w, sessionStorage: full });
  v.parts(v.rows()[0]).input.value = 'x';
  w.fire('pagehide');
  eq(v.rows().length, 1, 'without a storage:');
});

await check('shell.js: words that were on their way as the page was left come back unsent, and their item closes with "Answered."', async () => {
  const tab = storage();
  const items = [approval(11, { text: 'reason', created: 5 }), approval(12, { text: 'reason', created: 6 })];
  const at = async () => { const w = windowOf(); const p = await bar(items, () => ({ took: 'taken', said: '' }), false, { window: w, sessionStorage: tab }); p.window = w; return p; };
  // harness hasn't answered yet as the page is left; the other item's words were only typed
  const p = await at();
  p.held = true;
  p.rows().forEach((row, i) => { p.parts(row).input.value = ['sent', 'typed'][i]; });
  p.rows()[0].querySelectorAll('button').find((b) => b.textContent === 'Send').click();
  await p.settle();
  p.window.fire('pagehide');
  // (over a second reload too)
  const q = await at();
  q.window.fire('pagehide');
  const r = await at();
  const was = r.rows();
  eq(was.map((row) => r.parts(row).input.value).join('|') + ' ' + r.posted.length, 'sent|typed 0', 'back in their fields, nothing sent:');
  r.state.closed = items.map((it) => ended(it));
  r.state.items = [];
  await r.poll();
  eq(was.map((row) => r.parts(row).note.textContent).join('|'), 'Answered.Dismiss|Answered elsewhere.Dismiss', 'closed, they say:');
});

await check('shell.js and the apps: a theme changed elsewhere is worn from the answer the bar reads, and the app in the frame is told', async () => {
  const told = [];
  const frame = { contentWindow: { postMessage: (m, to) => { if ('theme' in m) told.push(JSON.stringify(m) + ' ' + to); } }, listeners: {}, classList: { remove() {} }, getAttribute: () => null, addEventListener(kind, fn) { (this.listeners[kind] = this.listeners[kind] || []).push(fn); }, focus() {} };
  const p = await bar([], () => ({}), false, { state: { theme: 'system' }, frame });
  const root = p.document.documentElement;
  eq(root.getAttribute('data-theme') + ' ' + told.length, 'system 0', 'as it came:');
  const asked = p.fetched.length;
  p.state.theme = 'dark';
  await p.poll();
  eq(root.getAttribute('data-theme'), 'dark', 'changed:');
  eq(told.join(), '{"theme":"dark"} *', 'the app is told, and nothing but the word:');
  eq(p.fetched.length, asked + 1, 'no request of its own:');
  await p.poll();
  eq(told.length, 1, 'once:');
  // an app that was still loading then
  frame.listeners.load.forEach((fn) => fn());
  eq(told.length, 2, 'and as it has loaded:');
  p.state.theme = 'x" onload="';
  await p.poll();
  eq(root.getAttribute('data-theme'), 'dark', 'only a theme\'s name:');
  // each app takes it from the page it is in, and from no other
  for (const app of ['log', 'files', 'inbox']) {
    const src = readFileSync(here('../src/apps/' + app + '/app.js'), 'utf8');
    const m = /\n  if \(win\)\n    win\.addEventListener\("message", function \(e\) \{\n[^]*?\n    \}\);\n/.exec(src);
    if (!m) throw new Error(app + ': no listener');
    const parent = {}, w = windowOf({ parent }), html = node({}, 'html');
    html.setAttribute('data-theme', 'system');
    vm.runInNewContext(m[0], { win: w, document: { documentElement: html } });
    const say = (source, data) => { w.fire('message', { source, data }); return html.getAttribute('data-theme'); };
    eq([say({}, { theme: 'dark' }), say(parent, null), say(parent, { theme: 'green' }), say(parent, { theme: ['dark', 'x'] }), say(parent, { theme: 'dark' })].join(), 'system,system,system,system,dark', app + ':');
  }
});

// the app's frame in harness's page, as the shell sees it: what it is told, and where it is sent
function frameOf(attrs = {}) {
  const f = {
    attrs: { src: '/a/one/?in=page&view=', ...attrs }, listeners: {}, style: {}, told: [], sent: [], title: 'Log', className: '', beside: [],
    classList: { add(c) { this.toggle(c, true); }, remove(c) { this.toggle(c, false); }, toggle(c, on) { const has = f.className.split(' ').filter((x) => x && x !== c); f.className = (on ? [...has, c] : has).join(' '); } },
    after(e) { this.beside.push(e); },
    // in view, and what stands in its place
    seen() { const n = this.beside[0]; return [this.className || '-', ...(n && !n.hidden ? n.children.filter((c) => !c.hidden).map((c) => plain(c.textContent)) : [])].join(' | '); },
    getAttribute(k) { return k in this.attrs ? this.attrs[k] : null; },
    addEventListener(kind, fn) { (this.listeners[kind] = this.listeners[kind] || []).push(fn); },
    load() { (this.listeners.load || []).forEach((fn) => fn({})); },
    focus() {},
    getBoundingClientRect() { return { top: 0, bottom: 0 }; },
  };
  f.contentWindow = { postMessage: (m) => { if (!('theme' in m)) f.told.push(JSON.stringify(m)); }, location: { replace: (to) => f.sent.push(to) } };
  return f;
}
// (of a page: the link in it, and its frame's)
class Parser {
  parseFromString(html) {
    const of = (re) => { const m = re.exec(html); return m && m[1].replaceAll('&amp;', '&'); };
    return { body: { getAttribute: () => of(/<body[^>]* data-api="([^"]*)"/) }, querySelector: () => ({ getAttribute: () => of(/<iframe[^>]* src="([^"]*)"/) }) };
  }
}
// harness's page of an app of the desk, with the history state it was left with
async function appPage(frame, state = null, more = {}) {
  const win = windowOf({ innerWidth: 390, performance: more.performance, history: { state, replaceState(s) { this.state = JSON.parse(JSON.stringify(s)); } } });
  const p = await bar([approval(11)], () => ({ took: 'taken', said: '' }), false, { window: win, history: win.history, location: { pathname: '/desk/apps/log', search: '', reload() { p.reloaded = true; } }, frame, ready: null, DOMParser: Parser, ...more });
  p.win = win;
  p.says = (place) => win.fire('message', { source: frame.contentWindow, data: { place } });
  p.lost = () => { const e = p.el('header').querySelector('.lost'); return e && !e.hidden ? plain(e.textContent) : ''; };
  p.newer = () => { const e = p.el('header').querySelector('.newer'); return e && !e.hidden ? plain(e.textContent) : ''; };
  return p;
}

await check("shell.js: where harness's own app stands is kept with this page's address, and told to it when either is loaded anew", async () => {
  const f = frameOf(), p = await appPage(f);
  eq(f.told.join(), '{"ended":"","place":null}', 'nothing was kept:');
  const at = { at: '#run-9', state: { words: 'gate', typed: '', all: true, line: 40, top: 12 } };
  p.says(at);
  eq(JSON.stringify(p.win.history.state), JSON.stringify({ app: at, by: '/a/one/?in=page&view=' }), 'kept:');
  // only its own frame's word, and only what has that form
  p.win.fire('message', { source: {}, data: { place: { at: '#run-1', state: null } } });
  for (const bad of [null, 'x', { at: 3 }, { at: 'https://x.test/' }, { at: '#a', state: 'x'.repeat(20000) }]) p.says(bad);
  eq(JSON.stringify(p.win.history.state), JSON.stringify({ app: at, by: '/a/one/?in=page&view=' }), 'nothing else is:');
  // the page is loaded again: the frame has its first address
  const g = frameOf(), q = await appPage(g, p.win.history.state);
  eq(g.told[0], JSON.stringify({ ended: '', place: at }), 'told at once (the app may be there already):');
  g.load();
  eq(g.told[1], JSON.stringify({ ended: '', place: at }), 'and as the app is loaded:');
  q.says(at);
  await q.elapse();
  eq(g.sent.join(), '', 'the app stays as it is:');
  g.told.length = 0;
  q.says(null);
  eq(g.told.join(), JSON.stringify({ ended: '', place: at }), 'or as it asks:');
  // the same address opened over itself is a visit, though the browser leaves the state with it
  for (const [type, place] of [['navigate', null], ['reload', at], ['back_forward', at]]) {
    const v = frameOf();
    await appPage(v, { app: at }, { performance: { now: () => 0, getEntriesByType: (k) => (k === 'navigation' ? [{ type }] : []) } });
    eq(v.told[0], JSON.stringify({ ended: '', place }), type + ':');
  }
  // an owner's app keeps its place itself
  const h = frameOf({ 'data-app': 'notes', 'data-version': '3' }), r = await appPage(h, { app: at });
  h.load();
  r.says({ at: '#other', state: null });
  eq(h.told.join() + JSON.stringify(r.win.history.state), JSON.stringify({ app: null, by: '/a/one/?in=page&view=' }), 'an owner\'s app is neither told nor heard:');
});

// harness after it was stopped and started again, as such a page finds it. `st`: `session` ('none', 'new',
// or an answer that is neither), `page` (the answer for the page's own address), `down`
function restarted(p, st) {
  const read = p.answer;
  p.answer = (url, opts) => {
    if (st.down) throw new Error('gone');
    if (url.startsWith('/shell/')) return { status: 404, body: 'This link is from an earlier start of harness. Ask for the app again.' };
    if (url.startsWith('/s/two/api/app/')) return { version: 3 };
    if (url.startsWith('/s/two/api/')) return read(url, opts);
    if (typeof st.session === 'object') return st.session;
    if (st.session === 'none') return { status: 401, body: url.startsWith('/desk/api/') ? { error: 'signed out' } : 'Open the desk from the Gweyn Harness app.' };
    if (url.startsWith('/desk/api/')) return { seq: 1, reset: true, events: [] };
    return st.page || { status: 200, body: '<!doctype html><html><body data-api="/s/two/api/"><iframe sandbox="allow-scripts" src="/a/' + (url === '/desk/apps/log' ? 'two' : 'other') + '/?in=page&amp;view=" title="Log"></iframe></body></html>' };
  };
}

await check('shell.js: signed out, the app is told so; signed in again elsewhere, the page finds back by itself, and its app with it', async () => {
  const at = { at: '#run-9', state: { words: '', typed: '', all: false } };
  for (const own of [true, false]) {
    const f = frameOf(own ? {} : { 'data-app': 'notes', 'data-version': '3' }), p = await appPage(f), st = { session: 'none' };
    if (own) p.says(at);
    f.load();
    f.told.length = 0;
    restarted(p, st);
    const name = own ? 'Log' : 'an owner\'s app';
    await p.poll();
    eq(p.lost(), 'Signed out. Open the desk from the Gweyn Harness app.', name + ', the header:');
    eq(f.told.join(), own ? '{"ended":"signed out."}' : '', name + ', the app is told, once:');
    p.toggle().click();
    p.press(p.parts(p.rows()[0]).buttons[0]);
    eq(plain(p.parts(p.rows()[0]).note.textContent), 'Signed out.', name + ', a press on an answer:');
    const n = p.fetched.length;
    await p.poll();
    await p.poll();
    eq(p.fetched.slice(n).join(' '), '/desk/api/events?after=0&wait=0 /desk/api/events?after=0&wait=0', name + ', it asks whether there is a session, not its dead link:');
    // harness gone meanwhile: the header says that, and the app with it
    st.down = true;
    await p.poll();
    await p.poll();
    eq(p.lost() + ' ' + f.told.slice(-1), "harness isn't answering. Trying again… " + (own ? '{"ended":""}' : ''), name + ', gone:');
    st.down = false;
    await p.poll();
    eq(p.lost() + ' ' + f.told.slice(-1), 'Signed out. Open the desk from the Gweyn Harness app. ' + (own ? '{"ended":"signed out."}' : ''), name + ', there again:');
    st.session = 'new';
    await p.poll();
    eq(p.lost(), '', name + ', signed in again:');
    eq(p.rows().length, 1, name + ', the list is as it was:');
    eq(f.told.slice(-1).join(), own ? '{"ended":"","from":"/a/two/"}' : '', name + ', the app asks from the new address:');
    eq(f.sent.join(), '', name + ', and stands as it is:');
    eq(p.newer(), own ? '' : 'This app is from an earlier start of harness.Reload', name + ', what is typed in an owner\'s app stays, with a way on:');
    eq(!!p.reloaded, false, name + ', the page itself is not loaded anew:');
    f.load();
    await p.elapse();
    eq(f.sent.join(), own ? '/a/two/?in=page&view=' : '', name + ', a frame that is loaded from the old address gets the new one:');
    p.fetched.length = 0;
    await p.poll();
    eq(p.fetched[0], '/s/two/api/inbox', name + ', and it goes on with the new link:');
  }
});

// an app's page as harness serves it: with the version of harness's files it was served (`built`)
// (`main`: the page's own part, where it has no app's frame)
const servedPage = async (built, attrs, main = null) => {
  const frame = main ? null : frameOf(attrs);
  const p = await appPage(frame, null, { getComputedStyle: () => ({ lineHeight: '20px' }), ready: (q) => {
    q.serves = 'one';
    q.document.currentScript = { getAttribute: (k) => (k === 'data-built' ? built : null) };
    const find = q.document.querySelector;
    q.document.querySelector = (sel) => (main && sel === 'body > .under > main' ? (q.ground = node(q.document, 'main')) : find(sel));
    if (frame) q.ground = frame;
    else q.el('header').append(node(q.document, 'h1'));
  } });
  const read = p.answer;
  p.version = 3;
  p.answer = (url, opts) => (url.startsWith('/shell/api/app/') ? { version: p.version } : read(url, opts));
  return p;
};
await check('shell.js: harness replaced while the page is open is said once, over an app\'s new version, and "Reload" waits half a second', async () => {
  const notes = { 'data-app': 'notes', 'data-version': '3' };
  for (const [attrs, name] of [[notes, 'an owner\'s app'], [{}, 'Log']]) {
    const p = await servedPage('one', attrs);
    await p.poll();
    await p.poll();
    await p.poll();
    eq(p.newer(), '', name + ', the same version:');
    p.serves = 'two';
    await p.poll();
    eq(p.newer(), 'harness was updated.Reload', name + ', another one:');
    const line = p.el('header').querySelector('.newer'), n = p.fetched.length;
    p.version = 4;
    await p.poll();
    await p.poll();
    eq(p.newer() + ' ' + p.el('header').querySelectorAll('.newer').length + ' ' + (p.el('header').querySelector('.newer') === line), 'harness was updated.Reload 1 true', name + ', once:');
    eq(p.fetched.slice(n).join(' '), '/shell/api/inbox /shell/api/inbox', name + ', nothing is asked for it:');
    eq(!!p.reloaded, false, name + ', the page is never loaded anew by itself:');
  }
  const p = await servedPage('one', notes);
  p.version = 4;
  await p.poll();
  eq(p.newer(), 'This app has a new version.Reload', 'the app\'s new version:');
  p.serves = 'two';
  await p.poll();
  eq(p.newer() + ' ' + p.el('header').querySelectorAll('.newer').length, 'harness was updated.Reload 1', 'harness\'s own in its place:');
  const q = await servedPage('one', notes);
  q.serves = 'two';
  await q.poll();
  const again = q.el('header').querySelector('.newer').querySelector('button');
  again.click();
  eq(!!q.reloaded, false, 'a press as it comes:');
  q.press(again);
  eq(!!q.reloaded, true, 'and after half a second:');
  // a page, or a harness, that names no version
  const none = await servedPage('', notes), old = await servedPage('one', notes);
  none.serves = 'two';
  old.serves = '';
  await none.poll();
  await old.poll();
  eq(none.newer() + old.newer(), '', 'no version, nothing to say:');
  // stopped and started again as another build: signed in again, the page says why it is to be loaded anew
  for (const attrs of [notes, {}]) {
    const w = await servedPage('one', attrs);
    restarted(w, { session: 'new' });
    w.serves = 'two';
    await w.poll();
    eq(w.newer(), 'harness was updated.Reload', 'a new start with other files:');
  }
  // at once with the new link, before the list came by it
  const w = await servedPage('one', notes);
  restarted(w, { session: 'new' });
  const read = w.answer;
  w.answer = (url, opts) => { if (url.startsWith('/s/two/api/inbox')) throw new Error('gone'); return read(url, opts); };
  w.serves = 'two';
  await w.poll();
  eq(w.newer(), 'harness was updated.Reload', 'and no word of an earlier start before it:');
});

await check('shell.js: the strip at the foot has its room from the app, or from the page\'s own part where there is no app', async () => {
  for (const main of [false, true]) {
    const p = await servedPage('one', {}, main);
    p.document.placeOf = (e) => (e.className === 'newer' ? { top: 768, bottom: 800, height: 32, left: 0, right: 390 } : p.document.place);
    p.serves = 'two';
    await p.poll();
    eq(p.newer() + ' ' + p.ground.style.marginBottom, 'harness was updated.Reload 32px', main ? 'the page\'s own part:' : 'the app:');
  }
});

await check('shell.js: "Reload" waits for the reply of an answer that is on its way, three seconds at most', async () => {
  for (const slow of [false, true]) {
    const p = await servedPage('one', {});
    p.serves = 'two';
    await p.poll();
    p.held = true;
    p.toggle().click();
    p.press(p.parts(p.rows()[0]).buttons[1]);
    p.press(p.el('header').querySelector('.newer').querySelector('button'));
    await p.elapse();
    eq(p.posted.length + ' ' + !!p.reloaded, '1 false', 'on its way:');
    if (slow) p.later(3000);
    else await p.release();
    await p.elapse();
    eq(!!p.reloaded, true, slow ? 'no reply in three seconds:' : 'the reply is there:');
  }
});

await check('shell.js: the app gets its new address also where it was never told "signed out.", and as it asks or is loaded after that', async () => {
  const at = { at: '#run-9', state: { words: '', typed: '', all: false } };
  // the owner signed in again before this page asked (it was out of view)
  const f = frameOf(), p = await appPage(f);
  p.says(at);
  f.told.length = 0;
  restarted(p, { session: 'new' });
  await p.poll();
  eq(f.told.join() + ' ' + p.lost(), '{"ended":"","from":"/a/two/"} ', 'at the first poll:');
  // a page that came into the frame as that was said had no listener yet
  f.told.length = 0;
  f.load();
  p.says(null);
  eq([...new Set(f.told)].join(), JSON.stringify({ ended: '', place: at, from: '/a/two/' }), 'said again as it is loaded, and as it asks:');
  // signed out, then harness gone, and a session as it is there again
  const g = frameOf(), q = await appPage(g), st = { session: 'none' };
  q.says(at);
  restarted(q, st);
  await q.poll();
  st.down = true;
  await q.poll();
  await q.poll();
  g.told.length = 0;
  Object.assign(st, { session: 'new', down: false });
  await q.poll();
  eq(g.told.join() + ' ' + q.lost(), '{"ended":"","from":"/a/two/"} ', 'after harness was away:');
});

await check('shell.js: "Signed out" is said where there is no session, not of another answer', async () => {
  for (const no of [{ status: 404, body: { error: 'not here' } }, { status: 500, body: { error: 'harness could not answer (OutOfMemory).' } }]) {
    const f = frameOf(), p = await appPage(f), st = { session: no };
    p.says({ at: '', state: null });
    f.told.length = 0;
    restarted(p, st);
    await p.poll();
    eq(p.lost() + f.told.join(), '', no.status + ', at first nothing is said:');
    await p.poll();
    eq(p.lost() + f.told.join(), "harness isn't answering. Trying again…", no.status + ', then what every page says:');
    st.session = 'none';
    await p.poll();
    eq(p.lost() + ' ' + f.told.join(), 'Signed out. Open the desk from the Gweyn Harness app. {"ended":"signed out."}', no.status + ', no session:');
    // a session, and an answer for this page that isn't one
    Object.assign(st, { session: 'new', page: no });
    await p.poll();
    await p.poll();
    eq(p.lost() + ' ' + f.told.slice(-1), "harness isn't answering. Trying again… {\"ended\":\"\"}", no.status + ', for the page itself:');
    delete st.page;
    await p.poll();
    eq(p.lost() + ' ' + f.told.slice(-1), ' {"ended":"","from":"/a/two/"}', no.status + ', there:');
  }
});

await check("shell.js: a page opened by a link says the link is an old one, to its app too, and looks for no session", async () => {
  const f = frameOf(), p = await appPage(f, null, { location: { pathname: '/s/one/log', search: '' } });
  f.told.length = 0;
  p.answer = () => ({ status: 404, body: 'This link is from an earlier start of harness. Ask for the app again.' });
  await p.poll();
  await p.poll();
  eq(p.lost() + ' ' + f.told.join(), 'This link is from an earlier start of harness. Ask for the app again. {"ended":"this link is from an earlier start of harness."}', 'said:');
  eq(p.fetched.some((u) => u.startsWith('/desk')), false, 'it asks the desk for nothing:');
});

await check("shell.js: the link its app's page came by is kept as it is: the new one once that page is loaded anew, and not before", async () => {
  const at = { at: '#run-9', state: null };
  for (const spoke of [true, false]) {
    const f = frameOf(), p = await appPage(f);
    if (spoke) p.says(at);
    restarted(p, { session: 'new' });
    await p.poll();
    eq(f.sent.join() + ' ' + p.win.history.state.by, spoke ? ' /a/one/?in=page&view=' : '/a/two/?in=page&view= /a/two/?in=page&view=', spoke ? 'an app that spoke stays:' : 'one that didn\'t is loaded by the new link:');
  }
});

// the browser's word on how the page was come to
const came = (type) => ({ performance: { now: () => 0, getEntriesByType: (k) => (k === 'navigation' ? [{ type }] : []) } });
const TODAY = '/a/one/?in=page&view=', DIDNT = "off | The Log didn't load. | Try again";

await check("shell.js: a frame that Back led to an address of an earlier start gets today's", async () => {
  const f = frameOf(), p = await appPage(f), at = { at: '', state: { words: 'gate' } };
  p.says(null);
  f.load();
  p.says(at);
  await p.elapse();
  eq(f.sent.join() + f.seen(), 'spoke', 'an app that spoke before its load is left alone, and in view:');
  f.load();
  eq(f.seen(), '-', 'a page without a word is not in view:');
  eq(f.told[f.told.length - 1], JSON.stringify({ ended: '', place: at }), 'and is asked:');
  p.says(at);
  await p.elapse();
  eq(f.sent.join() + f.seen(), 'spoke', 'one that answers is left alone:');
  f.load();
  await p.elapse();
  eq(f.sent.join(), TODAY, 'one that doesn\'t is loaded anew:');
  p.says(null);
  eq(f.told[f.told.length - 1], JSON.stringify({ ended: '', place: at }), 'and told where it was:');
  f.load();
  await p.elapse();
  eq(f.sent.length + ' ' + f.seen(), '1 spoke', 'once:');
});

await check('shell.js: an app that says no word is sent on once, whether its load was before or after the script; then the page says so', async () => {
  const at = { at: '#run-9', state: { words: '', typed: '', all: false } };
  for (const how of ['before', 'after', 'never']) {
    const f = frameOf(), p = await appPage(f, { app: at, by: TODAY }, came('back_forward'));
    eq(f.seen() + f.sent.join(), '-', 'load ' + how + ', at first:');
    if (how === 'after') f.load();
    if (how !== 'never') p.win.fire('load');
    eq(p.timeouts.some((t) => t.fn && t.ms === 8000), how === 'never', 'load ' + how + ', the long wait:');
    await p.elapse();
    eq(f.sent.join() + ' ' + f.seen(), TODAY + ' - | Loading…', 'load ' + how + ', sent on:');
    f.load();
    await p.elapse();
    eq(f.sent.length + ' ' + f.seen(), '1 ' + DIDNT, 'load ' + how + ', silent all the same:');
    await p.elapse();
    eq(f.sent.length, 1, 'load ' + how + ', and not again by itself:');
    f.beside[0].children[1].click();
    eq(f.sent.length + ' ' + f.seen(), '2 - | Loading…', 'load ' + how + ', "Try again":');
    p.says(null);
    eq(f.seen() + f.told[f.told.length - 1], 'spoke' + JSON.stringify({ ended: '', place: at }), 'load ' + how + ', there, where it was:');
    f.load();
    await p.elapse();
    eq(f.sent.length + ' ' + f.seen(), '2 spoke', 'load ' + how + ', it stays:');
  }
  // the load of what it was sent on to isn't told either
  const f = frameOf(), p = await appPage(f), waits = (ms) => p.timeouts.filter((t) => t.fn && t.ms === ms).length;
  // (the waits a load begins)
  const loads = () => { const was = [waits(500), waits(1000)]; f.load(); return (waits(500) - was[0]) + ' ' + (waits(1000) - was[1]); };
  p.says(at);
  f.load();
  // (the second is the one until "Loading…")
  eq(loads(), '1 1', 'a page without a word gets half a second:');
  // (the reader is in the frame)
  p.document.activeElement = f;
  f.focus = () => { p.document.activeElement = f; };
  await p.elapse();
  eq(f.sent.length + ' ' + waits(8000), '1 1', 'sent on, the long wait:');
  await p.elapse();
  eq(f.sent.length + ' ' + f.seen(), '1 ' + DIDNT, 'over:');
  const again = f.beside[0].children[1];
  eq(p.document.activeElement === again, true, 'the keys are on "Try again":');
  again.click();
  eq(p.document.activeElement === f, true, 'pressed, in the frame again:');
  eq(loads(), '0 1', 'sent on, one gets a second:');
  // the words are the app's name's
  for (const [title, words] of [['Files', "Files didn't load."], ['Inbox', "The Inbox didn't load."]]) {
    const f = frameOf(), p = await appPage(f);
    f.title = title;
    f.load();
    await p.elapse();
    f.load();
    await p.elapse();
    eq(f.seen(), 'off | ' + words + ' | Try again', title + ':');
  }
});

await check('shell.js: an app that is only slow is left alone once it spoke, also where its first word came before the script', async () => {
  const at = { at: '#run-9', state: null };
  // (the script comes after the app's first word, and before the load of its page, or after that)
  for (const order of ['word, load', 'load, word', 'word, window', 'window, word', 'question, load', 'load, question', 'question, window', 'window, question']) {
    const f = frameOf(), p = await appPage(f);
    for (const step of order.split(', ')) {
      if (step === 'word') p.says(at);
      if (step === 'question') p.says(null);
      if (step === 'load') f.load();
      if (step === 'window') p.win.fire('load');
    }
    await p.elapse();
    eq(f.sent.join() + f.seen(), 'spoke', order + ':');
    // a page without a word after it is known for one
    f.load();
    eq(f.seen(), '-', order + ', then Back to an old address:');
    await p.elapse();
    eq(f.sent.length, 1, order + ', sent on:');
  }
  // a second without a word: "Loading…"; its word takes that away, however late
  const f = frameOf(), p = await appPage(f);
  p.timeouts.filter((t) => t.fn && t.ms === 1000).forEach((t) => t.fn());
  eq(f.seen(), '- | Loading…', 'after a second:');
  p.says(null);
  eq(f.seen(), 'spoke', 'its word:');
});

await check("shell.js: Back to a page whose app is known to be of an earlier start goes to today's as soon as that is loaded; so does an owner's app", async () => {
  const at = { at: '#run-9', state: null };
  for (const own of [true, false]) for (const [type, by, sent] of [['back_forward', '/a/old/', TODAY], ['back_forward', TODAY, ''], ['reload', '/a/old/', ''], ['navigate', '/a/old/', '']]) {
    const f = frameOf(own ? {} : { 'data-app': 'notes', 'data-version': '3' }), p = await appPage(f, { app: own ? at : null, by }, came(type)), name = (own ? 'Log' : 'an owner\'s app') + ', ' + type + ', ' + by;
    eq(f.sent.join(), '', name + ', what is asked of a frame before its load is dropped:');
    eq(p.win.history.state.by, TODAY, name + ', kept from then on:');
    // (its load, or the window's where that one wasn't heard)
    if (own) f.load();
    p.win.fire('load');
    eq(f.sent.join(), sent, name + ':');
    if (!own) {
      f.load();
      eq(f.sent.join(), sent, name + ', once:');
    }
    if (!own || !sent) continue;
    p.says(null);
    eq(f.told[f.told.length - 1], JSON.stringify({ ended: '', place: at }), name + ', told where it was:');
    f.load();
    p.says(at);
    await p.elapse();
    eq(f.sent.length + ' ' + f.seen(), '1 spoke', name + ', once:');
  }
});

await check("shell.js: an app that says no word while harness isn't answering is sent on when it answers again", async () => {
  const f = frameOf(), p = await appPage(f), read = p.answer;
  p.says(null);
  f.load();
  p.answer = () => { throw new Error('gone'); };
  await p.poll();
  await p.poll();
  f.load();
  await p.elapse();
  eq(f.sent.length + ' ' + f.seen(), '0 ' + DIDNT, 'meanwhile:');
  p.answer = read;
  await p.poll();
  await p.elapse();
  eq(f.sent.length + ' ' + f.seen(), '1 - | Loading…', 'then:');
});

await check('shell.js: its line over the app\'s foot is told to the app by its height, and that it went', async () => {
  const f = frameOf(), p = await appPage(f, null, { innerWidth: 390 }), read = p.answer;
  f.getBoundingClientRect = () => ({ top: 45, bottom: 800 });
  p.document.placeOf = (e) => (e.className === 'lost' ? { top: 768, bottom: 800, height: 32, left: 0, right: 390 } : p.document.place);
  f.told.length = 0;
  p.answer = () => { throw new Error('gone'); };
  await p.poll();
  eq(f.told.join(), '', 'one miss:');
  await p.poll();
  eq(p.lost() + ' ' + f.told.join(), "harness isn't answering. Trying again… {\"under\":32}", 'at the foot:');
  f.told.length = 0;
  f.load();
  eq(f.told.join(), '{"ended":"","place":null,"under":32}', 'an app that is loaded meanwhile:');
  f.told.length = 0;
  p.win.innerWidth = 1280;
  p.win.fire('resize');
  eq(f.told.join(), '{"under":0}', 'in the header, where it has the room:');
  p.win.innerWidth = 390;
  p.win.fire('resize');
  p.answer = read;
  await p.poll();
  eq(p.lost() + f.told.join(), '{"under":0},{"under":32},{"under":0}', 'gone again:');
  // of half a pixel the app's own line lies under this one: no slit between them
  p.answer = () => { throw new Error('gone'); };
  p.document.placeOf = (e) => (e.className === 'lost' ? { top: 767.5, bottom: 800, height: 32.5, left: 0, right: 390 } : p.document.place);
  f.told.length = 0;
  await p.poll();
  await p.poll();
  eq(f.told.join(), '{"under":32}', '32.5 px high:');
});

await check('inbox/app.js: while an urgent alert is open "No open items." is not all it says; the desk, the bar and the Inbox have the same words', async () => {
  const p = await inbox([], { alerts: 1 });
  eq(p.el('state').textContent + ' ' + p.el('alerts').textContent, 'No open items. ' + ALERT, 'one:');
  eq(p.el('alerts').hidden, false, 'shown:');
  p.state.alerts = 2;
  await p.poll();
  eq(p.el('alerts').textContent, ALERTS, 'a changed count alone is drawn:');
  p.state.items = [item(11, 'open')];
  await p.poll();
  eq(p.el('alerts').hidden + p.el('alerts').textContent, 'true', 'with an item the list says enough:');
  p.state.items = [];
  p.state.alerts = 0;
  await p.poll();
  eq(p.el('alerts').hidden, true, 'someone is on it:');
  for (const f of ['../src/desk/desk.js', SHELL, INBOX]) {
    const src = readFileSync(here(f), 'utf8');
    for (const x of ['n === 1 ? "1 urgent alert open" : n + " urgent alerts open"', 'n === 1 ? "Answer it in Telegram, or under Needs you when it asks." : "Answer them in Telegram, or under Needs you when they ask."', '". " + alertsHow(']) if (!src.includes(x)) throw new Error(f + ' lacks ' + x);
  }
});

// ---- the Files app: what a path's answer is drawn as ----

const FILES = '../src/apps/files/app.js', LOG = '../src/apps/log/app.js';
async function files(tree, win) {
  const p = page(FILES, false, (url) => {
    const path = decodeURIComponent(String(url).split('path=')[1] || '');
    const e = tree[path];
    if (!e) return { status: 404, body: { error: 'no such file or folder' } };
    if (e.gone) throw new Error('gone');
    if (e.never) return e;
    if (e.failing) return { status: 500, body: { error: 'harness could not answer (OutOfMemory).' } };
    if ('raw' in e) return e.raw;
    if (e.error) return { status: 403, body: { error: e.error } };
    return { path, ...e };
  }, '', win ? { window: win, location: win.location, performance: win.performance } : {});
  await p.settle();
  p.tree = tree;
  p.rows = () => p.el('entries').children.map((li) => li.children[0]);
  p.trail = () => p.el('crumbs').children.map((pair) => pair.textContent).join(' ');
  p.last = () => { const pairs = p.el('crumbs').children; const pair = pairs[pairs.length - 1]; return pair.children[pair.children.length - 1]; };
  p.open = async (name) => { p.press(p.rows().find((b) => b.getAttribute('data-name') === name)); await p.settle(); };
  return p;
}
// a frame's window with its history: `past`, what a page loaded before left there
function framed(past = [{ url: '', state: null }]) {
  const list = past.map((e) => ({ ...e })), ears = {};
  let at = list.length - 1;
  let y = 0;
  const hash = (url) => (url === '#' ? '' : url), go = () => { win.location.hash = list[at].url; (ears.popstate || []).forEach((fn) => fn({ state: list[at].state })); };
  const win = {
    // (no further than what is laid out goes: `end`, the most it can be scrolled)
    get scrollY() { return Math.min(y, win.end()); }, set scrollY(v) { y = v; }, end: () => Infinity, innerHeight: 700, moves: 0, list,
    scrollTo(x, to) { this.moves += 1; to = Math.max(0, Math.min(to, this.end())); if (to !== this.scrollY) { this.scrollY = to; this.fire('scroll'); } },
    scrollBy(x, y) { if (y) this.scrollTo(0, this.scrollY + y); },
    addEventListener(kind, fn) { (ears[kind] = ears[kind] || []).push(fn); },
    fire(kind, e = {}) { (ears[kind] || []).forEach((fn) => fn(e)); },
    location: { hash: list[at].url },
    history: {
      get state() { return list[at].state; },
      pushState(state, title, url) { url = hash(url); list.splice(at + 1, list.length, { url, state }); at += 1; win.location.hash = url; },
      replaceState(state, title, url) { list[at].state = JSON.parse(JSON.stringify(state)); if (url != null) win.location.hash = list[at].url = hash(url); },
      back() { at -= 1; go(); },
      forward() { at += 1; go(); },
    },
  };
  win.parent = win;
  return win;
}
// the page as the browser loads it for Back or Forward, and for anything else
const byWay = (type) => ({ getEntriesByType: (kind) => (kind === 'navigation' ? [{ type }] : []) });
const folder = (...entries) => ({ kind: 'folder', entries: entries.map(([name, size]) => ({ name, kind: size == null ? 'folder' : 'file', size: size || 0 })) });

await check('files/app.js: a folder is rows that open, each with what it is; sizes have one decimal and never ".0"; the trail leads back', async () => {
  const p = await files({
    '': folder(['reports'], ['notes.md', 4812], ['data.bin', 20480], ['big.tar', 3565158], ['one.md', 1048576], ['todo.txt', 0], ['small', 812]),
    reports: folder(['boiler']),
    'reports/boiler': { kind: 'folder', more: true, entries: [{ name: 'a.md', kind: 'file', size: 1 }, { name: 'b.md', kind: 'file', size: 2 }] },
  });
  eq(p.rows().map((b) => b.tagName + ' ' + b.children.map((c) => c.textContent).join(' | ')).join('; '), 'BUTTON reports | Folder; BUTTON notes.md | 4.7 KB; BUTTON data.bin | 20 KB; BUTTON big.tar | 3.4 MB; BUTTON one.md | 1 MB; BUTTON todo.txt | 0 B; BUTTON small | 812 B', 'the rows:');
  eq(plain(p.el('state').textContent), '1 folder · 6 files', 'the count:');
  eq(p.trail(), 'Workspace', 'the trail at the top:');
  eq(p.last().tagName + ' ' + p.last().getAttribute('aria-current'), 'SPAN page', 'where this is, is no button:');
  await p.open('reports');
  await p.open('boiler');
  eq(p.fetched[p.fetched.length - 1], 'api/files?path=reports%2Fboiler', 'asked for:');
  eq(p.trail(), 'Workspace /reports /boiler', 'the trail, each "/" with the part after it:');
  // a folder with more than an answer carries says so
  eq(plain(p.el('state').textContent), '2 files · not all are listed (the folder has more than 2)', 'a folder cut short:');
  // up the trail
  p.press(p.el('crumbs').children[1].querySelector('button'));
  await p.settle();
  eq(p.trail(), 'Workspace /reports', 'after a press on "reports":');
  eq(p.rows().length, 1, 'its rows:');
});

await check('files/app.js: a file, an empty one, and what is not shown, each said in one sentence with its stop', async () => {
  const p = await files({
    '': folder(['empty'], ['linked'], ['both'], ['secret'], ['a.txt', 4], ['none.txt', 0], ['big.tar', 3565158], ['data.bin', 20480], ['lost.txt', 9], ['gone.txt', 9]),
    empty: folder(),
    linked: { ...folder(), links: 1 },
    both: { ...folder(['sub'], ['x.txt', 1]), links: 2 },
    secret: { error: "refused by the gate: an app's reads are not asked; a rule can allow this path" },
    'a.txt': { kind: 'file', size: 4, text: 'a\nb\n' },
    'none.txt': { kind: 'file', size: 0, text: '' },
    'big.tar': { kind: 'big', size: 3565158 },
    'data.bin': { kind: 'binary', size: 20480 },
    'gone.txt': { gone: true },
  });
  const back = async () => { p.press(p.el('crumbs').children[0].querySelector('button')); await p.settle(); };
  await p.open('empty');
  eq(p.el('state').textContent, 'This folder is empty.', 'an empty folder:');
  await back();
  await p.open('linked');
  eq(plain(p.el('state').textContent), '1 link, not shown', 'a folder of links alone:');
  await back();
  await p.open('both');
  eq(plain(p.el('state').textContent), '1 folder · 1 file · 2 links, not shown', 'links beside the rest:');
  await back();
  await p.open('a.txt');
  eq(plain(p.el('state').textContent), '4 B · 2 lines', 'a file (its last line\'s own end starts no third line):');
  eq(p.el('text').children.map((row) => row.children.map((c) => c.textContent).join(':')).join(' '), '1:a 2:b', 'its lines:');
  await back();
  await p.open('none.txt');
  eq(p.el('state').textContent, 'This file is empty.', 'an empty file:');
  eq(p.el('text').hidden, true, 'with no lone line number:');
  await back();
  await p.open('big.tar');
  eq(p.el('state').textContent, 'Not shown here: over 1 MB (3.4 MB).', 'over 1 MB:');
  eq(p.el('note').hidden + ' ' + p.el('note').textContent, 'false In the workspace folder: big.tar', 'with where it lies:');
  await back();
  eq(p.el('note').hidden, true, 'the note goes with it:');
  await p.open('data.bin');
  eq(p.el('state').textContent, 'Not shown here: not text (20 KB).', 'not text:');
  await back();
  // refused: harness's words have a colon of their own, so they follow as a sentence
  await p.open('secret');
  eq(p.el('state').textContent, "Not shown. Refused by the gate: an app's reads are not asked; a rule can allow this path.", 'refused:');
  eq(p.el('state').className, 'state bad', 'as a failure:');
  eq(p.rows().length, 0, 'no rows of the folder before under it:');
  eq(p.last().tagName + ' ' + p.last().textContent, 'BUTTON secret', 'the last part asks once more:');
  await back();
  await p.open('lost.txt');
  eq(p.el('state').textContent, 'Not shown: no such file or folder.', 'not there:');
  await back();
  await p.open('gone.txt');
  const gone = "Not shown: harness isn't answering. Trying again…";
  eq(p.el('state').textContent, gone, 'harness gone:');
  // it asks again by itself; a miss changes nothing, an answer is drawn
  const last = p.last(), asks = p.fetched.length;
  await p.elapse();
  eq(p.fetched.length, asks + 1, 'asked again:');
  eq(p.el('state').textContent + ' ' + (p.last() === last), gone + ' true', 'still gone, and the page as it was:');
  p.tree['gone.txt'] = { kind: 'file', size: 9, text: 'here now\n' };
  await p.elapse();
  eq(plain(p.el('state').textContent) + ' ' + p.last().tagName, '9 B · 1 line SPAN', 'back:');
  // the reader went elsewhere meanwhile: the path that was asked for does not come over it
  p.tree['gone.txt'] = { gone: true };
  await back();
  await p.open('gone.txt');
  await back();
  const n = p.fetched.length;
  await p.elapse();
  eq(p.fetched.length, n, 'no more asks for a path that was left:');
  eq(p.trail(), 'Workspace', 'the folder stays:');
});

await check("files/app.js: an error of harness's own is asked again as no answer is; a refusal is not; the first opening says that the folder didn't load", async () => {
  const broken = "The folder didn't load: harness could not answer (OutOfMemory). Trying again…";
  const p = await files({ '': { failing: true } });
  eq(p.el('state').textContent, broken, 'the first opening:');
  eq(p.el('state').className, 'state bad', 'as a failure:');
  let asks = p.fetched.length;
  await p.elapse();
  eq(p.fetched.length, asks + 1, 'asked again:');
  eq(p.el('state').textContent, broken, 'the same words:');
  // harness goes meanwhile: the words follow what happened last
  p.tree[''] = { gone: true };
  await p.elapse();
  eq(p.el('state').textContent, "The folder didn't load: harness isn't answering. Trying again…", 'gone meanwhile:');
  p.tree[''] = folder(['a.txt', 4], ['b.txt', 4]);
  p.tree['a.txt'] = { failing: true };
  p.tree['b.txt'] = { error: 'not listed in reads' };
  await p.elapse();
  eq(plain(p.el('state').textContent) + ' ' + p.el('state').className, '2 files state', 'back by itself:');
  // a file pressed later
  await p.open('a.txt');
  eq(p.el('state').textContent, 'Not shown: harness could not answer (OutOfMemory). Trying again…', 'a file:');
  const last = p.last();
  await p.elapse();
  eq(p.last() === last, true, 'the page stays as it was meanwhile:');
  p.tree['a.txt'] = { kind: 'file', size: 4, text: 'a\nb\n' };
  await p.elapse();
  eq(plain(p.el('state').textContent), '4 B · 2 lines', 'then the file:');
  // what isn't harness's answer at all (`null`, another shape) is none: asked again, here and at the first opening
  p.press(p.el('crumbs').children[0].querySelector('button'));
  await p.settle();
  for (const raw of [null, {}, []]) {
    p.tree['a.txt'] = { raw };
    await p.open('a.txt');
    eq(p.el('state').textContent, "Not shown: It didn't work. Trying again…", 'no answer of its own:');
    p.tree['a.txt'] = { kind: 'file', size: 4, text: 'a\nb\n' };
    await p.elapse();
    eq(plain(p.el('state').textContent), '4 B · 2 lines', 'then the file:');
    p.press(p.el('crumbs').children[0].querySelector('button'));
    await p.settle();
    const first = await files({ '': { raw } });
    eq(first.el('state').textContent, "The folder didn't load: It didn't work. Trying again…", 'the first opening:');
    first.tree[''] = folder(['a.txt', 4]);
    await first.elapse();
    eq(plain(first.el('state').textContent), '1 file', 'back by itself:');
  }
  // a refusal is an answer: not asked again
  await p.settle();
  await p.open('b.txt');
  eq(p.el('state').textContent, 'Not shown: not listed in reads.', 'refused:');
  asks = p.fetched.length;
  await p.elapse();
  eq(p.fetched.length, asks, 'not asked again:');
});

// What harness writes as a code (`visible` in askshow.zig), from the ranges in
// its own two functions: the page's set is checked against them, not against a copy.
const ZIG = readFileSync(here('../src/askshow.zig'), 'utf8');
function ranges(fn) {
  const at = ZIG.indexOf('fn ' + fn + '(cp: u21) bool {');
  if (at < 0) throw new Error('askshow.zig has no ' + fn);
  const body = ZIG.slice(at, ZIG.indexOf('\n}', at)).replace(/\/\/.*/g, '');
  const out = [];
  for (const [, arm] of body.matchAll(/([^{};>]*)=> true,/g)) for (const [, lo, hi] of arm.matchAll(/(0x[0-9a-f]+|\b\d+)(?:\.\.\.(0x[0-9a-f]+))?/gi)) out.push([Number(lo), Number(hi || lo)]);
  if (out.length < 5) throw new Error('could not read ' + fn);
  return (cp) => out.some(([lo, hi]) => cp >= lo && cp <= hi);
}
const spelled = (cp) => '\\u{' + cp.toString(16).toUpperCase().padStart(4, '0') + '}';
const hides = ranges('hides'), takes = ranges('takesSelector');
function visible(s) {
  const all = [...s].map((c) => c.codePointAt(0));
  return all.map((cp, i) => (hides(cp) && !(cp === 13 && all[i + 1] === 10) && !((cp === 0xfe0e || cp === 0xfe0f) && i > 0 && takes(all[i - 1])) ? spelled(cp) : String.fromCodePoint(cp))).join('');
}

await check('files/app.js: every character that hides or reorders text is shown as its code, the same ones as in what harness asks', async () => {
  // (a picture's own words are its path as shown: any text can be put through it whole)
  const p = await files({ '': folder(['a', 1]), a: { kind: 'image', mime: 'image/png', data: '', size: 1 } });
  const shown = async (s) => { p.tree.a = { ...p.tree.a, path: s }; await p.open('a'); const got = p.el('image').alt; p.press(p.el('crumbs').children[0].querySelector('button')); await p.settle(); return got; };
  const same = async (s, what) => { const got = await shown(s), want = visible(s); if (got !== want) { let i = 0; while (got[i] === want[i]) i++; throw new Error(what + ': at ' + i + ' expected ' + JSON.stringify(want.slice(i, i + 20)) + ', got ' + JSON.stringify(got.slice(i, i + 20))); } };
  // each character there is, alone, then with an emoji's selector after it
  let alone = '', emoji = '', words = '';
  for (let cp = 0; cp <= 0x10ffff; cp++) if (cp < 0xd800 || cp > 0xdfff) { const c = String.fromCodePoint(cp); alone += 'x' + c; if (cp < 0x20000) { emoji += c + '\ufe0f'; words += c + '\ufe0e'; } }
  await same(alone, 'alone');
  await same(emoji, 'before U+FE0F');
  await same(words, 'before U+FE0E');
  // the cases of askshow.zig's own tests, as written there
  const as = async (s, want) => { eq(visible(s), want, 'askshow.zig:'); eq(await shown(s), want, 'Files:'); };
  for (const s of ['shell: echo hi\n\tand Krak\u00f3w\r\n', 'Krak\u00f3w \u6771\u4eac a\u00a0b \u00fc', 'love \u2764\ufe0f', '\u263a\ufe0e ok', 'sun \u2600\ufe0f, \u{1f44d}\ufe0f', 'text: \u00a9\ufe0e']) await as(s, s);
  await as('to: eve\u202emoc.elpmaxe@nna', 'to: eve\\u{202E}moc.elpmaxe@nna');
  await as('a\u200bb\rc\x1b[2Jd\u{e0041}', 'a\\u{200B}b\\u{000D}c\\u{001B}[2Jd\\u{E0041}');
  for (const cp of [0x7f, 0x85, 0x9f, 0x34f, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180b, 0x180c, 0x180d, 0x180e, 0x180f, 0x200b, 0x200c, 0x200d, 0x200e, 0x200f, 0x2028, 0x2029, 0x202a, 0x202e, 0x2060, 0x2064, 0x2066, 0x2069, 0x2800, 0x3164, 0xfe00, 0xfe0f, 0xfeff, 0xffa0, 0x1d173, 0x1d17a, 0xe0000, 0xe0041, 0xe007f, 0xe0100, 0xe01ef]) await as('a' + String.fromCodePoint(cp) + 'b', 'a' + spelled(cp) + 'b');
  for (const [s, want] of [['\ufe0fx', '\\u{FE0F}x'], ['a\ufe0f1\ufe0e', 'a\\u{FE0F}1\\u{FE0E}'], ['\u00e9\ufe0f', '\u00e9\\u{FE0F}'], ['\u2764\ufe0f\ufe0f', '\u2764\ufe0f\\u{FE0F}'], ['\u200b\ufe0f', '\\u{200B}\\u{FE0F}'], ['to: \ufe0feve', 'to: \\u{FE0F}eve'], ['\u2764\ufe00', '\u2764\\u{FE00}'], ['a\rb', 'a\\u{000D}b'], ['a\r\r\nb', 'a\\u{000D}\r\nb']]) await as(s, want);
});

await check('files/app.js: a code is an element of its own, in a row, the trail and the text; a path is asked for by its real name', async () => {
  const evil = 'invoice\u202efdp.exe', dir = 'di\u200br';
  const p = await files({
    '': folder([dir], [evil, 9], ['plain.txt', 9], ['\u200b.iso', 4e9]),
    [dir]: folder(['in.txt', 2]),
    [evil]: { kind: 'file', size: 9, text: 'if admin\u202e then\u200b\ttab\r\nlove \u2764\ufe0f and typed \\u{202E}\nlone \r return\nlast\u00ad\u{e0041}\r\r\n' },
    '\u200b.iso': { kind: 'big', size: 4e9 },
  });
  const codes = (e) => e.querySelectorAll('.spelled').map((c) => c.textContent + '=' + c.getAttribute('data-is').codePointAt(0).toString(16)).join(' ');
  const names = p.rows().map((b) => b.children[0]);
  eq(names.map((e) => e.textContent).join(' | '), 'di\\u{200B}r | invoice\\u{202E}fdp.exe | plain.txt | \\u{200B}.iso', 'the rows:');
  eq(names.map(codes).join(' | '), '\\u{200B}=200b | \\u{202E}=202e |  | \\u{200B}=200b', 'their codes:');
  await p.open(evil);
  eq(p.fetched[p.fetched.length - 1], 'api/files?path=' + encodeURIComponent(evil), 'asked for:');
  eq(p.last().textContent + ' ' + codes(p.last()), 'invoice\\u{202E}fdp.exe \\u{202E}=202e', 'the heading:');
  const lines = p.el('text').children.map((row) => row.children[1]);
  eq(lines.map((l) => l.textContent).join('\n'), 'if admin\\u{202E} then\\u{200B}\ttab\nlove \u2764\ufe0f and typed \\u{202E}\nlone \\u{000D} return\nlast\\u{00AD}\\u{E0041}\\u{000D}', 'the lines:');
  // (the letters typed in line 2 are no code)
  eq(lines.map(codes).join(' | '), '\\u{202E}=202e \\u{200B}=200b |  | \\u{000D}=d | \\u{00AD}=ad \\u{E0041}=e0041 \\u{000D}=d', 'their codes:');
  p.press(p.el('crumbs').children[0].querySelector('button'));
  await p.settle();
  await p.open(dir);
  await p.open('in.txt');
  eq(p.fetched[p.fetched.length - 1], 'api/files?path=' + encodeURIComponent(dir + '/in.txt'), 'in a folder with one:');
  p.press(p.el('crumbs').children[1].querySelector('button'));
  await p.settle();
  eq(p.fetched[p.fetched.length - 1], 'api/files?path=' + encodeURIComponent(dir), 'up the trail:');
  p.press(p.el('crumbs').children[0].querySelector('button'));
  await p.settle();
  await p.open('\u200b.iso');
  eq(p.el('note').textContent + ' ' + codes(p.el('note')), 'In the workspace folder: \\u{200B}.iso \\u{200B}=200b', 'where it lies:');
});

await check('files/app.js: the second press of a double press opens nothing, nor does one in the first half second of a list, nor Enter held down', async () => {
  const p = await files({ '': folder(['a'], ['b']), a: folder(['x']), 'a/x': folder(['deep']), b: folder() });
  const where = () => p.trail().replace(/[^A-Za-z0-9]+/g, ' ').trim();
  p.press(p.rows()[0]);
  await p.settle();
  eq(where(), 'Workspace a', 'the first press opens:');
  // what comes at once after it, on the row that is there now
  p.rows()[0].fire('click', { detail: 2 });
  p.rows()[0].fire('click', { detail: 1 });
  p.later(400);
  p.rows()[0].fire('click', { detail: 1 });
  p.el('crumbs').children[0].querySelector('button').fire('click', { detail: 2 });
  await p.settle();
  eq(where(), 'Workspace a', 'the next ones are dropped:');
  let stopped = 0;
  const ev = (more) => ({ preventDefault() { stopped += 1; }, ...more });
  const down = (target, detail) => p.listeners.mousedown.forEach((fn) => fn(ev({ target, detail })));
  down(p.rows()[0], 1);
  eq(stopped, 1, 'and do not take the focus:');
  down(p.el('text'), 2);
  eq(stopped, 2, 'nor does the second of two that began on a row, wherever it falls:');
  // what is no row takes its press at once: a file's text, a folder of the trail
  down(p.el('text'), 1);
  down(p.el('text'), 2);
  down(p.el('crumbs').children[0].querySelector('button'), 1);
  eq(stopped, 2, "a press on the page's text or in the trail:");
  down(p.el('crumbs'), 2);
  eq(stopped, 3, 'the second of two that began in the trail:');
  stopped = 1;
  p.later(600);
  down(p.rows()[0], 1);
  eq(stopped, 1, 'later a press does:');
  // a slow double press is still one
  p.rows()[0].fire('click', { detail: 2 });
  await p.settle();
  eq(where(), 'Workspace a', 'the second of two:');
  p.rows()[0].fire('click', { detail: 1 });
  await p.settle();
  eq(where(), 'Workspace a x', 'a press of its own opens:');
  p.listeners.keydown.forEach((fn) => { fn(ev({ key: 'Enter', repeat: true })); fn(ev({ key: 'Enter', repeat: false })); fn(ev({ key: 'ArrowDown', repeat: true })); });
  eq(stopped, 2, 'Enter held down, and that alone:');
});

await check('files/app.js: the trail takes a press at once, but waits where the page was moved with the new list', async () => {
  const win = {
    scrollY: 0,
    scrollTo(x, y) { this.scrollY = y; },
    addEventListener() {},
    location: { hash: '' },
    history: { pushState(state, title, url) { win.location.hash = url; } },
  };
  win.parent = win;
  const p = await files({ '': folder(['a']), a: folder(['x']) }, win);
  const where = () => p.trail().replace(/[^A-Za-z0-9]+/g, ' ').trim();
  const up = async (detail) => { p.el('crumbs').children[0].querySelector('button').fire('click', { detail }); await p.settle(); };
  await p.open('a');
  eq(where(), 'Workspace a', 'the folder opens:');
  await up(2);
  eq(where(), 'Workspace a', 'the second of two:');
  await up(1);
  eq(where(), 'Workspace', 'a press of its own, at once:');
  p.later(600);
  win.scrollY = 300;
  await p.open('a');
  eq(win.scrollY, 0, 'a folder opens at its top:');
  await up(1);
  eq(where(), 'Workspace a', 'the page was moved:');
  p.later(600);
  await up(1);
  eq(where(), 'Workspace', 'and half a second later:');
  eq(win.scrollY, 300, 'back where the reader was:');
  // the focus goes along, but not while the keyboard is in another part of the window
  p.later(600);
  const row = p.document.activeElement;
  eq(row.getAttribute('data-name'), 'a', 'the focus is on the folder the reader came out of:');
  p.elsewhere = true;
  await p.open('a');
  eq(where(), 'Workspace a', 'the folder opens:');
  eq(p.document.activeElement === p.last(), false, 'the focus is not taken to its name:');
  p.later(600);
  p.elsewhere = false;
  await up(1);
  p.later(600);
  await p.open('a');
  eq(p.document.activeElement === p.last(), true, 'and is, with the keyboard here:');
});

await check('files/app.js: the place in the page is kept with its address, so a page loaded anew stands where it was left', async () => {
  const tree = { '': folder(['a'], ['b.txt', 5]), a: folder(['x']), 'b.txt': { kind: 'file', size: 5, text: 'one\ntwo\n' } };
  const win = framed(), p = await files(tree, win);
  eq(win.moves, 0, 'loaded for the first time, nothing is scrolled:');
  win.scrollTo(0, 300);
  await p.elapse();
  await p.open('a');
  eq(win.scrollY, 0, 'a folder opens at its top:');
  win.scrollTo(0, 120);
  win.scrollTo(0, 140);
  await p.elapse();
  eq(JSON.stringify(win.list), '[{"url":"","state":{"y":300,"row":"a"}},{"url":"#a","state":{"y":140}}]', 'kept:');
  // loaded anew
  const again = framed(win.list), q = await files(tree, again);
  eq(again.location.hash + ' ' + again.scrollY, '#a 140', 'the same folder at the same place:');
  again.history.back();
  await q.settle();
  eq(again.location.hash + ' ' + again.scrollY, ' 300', 'and the one before it:');
  // left before the scroll was written
  again.history.forward();
  await q.settle();
  again.scrollTo(0, 75);
  again.fire('pagehide');
  eq(JSON.stringify(again.list[1].state), '{"y":75}', 'left at once:');
  again.history.back();
  await q.settle();
  // a path that was not read has no place of its own, but its state as every address
  tree['b.txt'] = { gone: true };
  await q.open('b.txt');
  again.scrollTo(0, 30);
  await q.elapse();
  eq(JSON.stringify(again.list[1]), '{"url":"#b.txt","state":{"y":0}}', 'not read:');
});

await check('files/app.js: Back after a load shows the list, also one that nobody scrolled, with the focus on the row that was pressed', async () => {
  const tree = { '': folder(['a.txt', 5], ['r'], ['z']), r: folder(['in.txt', 5]), z: folder(), 'a.txt': { kind: 'file', size: 5, text: 'one\n' }, 'r/in.txt': { kind: 'file', size: 5, text: 'two\n' } };
  const on = (q) => { const e = q.document.activeElement; return e ? e.getAttribute('data-name') || e.textContent : 'nowhere'; };
  const win = framed(), page = inPage(win), p = await files(tree, win);
  page.say({ ended: '', place: null });
  eq(JSON.stringify(win.list), '[{"url":"","state":{"y":0}}]', 'a state of its own before anything is done:');
  await p.open('r');
  await p.open('in.txt');
  eq(JSON.stringify(win.list), '[{"url":"","state":{"y":0,"row":"r"}},{"url":"#r","state":{"y":0,"row":"in.txt"}},{"url":"#r%2Fin.txt","state":{"y":0}}]', 'and every address after it:');
  eq(page.last(), '{"place":{"at":"#r%2Fin.txt","state":{"y":0}}}', 'told:');
  const kept = page.told[page.told.length - 1].place;
  // the page is loaded: the focus is nowhere; then Back, which loads this one anew too
  const came = async (list, type, place = kept) => { const w = framed(list), other = inPage(w); w.performance = byWay(type); w.parent.postMessage = (m) => { other.told.push(m); if (!m.place) other.say({ ended: '', place }); }; return [w, await files(tree, w), other]; };
  let [w, q] = await came([...win.list.slice(0, 2), { url: '', state: null }], 'navigate');
  eq(q.trail() + ', ' + on(q), 'Workspace /r /in.txt, nowhere', 'a load alone:');
  [w, q] = await came(win.list.slice(0, 2), 'back_forward');
  eq(q.trail() + ', ' + on(q), 'Workspace /r, in.txt', 'Back after it:');
  w.history.back();
  await q.settle();
  eq(q.trail() + ', ' + on(q), 'Workspace, r', 'and once more:');
  [w, q] = await came(win.list, 'back_forward');
  eq(q.trail() + ', ' + on(q), 'Workspace /r /in.txt, in.txt', 'Forward to a file: on the trail, as without a load:');
  // an address with no state (an older harness kept none)
  [w, q] = await came([{ url: '', state: null }], 'back_forward');
  eq(q.trail(), 'Workspace', 'Back to an address with no state stays there:');
  [w, q] = await came([{ url: '', state: null }], 'reload');
  eq(q.trail(), 'Workspace /r /in.txt', 'and a load goes to where the page stood:');
  // the row is gone
  delete tree.r;
  tree[''] = folder(['a.txt', 5], ['z']);
  [w, q] = await came(win.list.slice(0, 1), 'back_forward');
  eq(on(q), 'Workspace', 'the row gone: on the trail, never nowhere:');
  // pressed by the trail, there is no row
  [w, q] = await came([{ url: '#z', state: { y: 0, row: 'old' } }], 'back_forward', null);
  q.press(q.el('crumbs').children[0].querySelector('button'));
  await q.settle();
  eq(JSON.stringify(w.list), '[{"url":"#z","state":{"y":0}},{"url":"","state":{"y":0}}]', 'up the trail:');
});

await check("files/app.js: a row pressed while Back's answer is on its way leaves the step Back led to its own row and place", async () => {
  const tree = { '': folder(['a.txt', 5], ['r']), r: folder(['in.txt', 5], ['sub']), 'r/sub': folder(['deep.txt', 5]), 'r/in.txt': { kind: 'file', size: 5, text: 'two\n' } };
  const win = framed(), p = await files(tree, win);
  win.scrollTo(0, 40);
  await p.open('r');
  win.scrollTo(0, 90);
  const root = tree[''];
  tree[''] = { never: true };
  win.history.back();
  await p.settle();
  eq(p.trail(), 'Workspace /r', "Back's answer is on its way:");
  await p.open('sub');
  tree[''] = root;
  eq(p.trail(), 'Workspace /r /sub', 'the press is what counts:');
  eq(JSON.stringify(win.list), '[{"url":"","state":{"y":40,"row":"r"}},{"url":"#r%2Fsub","state":{"y":0}}]', 'the steps:');
  win.history.back();
  await p.settle();
  eq(p.trail() + ', ' + p.document.activeElement.getAttribute('data-name') + ', ' + win.scrollY, 'Workspace, r, 40', 'Back from there:');
  // read on there, the row stays with the step
  win.scrollTo(0, 60);
  await p.elapse();
  eq(JSON.stringify(win.list[0]), '{"url":"","state":{"y":60,"row":"r"}}', 'scrolled:');
});

// Files laid out as in a window: the trail, the line under it, then rows or lines of 40 px from 80 px on (`p.head()`)
function laid(p, win) {
  p.head = () => 80;
  const box = (top, height) => ({ top, bottom: top + height, left: 0, right: 800 });
  p.document.placeOf = (e) => {
    for (const id of ['entries', 'text']) {
      if (e === p.el(id)) return box(p.head() - win.scrollY, 40 * e.children.length);
      for (let x = e; x; x = x.parentNode) if (x.parentNode === p.el(id)) return box(p.head() + 40 * x.parentNode.children.indexOf(x) - win.scrollY, 40);
    }
    return box(-win.scrollY, 30);
  };
}
const many = (n) => folder(...Array.from({ length: n }, (_, i) => ['f-' + String(i).padStart(2, '0'), 5]));
const without = (e, ...names) => ({ ...e, entries: e.entries.filter((x) => !names.includes(x.name)) });

await check('files/app.js: come back to a folder whose row is gone, the focus is on the one in its place', async () => {
  const tree = { '': many(30) };
  for (const e of tree[''].entries) tree[e.name] = { kind: 'file', size: 5, text: 'one\n' };
  const win = framed(), p = await files(tree, win), on = () => p.document.activeElement && (p.document.activeElement.getAttribute('data-name') || p.document.activeElement.textContent);
  laid(p, win);
  p.document.keyboard = true;
  const visit = async (name, change) => { win.scrollTo(0, 400); await p.open(name); eq(on(), name, 'opened:'); change(); p.document.scrolled.length = 0; win.history.back(); await p.settle(); };
  await visit('f-15', () => {});
  eq(on(), 'f-15', 'still there:');
  eq(p.document.scrolled.length, 0, 'the page as it was left:');
  await visit('f-15', () => { tree[''] = without(tree[''], 'f-15'); });
  eq(on(), 'f-16', 'gone: the next one:');
  eq(p.document.scrolled.includes(p.document.activeElement), true, 'in view:');
  await visit('f-29', () => { tree[''] = without(tree[''], 'f-29', 'f-28'); });
  eq(on(), 'f-27', 'none after it: the one before:');
  await visit('f-20', () => { tree[''] = folder(['new']); });
  eq(on(), 'Workspace', 'none of them left: the trail:');
  // loaded anew the page does not know what stood there: the first row in view
  tree[''] = without(many(30), 'f-15');
  const again = framed([{ url: '', state: { y: 400 } }, { url: '#f-15', state: null }]), q = await files(tree, again);
  laid(q, again);
  again.history.back();
  await q.settle();
  eq(again.scrollY + ' ' + q.document.activeElement.getAttribute('data-name'), '400 f-08', 'after a load:');
});

await check('files/app.js: the file that is open is read again, every 20 s in sight and when the page is shown again; what is read stays in its place', async () => {
  const text = (...l) => ({ kind: 'file', size: l.length, text: l.map((x) => x + '\n').join('') });
  const body = Array.from({ length: 40 }, (_, i) => 'line ' + i), tree = { '': folder(['a.txt', 40]), 'a.txt': text(...body) };
  const win = framed([{ url: '#a.txt', state: null }]), p = await files(tree, win);
  laid(p, win);
  const lines = () => p.el('text').children.map((r) => r.children[1].textContent), state = () => plain(p.el('state').textContent) + (p.el('state').className === 'state bad' ? ' (bad)' : '');
  const again = async () => { const n = p.fetched.length; p.tick(); await p.settle(); return p.fetched.length - n; };
  eq(p.timers.map((t) => t.ms).join(), '20000', 'the page asks by itself, in ms:');
  win.scrollTo(0, 480);
  const rows = [...p.el('text').children], line10 = rows[10];
  // the same answer
  eq(await again(), 1, 'asked:');
  eq(p.el('text').children.every((r, i) => r === rows[i]) && p.el('text').children.length === 40, true, 'the same answer draws nothing:');
  // a line before it
  const changed = async (y, ...l) => {
    tree['a.txt'] = text(...l);
    await again();
    eq(lines().join('|'), l.join('|'), 'changed:');
    eq(p.el('text').children.map((r) => r.children[0].textContent).join(), l.map((_, i) => i + 1).join(), 'numbered:');
    eq(state(), l.length + ' B · ' + l.length + ' lines', 'counted:');
    eq(win.scrollY, y, 'the line in view stays where it is in the window:');
  };
  await changed(520, 'new first', ...body);
  eq(p.el('text').children[11] === line10, true, 'a line that is there still is the same one:');
  // at several places: one more before it, the one in view itself, one at the end
  await changed(560, 'a', 'b', ...body.slice(0, 10), 'changed', ...body.slice(11), 'new last');
  // all of it other: the page stays
  await changed(560, ...body.map((x) => x + '!'));
  // hidden: nothing is asked; shown: at once
  const n = p.fetched.length;
  p.show(false);
  p.tick();
  await p.settle();
  eq(p.fetched.length, n, 'nothing is asked while hidden:');
  tree['a.txt'] = text('short');
  p.show(true);
  await p.settle();
  eq(lines().join('|') + ' ' + state(), 'short 1 B · 1 line', 'shown again:');
  // gone, over what was read; and there again
  delete tree['a.txt'];
  await again();
  eq(lines().join('|') + ' ' + state(), 'short Not shown: no such file or folder. (bad)', 'gone:');
  tree['a.txt'] = text('short');
  await again();
  eq(lines().join('|') + ' ' + state(), 'short 1 B · 1 line', 'there again:');
  // no answer, one of something between, and an ended session change nothing (the header says it)
  for (const e of [{ gone: true }, { failing: true }, { raw: { status: 404, body: 'Signed out' } }, { raw: { status: 401, body: { error: 'signed out' } } }]) {
    tree['a.txt'] = e;
    await again();
    eq(lines().join('|') + ' ' + state(), 'short 1 B · 1 line', JSON.stringify(e) + ':');
  }
  // emptied, and written again
  tree['a.txt'] = { kind: 'file', size: 0, text: '' };
  await again();
  eq(state() + ' ' + p.el('text').hidden, 'This file is empty. true', 'emptied:');
  tree['a.txt'] = text('one', 'two');
  await again();
  eq(lines().join('|') + ' ' + state() + ' ' + p.el('text').hidden, 'one|two 2 B · 2 lines false', 'written again:');
  // another kind of thing under the same name
  tree['a.txt'] = { kind: 'big', size: 3565158 };
  await again();
  eq(state() + ' ' + p.el('text').hidden + ' ' + p.el('note').hidden, 'Not shown here: over 1 MB (3.4 MB). true false', 'too big now:');
  tree['a.txt'] = { kind: 'image', size: 4, mime: 'image/png', data: 'AAAA' };
  await again();
  tree['a.txt'] = { kind: 'image', size: 4, mime: 'image/png', data: 'BBBB' };
  await again();
  eq(p.el('image').src + ' ' + p.el('image').hidden, 'data:image/png;base64,BBBB false', 'another picture:');
  // refused: each such call is a line of the log, so it is said once and not asked again
  tree['a.txt'] = { error: "not in the app's files" };
  await again();
  eq(state(), "Not shown: not in the app's files. (bad)", 'refused:');
  eq(await again(), 0, 'not asked again:');
});

await check('files/app.js: words selected in a text stay selected when it changes before and after them in one reading', async () => {
  const text = (l) => ({ kind: 'file', size: l.length, text: l.map((x) => x + '\n').join('') });
  // (a blank line among them, which stands more than once)
  const body = Array.from({ length: 40 }, (_, i) => (i % 5 === 3 ? '' : 'line ' + i)), tree = { '': folder(['a.txt', 40]), 'a.txt': text(body) };
  const win = framed([{ url: '#a.txt', state: null }]), p = await files(tree, win);
  laid(p, win);
  const rows = () => p.el('text').children, picked = rows().slice(21, 26);
  win.getSelection = () => ({ rangeCount: 1, isCollapsed: false, getRangeAt: () => ({ startContainer: picked[0].children[1], endContainer: picked[4].children[1], intersectsNode: () => true }) });
  const again = async (l) => {
    tree['a.txt'] = text(l);
    p.tick();
    await p.settle();
    eq(rows().map((r) => r.children[1].textContent).join('|'), l.join('|'), 'the text:');
    eq(rows().map((r) => r.children[0].textContent).join(), l.map((_, i) => i + 1).join(), 'numbered:');
    return picked.map((e) => rows().indexOf(e)).join();
  };
  let now = ['a date', ...body, 'one more'];
  eq(await again(now), '22,23,24,25,26', 'the same elements:');
  now = ['another', 'and one', ...now.slice(1, 10), ...now.slice(14, 41), 'and last'];
  eq(await again(now), '19,20,21,22,23', 'lines gone before them:');
  // one of them changed: those beside it stay
  now = now.map((x, i) => (i === 0 || i === 21 || i === now.length - 1 ? x + '!' : x));
  eq(await again(now), '19,20,-1,22,23', 'but the one that is another:');
  // all of it other
  eq(await again(body.map((x) => x + '?')), '-1,-1,-1,-1,-1', 'none of them there:');
});

await check('files/app.js: a path that is not there yet is shown once it is; none is asked twice at a time, nor beside a press', async () => {
  const tree = { '': folder(['a.txt', 1], ['b.txt', 1]) };
  const win = framed(), p = await files(tree, win);
  await p.open('a.txt');
  eq(p.el('state').textContent, 'Not shown: no such file or folder.', 'not there:');
  tree['a.txt'] = { kind: 'file', size: 1, text: 'x\n' };
  p.tick();
  await p.settle();
  eq(plain(p.el('state').textContent) + ' ' + p.last().tagName + ' ' + p.el('text').children.length, '1 B · 1 line SPAN 1', 'there:');
  // two ticks before the answer
  const n = p.fetched.length;
  p.tick();
  p.tick();
  eq(p.fetched.length, n + 1, 'one at a time:');
  // the reader goes elsewhere before it comes
  p.press(p.el('crumbs').children[0].querySelector('button'));
  p.tick();
  eq(p.fetched.length, n + 2, 'not beside a press:');
  await p.settle();
  eq(p.trail() + ' ' + p.rows().length, 'Workspace 2', 'the answer of the path before is dropped:');
  // what harness did not answer is asked for by its own timer
  tree['b.txt'] = { gone: true };
  await p.open('b.txt');
  const m = p.fetched.length;
  p.tick();
  eq(p.fetched.length, m, 'nor beside the page asking again by itself:');
});

await check('files/app.js: the folder that is open is read again: its rows come and go, the focus and the place stay', async () => {
  const tree = { '': many(30) };
  const win = framed(), p = await files(tree, win), names = () => p.rows().map((b) => b.getAttribute('data-name')).join(' ');
  laid(p, win);
  const again = async () => { p.tick(); await p.settle(); };
  const row = (name) => p.rows().find((b) => b.getAttribute('data-name') === name);
  win.scrollTo(0, 400);
  const f15 = row('f-15');
  f15.focus({ preventScroll: true });
  p.later(600);
  // one comes before it, one goes, one grows
  tree[''] = without(tree[''], 'f-20');
  tree[''].entries.unshift({ name: 'a', kind: 'folder', size: 0 });
  tree[''].entries.find((e) => e.name === 'f-16').size = 2048;
  const want = tree[''].entries.map((e) => e.name).join(' ');
  await again();
  eq(names(), want, 'the rows:');
  eq(row('f-16').textContent + ' ' + row('a').textContent, 'f-162 KB aFolder', 'their sizes:');
  eq(plain(p.el('state').textContent), '1 folder · 29 files', 'the count:');
  eq(row('f-15') === f15 && p.document.activeElement === f15, true, 'the focused row is the same:');
  eq(win.scrollY, 440, 'and stays where it is in the window:');
  // (rows that came or moved take no press for half a second; those that only grew do)
  const n = p.fetched.length;
  f15.fire('click', { detail: 1 });
  await p.settle();
  eq(p.fetched.length, n, 'a press at once opens nothing:');
  p.later(600);
  tree['f-15'] = { kind: 'file', size: 1, text: 'x\n' };
  tree[''] = { ...tree[''], entries: tree[''].entries.map((e) => (e.name === 'f-17' ? { ...e, size: 4096 } : e)) };
  await again();
  eq(row('f-17').textContent, 'f-174 KB', 'grown:');
  f15.fire('click', { detail: 1 });
  await p.settle();
  eq(p.trail(), 'Workspace /f-15', 'a press then does:');
  win.history.back();
  await p.settle();
  // the focused row goes: the one in its place
  tree[''] = without(tree[''], 'f-15');
  await again();
  eq(p.document.activeElement.getAttribute('data-name'), 'f-16', 'gone, the focus on the next:');
  // not with the keyboard in another part of the window
  p.elsewhere = true;
  tree[''] = without(tree[''], 'f-16');
  await again();
  eq(p.document.activeElement, null, 'the keyboard elsewhere, the focus is not taken:');
  p.elsewhere = false;
  // at the page's top the top stays, with what is new there
  win.scrollTo(0, 0);
  tree[''].entries.unshift({ name: '0', kind: 'folder', size: 0 });
  tree[''] = { ...tree[''] };
  await again();
  eq(win.scrollY + ' ' + p.rows()[0].textContent, '0 0Folder', 'at the top:');
  // the folder goes
  delete tree[''];
  const rows = names();
  await again();
  eq(p.el('state').textContent + ' ' + (names() === rows), 'Not shown: no such file or folder. true', 'gone, over its rows:');
});

await check("files/app.js: a folder read again keeps the pointer's row in its place, else the focused one while it is in view, else the first in view", async () => {
  const start = async (more = {}) => {
    const win = framed(), tree = { '': many(40), ...more }, p = await files(tree, win);
    laid(p, win);
    p.row = (name) => p.rows().find((b) => b.getAttribute('data-name') === name);
    p.again = async () => { p.tick(); await p.settle(); };
    // one more row after the one called `name`
    p.add = (name) => { const e = tree[''].entries.slice(); e.splice(e.findIndex((x) => x.name === name) + 1, 0, { name: name + '+', kind: 'file', size: 1 }); tree[''] = { ...tree[''], entries: e }; };
    win.scrollTo(0, 400);
    p.later(600);
    return [p, win, tree];
  };
  // the first in view is f-08, and the row comes under it
  let [p, win, tree] = await start();
  p.document.hovered = p.row('f-15');
  p.row('f-09').focus({ preventScroll: true });
  p.add('f-10');
  await p.again();
  eq(win.scrollY, 440, "the pointer's row, whatever has the focus:");
  [p, win, tree] = await start();
  p.row('f-15').focus({ preventScroll: true });
  p.add('f-10');
  await p.again();
  eq(win.scrollY, 440, 'the focused row, in view:');
  // the focus was left further up, as after Back: what is read stays
  for (const keyboard of [false, true]) {
    [p, win, tree] = await start();
    p.document.keyboard = keyboard;
    p.row('f-03').focus({ preventScroll: true });
    p.add('f-05');
    await p.again();
    eq(win.scrollY + ' ' + p.document.activeElement.getAttribute('data-name'), '440 f-03', 'the focus out of view, the first row in view:');
    // that row goes: its neighbour has the focus, and nothing is scrolled for it
    p.document.scrolled.length = 0;
    tree[''] = without(tree[''], 'f-03');
    await p.again();
    eq([win.scrollY, p.document.activeElement.getAttribute('data-name'), p.document.scrolled.length].join(' '), '400 f-04 0', 'gone:');
    // (in view, the one in its place comes into view with it)
    p.row('f-10').focus({ preventScroll: true });
    tree[''] = without(tree[''], 'f-10');
    await p.again();
    eq(p.document.activeElement.getAttribute('data-name') + ' ' + p.document.scrolled.length, 'f-11 ' + (keyboard ? 1 : 0), 'gone in view:');
  }
});

await check('files/app.js: rows moved by the line over them take no press for half a second', async () => {
  const tree = { '': many(5), 'f-02': { kind: 'file', size: 1, text: 'x\n' } }, win = framed(), p = await files(tree, win);
  laid(p, win);
  // the line under the trail wraps once it has the links too
  p.head = () => (p.el('state').textContent.includes('link') ? 100 : 80);
  p.later(600);
  tree[''] = { ...tree[''], links: 2 };
  p.tick();
  await p.settle();
  const press = async () => { p.rows()[2].fire('click', { detail: 1 }); await p.settle(); return p.trail(); };
  eq(plain(p.el('state').textContent) + ' ' + win.moves, '5 files · 2 links, not shown 0', 'read again, the same rows:');
  eq(await press(), 'Workspace', 'a press at once:');
  p.later(600);
  eq(await press(), 'Workspace /f-02', 'half a second later:');
});

await check('files/app.js: a page that came by itself takes the focus only from the trail', async () => {
  for (const [from, to] of [['trail', 'the trail'], ['text', 'where it was']]) {
    const tree = { '': folder(['b.txt', 1]), 'b.txt': { gone: true } }, win = framed(), p = await files(tree, win);
    await p.open('b.txt');
    eq(p.document.activeElement === p.last(), true, 'pressed, and no answer: the trail has it:');
    // (a press on the page's text takes it away)
    if (from === 'text') p.document.activeElement = p.document.body;
    tree['b.txt'] = { kind: 'file', size: 1, text: 'x\n' };
    await p.elapse();
    eq(p.trail() + ' ' + p.el('text').children.length, 'Workspace /b.txt 1', 'then it is shown:');
    eq(p.document.activeElement === p.last() ? 'the trail' : p.document.activeElement === p.document.body ? 'where it was' : 'elsewhere', to, 'the focus from the ' + from + ':');
  }
});

await check("files/app.js: what a reading of its own finds is written, not announced; what the reader's press brought is", async () => {
  const tree = { '': folder(['a.txt', 1], ['p.png', 4]), 'a.txt': { kind: 'file', size: 1, text: 'x\n' }, 'p.png': { kind: 'image', size: 4, mime: 'image/png', data: 'AAAA' } };
  const win = framed(), p = await files(tree, win), heard = [], state = p.el('state');
  // what a screen reader is given: the line's words where they change, unless its announcements are off
  const say = () => { const live = state.getAttribute('aria-live') !== 'off', words = plain(state.textContent); if (live && words !== say.was) heard.push(words); say.was = words; };
  const again = async () => { p.tick(); await p.settle(); say(); };
  say();
  await p.open('a.txt');
  say();
  tree['a.txt'] = { kind: 'file', size: 3, text: 'x\ny\n' };
  await again();
  eq(plain(state.textContent), '3 B · 2 lines', 'the file grew:');
  const up = async () => { p.press(p.el('crumbs').children[0].querySelector('button')); await p.settle(); say(); };
  await up();
  await p.open('a.txt');
  say();
  delete tree['a.txt'];
  await again();
  eq(state.textContent, 'Not shown: no such file or folder.', 'it went:');
  await up();
  eq(heard.join(' | '), '2 files | 1 B · 1 line | 2 files | 3 B · 2 lines | 2 files', 'announced:');
  // a picture that can't be drawn, and then can: nothing is left of what was said under it
  await p.open('p.png');
  p.el('image').fire('error');
  eq(plain(state.textContent) + ' ' + p.el('note').hidden + ' ' + p.el('image').hidden, "Not shown: the image can't be drawn (4 B). false true", 'a broken picture:');
  tree['p.png'] = { ...tree['p.png'], data: 'BBBB' };
  await again();
  eq(plain(state.textContent) + ' ' + p.el('note').hidden + ' ' + p.el('image').hidden, '4 B true false', 'whole again:');
});

await check('files/app.js: a request that never ends holds up no later one', async () => {
  const tree = { '': folder(['a.txt', 1], ['b.txt', 1]), 'a.txt': { kind: 'file', size: 1, text: 'x\n' } };
  const win = framed(), p = await files(tree, win), lines = () => p.el('text').children.length;
  await p.open('a.txt');
  const minute = async () => { for (const t of p.timeouts.filter((t) => t.ms === 60000)) { const fn = t.fn; t.fn = null; if (fn) fn(); } await p.settle(); };
  const whole = tree['a.txt'];
  tree['a.txt'] = { never: true };
  p.tick();
  await p.settle();
  tree['a.txt'] = { ...whole, text: 'x\ny\n' };
  p.tick();
  await p.settle();
  eq(lines(), 1, 'one is out:');
  await minute();
  eq(lines() + ' ' + p.el('state').className, '1 state', 'after a minute it is given up, and nothing said:');
  p.tick();
  await p.settle();
  eq(lines(), 2, 'the next one reads:');
  // one the reader asked for is asked again, as where harness gives no answer
  tree['b.txt'] = { never: true };
  p.press(p.el('crumbs').children[0].querySelector('button'));
  await p.settle();
  await p.open('b.txt');
  await minute();
  eq(p.el('state').textContent, "Not shown: harness isn't answering. Trying again…", 'an opening:');
  tree['b.txt'] = whole;
  await p.elapse();
  eq(p.trail() + ' ' + lines(), 'Workspace /b.txt 1', 'and then it is there:');
});

await check('files/app.js: a folder with the name of something every object has is come back to as any other', async () => {
  const tree = { '': folder(['constructor']), constructor: folder(['x']) }, win = framed([{ url: '', state: null }, { url: '#constructor', state: { y: 90 } }]), p = await files(tree, win);
  eq(p.trail() + ' ' + win.scrollY, 'Workspace /constructor 90', 'where it was left:');
});

await check("log, inbox and shell.js know the same characters as Files, and write their codes the same", () => {
  const of = (file, from, to) => { const s = readFileSync(here(file), 'utf8'), i = s.indexOf(from), j = s.indexOf(to, i); if (i < 0 || j < 0) throw new Error(file + ' has no ' + from); return s.slice(i, j); };
  const plainly = (file) => of(file, '  function plain(s) {', '\n  }\n');
  for (const file of [LOG, INBOX, SHELL]) {
    eq(of(file, '  var HIDDEN = ', '\n'), of(FILES, '  var HIDDEN = ', '\n'), file + ', the characters:');
    eq(of(file, '  function code(c) {', '\n  }\n'), of(FILES, '  function code(c) {', '\n  }\n'), file + ', a code:');
    eq(plainly(file), plainly(FILES), file + ', a text:');
  }
  eq(of(LOG, '  function put(e, s) {', '\n  }\n'), of(FILES, '  function put(e, s) {', '\n  }\n'), 'the Log, its marks:');
  eq(of(INBOX, '  function mark(e, s) {', '\n  }\n'), of(SHELL, '  function mark(e, s) {', '\n  }\n'), "the Inbox's marks, and the list's:");
});

// ---- the Log app: what the filter looks at, and what waits ----

const L = (seq, o) => ({ seq, time: '2026-12-20T19:34:' + String(seq % 60).padStart(2, '0') + 'Z', ...o });
// The Log laid out as in a window: the runs' heading, their rows of 60 px, "Show all", the title's row, the filter's,
// the bar with the count, which stays at the window's top, and the lines of 50 px. (`p.high(li)`: the height of a row that has another)
function logLaid(p, win) {
  const runs = p.el('runs'), lines = p.el('lines'), bar = p.el('countBar'), head = p.el('titleRow');
  bar.append(p.el('fresh'));
  head.append(p.el('title'));
  p.high = () => 0;
  const height = (li, usual) => p.high(li) || usual;
  const sum = (list, n, usual) => list.children.slice(0, n).reduce((all, li) => all + height(li, usual), 0);
  const at = () => { const more = 40 + sum(runs, runs.children.length, 60), title = more + 30; return { more, title, tools: title + 40, bar: title + 90, lines: title + 135 }; };
  win.end = () => Math.max(0, at().lines + sum(lines, lines.children.length, 50) + 60 - win.innerHeight);
  p.document.placeOf = (e) => {
    const box = (top, h) => ({ top: top - win.scrollY, bottom: top - win.scrollY + h, left: 0, right: 800 }), y = at();
    // (a row taken out of the page measures nothing)
    for (let x = e; x; x = x.parentNode) if (x.tagName === 'LI' && !x.parentNode) return { top: 0, bottom: 0, left: 0, right: 0 };
    for (const [list, from, usual] of [[runs, 40, 60], [lines, y.lines, 50]]) {
      if (e === list) return box(from, sum(list, list.children.length, usual));
      for (let x = e; x; x = x.parentNode) if (x.parentNode === list) { const i = list.children.indexOf(x); return box(from + sum(list, i, usual), height(x, usual)); }
    }
    if (e === bar) { const top = Math.max(y.bar - win.scrollY, 0); return { top, bottom: top + 45, left: 0, right: 800 }; }
    return e === p.el('runsMore') ? box(y.more, 20) : e === head || e === p.el('title') || e === p.el('back') ? box(y.title, 30) : e === p.el('filter') || e === p.el('verify') ? box(y.tools, 40) : box(0, 0);
  };
}
async function log(more = {}, hash = '', win = null) {
  const st = {
    down: false, error: '', verify: { ok: true, lines: 9, broken_at: 0 },
    runs: [
      { rid: 19, time: '2026-12-20T19:34:19Z', label: 'Compare the quotes', by: 'trigger:mail', conversation: 'house-search', parent: null, steps: null, end: '', running: true },
      { rid: 1, time: '2026-12-20T19:34:01Z', label: '(private, 412 bytes)', by: 'owner', conversation: 'main', parent: null, steps: 2, end: 'answered' },
    ],
    lines: [
      L(1, { kind: 'turn', rid: 1, run: 'chat', by: 'owner', conversation: 'main', agent: 'main', text: 'hello' }),
      L(2, { kind: 'gate', rid: 1, run: 'chat', by: 'owner', tool: 'shell', decision: 'deny', why: 'never allowed', arg: 'rm -rf /' }),
      L(3, { kind: 'send', rid: 1, run: 'chat', by: 'owner', text: { bytes: 412 } }),
      L(4, { kind: 'turn', rid: 1, run: 'chat', answer: 'Done.', steps: 2 }),
      L(5, { kind: 'config', event: 'desk setting', name: 'theme', arg: 'dark' }),
      L(19, { kind: 'turn', rid: 19, run: 'task quotes', by: 'trigger:mail', conversation: 'house-search', agent: 'main', text: 'compare them' }),
      L(20, { kind: 'tool', rid: 19, run: 'task quotes', by: 'trigger:mail', tool: 'read_file', arg: 'quotes/a.md', output: 'x'.repeat(700), is_error: false }),
    ],
    ...more,
  };
  const p = page(LOG, false, (asked) => {
    // (harness started again gives the page another address)
    const url = asked.replace(/^\/a\/\w+\//, '');
    if (st.old && url === asked) return OLD_LINK;
    if (st.down || (st.off && st.off.test(url))) throw new Error('gone');
    if (st.error) return { status: 500, body: { error: st.error } };
    if (url.startsWith('api/log/runs')) return { runs: st.runs, utc_offset: 0, utc_changes: st.changes, conversations: [{ name: 'main', title: 'Main' }, { name: 'house-search', title: 'House search' }] };
    if (url.startsWith('api/log/verify')) return st.verify;
    if (url.startsWith('api/log/session/')) {
      if (st.unread) return { status: st.unread, body: { error: 'OutOfMemory' } };
      const rid = Number(url.split('/').pop());
      const lines = st.lines.filter((l) => l.rid === rid);
      return lines.length ? { lines, last: lines[lines.length - 1].seq, utc_offset: 0, utc_changes: st.changes } : { status: 404, body: { error: 'no such run in the log' } };
    }
    const after = Number(/after=(\d+)/.exec(url)[1]);
    const lines = st.lines.filter((l) => l.seq > after);
    return { lines, last: lines.length ? lines[lines.length - 1].seq : after, utc_offset: 0, utc_changes: st.changes };
  }, '', win ? { window: win, location: win.location, performance: win.performance, ready: (p) => logLaid(p, win) } : { location: { hash } });
  await p.settle();
  p.st = st;
  p.rows = () => p.el('lines').children;
  p.type = (v) => { p.el('filter').value = v; p.el('filter').fire('input'); };
  p.count = () => plain(p.el('state').textContent);
  p.runs = () => p.el('runs').querySelectorAll('button');
  // the page asks again (its wait for a new line is over)
  p.next = () => p.elapse();
  return p;
}

await check('inbox/app.js, log/app.js: a time goes by the offset of its own moment, today\'s when the answer has no changes', async () => {
  // an hour east from the start, back to none a minute after what is shown (20 Dec 19:34)
  const changes = [[0, 60], [Date.UTC(2026, 11, 20, 19, 36) / 1000, 0]];
  for (const [said, at] of [[undefined, '19:34'], [changes, '20:34'], ['x', '19:34'], [[null, [0], ['0', 60]], '19:34']]) {
    const p = await inbox([item(10, 'open')], { offset: 0, changes: said });
    eq(plain(p.el('open').querySelector('.meta').textContent).split(' · ').pop(), '20 Dec ' + at, 'Inbox, ' + JSON.stringify(said) + ':');
    const q = await log({ changes: said });
    eq(plain(q.rows()[6].children[1].textContent).split(' · ')[0], '20 Dec ' + at + ':01', 'Log, ' + JSON.stringify(said) + ':');
    eq(plain(q.runs()[0].textContent).includes('20 Dec ' + at + ' ·'), true, 'its runs, ' + JSON.stringify(said) + ':');
  }
});

await check('log/app.js: the filter looks at what a row says, a run\'s number finds that run alone, and the count says what matched', async () => {
  const p = await log();
  eq(p.rows().length, 7, 'rows:');
  eq(p.count(), '7 lines', 'the count:');
  eq(plain(p.rows()[6].textContent), 'hello20 Dec 19:34:01 · Turn · Run 1 · chat · started by you', 'a row: what happened, then when, its kind, its run and who started it:');
  eq(plain(p.rows()[4].children[0].textContent), 'Private, 412 bytes', 'a private text by its size:');
  eq(p.rows()[5].className, 'bad', 'a denied call is marked:');
  // a long text folds behind "Show all": never cut without a sign
  const long = p.rows()[0];
  eq(long.children[0].textContent.length > 700, true, 'the whole text is in the row:');
  eq(long.querySelector('.more').textContent, 'Show all', 'folded:');
  eq(long.children.map((c) => c.className).join(' | '), 'what clamp | link more | meta', 'the link under the text:');
  p.press(long.querySelector('.more'));
  eq(long.children[0].className + ' ' + long.querySelector('.more').textContent, 'what whole Show less', 'opened:');
  for (const [typed, rows, count] of [['started by you', 3, '3 of 7 lines'], ['private', 1, '1 of 7 lines'], ['kind', 0, 'No line matches.'], ['false', 0, 'No line matches.'], ['run 1', 4, '4 of 7 lines'], ['RUN 19 read_file', 1, '1 of 7 lines'], ['the trigger “mail”', 2, '2 of 7 lines'], ['20 dec', 7, '7 of 7 lines'], ['', 7, '7 lines']]) {
    p.type(typed);
    eq(p.rows().length, rows, JSON.stringify(typed) + ' rows:');
    eq(p.count(), count, JSON.stringify(typed) + ' count:');
  }
  // the runs: the label (a private one by its size), then its facts; main's conversation is not said
  eq(p.el('runsTitle').textContent, 'Runs (2)', 'the runs\' heading:');
  eq(p.runs().map((b) => b.children.map((c) => plain(c.textContent)).join(' | ')).join('; '), 'Compare the quotes | Run 19 · 20 Dec 19:34 · started by the trigger “mail” · in House search · Running; Private, 412 bytes | Run 1 · 20 Dec 19:34 · started by you · 2 steps · Answered', 'the runs:');
  eq(p.runs().map((b) => b.tabIndex).join(','), '0,-1', 'one stop for the Tab key:');
  // as many runs as one read carries: there may be more
  const many = await log({ runs: Array.from({ length: 100 }, (_, i) => ({ rid: 200 - i, time: '2026-12-20T19:34:01Z', label: 'r', by: 'owner', conversation: 'main', parent: null, steps: 1, end: 'answered' })) });
  eq(many.el('runsTitle').textContent, 'The newest 100 runs', 'the heading over a full list:');
});

await check("log/app.js: a value, a run's name and harness's reasons are spelled out and marked; the filter finds them as they are and as they are read", async () => {
  const p = await log({ runs: [
    { rid: 19, time: '2026-12-20T19:34:19Z', label: 'Sort \u202eliam', by: 'trigger:se\u200bnsor', conversation: 'main', parent: null, steps: null, end: '', running: true },
    { rid: 1, time: '2026-12-20T19:34:01Z', label: 'chat', by: 'owner', conversation: 'main', parent: null, steps: 2, end: 'the model said \u202eon' },
  ] });
  p.st.lines.push(L(21, { kind: 'tool', rid: 19, run: 'Sort \u202eliam', by: 'owner', tool: 'read_file', arg: 'invoice\u202efdp.exe', output: 'typed \\u{202E}, love \u2764\ufe0f' }));
  await p.next();
  p.type(' ');
  p.type('');
  const row = p.rows()[0];
  eq(plain(row.children[0].textContent) + ' = ' + marks(row.children[0]), 'read_file · arg: invoice\\u{202E}fdp.exe · output: typed \\u{202E}, love \u2764\ufe0f = \\u{202E}', 'a line, the letters typed in it unmarked:');
  eq(marks(row.children[row.children.length - 1]), '\\u{202E}', 'its second row:');
  eq(p.runs().map((b) => b.children.map((c) => marks(c)).join(' ')).join(' | '), '\\u{202E} \\u{200B} |  \\u{202E}', 'the runs:');
  for (const typed of ['invoice\u202efdp', 'INVOICE\\u{202e}fdp']) { p.type(typed); eq(p.count(), '1 of 8 lines', JSON.stringify(typed) + ':'); }
  p.press(p.runs()[0]);
  await p.settle();
  eq(p.el('title').textContent + ' = ' + marks(p.el('title')), 'Run 19: Sort \\u{202E}liam = \\u{202E}', 'the heading over its lines:');
  p.st.error = 'can\'t read \u202elog';
  await p.next();
  await p.next();
  await p.next();
  eq(marks(p.el('lost')).startsWith('\\u{202E}') && !p.el('lost').textContent.includes('\u202e'), true, "harness's reason: " + p.el('lost').textContent);
});

await check('log/app.js: with a filter set, the lines that wait are counted by it; a run opens without it and "All lines" has it again', async () => {
  const p = await log();
  p.type('read_file');
  eq(p.rows().length, 1, 'rows:');
  p.st.lines.push(L(21, { kind: 'tool', rid: 1, run: 'chat', tool: 'shell' }));
  await p.next();
  eq(p.el('fresh').textContent, '1 new line, no match', 'one that the filter hides:');
  p.st.lines.push(L(22, { kind: 'tool', rid: 1, run: 'chat', tool: 'shell' }));
  await p.next();
  eq(p.el('fresh').textContent, '2 new lines, none match', 'two:');
  p.st.lines.push(L(23, { kind: 'tool', rid: 1, run: 'chat', tool: 'read_file' }));
  await p.next();
  eq(p.el('fresh').textContent, '1 new line', 'one of the three matches:');
  // (a filter typed anew looks at everything written so far)
  p.type('read_fil');
  eq(p.el('fresh').hidden + ' ' + p.count(), 'true 2 of 10 lines', 'typed anew:');
  p.press(p.runs()[1]);
  await p.settle();
  eq(JSON.stringify(p.el('filter').value) + ' ' + p.count(), '"" 7 lines', 'a run opens with all of its lines:');
  p.type('hello');
  p.press(p.el('back'));
  eq(p.el('filter').value + ' ' + p.count(), 'read_fil 2 of 10 lines', 'all lines, as filtered before:');
});

await check('log/app.js: a run that ended says so in its row and in the bar over its lines, by itself', async () => {
  const p = await log();
  eq(p.el('going').hidden, true, 'no "Running" over all lines:');
  const row = p.runs()[0];
  p.press(row);
  await p.settle();
  eq(p.el('going').hidden, false, '"Running" over a run that runs:');
  // (one that has an end is over, whatever else is said of it)
  p.st.runs = [{ ...p.st.runs[0], end: 'answered', steps: 3 }, p.st.runs[1]];
  p.st.lines.push(L(21, { kind: 'turn', rid: 19, run: 'task quotes', answer: 'Done.', steps: 3 }));
  await p.next();
  eq(p.runs()[0] === row, true, 'the same row:');
  eq(plain(row.children[1].textContent), 'Run 19 · 20 Dec 19:34 · started by the trigger “mail” · in House search · 3 steps · Answered', 'which says:');
  eq(p.el('going').hidden, true, 'no "Running" now:');
  eq(p.rows().length + ' ' + p.el('fresh').textContent, '2 1 new line', 'its last line waits:');
  p.press(p.runs()[1]);
  await p.settle();
  eq(p.el('going').hidden, true, 'nor over one that ended before:');
});

// a log long enough to be scrolled: runs 100, 110 and so on up to `last`, each with nine lines of its own, "step 101" to "step 109"
const longLog = (last = 190) => {
  const runs = [], lines = [];
  for (let rid = 100; rid <= last; rid += 10) {
    runs.unshift({ rid, time: '2026-12-20T19:34:19Z', label: 'Task ' + rid, by: 'owner', conversation: 'main', parent: null, steps: 9, end: 'answered' });
    lines.push(L(rid, { kind: 'turn', rid, run: 'Task ' + rid, by: 'owner', conversation: 'main', agent: 'main', text: 'begin ' + rid }));
    for (let i = 1; i < 9; i++) lines.push(L(rid + i, { kind: 'tool', rid, run: 'Task ' + rid, by: 'owner', tool: 'read_file', arg: 'step ' + (rid + i) }));
    lines.push(L(rid + 9, { kind: 'turn', rid, run: 'Task ' + rid, answer: 'step ' + (rid + 9), steps: 9 }));
  }
  return { runs, lines };
};
// where the row with these words stands in the window, a line or ("Run 120") a run (null: it isn't there), and what the page shows
const topOf = (p, words) => { const li = (/^Run/.test(words) ? p.el('runs').children : p.rows()).find((x) => plain(x.textContent).includes(words.replace(/^Run/, 'Task'))); return li ? li.getBoundingClientRect().top : null; };
const page1 = (p) => plain(p.el('title').textContent).replace(/^$|^Lines, newest first$/, 'All').replace(/:.*/, '');
// so that the row stands `top` px under the window's top
const bring = (p, win, words, top) => win.scrollBy(0, topOf(p, words) - top);
// what the reader does, as the page's document hears of it first
const does = (p, kind, e = {}) => (p.listeners[kind] || []).forEach((fn) => fn({ type: kind, key: 'Tab', deltaX: 0, deltaY: 100, target: p.document.body, ...e }));

await check('log/app.js: the place in the page is kept with its address: the row at the top by its number, not in pixels', async () => {
  const win = framed(), p = await log(longLog(), '', win);
  eq(win.moves, 0, 'loaded for the first time, nothing is scrolled:');
  bring(p, win, 'step 175', 40);
  eq(win.list[0].state, null, 'not at every scroll:');
  await p.elapse();
  eq(JSON.stringify(win.list), '[{"url":"","state":{"words":"","typed":"","all":false,"line":175,"top":40}}]', 'kept:');
  // left before that is written
  bring(p, win, 'step 165', 32.5);
  win.fire('pagehide');
  // loaded anew: two runs came meanwhile, twenty lines over that one
  const again = framed(win.list), q = await log(longLog(210), '', again);
  eq(topOf(q, 'step 165') + ' ' + again.moves, '32.5 1', 'the same line in its place, in one step:');
  // a run, opened there and left further down
  q.press(q.runs().find((x) => x.getAttribute('data-run') === '180'));
  await q.settle();
  eq(page1(q) + ' ' + again.location.hash, 'Run 180 #run-180', 'opened:');
  eq(again.list[0].state.line + ' ' + again.list[0].state.top, '165 32.5', 'all lines as they were left:');
  q.high = (li) => (plain(li.textContent).includes('Task 180') && !li.querySelector('button') ? 400 : 0);
  bring(q, again, 'step 184', 40);
  await q.elapse();
  const third = framed(again.list), r = await log(longLog(230), '', third);
  eq(page1(r) + ' ' + JSON.stringify(third.list[1].state), 'Run 180 {"words":"","typed":"","all":false,"line":184,"top":40}', 'the run, and what is kept of it:');
  // (its rows are of 50 px here: the page is too short to be scrolled so far)
  eq(topOf(r, 'step 184') >= 40, true, 'as near as the page goes:');
  // at the page's top it stays there, whatever was written
  const top = framed([{ url: '', state: { words: '', typed: '', all: false } }]);
  await log(longLog(210), '', top);
  eq(top.scrollY, 0, 'its top:');
  // what an earlier harness kept there says nothing now
  const old = framed([{ url: '', state: { y: 900 } }]);
  await log(longLog(), '', old);
  eq(old.scrollY, 0, 'pixels:');
});

await check('log/app.js: come back to where the row read is gone or lower, the page stands at the nearest newer one, in view', async () => {
  const at = (line, more = {}) => framed([{ url: '', state: { words: '', typed: '', all: false, line, top: 60, ...more } }]);
  const without = (...seqs) => { const l = longLog(); l.lines = l.lines.filter((x) => !seqs.includes(x.seq)); return l; };
  let win = at(165), p = await log(without(165, 166), '', win);
  eq(topOf(p, 'step 167'), 60, 'the next one written after it:');
  win = at(999);
  p = await log(longLog(), '', win);
  eq(topOf(p, 'step 199'), 60, 'none newer: the newest:');
  win = at(3);
  p = await log(longLog(), '', win);
  eq(win.scrollY, win.end(), 'older than all of them: the end:');
  // it was open to its last line, and is folded again: not left under the bar
  win = at(165, { top: -300 });
  p = await log(longLog(), '', win);
  eq(topOf(p, 'step 165'), 45, 'a row lower than it was:');
  // a run's row
  win = framed([{ url: '', state: { words: '', typed: '', all: false, run: 170, top: -10 } }]);
  p = await log(longLog(260), '', win);
  eq(p.runs().length + ' ' + topOf(p, 'Run 220'), '5 -10', 'a run no longer among the five shown:');
});

await check("log/app.js: with the place the filter's words are kept, a run's and those over all lines, and whether all runs are shown", async () => {
  const win = framed(), p = await log(longLog(), '', win);
  p.type('step 1');
  p.press(p.el('runsMore'));
  eq(p.runs().length, 10, 'all runs:');
  bring(p, win, 'Run 120', -10);
  await p.elapse();
  eq(JSON.stringify(win.list[0].state), '{"words":"step 1","typed":"","all":true,"run":120,"top":-10}', 'kept:');
  p.press(p.runs()[7]);
  await p.settle();
  p.type('step 12');
  // (typed, and gone before the page has written it)
  win.fire('pagehide');
  eq(win.list[1].state.words + ' | ' + win.list[1].state.typed, 'step 12 | step 1', "the run's own, and those under it:");
  const again = framed(win.list), q = await log(longLog(210), '', again);
  eq([page1(q), q.el('filter').value, q.count(), q.runs().length].join(' | '), 'Run 120 | step 12 | 9 of 10 lines | 12', 'loaded anew:');
  again.history.back();
  await q.settle();
  eq([page1(q), q.el('filter').value, q.runs().length, topOf(q, 'Run 120')].join(' | '), 'All | step 1 | 12 | -10', 'and Back:');
  again.history.forward();
  await q.settle();
  eq([page1(q), q.el('filter').value, q.count()].join(' | '), 'Run 120 | step 12 | 9 of 10 lines', 'and Forward:');
  q.press(q.el('back'));
  eq(q.el('filter').value, 'step 1', 'and "All lines":');
  // (folded again, and gone at once)
  const less = framed(win.list.slice(0, 1)), r = await log(longLog(), '', less);
  r.press(r.el('runsMore'));
  await r.elapse();
  eq(less.list[0].state.all, false, '"Show less" is kept too:');
});

await check("log/app.js: Back and Forward lead to each entry's own place", async () => {
  const win = framed(), p = await log(longLog(), '', win);
  p.high = (li) => (li.querySelector('button') ? 0 : 200);
  const open = async (rid) => { p.press(p.runs().find((x) => x.getAttribute('data-run') === rid)); await p.settle(); };
  await open('190');
  bring(p, win, 'step 194', 70);
  await p.elapse();
  const read = win.scrollY;
  win.history.back();
  await p.settle();
  eq(page1(p) + ' ' + win.scrollY, 'All 0', 'all lines, at the top as they were left:');
  win.history.forward();
  await p.settle();
  eq(page1(p) + ' ' + topOf(p, 'step 194') + ' ' + win.scrollY, 'Run 190 70 ' + read, 'the run, where it was read:');
  // a run that is pressed opens at its title, whatever was kept with another address
  await open('180');
  eq(page1(p) + ' ' + (p.el('title').getBoundingClientRect().top < 60), 'Run 180 true', 'pressed:');
  eq(p.el('title').getBoundingClientRect().top >= 0, true, 'its title in view:');
  // Back while harness doesn't answer, and then it does: also there
  p.st.off = /session/;
  win.history.back();
  await p.settle();
  eq(page1(p) + ' ' + p.el('lost').textContent, "Run 180 Not opened: harness isn't answering. Trying again…", 'asked for:');
  p.st.off = null;
  await p.elapse();
  eq(page1(p) + ' ' + topOf(p, 'step 194'), 'Run 190 70', 'opened by itself, where it was read:');
});

await check('log/app.js: Back puts the focus on the row that was pressed, also where the run opened at its title', async () => {
  const win = framed(), p = await log(longLog(), '', win);
  const on = () => (p.document.activeElement === p.el('title') ? 'title' : p.document.activeElement.getAttribute('data-run'));
  const open = async (rid) => { const b = p.runs().find((x) => x.getAttribute('data-run') === rid); b.focus(); p.press(b); await p.settle(); p.el('title').focus(); };
  const go = async (to) => { win.history[to](); await p.settle(); return page1(p) + ' ' + on(); };
  await open('190');
  await open('180');
  eq(await go('back'), 'Run 190 180', 'back to the run it was pressed over:');
  eq(await go('back'), 'All 190', 'and to all lines:');
  // two at once: the run shown last wasn't pressed here
  await go('forward');
  await go('forward');
  win.history.back();
  eq(await go('back'), 'All 190', 'twice at once:');
  // the reader's own place is left alone
  await go('forward');
  p.el('filter').focus();
  await go('forward');
  eq(p.document.activeElement === p.el('filter'), true, 'the focus in the filter stays:');
});

await check('log/app.js: Back after a load puts the focus on the row that was pressed; a load moves none', async () => {
  const on = (p) => { const e = p.document.activeElement; return !e || e === p.document.body ? 'nowhere' : e.getAttribute('data-run') || (e === p.el('filter') ? 'the filter' : e === p.el('title') ? 'the title' : '?'); };
  const list = { words: 'step', typed: '', all: false, pressed: 180 }, open = { words: '', typed: 'step', all: false };
  const came = async (type, past, more = longLog(), high = 700) => { const win = framed(past); win.innerHeight = high; win.performance = byWay(type); return [win, await log(more, '', win)]; };
  let [win, p] = await came('navigate', [{ url: '', state: list }, { url: '#run-180', state: open }]);
  eq(page1(p) + ', ' + on(p), 'Run 180, nowhere', 'a load of an open run:');
  [win, p] = await came('back_forward', [{ url: '', state: list }]);
  eq(page1(p) + ', ' + p.el('filter').value + ', ' + on(p), 'All, step, 180', 'Back after it:');
  [win, p] = await came('back_forward', [{ url: '', state: { ...list, pressed: 7 } }]);
  eq(on(p), 'the filter', 'the row gone:');
  for (const own of [false, true]) {
    [win, p] = await came('back_forward', [{ url: '', state: list }], { ...longLog(), down: true });
    if (own) p.el('verify').focus();
    p.st.down = false;
    await p.next();
    eq(page1(p) + ', ' + (p.document.activeElement === p.el('verify') ? '"Verify the log"' : on(p)), 'All, ' + (own ? '"Verify the log"' : '180'), own ? 'the focus is elsewhere already, and stays:' : 'an answer that came late:');
  }
  [win, p] = await came('back_forward', [{ url: '', state: { ...list, pressed: undefined } }]);
  eq(on(p), 'nowhere', 'where none was pressed:');
  [win, p] = await came('reload', [{ url: '', state: list }]);
  eq(on(p), 'nowhere', 'a load of the list:');
  for (const [type, where] of [['back_forward', 'the title'], ['navigate', 'nowhere']]) {
    [win, p] = await came(type, [{ url: '', state: list }, { url: '#run-110', state: open }], longLog(110));
    eq(page1(p) + ', ' + on(p), 'Run 110, ' + where, 'to the run, ' + type + ':');
  }
  // the title out of view, as in a narrow window: a load moves no focus there either
  for (const [type, where] of [['navigate', 'nowhere'], ['back_forward', 'the title']]) {
    [win, p] = await came(type, [{ url: '#run-100', state: null }], longLog(), 100);
    eq(page1(p) + ', ' + on(p), 'Run 100, ' + where, 'a run further down, ' + type + ':');
  }
});

await check("log/app.js: what the browser remembers of the filter goes under the page's own; a run's word is never the list's", async () => {
  const words = (p) => p.el('filter').value + ' ' + p.rows().length;
  const list = { words: 'step 17', typed: '', all: false, pressed: 180 };
  // the browser puts its own back once the page is loaded, without a word to it
  const back = async (past, theirs) => { const win = framed(past), p = await log(longLog(), '', win); p.el('filter').value = theirs; win.fire('pageshow'); await p.settle(); return [win, p]; };
  let [win, p] = await back([{ url: '', state: list }], '');
  eq(words(p), 'step 17 12', "the list's, and its lines:");
  [win, p] = await back([{ url: '', state: null }], 'mv');
  eq(p.el('filter').value, '', 'where nothing was typed:');
  // (lines came by the browser's word before that)
  win = framed([{ url: '', state: list }]);
  p = await log({ ...longLog(), down: true }, '', win);
  p.el('filter').value = 'no such word';
  p.st.down = false;
  await p.next();
  eq(p.rows().length, 0, "drawn by the browser's word:");
  win.fire('pageshow');
  eq(words(p), 'step 17 12', 'drawn anew by its own:');
  [win, p] = await back([{ url: '#run-180', state: { words: '', typed: 'step 17', all: false } }], 'mv');
  eq(p.el('filter').value + '|' + page1(p), '|Run 180', "a run's:");
  p.press(p.el('back'));
  eq(words(p), 'step 17 12', '"All lines":');
  // what the reader typed before that stays
  win = framed([{ url: '', state: list }]);
  p = await log(longLog(), '', win);
  p.el('filter').value = 'step 18';
  p.el('filter').fire('input');
  win.fire('pageshow');
  eq(p.el('filter').value, 'step 18', "the reader's own:");
  eq(/<input[^>]* id="filter"[^>]* autocomplete="off"/.test(readFileSync(new URL('../src/apps/log/index.html', import.meta.url), 'utf8')), true, 'the field asks the browser to keep out:');
  // a run that was only opened: its address keeps the list's word at once, for a load
  win = framed();
  p = await log(longLog(), '', win);
  p.el('filter').value = 'step 17';
  p.el('filter').fire('input');
  p.press(p.runs()[1]);
  await p.settle();
  eq(JSON.stringify(win.list[1]), '{"url":"#run-180","state":{"words":"","typed":"step 17","all":false}}', 'kept with the run:');
  p.press(p.el('back'));
  eq(JSON.stringify(win.list[2]), '{"url":"","state":{"words":"step 17","typed":"","all":false}}', '"All lines" is a step with its own:');
});

await check("log/app.js: a key, a press or a scroll of the reader's ends the going back", async () => {
  const state = { words: '', typed: '', all: false, line: 165, top: 60 };
  const late = async (then) => {
    const win = framed([{ url: '', state }]), p = await log({ ...longLog(), off: /log\?after/ }, '', win);
    eq(p.rows().length + ' ' + win.scrollY, '0 0', 'no lines yet:');
    then(p, win);
    p.st.off = null;
    await p.elapse();
    eq(p.rows().length > 0, true, 'the lines came:');
    return win.scrollY > 0 ? topOf(p, 'step 165') : 'the top';
  };
  eq(await late(() => {}), 60, 'nothing done:');
  for (const kind of ['keydown', 'pointerdown', 'click', 'wheel', 'touchmove']) eq(await late((p) => does(p, kind)), 'the top', kind + ':');
  for (const key of ['ArrowUp', 'ArrowDown', 'PageUp', 'PageDown', 'Home', 'End', ' ']) eq(await late((p) => does(p, 'keydown', { key })), 'the top', 'the key ' + key + ':');
  eq(await late((p) => does(p, 'wheel', { deltaY: -1 })), 'the top', 'a wheel upwards:');
  // what scrolls nothing doesn't end it
  for (const key of ['Shift', 'Meta', 'Control', 'Alt', 'CapsLock', 'Escape', 'ArrowLeft', 'F5']) eq(await late((p) => does(p, 'keydown', { key })), 60, 'the key ' + key + ':');
  eq(await late((p) => does(p, 'wheel', { deltaX: -120, deltaY: 0 })), 60, 'a sideways wheel:');
  eq(await late((p) => p.type('step')), 'the top', 'words that come without a key (pasted from a menu, dictated):');
  eq((await late((p, win) => { p.high = (li) => (li.querySelector('button') ? 300 : 0); win.scrollTo(0, 40); })) > 1000, true, 'scrolled by the bar at its side:');
  // a run its address names, slow to come
  const opens = async (then) => {
    const win = framed([{ url: '', state: null }, { url: '#run-190', state: { ...state, line: 194 } }]), p = await log({ ...longLog(), off: /session/ }, '', win);
    p.high = (li) => (li.querySelector('button') ? 0 : 200);
    then(p, win);
    p.st.off = null;
    await p.elapse();
    return page1(p) + ' ' + (topOf(p, 'step 194') === 60 ? 'its place' : 'title at ' + p.el('title').getBoundingClientRect().top);
  };
  eq(await opens(() => {}), 'Run 190 its place', 'nothing done:');
  eq(await opens((p, win) => win.scrollTo(0, 1500)), 'Run 190 title at 12', 'scrolled meanwhile:');
  // left before it was gone back to, the place is still the one that was kept; so is that of a run not open yet
  const win = framed([{ url: '', state }]), p = await log({ ...longLog(), off: /log\?after/ }, '', win);
  win.fire('pagehide');
  eq(JSON.stringify(win.list[0].state), JSON.stringify(state), 'left while the lines were on their way:');
  const run = { words: 'step', typed: 'one', all: false, line: 184, top: 45 }, there = framed([{ url: '', state: null }, { url: '#run-180', state: run }]), q = await log({ ...longLog(), off: /session/ }, '', there);
  there.scrollTo(0, 300);
  await q.elapse();
  there.fire('pagehide');
  eq(JSON.stringify(there.list[1].state), JSON.stringify(run), 'left while the run was asked for:');
});

await check('log/app.js: a run still asked for is let go as soon as the reader goes elsewhere: nothing opens over typed words', async () => {
  const row = (p, rid) => p.runs().find((x) => x.getAttribute('data-run') === String(rid));
  const says = (p, win) => [page1(p), p.el('filter').value, win.location.hash, plain(p.el('lost').textContent)].join(' | ');
  const TRYING = "Not opened: harness isn't answering. Trying again…";
  // come by Forward to a run harness doesn't give now
  const asks = async (list = [{ url: '', state: null }, { url: '#run-170', state: null }]) => {
    const win = framed(list), p = await log({ ...longLog(), off: /session/ }, '', win);
    eq(says(p, win), 'All |  | #run-170 | ' + TRYING, 'asked for:');
    return [win, p];
  };
  const answered = async (p) => { p.st.off = null; for (let i = 0; i < 3; i++) await p.elapse(); };
  // reading on is not going elsewhere, nor are the page's other buttons
  let [win, p] = await asks();
  win.scrollTo(0, 900);
  does(p, 'wheel');
  p.press(p.el('runsMore'));
  p.press(p.el('verify'));
  await p.elapse();
  eq(says(p, win), 'All |  | #run-170 | ' + TRYING, 'scrolled, and other buttons pressed:');
  await answered(p);
  eq(says(p, win), 'Run 170 |  | #run-170 | ', 'it opens by itself:');
  // a word in the filter
  [win, p] = await asks();
  p.type('step 18');
  eq(says(p, win), 'All | step 18 |  | ', 'typed: its sentence goes, the address is that of all lines:');
  const asked = p.fetched.filter((u) => u.includes('session')).length;
  await answered(p);
  eq(says(p, win) + ' ' + p.count(), 'All | step 18 |  |  12 of the newest 100 lines', 'harness answers: nothing opens:');
  eq(p.fetched.filter((u) => u.includes('session')).length, asked, 'nor is it asked for:');
  eq(win.list.map((x) => x.url).join(), ',', 'put right in its place, no step more:');
  // a word while a pressed run is on its way
  p.press(row(p, 180));
  p.type('step 19');
  await p.settle();
  eq(says(p, win), 'All | step 19 |  | ', 'typed before the run came:');
  // another row, which doesn't open either: it says so, and that is all
  [win, p] = await asks();
  p.press(row(p, 180));
  await p.settle();
  eq(says(p, win), "All |  |  | Not opened: harness isn't answering.", 'another row, not given either:');
  await answered(p);
  eq(says(p, win), 'All |  |  | ', 'harness answers: nothing by itself, and its sentence goes:');
  // another row, which opens: Back leads to what the page showed
  [win, p] = await asks();
  p.st.off = null;
  p.press(row(p, 180));
  await p.settle();
  eq(says(p, win) + win.list.map((x) => x.url).join(), 'Run 180 |  | #run-180 | ,,#run-180', 'another row, given:');
  win.history.back();
  await p.settle();
  eq(says(p, win), 'All |  |  | ', 'and Back:');
  // the row of the run that is asked for: at once, and on as before
  [win, p] = await asks();
  p.press(row(p, 170));
  await p.settle();
  eq(says(p, win), 'All |  | #run-170 | ' + TRYING, 'its own row:');
  p.st.off = null;
  p.press(row(p, 170));
  await p.settle();
  eq(says(p, win) + win.list.map((x) => x.url).join(), 'Run 170 |  | #run-170 | ,#run-170', 'opened, no step more:');
  // over an open run: the address is that run's again, and "All lines" leads on from there
  for (const [goes, then] of [[(p) => p.type('step 17'), 'Run 170 | step 17 | #run-170 | ,#run-170,#run-170'], [(p) => p.press(p.el('back')), 'All |  |  | ,#run-170,#run-170,']]) {
    [win, p] = await asks([{ url: '', state: null }, { url: '#run-170', state: null }]);
    await answered(p);
    p.press(row(p, 180));
    await p.settle();
    win.history.back();
    await p.settle();
    p.st.off = /session/;
    win.history.forward();
    await p.settle();
    eq(says(p, win), 'Run 170 |  | #run-180 | ' + TRYING, 'over an open run:');
    goes(p);
    eq(says(p, win) + win.list.map((x) => x.url).join(), then, 'gone elsewhere:');
  }
  // before the runs themselves were read
  win = framed([{ url: '#run-170', state: null }]);
  p = await log({ ...longLog(), off: /./ }, '', win);
  p.type('step 18');
  await answered(p);
  eq(says(p, win), 'All | step 18 |  | ', 'typed before anything was read:');
});

await check("log/app.js: what is read stays in its place; the focus counts only where its row is in view, the pointer's row before it", async () => {
  // a run ends, and its row, the newest, is a line higher then
  const ends = async (then) => {
    const l = longLog();
    delete l.runs[0].end;
    Object.assign(l.runs[0], { end: '', steps: null, running: true });
    l.lines.pop();
    const win = framed(), p = await log(l, '', win);
    let ended = false;
    p.high = (li) => (ended && li === p.el('runs').children[0] ? 90 : 0);
    const facts = p.runs()[0].querySelector('.meta'), swap = facts.replaceWith.bind(facts);
    facts.replaceWith = (e) => { swap(e); ended = true; };
    const e = then(p, win), top = e.getBoundingClientRect().top;
    p.later(600);
    p.st.lines.push(L(199, { kind: 'turn', rid: 190, run: 'Task 190', answer: 'step 199', steps: 9 }));
    await p.next();
    eq(ended, true, 'the run ended:');
    return e.getBoundingClientRect().top - top;
  };
  eq(await ends((p, win) => { p.runs()[1].focus({ preventScroll: true }); win.scrollTo(0, 1500); return p.rows().find((x) => x.getBoundingClientRect().bottom > 45); }), 0, 'the focus out of view, the first line in view:');
  eq(await ends((p) => { p.runs()[1].focus({ preventScroll: true }); return p.runs()[1]; }), 0, 'the focus in view, its row:');
  eq(await ends((p) => { p.runs()[3].focus({ preventScroll: true }); p.document.hovered = p.runs()[0]; return p.runs()[0]; }), 0, "the pointer's row:");
  // the times are written anew at midnight, and the rows are higher with their dates
  const dated = async (then) => {
    const win = framed(), p = await log(longLog(), '', win);
    let day = false;
    const first = p.runs()[0].querySelector('.meta'), swap = first.replaceWith.bind(first);
    first.replaceWith = (e) => { swap(e); day = true; };
    p.high = (li) => (day ? (li.querySelector('button') ? 80 : 70) : 0);
    const e = then(p, win), top = e.getBoundingClientRect().top;
    p.later(86400000);
    await p.next();
    eq(day, true, 'the day changed:');
    return e.getBoundingClientRect().top - top;
  };
  eq(await dated((p, win) => { p.runs()[1].focus({ preventScroll: true }); win.scrollTo(0, 1500); return p.rows().find((x) => x.getBoundingClientRect().bottom > 45); }), 0, 'at midnight, the focus out of view:');
  eq(await dated((p, win) => { win.scrollTo(0, 60); p.runs()[3].focus({ preventScroll: true }); return p.runs()[3]; }), 0, 'at midnight, the focus in view:');
});

await check('log/app.js: a run that opens by itself holds the buttons it moved, and takes the focus from nothing that has it', async () => {
  // the check button and "All lines" stand where the page put them just now
  const opens = async (then) => {
    const win = framed([{ url: '', state: null }, { url: '#run-170', state: null }]), p = await log({ ...longLog(), off: /session/ }, '', win);
    p.later(600);
    then(p, win);
    p.st.off = null;
    await p.elapse();
    eq(page1(p), 'Run 170', 'opened by itself:');
    return [p, win];
  };
  const checks = async (p) => { p.el('verify').fire('click', { detail: 1 }); await p.settle(); return p.el('verified').textContent !== ''; };
  // (nothing is scrolled for it: its title and lines are in view)
  let [p, win] = await opens(() => {});
  eq(win.moves + ' ' + (await checks(p)), '0 false', 'the check button at once:');
  p.el('back').fire('click', { detail: 1 });
  eq(page1(p), 'Run 170', '"All lines" at once:');
  p.later(300);
  eq(await checks(p), false, 'before its half second is over:');
  p.later(200);
  eq(await checks(p), true, 'and after it:');
  // the title out of view (its lines are high): it comes into view, the focus only from the page itself
  const far = (p, win) => { p.high = (li) => (li.querySelector('button') ? 0 : 200); win.scrollTo(0, 1500); };
  [p, win] = await opens((p, win) => { p.el('verify').focus({ preventScroll: true }); far(p, win); });
  eq(win.moves + ' ' + p.el('title').getBoundingClientRect().top + ' ' + (p.document.activeElement === p.el('verify')), '2 12 true', 'the focus on a button:');
  [p, win] = await opens((p, win) => { p.document.activeElement = p.document.body; far(p, win); });
  eq(p.document.activeElement === p.document.body, true, 'on nothing, after a load: it moves no focus:');
  // a run pressed while its address's place is still to come back opens at its title
  const state = { words: 'step 17', typed: '', all: false, line: 173, top: 45 };
  win = framed([{ url: '', state }]);
  p = await log({ ...longLog(), off: /log\?after/ }, '', win);
  p.runs()[2].fire('click', { detail: 1 });
  p.later(600);
  p.runs()[2].fire('click', { detail: 1 });
  await p.settle();
  eq([page1(p), p.el('filter').value, win.scrollY].join(' | '), 'Run 170 |  | 0', 'pressed:');
});

await check('log/app.js: a conversation or a value with the name of something every object has is said as it is', async () => {
  const p = await log({ runs: [{ rid: 1, time: '2026-12-20T19:34:01Z', label: 'x', by: 'owner', conversation: 'constructor', parent: null, steps: 2, end: 'answered' }] });
  eq(plain(p.runs()[0].querySelector('.meta').textContent).includes('in constructor'), true, 'its own name:');
});

await check('log/app.js: every line says what it is about, by the names the desk has', async () => {
  const p = await log();
  const say = async (l) => {
    p.st.lines.push(L(Math.max(100, p.st.lines[p.st.lines.length - 1].seq + 1), l));
    await p.next();
    if (!p.el('fresh').hidden) p.press(p.el('fresh'));
    await p.settle();
    return plain(p.rows()[0].children[0].textContent + ' | ' + p.rows()[0].children[1].textContent).replace(/20 Dec \d\d:\d\d:\d\d · /, '');
  };
  const all = p.rows().length;
  const title = 'Write a file (write_file): a.md, 12 bytes';
  const lines = [
    [{ kind: 'inbox', event: 'open', item: 3, type: 'approval', conversation: 'house-search', rid: 19, title: title + ':' }, 'Item 3 opened: ' + title + ' · type: approval · in House search | Inbox · Run 19'],
    [{ kind: 'inbox', event: 'answered', item: 3, title, answer: 'Allow once', key: 'once', via: 'bar', bytes: 9 }, 'Item 3 answered: ' + title + ' · answer: Allow once · from the desk | Inbox'],
    [{ kind: 'inbox', event: 'answered', item: 3, key: 'once', via: 'bar', bytes: 9 }, 'Item 3 answered · from the desk · answer: once | Inbox'],
    // (a kept message, dropped after its first messages arrived)
    [{ kind: 'inbox', event: 'answered', item: 7, title: 'Not delivered', answer: 'Drop', key: 'drop', via: 'bar', bytes: 4, rest: 4904 }, 'Item 7 answered: Not delivered · answer: Drop · from the desk · only the first part was delivered | Inbox'],
    [{ kind: 'inbox', event: 'expired', item: 7, title: 'Not delivered', why: null, rest: 4904 }, 'Item 7 expired: Not delivered · only the first part was delivered | Inbox'],
    [{ kind: 'inbox', event: 'expired', item: 7, title: 'Not delivered', why: null, rest: null }, 'Item 7 expired: Not delivered | Inbox'],
    [{ kind: 'inbox', event: 'answered', item: 5, title, answer: 'Allow once', key: 'once', via: 'whatsapp', bytes: 9 }, 'Item 5 answered: ' + title + ' · answer: Allow once · from WhatsApp | Inbox'],
    [{ kind: 'inbox', event: 'answered', item: 6, title, answer: 'Work', key: 'work', via: 'fallback', bytes: 9 }, 'Item 6 answered: ' + title + ' · answer: Work · by harness, as nobody answered | Inbox'],
    // (an item that harness's end took with it)
    [{ kind: 'inbox', event: 'void', item: 8, title, why: 'harness restarted' }, 'Item 8 cancelled: ' + title + ' · why: harness restarted | Inbox'],
    [{ kind: 'config', event: 'change undone', change: 4, what: 'trigger', name: 'check', via: 'desk' }, 'Change undone: trigger check · change: 4 · from the desk | Config'],
    [{ kind: 'config', event: 'signed in', server: 'mail', via: 'chat' }, 'Signed in: mail · via: chat | Config'],
    [{ kind: 'inbox', event: 'open', item: 4, title: { bytes: 44 } }, 'Item 4 opened: Private, 44 bytes | Inbox'],
    [{ kind: 'model', rid: 19, run: 'task quotes', provider: 'venice', model: 'glm-5.2', result: 'ok', input_tokens: 51, output_tokens: 2, cache_read: 0, stop_reason: 'end_turn' }, 'Model call: glm-5.2 · venice · tokens: 51 in, 2 out · stop reason: end_turn | Model · Run 19 · task quotes'],
    [{ kind: 'model', rid: 19, run: 'task quotes', provider: 'venice', result: 'NoUrl', detail: 'no url is set' }, 'Model call: venice · failed: no address is set · no url is set | Model · Run 19 · task quotes'],
    // an error by the name the program has for it is said in words, wherever
    // it stands; one without any says what is known, and has its name at the end
    [{ kind: 'model', rid: 19, run: 'task quotes', provider: 'venice', result: 'RateLimited' }, 'Model call: venice · failed: asked to wait | Model · Run 19 · task quotes'],
    [{ kind: 'model', rid: 19, run: 'task quotes', provider: 'venice', result: 'NoSuchThing', detail: 'x' }, 'Model call: venice · failed · x · error name: NoSuchThing | Model · Run 19 · task quotes'],
    [{ kind: 'chat', event: 'research failed', err: 'ConnectFailed' }, 'Research failed · why: no connection could be opened | Chat'],
    [{ kind: 'chat', event: 'research done', stopped: 'no', report: 'r.md', write_error: 'NoSpaceLeft' }, 'Research done · stopped: no · report: r.md · write error: the disk is full | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'Timeout' }, "Not delivered · why: no answer in time | Chat"],
    [{ kind: 'chat', event: 'not delivered', why: 'IMessageNoFiles' }, 'Not delivered · why: no files can be sent there | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'Unexpected' }, 'Not delivered · why: it was not sent · error name: Unexpected | Chat'],
    [{ kind: 'files', event: 'prune failed', why: 'NoSuchThing', folder: 'notes' }, 'Prune failed · why: it failed · folder: notes · error name: NoSuchThing | Files'],
    [{ kind: 'turn', rid: 260, run: 'chat', steps: 1, ended_by: 'Model call failed: Upstream no route' }, 'ended: Model call failed: the provider answers with an error (no route) · 1 step | Turn · Run 260 · chat'],
    [{ kind: 'turn', rid: 260, run: 'chat', steps: 1, ended_by: 'NoSuchThing' }, 'ended: it failed (error name: NoSuchThing) · 1 step | Turn · Run 260 · chat'],
    [{ kind: 'tool', rid: 260, run: 'live', tool: 'desk_live', is_error: true, output: 'ConnectionClosed' }, 'desk_live · output: the connection was closed | Tool · Run 260 · live'],
    // (a program's own output, and a person's word, are as they are)
    [{ kind: 'tool', rid: 260, run: 'chat', tool: 'shell', output: 'ConnectionClosed' }, 'shell · output: ConnectionClosed | Tool · Run 260 · chat'],
    [{ kind: 'send', rid: 19, run: 'task quotes', event: 'refused', text: 'All is well.', bytes: 12, to: 'main', final: true, why: 'no answer in time' }, 'Not sent: All is well · why: no answer in time | Send · Run 19 · task quotes'],
    // (what stood in front of a message; its text keeps its own direction)
    [{ kind: 'send', rid: 19, run: 'task quotes', event: 'sent', tag: '[quotes]', text: 'All is well.', bytes: 12, to: 'main', final: true }, 'Sent: [quotes] All is well. | Send · Run 19 · task quotes'],
    [{ kind: 'send', event: 'sent', tag: '[quotes]', text: { bytes: 44 }, to: 'main' }, 'Sent: [quotes] Private, 44 bytes | Send'],
    // (harness's own lines behind a message: said to be harness's, the same way for words and for sizes)
    [{ kind: 'send', event: 'sent', tag: '[quotes]', text: 'All is well.', after: 'Skipped: 2 mails.\nThe reply was cut at the output limit.', to: 'main' }, 'Sent: [quotes] All is well\n· added by harness: Skipped: 2 mails.\nThe reply was cut at the output limit. | Send'],
    [{ kind: 'send', event: 'refused', text: 'All is well.', after: 'Skipped: 3 mails.', to: 'main', why: 'no answer in time' }, 'Not sent: All is well\n· added by harness: Skipped: 3 mails · why: no answer in time | Send'],
    [{ kind: 'send', event: 'sent', text: 'Here is the list', after: 'Changed 2 files in notes/.', to: 'main' }, 'Sent: Here is the list\n· added by harness: Changed 2 files in notes/. | Send'],
    [{ kind: 'send', event: 'sent', text: 'הנה הרשימה', after: 'Changed 3 files in notes/.', to: 'main', files: 'a.md' }, 'Sent: הנה הרשימה\n· added by harness: Changed 3 files in notes/ · files: a.md | Send'],
    [{ kind: 'send', event: 'sent', text: 'All is well.', after: null, to: 'main' }, 'Sent: All is well. | Send'],
    [{ kind: 'send', event: 'sent', after: 'Skipped: 4 mails.', to: 'main' }, 'Sent: Skipped: 4 mails. | Send'],
    [{ kind: 'send', event: 'sent', text: '', after: 'Skipped: 5 mails.', to: 'main' }, 'Sent: Skipped: 5 mails. | Send'],
    [{ kind: 'send', event: 'sent', text: { bytes: 44 }, after: { bytes: 40 }, to: 'main' }, 'Sent: Private, 44 bytes\n· added by harness: Private, 40 bytes | Send'],
    // (a message that didn't get through: what became of it, and the item it is kept as)
    [{ kind: 'send', event: 'kept', text: 'And bring the bowl.', bytes: 19, to: 'family', final: false, implicit: false, delivered: false, message: 0, parts: 0, why: 'ConnectionRefused', item: 12 }, 'Not sent yet: And bring the bowl · why: connection refused · to: family · item: 12 | Send'],
    // (its first messages arrived: `rest` is what did not, in bytes)
    [{ kind: 'send', event: 'kept', text: 'The whole list.', bytes: 9000, to: 'family', delivered: false, message: 5, parts: 1, rest: 4904, why: 'ConnectionRefused', item: 15 }, 'Sent in part: The whole list · why: connection refused · to: family · item: 15 | Send'],
    [{ kind: 'send', event: 'failed', text: 'The whole list.', bytes: 9000, to: 'main', delivered: false, message: 5, parts: 2, rest: 808, why: 'the chat is gone', item: 16 }, 'Sent in part: The whole list · why: the chat is gone · item: 16 | Send'],
    [{ kind: 'send', event: 'sent', text: 'The whole list.', bytes: 9000, to: 'main', delivered: true, message: 5, parts: 3, rest: 0 }, 'Sent: The whole list. | Send'],
    [{ kind: 'send', event: 'failed', text: 'Dinner at 7.', to: 'family', delivered: false, parts: 0, why: 'the chat is gone', item: 13 }, 'Failed: Dinner at 7 · why: the chat is gone · to: family · item: 13 | Send'],
    [{ kind: 'send', event: 'held', text: 'Dinner at 7.', to: 'family', delivered: false, parts: 0, why: '20 posts this hour', item: 14 }, 'Held: Dinner at 7 · why: 20 posts this hour · to: family · item: 14 | Send'],
    [{ kind: 'send', event: 'sent', text: 'Dinner at 7.', to: 'family', delivered: true, item: 13 }, 'Sent: Dinner at 7 · to: family · item: 13 | Send'],
    // (its words arrived, a file of it didn't)
    // in the form harness writes: `files` is one string, and how many of them arrived stands beside it
    // (src/core.zig, the_log_says_how_many_files_of_a_message_arrived)
    [JSON.parse('{"kind":"send","to":"main","event":"failed","bytes":20,"tag":null,"text":"Here are the quotes.","after":null,"files":"a.pdf, b.pdf, c.pdf","files_sent":1,"files_total":3,"buttons":null,"final":false,"implicit":false,"delivered":false,"message":5,"parts":1,"rest":null,"why":"b.pdf was not delivered (TelegramRefused)","item":null,"changed":null}'), 'Sent with 1 of 3 files: Here are the quotes · why: b.pdf was not delivered (it answers with an error) · files: a.pdf, b.pdf, c.pdf | Send'],
    [{ kind: 'send', event: 'failed', text: 'Here is the quote.', files: 'b.pdf', files_sent: 0, files_total: 1, to: 'main', delivered: false, message: 5, parts: 1, why: 'b.pdf was not delivered (TelegramRefused)' }, 'Sent without its file: Here is the quote · why: b.pdf was not delivered (it answers with an error) · files: b.pdf | Send'],
    [{ kind: 'send', event: 'failed', text: 'Here are the quotes.', files: 'a.pdf, b.pdf', files_sent: 0, files_total: 2, to: 'main', delivered: false, message: 5, parts: 1, why: 'a.pdf was not delivered (TelegramRefused)' }, 'Sent without its files: Here are the quotes · why: a.pdf was not delivered (it answers with an error) · files: a.pdf, b.pdf | Send'],
    [{ kind: 'send', event: 'failed', text: { bytes: 20 }, files: { bytes: 12 }, files_sent: 1, files_total: 2, to: 'diary', delivered: false, message: 5, parts: 1, why: 'b.pdf was not delivered (TelegramRefused)' }, 'Sent with 1 of 2 files: Private, 20 bytes · why: b.pdf was not delivered (it answers with an error) · files: Private, 12 bytes · to: diary | Send'],
    // (an older line has no count: a file didn't arrive, and which did is not known)
    [{ kind: 'send', event: 'failed', text: 'Here are the quotes.', files: 'a.pdf, b.pdf', to: 'main', delivered: false, message: 5, parts: 1, why: 'b.pdf was not delivered (TooLarge)' }, 'Sent, but not whole: Here are the quotes · why: b.pdf was not delivered (it answers with an error) · files: a.pdf, b.pdf | Send'],
    // (none of it arrived)
    [{ kind: 'send', event: 'failed', text: 'Here are the quotes.', files: 'a.pdf', files_sent: 0, files_total: 1, to: 'main', delivered: false, message: 0, parts: 0, why: 'not paired yet' }, 'Failed: Here are the quotes · why: not paired yet · files: a.pdf | Send'],
    [{ kind: 'send', event: 'sent', text: 'Here are the quotes.', files: 'a.pdf, b.pdf', files_sent: null, files_total: null, to: 'main', delivered: true, message: 5, parts: 1 }, 'Sent: Here are the quotes · files: a.pdf, b.pdf | Send'],
    // the first words say what happened, also where the log's event is what was tried
    [{ kind: 'alert', event: 'rang', alert: 2, step: 1, to: '4711', placed: false, why: 'Twilio answered 401' }, 'Alert 2 not placed · step: 1 · to: 4711 · why: Twilio answered 401 | Alert'],
    [{ kind: 'alert', event: 'rang', alert: 2, step: 1, to: '4711', placed: true }, 'Alert 2 rang · step: 1 · to: 4711 · placed: yes | Alert'],
    [{ kind: 'alert', event: 'escalated', alert: 2, member: 'anna', delivered: false, step: 2, why: 'no chat of hers is known' }, 'Alert 2 not delivered · member: anna · step: 2 · why: no chat of hers is known | Alert'],
    [{ kind: 'alert', event: 'announced', alert: 2, step: 1, is_error: true, output: 'no speaker' }, 'Alert 2 not announced · step: 1 · output: no speaker | Alert'],
    [{ kind: 'workflow', event: 'told', instance: 'trips#3', step: 'tell', member: 'anna', delivered: false, why: 'ConnectionRefused' }, 'Workflow message not delivered: trips#3 · step: tell · member: anna · why: connection refused | Workflow'],
    [{ kind: 'workflow', event: 'told done', instance: 'trips#3', step: 'tell', member: 'anna', delivered: false }, 'Workflow message not delivered: trips#3 · step: tell · member: anna | Workflow'],
    [{ kind: 'workflow', event: 'told', instance: 'trips#3', step: 'tell', member: 'anna', delivered: true }, 'Workflow told: trips#3 · step: tell · member: anna · delivered: yes | Workflow'],
    [{ kind: 'chat', event: 'held before, sent', conversation: 'family', delivered: false, why: 'ConnectionRefused', item: 9 }, 'Still not sent · in family · why: connection refused · item: 9 | Chat'],
    [{ kind: 'chat', event: 'held before, sent', item: 9, shown: false }, 'Still not sent · item: 9 | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'raw' }, 'Not delivered · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'house-search', what: 'raw' }, 'Not delivered · why: the messenger refused it · in House search | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'say' }, 'Not delivered · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'post' }, 'Not delivered · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'a_new_kind' }, 'Not delivered · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'house-search', what: 'card' }, 'Not delivered: the topic\'s card · why: the messenger refused it · in House search | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'list' }, 'Not delivered: a list with buttons · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'echo' }, 'Not delivered: what you typed on the desk · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'edit' }, 'Not delivered: a change to a message · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'clear' }, 'Not delivered: a change to a message · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'remove' }, 'Not delivered: a change to a message · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'item' }, 'Not delivered: an item · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'point' }, 'Not delivered: an item · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'again' }, 'Not delivered: a post sent again · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'file' }, 'Not delivered: a file · why: the messenger refused it | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'the messenger refused it', conversation: 'main', what: 'pin' }, 'Not delivered: a pin · why: the messenger refused it | Chat'],
    [{ kind: 'config', event: 'away off', why: 'first_home' }, 'Away off · why: first home | Config'],
    [{ kind: 'chat', event: 'away summary', delivered: false, why: 'ConnectionRefused', item: 9 }, 'Away summary not delivered · why: connection refused · item: 9 | Chat'],
    [{ kind: 'inbox', event: 'answered', item: 3, title: title, answer: 'denied with your reason', key: 'text', via: 'bar', bytes: 9 }, 'Item 3 answered: ' + title + ' · answer: denied with your reason · from the desk | Inbox'],
    [{ kind: 'config', event: 'ending' }, 'Harness stopping | Config'],
    [{ kind: 'config', event: 'goal added', name: 'garden', by: 'owner', agent: 'main', sha256: 'd6' }, 'Goal added: garden | Config · by you'],
    [{ kind: 'chat', event: 'command', command: '/trigger', args: 'run check' }, 'Command: /trigger run check | Chat'],
    [{ kind: 'app', event: 'approved', name: 'kitchen', version: '2' }, 'App approved: kitchen · version: 2 | App'],
    [{ kind: 'config', event: 'grant added', key: 'shell', until: Date.UTC(2026, 11, 21, 9) / 1000 }, 'Grant added: shell · until: 21 Dec 09:00 | Config'],
    [{ kind: 'something', event: 'new here', of_it: [1, 'two'], ok: false, none: null }, 'New here · of it: 1, two · ok: no | Something'],
    // an undo is no line of the run whose changes it takes back, and says which run that is
    // (in the words of `harness log session`: src/session.zig has these lines too)
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', undone: 3, left: 0 }, 'Undone: 3 files in notes | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes, /', undone: 1, left: 2 }, 'Undone: 1 file in notes, the workspace; 2 changed since, left as they are | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', undone: 0, left: 0 }, 'Undo: nothing put back in notes | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', undone: 0, left: 1 }, 'Undo: nothing put back in notes; 1 changed since, left as it is | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: '', undone: 0, left: 0 }, 'Undo: no changes to put back | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', undone: 0, left: 0, already: 2, failed: 0, why: '' }, 'Undo: nothing put back in notes; 2 undone already | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', theirs: 1 }, 'Undo: nothing put back in notes; 1 of a run undone before, left as it is | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', undone: 1, failed: 3, unremoved: 1 }, 'Undone: 1 file in notes; 2 could not be put back; 1 could not be removed | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', failed: 1, unremoved: 1 }, 'Undo: nothing put back in notes; 1 could not be removed | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', undone: 1, theirs: 2 }, 'Undone: 1 file in notes; 2 of a run undone before, left as they are | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', undone: 2, left: 0, already: 0, failed: 1, why: '' }, 'Undone: 2 files in notes; 1 could not be put back | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes, site', undone: 0, left: 0, already: 0, failed: 0, why: 'notes: a symbolic link; site: its snapshots were pruned' }, 'Undo: nothing put back in notes, site; notes: a symbolic link; site: its snapshots were pruned | Files · Run 15'],
    // what nobody changed, but harness keeps no copy of; a number that is 0 is left out
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', undone: 2, kept: 3 }, 'Undone: 2 files in notes; 3 left as they are: no copy of them is kept | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', undone: 0, left: 2, kept: 1, failed: 1 }, 'Undo: nothing put back in notes; 2 changed since, left as they are; 1 left as it is: no copy of it is kept; 1 could not be put back | Files · Run 15'],
    // a restore's number of them is `left`
    [{ kind: 'files', event: 'restore', folder: 'notes', id: 7, before_id: 9, written: 2, deleted: 1, left: 3 }, 'Restore · folder: notes · id: 7 · before id: 9 · written: 2 · deleted: 1 · 3 left as they are: no copy of them is kept | Files'],
    [{ kind: 'files', event: 'restore', folder: 'notes', id: 7, before_id: 9, written: 2, deleted: 1, left: 1 }, 'Restore · folder: notes · id: 7 · before id: 9 · written: 2 · deleted: 1 · 1 left as it is: no copy of it is kept | Files'],
    [{ kind: 'files', event: 'restore', folder: 'notes', id: 7, before_id: 9, written: 2, deleted: 1, left: 0 }, 'Restore · folder: notes · id: 7 · before id: 9 · written: 2 · deleted: 1 | Files'],
    // one name for a schedule: its own run by its name too, and the lines after the first, which don't say what started it
    [{ kind: 'task', name: 'check', event: 'done', sent: true }, 'Schedule done: check · sent: yes | Schedule'],
    [{ seq: 250, kind: 'turn', rid: 250, run: 'task check', by: 'schedule:check', text: 'Check them.' }, 'Check them. | Turn · Run 250 · Schedule: check · started by the schedule “check”'],
    [{ kind: 'tool', rid: 250, run: 'task check', tool: 'read_file', arg: 'a.md' }, 'read_file · arg: a.md | Tool · Run 250 · Schedule: check'],
    // started by hand; a reply that is not whole says so
    [{ seq: 260, kind: 'turn', rid: 260, run: 'task check', by: 'schedule:check', started_by: 'owner', text: 'Check them.' }, 'Check them. | Turn · Run 260 · Schedule: check · started by you'],
    // what a workflow waits on and which call of a worker was judged; an older log has both as a second `kind`
    [{ kind: 'workflow', instance: 'trips#3', event: 'wait', step: 'choose', waits_on: 'item', item: 16 }, 'Workflow waits: trips#3 · step: choose · waits on: item · item: 16 | Workflow'],
    [{ kind: 'item', instance: 'trips#3', event: 'wait', step: 'choose', item: 16 }, 'Workflow waits: trips#3 · step: choose · item: 16 · waits on: item | Workflow'],
    [{ kind: 'timer', instance: 'nap#1', event: 'wait', step: 'rest', until: Date.UTC(2026, 11, 21, 9) / 1000 }, 'Workflow waits: nap#1 · step: rest · until: 21 Dec 09:00 · waits on: timer | Workflow'],
    [{ kind: 'gate', run: 'job 4', by: 'job:4', agent: 'coder', tool: 'worker', call: 'edit', decision: 'deny', why: 'out of its copy', arg: 'notes/a.md' }, 'worker · call: edit · decision: deny · why: out of its copy · arg: notes/a.md | Gate · job 4 · by the job “4”'],
    [{ kind: 'edit', run: 'job 4', by: 'job:4', agent: 'coder', tool: 'worker', decision: 'deny', why: 'out of its copy', arg: 'notes/a.md' }, 'worker · call: edit · decision: deny · why: out of its copy · arg: notes/a.md | Gate · job 4 · by the job “4”'],
    [{ kind: 'turn', rid: 260, run: 'task check', answer: 'The first of the', cut: true, steps: 1 }, "answered: The first of the · cut at the model's output limit · 1 step | Turn · Run 260 · Schedule: check"],
    // a run the owner stopped, and one that harness's own stopping ended: the log says which, and so does its command's output
    [{ kind: 'turn', rid: 260, run: 'chat', answer: 'Stopped.', steps: 1, ended_by: 'Stopped.' }, 'ended: Stopped · 1 step | Turn · Run 260 · chat'],
    [{ kind: 'turn', rid: 260, run: 'chat', answer: 'Stopped: harness stopped.', steps: 1, ended_by: 'Stopped: harness stopped.' }, 'ended: harness stopped · 1 step | Turn · Run 260 · chat'],
    [{ kind: 'tool', rid: 260, run: 'chat', tool: 'shell', arg: 'sleep 30', output: '[harness stopped]', is_error: true }, 'shell · arg: sleep 30 · output: [harness stopped] | Tool · Run 260 · chat'],
    // (one harness took back; the one above, closed with it, is "cancelled" as the Inbox says)
    [{ kind: 'inbox', event: 'withdrawn', item: 9, title, why: 'its run stopped' }, 'Item 9 withdrawn: ' + title + ' · why: its run stopped | Inbox'],
    // a run harness was killed in, by the line it has from the next start (src/core.zig, cutLine), in the words of
    // `harness log session`; then each folder beside the snapshot of before the run
    [{ kind: 'files', rid: 202, conversation: 'main', run: 'chat', event: 'cut off', why: 'harness stopped', folders: ['notes'], before: [9], files: ['differ'], way: '/restore notes 9 puts the folder back' }, 'Cut off: harness stopped. /restore notes 9 puts the folder back · notes differs from snapshot 9 | Files · Run 202 · chat'],
    [{ kind: 'files', rid: 203, conversation: 'house-search', run: 'chat/h1', event: 'cut off', why: 'harness stopped' }, 'Cut off: harness stopped · in House search | Files · Run 203 · chat/h1'],
    [{ kind: 'files', rid: 204, conversation: 'main', run: 'chat', event: 'cut off', why: 'harness stopped', folders: ['notes', 'site', '/'], before: [9, 4, 2], files: ['differ', 'same', 'unknown'], way: '/restore notes 9 and /restore / 2 put the folders back' }, 'Cut off: harness stopped. /restore notes 9 and /restore / 2 put the folders back · notes differs from snapshot 9 · site is as in snapshot 4 · the workspace may differ from snapshot 2 | Files · Run 204 · chat'],
    [{ kind: 'files', rid: 204, conversation: 'main', run: 'chat', event: 'cut off', why: 'harness stopped', folders: ['site'], before: [4], files: ['same'] }, 'Cut off: harness stopped · site is as in snapshot 4 | Files · Run 204 · chat'],
    // (what only a later start could look at)
    [{ kind: 'files', rid: 202, conversation: 'main', run: 'chat', event: 'folder looked at', folders: ['notes'], before: [9], files: ['unknown'], way: '/restore notes 9 puts the folder back' }, 'Folder looked at. /restore notes 9 puts the folder back · notes may differ from snapshot 9 | Files · Run 202 · chat'],
    // (the line of before 0.5.2, one for each folder: its fields by their names, and no run's own line)
    [{ kind: 'files', event: 'cut off', run: 202, folder: 'notes', before: 9, files: 'differ', way: true }, 'Cut off · folder: notes · before: 9 · files: differ · way: yes | Files · 202'],
    // no error by the program's name for it: the desk's words where it has some (a log of before 0.5.2 has the names)
    [{ kind: 'chat', event: 'not delivered', why: 'TelegramRefused', bytes: 13 }, 'Not delivered · why: it answers with an error · bytes: 13 | Chat'],
    [{ kind: 'chat', event: 'desk echo not sent', why: 'RateLimited' }, 'Desk echo not sent · why: it asked to wait | Chat'],
    // the same names of another event's error say nothing of a channel
    [{ kind: 'chat', event: 'voice note not transcribed', why: 'TooLarge' }, 'Voice note not transcribed · why: too large | Chat'],
    [{ kind: 'chat', event: 'photo not read', why: 'BadResponse' }, 'Photo not read · why: its answer could not be read | Chat'],
    [{ kind: 'chat', event: 'not delivered', why: 'it can\'t be reached', bytes: 13 }, 'Not delivered · why: it can\'t be reached · bytes: 13 | Chat'],
    [{ kind: 'files', event: 'prune failed', why: 'NoSpaceLeft' }, 'Prune failed · why: the disk is full | Files'],
    [{ kind: 'chat', event: 'not delivered', why: 'Telegram is off', bytes: 13 }, 'Not delivered · why: Telegram is off · bytes: 13 | Chat'],
    // /stop: "nothing was running" only when nothing was, also not a command a killed harness left
    [{ kind: 'chat', event: 'stop', chat_turn: false, background_runs: 0, client_requests: 0, queued_dropped: 0, still_ending: false, research: 0 }, 'Stop: nothing was running | Chat'],
    [{ kind: 'chat', event: 'stop', chat_turn: false, background_runs: 0, client_requests: 0, queued_dropped: 0, still_ending: false, research: 0, earlier_ended: 1, earlier_left: 0 }, 'Stop · 1 command from before harness stopped ended | Chat'],
    [{ kind: 'chat', event: 'stop', chat_turn: false, background_runs: 0, client_requests: 0, queued_dropped: 0, still_ending: false, research: 0, earlier_ended: 2, earlier_left: 1 }, 'Stop · 2 commands from before harness stopped ended · 1 command from before harness stopped not ended | Chat'],
    [{ kind: 'chat', event: 'stop', chat_turn: true, background_runs: 0, client_requests: 0, queued_dropped: 0, still_ending: false, research: 0, earlier_ended: 0, earlier_left: 1 }, 'Stop · 1 command from before harness stopped not ended · chat turn: yes | Chat'],
    // an app's act, a call of harness's own and a live session are something too
    [{ kind: 'chat', event: 'stop', chat_turn: false, background_runs: 0, client_requests: 0, queued_dropped: 0, still_ending: false, research: 0, app_acts: 2, other_calls: 1, live_session: true }, 'Stop · app acts: 2 · other calls: 1 · live session: yes | Chat'],
    // a command a killed harness left, that /stop ended or couldn't (it has the run's number alone)
    [{ kind: 'chat', event: 'command ended', run: 205, conversation: 'main', why: null }, 'Command ended | Chat · Run 205'],
    [{ kind: 'chat', event: 'command not ended', run: 205, conversation: 'house-search', why: 'still going after it was ended' }, 'Command not ended · in House search · why: still going after it was ended | Chat · Run 205'],
    [{ kind: 'chat', event: 'command not ended', run: 205, conversation: 'main', why: 'harness was started from it' }, 'Command not ended · why: harness was started from it | Chat · Run 205'],
    [{ kind: 'chat', event: 'command not ended', run: 205, conversation: 'main', why: 'not known which process it is' }, 'Command not ended · why: not known which process it is | Chat · Run 205'],
    // a goal's runs; the runs of an older log are "done" as a schedule's
    [{ kind: 'task', name: 'garden', event: 'goal run started' }, 'Goal run started: garden | Schedule'],
    [{ kind: 'task', name: 'garden', event: 'goal run done', sent: true }, 'Goal run done: garden · sent: yes | Schedule'],
    [{ kind: 'task', name: 'garden', event: 'goal run done', sent: false, why: 'the answer was NOTHING' }, 'Goal run done: garden · sent: no · why: the answer was NOTHING | Schedule'],
    // (why the run failed, not why its message wasn't sent)
    [{ kind: 'task', event: 'goal run failed', name: 'garden', sent: true, why: 'Model budget used up: 3 of 3.' }, 'Goal run failed: garden · why: Model budget used up: 3 of 3 · sent: yes | Schedule'],
    [{ kind: 'task', event: 'goal run failed', name: 'garden', sent: false, why: 'Model budget used up: 3 of 3.' }, 'Goal run failed: garden · why: Model budget used up: 3 of 3 · sent: no | Schedule'],
    [{ kind: 'task', name: 'garden', event: 'goal run failed', why: 'its agent is not defined', agent: 'coder' }, 'Goal run failed: garden · why: its agent is not defined · agent: coder | Schedule'],
    [{ kind: 'task', name: 'garden', event: 'goal done', run: 'goal garden/9', outside: false }, 'Goal done: garden · outside: no | Schedule · goal garden/9'],
    // a channel that asks to wait, and what goes out there after that: the text's first messages may be there already
    [{ kind: 'chat', event: 'rate limited', conversation: 'main', wait_s: 20 }, 'Channel asked to wait: 20 s | Chat'],
    [{ kind: 'chat', event: 'rate limited', conversation: 'house-search', wait_s: 3600 }, 'Channel asked to wait: 3600 s · in House search | Chat'],
    [{ kind: 'send', event: 'sent', text: 'Dinner at 7.', bytes: 12, to: 'family', delivered: null, later: true, message: 0, parts: 0 }, 'Sent later: Dinner at 7 · its channel asked to wait · to: family | Send'],
    [{ kind: 'send', event: 'sent', text: 'The whole list.', bytes: 9000, to: 'main', delivered: null, later: true, message: 5, parts: 1 }, 'Sent in part, the rest later: The whole list · its channel asked to wait | Send'],
    [{ kind: 'send', rid: 19, run: 'task quotes', event: 'sent', after: 'Too many steps.', bytes: 15, to: 'main', delivered: null, later: true }, 'Sent later: Too many steps · its channel asked to wait | Send · Run 19 · task quotes'],
    [{ kind: 'send', event: 'sent', text: { bytes: 44 }, to: 'main', delivered: null, later: true }, 'Sent later: Private, 44 bytes · its channel asked to wait | Send'],
    // what a symbolic link stands in the place of now (`undoSaid` in session.zig)
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', undone: 2, left: 1, kept: 1, links: 1, failed: 1 }, 'Undone: 2 files in notes; 1 changed since, left as it is; 1 left as it is: no copy of it is kept; 1 is a link now, not undone; 1 could not be put back | Files · Run 15'],
    [{ kind: 'files', event: 'undo', run: 15, folders: 'notes', links: 2 }, 'Undo: nothing put back in notes; 2 are links now, not undone | Files · Run 15'],
    // the runs of a killed harness that had a command going in the folder a restore wrote
    [{ kind: 'files', event: 'restore', folder: 'notes', id: 7, before_id: 9, written: 2, deleted: 1, left: 1, going: [202] }, 'Restore · folder: notes · id: 7 · before id: 9 · written: 2 · deleted: 1 · 1 left as it is: no copy of it is kept · run 202 had a command going there | Files'],
    [{ kind: 'files', event: 'restore', folder: 'notes', id: 7, before_id: 9, written: 2, deleted: 1, going: [202, 205, 207] }, 'Restore · folder: notes · id: 7 · before id: 9 · written: 2 · deleted: 1 · runs 202, 205 and 207 had commands going there | Files'],
    [{ kind: 'files', event: 'restore', folder: 'notes', id: 7, before_id: 9, written: 2, deleted: 1, going: [] }, 'Restore · folder: notes · id: 7 · before id: 9 · written: 2 · deleted: 1 | Files'],
    [{ kind: 'files', event: 'restore begun', folder: 'notes', id: 7, before_id: 9, going: null }, 'Restore begun · folder: notes · id: 7 · before id: 9 | Files'],
    [{ kind: 'files', event: 'restore begun', folder: 'notes', id: 7, before_id: 9, going: [202] }, 'Restore begun · folder: notes · id: 7 · before id: 9 · run 202 had a command going there | Files'],
    // the clean-up, where a kept snapshot can't be read (`prune` in snapshots.zig)
    [{ kind: 'files', event: 'prune', snapshots: 1, objects: 0, unread: 'snapshots/folders/ab12/1 (notes)', why: null }, 'Prune · snapshots: 1 · objects: 0 · unread: snapshots/folders/ab12/1 (notes) | Files'],
    [{ kind: 'files', event: 'prune', snapshots: 0, objects: 0, unread: 'snapshots/folders/ab12', why: 'over the size limit until they can be read' }, 'Prune · snapshots: 0 · objects: 0 · unread: snapshots/folders/ab12 · why: over the size limit until they can be read | Files'],
    // where outside text came from: a case and a job's report in the words of harness's question (src/outside.zig), all else as before
    [{ kind: 'turn', rid: 260, run: 'chat', event: 'failed', why: 'ConnectionRefused', outside: ['case Boiler leaks', 'job 3', 'page a.example'], outside_more: 2 }, 'Failed · why: connection refused · outside: the case “Boiler leaks”, the report of job 3, page a.example, and 2 more | Turn · Run 260 · chat'],
    [{ kind: 'turn', rid: 260, run: 'chat', event: 'summarised', turns: 4, outside: ['case הדוד'] }, 'Summarised · turns: 4 · outside: the case “הדוד” | Turn · Run 260 · chat'],
    [{ kind: 'turn', rid: 260, run: 'chat', event: 'failed', why: 'ConnectionRefused', outside: ['page a.example', 'job', 'job Boiler', 'mail quoted'], outside_more: 2 }, 'Failed · why: connection refused · outside: page a.example, job, job Boiler, mail quoted · outside more: 2 | Turn · Run 260 · chat'],
    [{ kind: 'gate', rid: 260, run: 'chat', tool: 'shell', arg: 'ls', decision: 'ask', outside: ['case Boiler leaks'] }, 'shell · decision: ask · arg: ls | Gate · Run 260 · chat'],
  ];
  for (const [l, said] of lines) eq(await say(l), said, l.kind + ' ' + (l.event || '') + ':');
  // an alert's own steps are no run's last line
  eq(await say({ kind: 'alert', event: 'open', alert: 4, rid: 19, run: 'task quotes', steps: 2, text: 'The kettle is on.' }), 'Alert 4 opened: The kettle is on · steps: 2 | Alert · Run 19 · task quotes', 'an alert:');
  eq(plain(p.runs().find((b) => b.textContent.includes('Compare the quotes')).textContent).includes('Running'), true, 'its run is still going:');
  p.type('');
  eq(p.rows().length, all + lines.length + 1, 'no line is left out:');
  for (const [typed, n] of [['family item: 12', 1], ['cancelled', 1], ['withdrawn', 1], ['cut off', 5], ['cut off run 202', 1], ['run 202', 2], ['folder looked at', 1], ['/restore notes 9', 3], ['rang', 1], ['escalated', 0], ['announced', 1], ['workflow told', 1], ['failed', 21], ['kept bowl', 1], ['item answered', 6], ['sent in part', 3], ['task done', 4], ['schedule done', 4], ['house search', 6], ['skipped mails', 4], ['reply output limit', 1], ['added by harness:', 5], ['list changed', 1], ['workflow waits', 3], ['run 15', 16], ['run 1', 4], ['gate notes/a.md', 2], ['command ended run 205', 4], ['run 205', 4], ['goal run garden', 6], ['rate limited', 2], ['channel asked to wait', 6], ['sent later', 4], ['links now', 1], ['had a command', 3], ['boiler leaks', 1], ['report of job 3', 1]]) { p.type(typed); eq(p.rows().length, n, 'the filter, ' + typed + ':'); }
  // the runs by the same names
  const own = (rid, label, by) => ({ rid, time: '2026-12-20T19:37:00Z', label, by, conversation: 'main', parent: null, steps: 1, end: 'answered' });
  const q = await log({ runs: [own(9, 'task check', 'schedule:check'), own(8, 'goal garden', 'goal:garden'), own(7, 'poll news', 'trigger:news'), own(6, 'task check', 'owner'), own(5, 'Schedule: check', 'owner')], lines: [L(9, { kind: 'turn', rid: 9, run: 'task check', by: 'schedule:check', text: 'go' })] });
  eq(q.runs().map((b) => b.children[0].textContent).join(' | '), 'Schedule: check | Goal: garden | Trigger: news | task check | Schedule: check', 'the runs:');
  // why one failed is in words, of an older log too
  const bad = (rid, end) => ({ ...own(rid, 'chat', 'owner'), end });
  const f = await log({ runs: [bad(9, 'ConnectionRefused'), bad(8, 'NoSuchThing'), bad(7, 'Model call failed at local: Timeout '), bad(6, 'Time limit reached for this turn.')] });
  eq(f.runs().map((b) => plain(b.textContent).split(' · ').pop()).join(' | '), 'connection refused | it failed (error name: NoSuchThing) | Model call failed at local: no answer in time | Time limit reached for this turn.', 'how they ended:');
  q.press(q.runs()[0]);
  await q.settle();
  eq(plain(q.el('title').textContent), 'Run 9: Schedule: check', 'the title:');
});

await check("log/app.js: a long text opened out keeps its paragraphs, harness's own lines one of them; folded it is one with them", async () => {
  const long = 'All is well. '.repeat(30).trim() + '\n\n' + 'Nothing is due. '.repeat(30).trim(), own = { rid: 1, run: 'chat', by: 'owner' };
  const p = await log({ lines: [L(1, { kind: 'send', event: 'sent', ...own, text: long, after: 'Skipped: 2 mails.' }), L(2, { kind: 'send', event: 'sent', ...own, text: long }), L(3, { kind: 'turn', ...own, answer: long, steps: 1 })] });
  const broken = () => p.rows().map((li) => li.children[0].classList.contains('whole')).join(' ');
  const link = (i) => p.rows()[i].children.find((x) => x.tagName === 'BUTTON');
  eq(plain(p.rows()[2].children[0].textContent).endsWith('is due\n· added by harness: Skipped: 2 mails.'), true, 'its words:');
  eq(broken(), 'false false false', 'folded:');
  for (let i = 0; i < 3; i++) p.press(link(i));
  eq([0, 1, 2].map((i) => link(i).textContent).join(' ') + ' ' + broken(), 'Show less Show less Show less true true true', 'opened:');
  p.press(link(1));
  eq(broken(), 'true false true', 'folded again:');
});

await check("log/app.js: a run's title stands in quotation marks where it is the words of the owner's own message, and nowhere else", async () => {
  const own = (rid, label, said, by = 'owner') => ({ rid, time: '2026-12-20T19:37:00Z', label, ...(said === undefined ? {} : { said }), by, conversation: 'main', parent: null, steps: 1, end: 'answered' });
  const runs = [own(9, 'Book the train', true), own(8, 'Private message', false), own(7, 'task check', false, 'schedule:check'), own(6, 'An older harness', undefined), own(5, '', true), own(4, 'להזמין רכבת ל-Lviv', true)];
  const shown = ['“Book the train”', 'Private message', 'Schedule: check', 'An older harness', 'Run 5', '“להזמין רכבת ל-Lviv”'];
  const p = await log({ runs, lines: runs.map((r) => L(r.rid, { kind: 'turn', rid: r.rid, run: r.label, by: r.by, text: 'x' })).concat([L(2, { kind: 'turn', rid: 2, run: 'Older than the list', by: 'owner', text: 'x' })]).reverse() });
  p.press(p.el('runsMore'));
  const name = (i) => p.runs()[i].children[0];
  eq(runs.map((r, i) => name(i).textContent).join(' | '), shown.join(' | '), 'the runs:');
  eq([name(0).dir || '', name(5).dir].join(' '), ' rtl', 'each runs its own way, whole:');
  for (let i = 0; i < runs.length; i++) {
    p.later(600);
    p.press(p.runs()[i]);
    await p.settle();
    eq(plain(p.el('title').textContent), 'Run ' + runs[i].rid + (i === 4 ? '' : ': ' + shown[i]), 'the title of ' + runs[i].rid + ':');
  }
  // a line's details name the run as its line has it
  const line = p.rows()[0].querySelector('.meta').textContent;
  eq(line.includes('“'), false, "a line's details, " + line + ':');
  const q = await log({ runs, lines: p.st.lines }, '#run-2');
  eq(plain(q.el('title').textContent), 'Run 2: Older than the list', 'what does not say so:');
});

await check("log/app.js: the run its address names is asked for again once harness answers", async () => {
  const shown = (p) => (p.el('title').textContent || 'All') + ' | ' + p.el('lost').textContent;
  for (const [unread, again] of [[500, true], [404, false]]) {
    const p = await log({ unread }, '#run-19');
    eq(shown(p), 'All | Not opened: OutOfMemory.' + (again ? ' Trying again…' : ''), unread + ':');
    await p.next();
    eq(shown(p), 'All | Not opened: OutOfMemory.' + (again ? ' Trying again…' : ''), unread + ', still:');
    p.st.unread = 0;
    await p.next();
    eq(shown(p), again ? 'Run 19: Compare the quotes | ' : 'All | Not opened: OutOfMemory.', unread + ', and harness answers:');
  }
  // another was opened meanwhile: the first is let go
  const q = await log({ unread: 500 }, '#run-19');
  q.st.unread = 0;
  q.press(q.runs()[1]);
  await q.settle();
  await q.next();
  eq(plain(q.el('title').textContent), 'Run 1: Private, 412 bytes', 'the one pressed stays:');
  // a press that opens nothing is pressed again by the reader
  const r = await log({ unread: 500 });
  r.press(r.runs()[1]);
  await r.settle();
  r.st.unread = 0;
  await r.next();
  eq(shown(r), 'All | Not opened: OutOfMemory.', 'a press:');
});

await check('log/app.js: a run cut off, or ended when the list no longer holds it, isn\'t "Running" any more', async () => {
  const facts = (p) => plain(p.runs()[0].children[1].textContent).split(' · ').pop();
  const p = await log();
  p.press(p.runs()[0]);
  await p.settle();
  eq(facts(p) + ' ' + p.el('going').hidden, 'Running false', 'it runs:');
  // harness was away, and started again: its run neither runs nor ended
  p.st.down = true;
  await p.next();
  p.st.runs = [{ ...p.st.runs[0], running: false }, p.st.runs[1]];
  p.st.down = false;
  await p.next();
  await p.settle();
  eq(facts(p) + ' ' + p.el('going').hidden, 'in House search true', 'cut off:');
  // its line of the next start says it, in its row and on its page, whether the list has it yet or not
  const row = { kind: 'files', rid: 19, conversation: 'house-search', run: 'task quotes', event: 'cut off', why: 'harness stopped' };
  const more = { folders: ['notes'], before: [9], files: ['differ'], way: '/restore notes 9 puts the folder back' };
  for (const [had, end] of [[{}, ''], [more, ''], [more, 'Cut off: harness stopped.']]) {
    const c = await log();
    c.press(c.runs()[0]);
    await c.settle();
    c.st.down = true;
    await c.next();
    c.st.runs = [{ ...c.st.runs[0], running: false, end }, c.st.runs[1]];
    c.st.lines.push(L(21, { ...row, ...had }));
    c.st.down = false;
    await c.next();
    await c.settle();
    eq(facts(c) + ' ' + c.el('going').hidden, 'Cut off: harness stopped. true', 'its row:');
    eq(c.runs()[0].querySelector('.bad') ? 'marked' : 'not marked', 'marked', 'as an end without an answer:');
    if (!c.el('fresh').hidden) c.press(c.el('fresh'));
    eq(plain(c.rows()[0].children[0].textContent), had.way ? 'Cut off: harness stopped. /restore notes 9 puts the folder back · notes differs from snapshot 9 · in House search' : 'Cut off: harness stopped · in House search', 'its page:');
    eq(c.rows()[0].className, 'bad', 'its line is marked:');
    // read anew, the list has it from the line as well
    const d = await log({ runs: c.st.runs, lines: c.st.lines });
    eq(facts(d), 'Cut off: harness stopped.', 'read anew:');
  }
  // a run that ended is not cut off, whatever a line after that says
  const ended = await log();
  ended.press(ended.runs()[0]);
  await ended.settle();
  ended.st.lines.push(L(21, { kind: 'turn', rid: 19, run: 'task quotes', answer: 'Done.', steps: 3 }), L(22, { ...row }));
  await ended.next();
  eq(facts(ended) + ' ' + ended.el('going').hidden, 'Answered true', 'ended before:');
  // more than 99 others started since: its own last line says it
  for (const [last, said] of [[{ answer: 'Done.', steps: 3 }, 'Answered'], [{ ended_by: 'Too many steps.', steps: 3 }, 'Too many steps.'], [{ ended_by: 'Stopped.', steps: 1 }, 'Stopped.'], [{ ended_by: 'Stopped: harness stopped.', steps: 1 }, 'Stopped: harness stopped.']]) {
    const q = await log();
    q.press(q.runs()[0]);
    await q.settle();
    q.st.runs = Array.from({ length: 100 }, (_, i) => ({ rid: 200 - i, time: '2026-12-20T19:37:00Z', label: 'r', by: 'owner', conversation: 'main', parent: null, steps: 1, end: 'answered' }));
    q.st.lines.push(L(201, { kind: 'turn', rid: 19, run: 'task quotes', ...last }));
    await q.next();
    eq(facts(q) + ' ' + q.el('going').hidden, said + ' true', 'ended past the newest 100:');
  }
  // the list is read before the run's end is in it, but after its last line came
  const s = await log();
  s.st.lines.push(L(21, { kind: 'turn', rid: 19, run: 'task quotes', answer: 'Done.', steps: 3 }), L(22, { kind: 'turn', rid: 22, run: 'more', by: 'owner', text: 'go' }));
  s.st.runs = [{ rid: 22, time: '2026-12-20T19:37:00Z', label: 'more', by: 'owner', conversation: 'main', parent: null, steps: null, end: '', running: true }, ...s.st.runs];
  await s.next();
  s.press(s.el('runsFresh'));
  await s.settle();
  const behind = s.runs().find((b) => b.getAttribute('data-run') === '19');
  eq(plain(behind.textContent).replace(/ · .* · /, ' … '), 'Compare the quotesRun 19 … Answered', 'a list a moment behind its lines:');
});

await check('log/app.js: a line written after the page was drawn waits behind "N new lines"; an opened run follows its own', async () => {
  const p = await log();
  const first = p.rows()[0];
  eq(p.el('fresh').hidden, true, 'nothing waits at first:');
  p.st.lines.push(L(21, { kind: 'tool', rid: 1, run: 'chat', tool: 'send_mail', output: 'sent' }));
  await p.next();
  eq(p.rows().length, 7, 'the rows are as they were:');
  eq(p.rows()[0] === first, true, 'the first row is the same element:');
  eq(p.el('fresh').hidden + ' ' + p.el('fresh').textContent, 'false 1 new line', 'the button:');
  p.st.lines.push(L(22, { kind: 'tool', rid: 1, run: 'chat', tool: 'read_file' }));
  await p.next();
  eq(p.el('fresh').textContent, '2 new lines', 'and counts:');
  p.press(p.el('fresh'));
  eq(p.rows().length, 9, 'taken:');
  eq(p.el('fresh').hidden, true, 'the button goes:');
  eq(p.document.activeElement === p.el('lines'), true, 'the focus goes to the list:');
  eq(p.count(), '9 lines', 'the count:');
  // a run opened: marked in the list, and its new lines (a helper's too) wait for it; another run's do not
  p.press(p.runs()[0]);
  await p.settle();
  eq(p.el('title').textContent, 'Run 19: Compare the quotes', 'the heading:');
  eq(p.el('back').hidden, false, '"All lines" shows:');
  eq(p.runs().map((b) => b.getAttribute('aria-current')).join(','), 'true,false', 'the open run is marked:');
  eq(p.rows().length, 2, 'its lines:');
  p.st.lines.push(L(23, { kind: 'tool', rid: 19, run: 'task quotes', tool: 'web_fetch' }), L(24, { kind: 'tool', rid: 1, run: 'chat', tool: 'shell' }), L(25, { kind: 'turn', rid: 25, parent: 19, run: 'task quotes/h1', by: 'trigger:mail', text: 'look it up' }));
  await p.next();
  eq(p.rows().length, 2, 'the rows are as they were:');
  eq(p.el('fresh').textContent, '2 new lines', 'its own two wait:');
  p.press(p.el('fresh'));
  eq(p.rows().length, 4, 'taken:');
  eq(p.count(), '4 lines', 'the run\'s count:');
  // its changes put back: a line of its page too; another run's is not
  p.st.lines.push(L(26, { kind: 'files', event: 'undo', run: 1, folders: 'notes', undone: 1, left: 0 }), L(27, { kind: 'files', event: 'undo', run: 19, folders: 'notes', undone: 2, left: 0 }));
  await p.next();
  eq(p.el('fresh').textContent, '1 new line', 'the undo of its changes waits:');
  p.press(p.el('fresh'));
  eq(plain(p.rows()[0].children[0].textContent), 'Undone: 2 files in notes', 'and is on its page:');
  // a command it left, that /stop ended later or didn't: a line of its page too; another run's is not
  p.st.lines.push(L(28, { kind: 'chat', event: 'command ended', run: 1, conversation: 'main' }), L(29, { kind: 'chat', event: 'command ended', run: 19, conversation: 'main' }), L(30, { kind: 'chat', event: 'command not ended', run: 19, conversation: 'main', why: 'harness was started from it' }));
  await p.next();
  eq(p.el('fresh').textContent, '2 new lines', 'what became of its commands waits:');
  p.press(p.el('fresh'));
  eq(p.rows().slice(0, 2).map((r) => plain(r.children[0].textContent)).join(' | '), 'Command not ended · why: harness was started from it | Command ended', 'and is on its page:');
  // (a line that only names a run is not of it)
  p.st.lines.push(L(31, { kind: 'chat', event: 'started', run: 19, conversation: 'main' }));
  await p.next();
  eq(p.el('fresh').hidden + ' ' + p.rows().length, 'true 7', 'no line of its page:');
  // "All lines": everything written meanwhile is there, the focus on the run that was open
  p.press(p.el('back'));
  eq(p.rows().length, 18, 'all lines:');
  eq(p.el('title').textContent, 'Lines, newest first', 'the heading:');
  eq(p.document.activeElement === p.runs()[0], true, 'the focus on the run that was open:');
  eq(p.runs().map((b) => b.getAttribute('aria-current')).join(','), 'false,false', 'no run is marked:');
  // a run that can't be read: what is shown stays, and the line says which
  p.st.runs = [...p.st.runs, { rid: 77, time: '2026-12-20T19:35:00Z', label: 'gone run', by: 'owner', conversation: 'main', parent: null, steps: null, end: '' }];
  p.st.lines.push(L(29, { kind: 'config', event: 'reload' }));
  await p.next();
  p.press(p.el('fresh'));
  await p.settle();
  p.press(p.runs()[2]);
  await p.settle();
  eq(p.el('lost').textContent, 'Not opened: no such run in the log.', 'a run that is not there:');
  eq(p.rows().length, 18, 'the lines stay:');
});

const named = (p) => p.runs().map((b) => b.getAttribute('data-rid')).join();
await check('log/app.js: a run opened leaves the list of runs as it is; those that started since wait behind "N new runs"', async () => {
  const p = await log();
  const row = p.runs()[1], asked = () => p.fetched.filter((u) => u.startsWith('api/log/runs')).length;
  const before = asked();
  // two runs start; the one below the fold is pressed
  const started = (rid, label) => { p.st.runs = [{ rid, time: '2026-12-20T19:36:00Z', label, by: 'owner', conversation: 'main', parent: null, steps: null, end: '', running: true }, ...p.st.runs]; p.st.lines.push(L(rid, { kind: 'turn', rid, run: label, by: 'owner', text: 'go' })); };
  started(21, 'first new');
  await p.next();
  eq(p.el('runsFresh').hidden + ' ' + p.el('runsFresh').textContent, 'false 1 new run', 'offered:');
  started(22, 'second new');
  await p.next();
  eq(p.el('runsFresh').textContent, '2 new runs', 'and counted:');
  row.focus();
  p.press(row);
  await p.settle();
  eq(p.runs().length + ' ' + (p.runs()[1] === row), '2 true', 'the rows are the same ones:');
  eq(p.document.activeElement === row, true, 'the focus is on the pressed row:');
  eq(p.runs().map((b) => b.getAttribute('aria-current')).join(), 'false,true', 'which is marked:');
  eq(asked(), before, 'the list was not read again:');
  p.press(p.el('back'));
  await p.settle();
  eq(p.runs().length + ' ' + p.el('runsFresh').textContent, '2 2 new runs', 'nor by "All lines":');
  // asked for: there, the newest first, the focus on it
  p.el('runsFresh').focus();
  p.press(p.el('runsFresh'));
  await p.settle();
  eq(p.runs().length, 4, 'all of them:');
  eq(p.runs()[0].textContent.includes('second new'), true, 'the newest first:');
  eq(p.el('runsFresh').hidden, true, 'none waits:');
  eq(p.document.activeElement === p.runs()[0], true, 'the focus goes to the newest:');
  // more than a list holds: those older than its newest run are none of the new ones
  const many = Array.from({ length: 130 }, (_, i) => ({ rid: 200 - i, time: '2026-12-20T19:37:00Z', label: 'r', by: 'owner', conversation: 'main', parent: null, steps: 1, end: 'answered' }));
  p.st.runs = many.slice(0, 100);
  for (const r of many.slice().reverse()) p.st.lines.push(L(r.rid, { kind: 'turn', rid: r.rid, run: 'r', by: 'owner', text: 'go' }));
  await p.next();
  eq(p.el('runsFresh').textContent, '130 new runs', 'more than the list holds:');
  p.press(p.el('runsFresh'));
  await p.settle();
  eq(p.el('runsTitle').textContent + ' ' + p.el('runsFresh').hidden, 'The newest 100 runs true', 'none waits once the newest are shown:');
});

await check('log/app.js: the open run\'s row is among the first five or after them; a second press opens nothing', async () => {
  const runs = [], lines = [];
  for (let i = 9; i > 0; i--) { runs.push({ rid: i, time: '2026-12-20T19:34:0' + i + 'Z', label: 'run ' + i, by: 'owner', conversation: 'main', parent: null, steps: 1, end: 'answered' }); lines.unshift(L(i, { kind: 'turn', rid: i, run: 'chat', by: 'owner', text: 'hi' })); }
  const p = await log({ runs, lines });
  const shownRuns = () => p.runs().filter((b) => /run \d/.test(b.textContent)).map((b) => /run (\d)/.exec(b.textContent)[1]).join('');
  eq(shownRuns(), '98765', 'the first five:');
  p.press(p.el('runsMore'));
  eq(shownRuns(), '987654321', 'all:');
  // just drawn, and the second of a double press
  p.runs()[8].fire('click', { detail: 1 });
  p.later(600);
  p.runs()[8].fire('click', { detail: 2 });
  await p.settle();
  eq(p.el('title').textContent.startsWith('Run'), false, 'neither opens one:');
  p.press(p.runs()[8]);
  await p.settle();
  eq(p.el('title').textContent, 'Run 1: run 1', 'a press of its own does:');
  p.press(p.el('runsMore'));
  eq(shownRuns(), '987651', 'fewer, with the open one:');
  // the half second is the rows': "All lines", which didn't move, takes a press at once, but not a second one
  p.el('back').fire('click', { detail: 2 });
  await p.settle();
  eq(p.el('title').textContent, 'Run 1: run 1', 'the second of a double press leaves the run open:');
  p.el('back').fire('click', { detail: 1 });
  await p.settle();
  eq(p.el('title').textContent, 'Lines, newest first', '"All lines" right after the rows changed:');
  // by a key the focus goes on to the first run that came; under the pointer it stays
  p.press(p.el('runsMore'));
  p.press(p.el('runsMore'));
  p.el('runsMore').focus();
  p.press(p.el('runsMore'));
  eq(shownRuns() + ' ' + (p.document.activeElement === p.el('runsMore')), '987654321 true', 'all, by the pointer:');
  p.press(p.el('runsMore'));
  p.later(600);
  p.el('runsMore').fire('click', { detail: 0 });
  eq(shownRuns() + ' ' + p.document.activeElement.getAttribute('data-run'), '987654321 4', 'all, by a key:');
});

// `rows`: the list's buttons; `opened`: whether one of them was opened. Its half second counts from the frame that shows it.
async function heldUnseen(p, again, rows, opened) {
  const press = async () => { rows()[0].fire('click', { detail: 1 }); await p.settle(); return opened(); };
  p.still = true;
  await again();
  p.later(5000);
  eq(await press(), false, 'no frame drawn since, after 5 s:');
  p.frame();
  p.later(400);
  eq(await press(), false, '400 ms after the frame:');
  // out of sight before the half second is over
  p.show(false);
  p.later(5000);
  p.show(true);
  eq(await press(), false, 'shown again, no frame yet:');
  p.frame();
  p.later(400);
  eq(await press(), false, '400 ms after that frame:');
  p.later(200);
  // seen for its half second: nothing starts anew
  p.show(false);
  p.show(true);
  eq(await press(), true, '600 ms after it:');
}

await check('files/app.js: the half second of a list counts from the first frame that shows it, anew if the window was hidden within it', async () => {
  const p = await files({ '': folder(['a']), a: folder(['b']), 'a/b': folder(['c']), 'a/b/c': folder() });
  const where = () => p.trail().replace(/[^A-Za-z0-9]+/g, ' ').trim();
  await heldUnseen(p, () => p.open('a'), p.rows, () => where() !== 'Workspace a');
  eq(where(), 'Workspace a b', 'then it opens:');
});

await check('log/app.js: the half second of the runs counts from the first frame that shows them, anew if the window was hidden within it', async () => {
  const p = await log();
  p.st.runs = [{ rid: 25, time: '2026-12-20T19:35:19Z', label: 'A new one', by: 'owner', conversation: 'main', parent: null, steps: 1, end: 'answered' }].concat(p.st.runs);
  p.st.lines.push(L(25, { kind: 'turn', rid: 25, run: 'A new one', by: 'owner', conversation: 'main', agent: 'main', text: 'one more' }));
  await p.next();
  const title = () => plain(p.el('title').textContent);
  await heldUnseen(p, async () => { p.press(p.el('runsFresh')); await p.settle(); eq(p.runs().length, 3, 'the runs:'); }, p.runs, () => title() !== '');
  eq(title(), 'Run 25: A new one', 'then it opens:');
});

await check('log/app.js: a run that ends holds the rows only where one of them moved, a page put back to its place always', async () => {
  // the rows are 60 px high, the first one `tall` px, and what is under them follows
  const lay = (p, win) => {
    p.tall = 60;
    p.document.placeOf = (e) => {
      const all = p.runs(), i = all.indexOf(e), top = (n) => 100 + (n ? p.tall + (n - 1) * 60 : 0) - win.scrollY;
      return i < 0 ? { top: top(all.length), bottom: top(all.length) + 20, left: 0, right: 300 } : { top: top(i), bottom: top(i + 1), left: 0, right: 300 };
    };
  };
  const ends = async (tall) => {
    const win = framed(), p = await log({}, '', win);
    lay(p, win);
    p.later(600);
    p.tall = 60;
    const facts = p.runs()[0].querySelector('.meta');
    const swap = facts.replaceWith.bind(facts);
    facts.replaceWith = (e) => { swap(e); p.tall = tall; };
    p.st.lines.push(L(21, { kind: 'turn', rid: 19, run: 'Compare the quotes', answer: 'Done.', steps: 3 }));
    await p.next();
    eq(plain(p.runs()[0].querySelector('.meta').textContent).endsWith('Answered'), true, 'the run ended:');
    p.runs()[1].fire('click', { detail: 1 });
    await p.settle();
    return plain(p.el('title').textContent).slice(0, 6);
  };
  eq(await ends(60), 'Run 1:', 'each row where it was, a press on one:');
  eq(await ends(80), '', 'the first row a line higher, a press on the next:');
  const win = framed([{ url: '', state: { words: '', typed: '', all: false, line: 165, top: 60 } }]), p = await log(longLog(), '', win);
  eq(topOf(p, 'step 165'), 60, 'back to its place:');
  const says = async () => { p.el('verify').fire('click', { detail: 1 }); await p.settle(); return p.el('verified').textContent !== ''; };
  eq(await says(), false, 'a press on what moved with it:');
  p.later(600);
  eq(await says(), true, 'half a second later:');
});

await check('log/app.js: the check names the line it found with its time, and "line N" in the filter finds it', async () => {
  const p = await log();
  const says = () => p.el('verified').textContent.replace(/^Checked at \d\d:\d\d: /, '');
  const shown = () => p.rows().map((r) => r.querySelector('.what').textContent);
  const check = async (verify) => { p.st.verify = { ok: false, lines: 9, missing: false, wrote: 9, ...verify }; p.press(p.el('verify')); await p.settle(); return says(); };
  const words = p.rows().map((r) => r.textContent);
  const one = p.st.lines[2];
  // one of those read
  eq((await check({ broken_at: one.seq, line: one })).replace(/\u00a0/g, ' '), 'line ' + one.seq + ' (' + p.rows().find((r, i) => p.st.lines[p.st.lines.length - 1 - i] === one).querySelector('.meta').textContent.replace(/\u00a0/g, ' ').split(' · ')[0] + '), or one before it, was changed, removed or reordered.', 'its time as in its row:');
  p.type('line ' + one.seq);
  eq(p.rows().length + ' ' + p.el('state').textContent, '1 1 of 7 lines', 'found by its number:');
  p.type('Line ' + one.seq + ' nothing');
  eq(p.el('state').textContent, 'No line matches.', 'with another word:');
  // a line that says "line 2" itself is found by it as before
  p.type('');
  eq(p.rows().map((r) => r.textContent).join('|'), words.join('|'), 'all again:');
  // the line in the place of a removed one: by its own number; one older than those read comes with the check
  p.type('line 4711');
  eq(p.el('state').textContent, 'No line matches.', 'not read:');
  const old = L(4711, { kind: 'workflow', event: 'start', instance: 'trips-3', time: '2026-12-19T08:23:36Z' });
  eq(/^line 4711 \(19.Dec.*\d\d:\d\d:36\), or one before it, was changed, removed or reordered\.$/.test(await check({ broken_at: 4710, line: old })), true, 'its own number: ' + says());
  eq(shown().join('|') + ' ' + p.el('state').textContent, 'Workflow started: trips-3 1 line', 'and it is there:');
  p.type('');
  eq(p.rows().length + ' ' + p.el('state').textContent, '7 7 lines', 'only when asked for:');
  // of a log with more lines than were read, only those were looked through; of a run all
  const more = await log({ lines: p.st.lines.map((l) => ({ ...l, seq: l.seq + 100 })), verify: { ok: true, lines: 107, broken_at: 0 } });
  more.type('line 17');
  eq(more.el('state').textContent, 'No match in the newest 7 lines.', 'older lines there:');
  more.press(more.runs()[1]);
  await more.settle();
  more.type('line 17');
  eq(more.el('state').textContent, 'No line matches.', "a run's lines are all there:");
  // what stands there is no line of the log's
  eq(await check({ broken_at: 5 }), 'line 5, or one before it, was changed, removed or reordered.', 'its number alone:');
  p.type('line 4711');
  eq(p.el('state').textContent, 'No line matches.', 'gone with the check that named it:');
  // what stands there can't be read as lines: the line before it, found by its number like the others
  eq(/^the log can't be read after line 4711 \(19.Dec.*\d\d:\d\d:36\)\.$/.test(await check({ broken_at: 4712, after: true, line: old })), true, 'the line before: ' + says());
  eq(shown().join('|') + ' ' + p.el('state').textContent, 'Workflow started: trips-3 1 line', 'and it is there:');
});

await check('log/app.js: "Verify the log" again with "line N" in the filter: the row at hand stays where it is, and the focus in it', async () => {
  const again = async (then, line = 51) => {
    const win = framed(), p = await log(longLog(), '', win), old = (seq) => L(seq, { kind: 'tool', tool: 'read_file', arg: 'x'.repeat(700) });
    p.high = (li) => (li.parentNode === p.el('lines') ? 1500 : 0);
    p.st.verify = { ok: false, lines: 191, missing: false, wrote: 191, broken_at: 51, line: old(51) };
    p.press(p.el('verify'));
    await p.settle();
    p.type('line 51');
    eq(p.rows().length + ' ' + !!p.rows()[0].querySelector('.more'), '1 true', 'its row:');
    p.later(600);
    p.st.verify = { ...p.st.verify, line: old(line) };
    p.press(p.el('verify'));
    then(p, win);
    const top = p.rows()[0].getBoundingClientRect().top, y = win.scrollY;
    await p.settle();
    const row = p.rows()[0];
    return (row ? row.getBoundingClientRect().top - top : 'no row') + ' ' + (win.scrollY - Math.min(y, win.end())) + (row && p.document.activeElement === row.querySelector('.more') ? ' focus' : '');
  };
  eq(await again((p, win) => { win.scrollTo(0, 300); p.document.hovered = p.rows()[0]; }), '0 0', 'the pointer on it:');
  eq(await again((p, win) => { win.scrollTo(0, 300); p.rows()[0].querySelector('.more').focus({ preventScroll: true }); }), '0 0 focus', 'the focus on its "Show all":');
  eq(await again((p, win) => win.scrollTo(0, 900)), '0 0', 'no run in view:');
  // (the page is shorter then: it stands at its end)
  eq(await again((p, win) => win.scrollTo(0, 900), 52), 'no row 0', 'the check names another one, which was not asked for:');
});

await check('log/app.js: with harness gone before anything was read it says so once, as Files does, and then what it reads', async () => {
  const p = await log({ down: true });
  const says = () => [p.el('runsState'), p.el('state'), p.el('lost')].map((x) => x.textContent).join('|');
  eq(says(), "The log didn't load: harness isn't answering. Trying again…||", 'the sentence, once:');
  await p.elapse();
  eq(says(), "The log didn't load: harness isn't answering. Trying again…||", 'no "Loading…" beside it:');
  p.st.down = false;
  for (let i = 0; i < 3; i++) await p.elapse();
  eq(says() + ' ' + p.rows().length, '|7 lines| 7', 'then the lines:');
});

await check('log/app.js: at harness\'s midnight the times take their date, the rows are the same ones', async () => {
  const p = await log({ lines: [L(1, { kind: 'turn', rid: 1, run: 'chat', by: 'owner', text: 'hello', time: new Date().toISOString() })] });
  const row = p.rows()[0], meta = () => row.querySelector('.meta').textContent;
  const before = meta();
  if (/[A-Z][a-z]{2}\s\d\d:\d\d/.test(before)) throw new Error('a line of today has its date: ' + before);
  await p.next();
  eq(meta(), before, 'the same day:');
  p.later(24 * 3600 * 1000);
  await p.next();
  eq(/\d+\u00a0[A-Z][a-z]{2}\u00a0\d\d:\d\d/.test(meta()), true, 'the next day (' + meta() + '):');
  eq(p.rows()[0] === row, true, 'the same row:');
});

await check('log/app.js: the check says when it was made and what it found; harness gone is the header\'s to say', async () => {
  const p = await log();
  p.press(p.el('verify'));
  eq(p.el('verified').textContent, 'Checking…', 'while it checks:');
  eq(p.el('verify').getAttribute('aria-disabled'), 'true', 'the button is off, and keeps the focus:');
  p.press(p.el('verify'));
  eq(p.fetched.filter((u) => u.includes('verify')).length, 1, 'a second press asks nothing:');
  await p.settle();
  eq(/^Checked at \d\d:\d\d: all 9 lines are as harness wrote them\.$/.test(p.el('verified').textContent), true, 'intact: ' + p.el('verified').textContent);
  eq(p.el('verify').getAttribute('aria-disabled'), 'false', 'on again:');
  p.st.verify = { ok: false, lines: 9, broken_at: 17 };
  p.press(p.el('verify'));
  await p.settle();
  eq(/^Checked at \d\d:\d\d: line 17, or one before it, was changed, removed or reordered\.$/.test(p.el('verified').textContent), true, 'broken: ' + p.el('verified').textContent);
  eq(p.el('verified').className, 'bad', 'as a failure:');
  // its last lines cut off, or all of them: the chain of those left is whole
  for (const [lines, wrote, says] of [[9, 12, 'lines are missing from the end of the log. It has 9 lines, harness wrote 12.'], [1, 12, 'lines are missing from the end of the log. It has 1 line, harness wrote 12.'], [12, 12, 'lines are missing from the end of the log.'], [0, 12, 'all 12 lines harness wrote are missing.']]) {
    p.st.verify = { ok: false, lines, broken_at: 0, missing: true, wrote };
    p.press(p.el('verify'));
    await p.settle();
    eq(p.el('verified').textContent.replace(/^Checked at \d\d:\d\d: /, '') + ' ' + p.el('verified').className, says + ' bad', 'cut short:');
  }
  p.st.verify = { ok: false, lines: 9, broken_at: 17 };
  p.press(p.el('verify'));
  await p.settle();
  // at midnight its time takes its date, like the times beside it
  p.later(24 * 3600 * 1000);
  await p.next();
  eq(/^Checked at \d+\u00a0[A-Z][a-z]{2}\u00a0\d\d:\d\d: line 17, or one before it, /.test(p.el('verified').textContent) + ' ' + p.el('verified').className, 'true bad', 'the next day: ' + p.el('verified').textContent);
  // harness gone: the check says it was not made; the lines stay and this page adds nothing
  p.st.down = true;
  p.press(p.el('verify'));
  await p.settle();
  eq(p.el('verified').textContent, "Not checked: harness isn't answering.", 'not checked:');
  await p.next();
  await p.next();
  eq(p.el('lost').hidden, true, 'nothing said here while harness is gone:');
  eq(p.rows().length, 7, 'the lines stay:');
  // a run asked for now is not opened; that line goes with the first good read too
  p.press(p.runs()[1]);
  await p.settle();
  eq(p.el('lost').textContent, "Not opened: harness isn't answering.", 'a run asked for with harness gone:');
  // back: the check's line is no longer true and goes
  p.st.down = false;
  await p.next();
  eq(p.el('verified').textContent + '|' + p.el('verified').className, '|', 'gone when harness answers:');
  eq(p.el('lost').hidden, true, 'and so is the other:');
  // an answer that says no: said here from the second in a row, and gone when harness answers
  p.st.error = 'OutOfMemory';
  await p.next();
  eq(p.el('lost').hidden, true, 'nothing after one:');
  await p.next();
  eq(p.el('lost').textContent, "The lines didn't load: OutOfMemory. Trying again…", 'after two:');
  p.st.error = '';
  await p.next();
  eq(p.el('lost').hidden, true, 'gone when harness answers:');
  // a first read that is refused: said at once, in the runs' own line and the lines' own (nothing is there to lie over)
  const r = await log({ error: 'refused by the gate: deny app_read * log' });
  eq(r.el('runsState').textContent + ' | ' + r.el('runsState').className, "The runs didn't load. Refused by the gate: deny app_read * log. Trying again… | state bad", 'the runs:');
  eq(r.el('state').textContent + ' | ' + r.el('state').className, "The lines didn't load. Refused by the gate: deny app_read * log. Trying again… | state bad", 'the lines:');
  eq(r.el('lost').hidden, true, 'and not at the foot too:');
  r.st.error = '';
  await r.next();
  eq(r.count() + ' | ' + r.el('state').className + ' | ' + r.el('runsTitle').textContent, '7 lines | state | Runs (2)', 'both are read when harness answers:');
});

// ---- the style sheet: which rule wins ----

// The rules outside "@media", in their order: { sel, decls }. One selector each.
const rules = [];
{
  let css = STYLE.replace(/\/\*[^]*?\*\//g, ''), at;
  while ((at = css.indexOf('@media')) >= 0) {
    let i = css.indexOf('{', at) + 1;
    for (let open = 1; open; i++) open += css[i] === '{' ? 1 : css[i] === '}' ? -1 : 0;
    css = css.slice(0, at) + css.slice(i);
  }
  for (const [, sels, body] of css.matchAll(/([^{}]+)\{([^{}]*)\}/g)) {
    const decls = body.split(';').map((d) => /^\s*([\w-]+)\s*:\s*([^]*?)\s*$/.exec(d)).filter(Boolean).map((d) => [d[1], d[2]]);
    for (const sel of sels.split(',')) rules.push({ sel: sel.trim(), decls });
  }
}
// The value the sheet gives an element for `prop`, or null. The element is told
// as its path: "ul.list.lines > li.bad > div.what". (A selector with a state or
// an attribute is no part of this; "font" sets the ligatures back to normal.)
function won(path, prop) {
  const el = path.split(' > ').map((x) => ({ tag: /^\w*/.exec(x)[0], id: (/#([\w-]+)/.exec(x) || [])[1], cls: [...x.matchAll(/\.([\w-]+)/g)].map((m) => m[1]) }));
  const is = (e, one) => [...one.matchAll(/([#.]?)([\w-]+)/g)].every(([, k, name]) => (k === '#' ? e.id === name : k === '.' ? e.cls.includes(name) : e.tag === name));
  const fits = (parts, i) => {
    if (!is(el[i], parts[parts.length - 1])) return false;
    if (parts.length === 1) return true;
    const child = parts[parts.length - 2] === '>', up = parts.slice(0, child ? -2 : -1);
    for (let j = i - 1; j >= 0; j--) { if (fits(up, j)) return true; if (child) break; }
    return false;
  };
  let best = null;
  rules.forEach(({ sel, decls }) => {
    if (/[:[*]/.test(sel) || !fits(sel.split(/\s+/), el.length - 1)) return;
    const weight = (sel.match(/#/g) || []).length * 10000 + (sel.match(/\./g) || []).length * 100 + (sel.match(/(^|[\s>])\w/g) || []).length;
    for (const [k, v] of decls) {
      const value = k === prop ? v : prop === 'font-variant-ligatures' && k === 'font' ? 'normal' : null;
      if (value !== null && (!best || weight >= best.weight)) best = { weight, value, sel };
    }
  });
  return best;
}

await check("common/style.css: what failed is in its own colour wherever it is said, whatever an id's rule or a later one gives there", () => {
  for (const e of ['p#state.state.bad', 'p#runsState.state.bad', 'p#missing.state.bad', 'p#lost.lost', 'p.tools > span#verified.bad', 'div.count > p#state.state.bad', 'ul#runs.list.runs > li > button.open > span.meta > span.bad', 'ul#lines.list.lines > li.bad > div.what', 'ul#lines.list.lines > li.bad > div.what.clamp', 'div#text.text > div.line > span > span.spelled', 'span.part > span.here > span.spelled', 'span.part > button.link > span.spelled', 'ul#lines.list.lines > li > div.what > span.spelled', 'ul#lines.list.lines > li > div.meta > span.spelled', 'ul#runs.list.runs > li > button.open > span.name > span.spelled', 'ul.list > li > div.title > span.spelled', 'ul.list > li > pre.draft > span.spelled', 'ul#entries.list.files > li > button.open > span.name > span.spelled', 'p#note.note > code > span.spelled']) {
    const got = won(e, 'color');
    eq(got && got.value, 'var(--bad)', e + ', by ' + (got && got.sel) + ':');
  }
  // and what did not fail is not
  for (const e of ['p#state.state', 'p.tools > span#verified', 'ul#lines.list.lines > li > div.what', 'ul#lines.list.lines > li.bad > div.meta']) { const got = won(e, 'color'); if (got && got.value === 'var(--bad)') throw new Error(e + ' is in the colour of what failed, by ' + got.sel); }
});

await check('common/shell.css: a frame is not in view before its app\'s first word, nor one that didn\'t load; an answer at the foot is dimmed', () => {
  const css = readFileSync(here('../src/apps/common/shell.css'), 'utf8');
  // (15 s at most, for a browser whose shell.js never ran)
  eq(css.includes('\n.under > iframe:not([data-app]):not(.spoke) { animation: late 0s 15s backwards; }\n@keyframes late { from { opacity: 0; } }\n'), true, 'before its first word:');
  eq(css.includes('\n.under > iframe.off { visibility: hidden; }\n'), true, 'one that didn\'t load:');
  eq(css.includes('#bar .choices button.far { cursor: default; opacity: 0.5; }'), true, 'an answer at the foot of the list looks as one that is off:');
});
await check("common/style.css: under the system's contrast theme what a fill or a shadow marks is an edge; the block stands before the last one", () => {
  const css = STYLE.replace(/\/\*[^]*?\*\//g, '');
  const at = css.indexOf('@media (forced-colors: active)'), last = css.indexOf('@media (prefers-reduced-motion: reduce)');
  eq(at > 0 && at < last && css.lastIndexOf('@media') === last, true, 'its place:');
  const block = css.slice(at, last);
  for (const rule of ['ul.list li.urgent::before { width: 4px; background: Highlight; }', 'ul.list li.wanted::before { top: 4px; bottom: 4px; width: 10px; border: 4px solid Highlight; border-right: 0; background: none; }', 'button.open[aria-current="true"] { border-left: 4px solid Highlight;', 'ul.rows li + li::before { height: 0; border-top: 1px solid; }', 'button.btn { clip-path: none; border: 1px solid ButtonText; }', 'button.btn:focus-visible { outline: 2px solid Highlight;', '.spelled { outline: 1px solid currentColor;']) if (!block.includes(rule)) throw new Error('missing: ' + rule);
});

await check('common/style.css: no ligatures in code, a file or a log line, whatever a "font" says after it', () => {
  for (const e of ['pre.body', 'pre.body.clamp', 'pre.draft', 'pre.draft.clamp', 'p#note.note > code', 'div#text.text', 'ul#lines.list.lines > li > div.what', 'ul#lines.list.lines > li > div.what.clamp']) {
    const got = won(e, 'font-variant-ligatures');
    eq(got && got.value, 'none', e + ', by ' + (got && got.sel) + ':');
  }
  for (const e of ['div#text.text > div.line', 'div#text.text > div.line > span', 'p#note.note > code > span.spelled']) { const got = won(e, 'font-variant-ligatures'); if (got) throw new Error(e + ' no longer has its parent\'s, by ' + got.sel); }
});

await check('bidi.js: an option is a box of its own, with what opens and closes it and nothing of the text round it; every letter stays', () => {
  const doc = {};
  const el = (tag, cls, text) => { const e = node(doc, tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };
  const { paths } = vm.runInNewContext(readFileSync(here('../src/apps/common/bidi.js'), 'utf8') + ';bidi', { document: { createElement: (tag) => el(tag), createTextNode: (x) => { const e = node(doc, '#text'); e.text = x; return e; } } });
  const all = (e) => (e.nodeType === 3 ? e.data : e.childNodes.map(all).join(''));
  const show = (w, asIs) => { const e = paths(el('p', '', w), asIs); eq(all(e), w, 'its letters:'); return e.childNodes.map((x) => (x.nodeType === 3 ? x.data : x.tagName === 'WBR' ? '·' : '{' + all(x) + '}')).join(''); };
  for (const want of ['npm test {--run}', '{`--all`}', '{"--quiet",}', '{(--all),}', '{--depth=1,}', '{--filter=a,b}', '{--include=*.js}', '{--dry-run`?}', '{--}', '{-rf.}', '{-5}',
    '执行{--all}以覆盖', '执行{-f}以', '运行{（--all）}吗', 'שלום{--all}', 'Команда{--all}—volumes', 'é{--all}', '?a={--all}&b={--volumes}&page=2', '{[-f}|{--force]}', 'a|{--b}', '😀{-f}',
    'well-known', 'C++-Code', 'Café-Bar', 'été-hiver', 'кто-то', 'תל-אביב', '„A“-B', 'a--b', '---', '-----BEGIN', '2024-12-24', '-']) eq(show(want.replace(/[{}]/g, ''), true), want, 'its boxes:');
  eq(show('Run `tool --config=/srv/a/b.json --x'), 'Run `tool {--config=/}·srv/·a/·b.json {--x}', 'a path in a title:');
  eq(show('tool --config=/srv/a/b.json', true), 'tool {--config=/}srv/a/b.json', 'and in a text:');
});

// ---- the desk app's setup page (desk-app/src/pages.zig): when an http:// warning counts as seen ----

await check('desk-app setup page: the second a warning is to be seen for is one with no "i" bubble over it', async () => {
  const zig = readFileSync(here('../desk-app/src/pages.zig'), 'utf8');
  const m = /const setup_script =\n((?:\s*\\\\.*\n)+)/.exec(zig);
  if (!m) throw new Error('pages.zig: no setup_script');
  const script = m[1].split('\n').map((l) => l.trimStart().slice(2)).join('\n');
  const setup = () => {
    const sent = [], w = windowOf({ chrome: { webview: { postMessage: (x) => sent.push(x) } } });
    const code = 'var models = {"omnigate":"m"}, addressed = {"omnigate":true};\n' + script;
    const p = page('setup page', false, undefined, '', { code, window: w, ready({ el }) {
      const box = (top, bottom) => () => ({ top, bottom, left: 0, right: 300 });
      for (const id of ['setup', 'provider', 'model', 'url', 'api', 'pmodel', 'purl', 'papi', 'replace', 'cancel', 'continue', 'warn-address', 'warn-private', 'bubble-address', 'bubble-provider', 'bubble-private', 'note']) { el(id).id = id; el(id).scrollIntoView = () => {}; }
      el('provider').value = 'omnigate';
      el('model').value = 'm';
      for (const id of ['warn-address', 'warn-private', 'bubble-address', 'bubble-provider', 'bubble-private']) el(id).hidden = true;
      el('warn-address').getBoundingClientRect = box(100, 140);
      el('warn-private').getBoundingClientRect = box(500, 540);
      el('bubble-address').getBoundingClientRect = box(60, 160);
      el('bubble-provider').getBoundingClientRect = box(10, 60);
      el('bubble-private').getBoundingClientRect = box(400, 480);
    } });
    return Object.assign(p, { sent, warning: p.el('warn-address'), i: (name) => p.el('i-' + name).fire('click', { detail: 1 }), outside: () => (p.listeners.click || []).forEach((fn) => fn({ type: 'click', target: p.el('setup') })), go() { p.el('setup').fire('submit', { preventDefault() {} }); return sent.length; }, address(v) { p.el('url').value = v; p.el('url').fire('blur', { type: 'blur' }); } });
  };
  // nothing over it: after a second Continue goes on
  let p = setup();
  p.address('http://192.0.2.7:8080/v1');
  eq(p.warning.hidden, false, 'the warning is there:');
  p.later(900);
  eq(p.go(), 0, 'before a second:');
  p.later(200);
  eq(p.go(), 1, 'after it:');
  // a bubble opened over it within that second: the time under it does not count
  p = setup();
  p.address('http://192.0.2.7:8080/v1');
  p.later(300);
  p.i('address');
  p.later(5000);
  eq(p.go(), 0, 'covered for five seconds:');
  p.outside();
  p.later(900);
  eq(p.go(), 0, 'open to view for less than one:');
  p.later(200);
  eq(p.go(), 1, 'and for one:');
  // the warning comes while the bubble is open
  p = setup();
  p.i('address');
  p.address('http://192.0.2.7:8080/v1');
  p.later(5000);
  eq(p.go(), 0, 'it came under the bubble:');
  p.outside();
  p.later(1100);
  eq(p.go(), 1, 'then seen:');
  // one that lies elsewhere, or comes after the second, changes nothing
  p = setup();
  p.address('http://192.0.2.7:8080/v1');
  p.i('provider');
  p.later(1100);
  p.i('address');
  p.later(100);
  eq(p.go(), 1, 'seen before the bubble came:');
});

// Text from right to left (apps/common/bidi.js): what stands apart in a line.
const bidi = vm.runInNewContext(readFileSync(here('../src/apps/common/bidi.js'), 'utf8') + ';bidi');
const apart = (s, as) => bidi.all(s, as).map(([from, to, dir]) => s.slice(from, to) + (dir === 'rtl' ? ' <' : ' >')).join(' | ');
await check('bidi.js: a command, an address and an amount in a Hebrew line stand apart whole, and so does a Hebrew name in an English one', () => {
  eq(apart('גדי rm -rf /home/dana --keep 500 USD pay@evil.example'), 'rm -rf /home/dana --keep 500 USD pay@evil.example >', 'a command:');
  eq(apart('העברה של 500 € ל-pay@evil.example, 5% עד 2026-12-24.'), "500 € > | pay@evil.example, 5% > | 2026-12-24 >", 'amounts:');
  eq(apart('שילמתי 500 \u{1f642} תודה'), '', 'a picture beside a number:');
  eq(apart('שילמתי 5 %, −20 ₪ -5, 10. תודה'), '5 % > | −20 ₪ -5 >', 'two amounts:');
  eq(apart('שלום (-500) או -20, -5 %'), '-500 > | -20 > | -5 % >', 'a minus:');
  eq(apart('Send 500 to גדי 900 PLN, שרה 10.'), 'גדי < | שרה <', 'names:');
  eq(apart('Run a command (shell): cp גדי שרה 5 /tmp'), 'גדי < | שרה <', 'a command, word by word:');
  eq(apart('Send 500 to X, 10-20.'), '', 'no such letter:');
  eq(bidi.line('Open גדי 5', 'label').replace(/[\u2066-\u2069]/g, (c) => '{' + c.charCodeAt(0).toString(16) + '}'), 'Open {2067}גדי{2069} 5', 'a tooltip:');
});

await check('bidi.js: a number in Arabic or Persian digits is one part, and quotes of every kind stand on both sides of their word', () => {
  eq(apart('السعر ٣٫٥ دولار لكل قطعة.'), '٣٫٥ > | ٣٫٥ >', 'a decimal sign:');
  eq(apart('قیمت ۱٬۲۰۰٫۵۰ یورو است.'), '۱٬۲۰۰٫۵۰ > | ۱٬۲۰۰٫۵۰ >', 'thousands, in Persian digits:');
  eq(apart('Send ۱۲٫۵ یورو now?', 'label'), '۱۲٫۵ > | یورو <', 'in an English line:');
  eq(apart('לפתוח את „Mail“ עכשיו?'), '„Mail“ >', 'German quotes:');
  eq(apart('לפתוח את »Mail« עכשיו?'), '»Mail« >', 'the other way round:');
  eq(apart("הקובץ 'Mail חדש' נוסף."), 'Mail >', 'quotes that hold more than the Latin word:');
  eq(apart("Open 'דוח Mail' now?", 'label'), 'דוח Mail < | Mail >', 'a name in quotes in an English line:');
  eq(apart("Dana's דוח and Tom's Mail", 'label'), 'דוח <', 'apostrophes are no quotes:');
  eq(apart('افتح Mail، ثم Safari، ثم الملف'), 'Mail > | Safari >', 'an Arabic comma is the line\'s:');
  eq(apart('ادفع 20 €، 30 € اليوم'), '20 € > | 30 € >', 'between two amounts, too:');
});

await check('bidi.js: a name someone gave runs in a line of the page\'s words as it does alone', () => {
  const line = (s, names) => bidi.line(s, 'label', names).replace(/[\u2066-\u2069]/g, (c) => '{' + c.charCodeAt(0).toString(16) + '}');
  eq(line('Run 5: שלום Safari · started by you', ['שלום Safari']), 'Run 5: {2067}שלום {2066}Safari{2069}{2069} · started by you', 'a run:');
  eq(line('Not sent to Safari שלום עולם: no such conversation.', ['Safari שלום עולם']), 'Not sent to {2066}Safari {2067}שלום עולם{2069}{2069}: no such conversation.', 'one that begins in Latin letters:');
  eq(line('Answered: שלום Safari · on the desk', ['שלום Safari']), 'Answered: {2067}שלום {2066}Safari{2069}{2069} · on the desk', 'an answer, and what follows it:');
  eq(line('In Backup now', ['Backup now']), 'In Backup now', 'no such letter:');
  eq(line('In שלום Safari', [undefined, '', null]), 'In {2067}שלום{2069} Safari', 'no name given:');
});

await check('bidi.js: a title in quotation marks runs its own way between them, whole', () => {
  eq(apart('Run 4: “להזמין רכבת ל-Lviv”', 'label'), 'להזמין רכבת ל-Lviv < | Lviv >', 'from the right:');
  eq(apart('Run 4: “Book להזמין 5”', 'label'), 'להזמין <', 'from the left:');
});

await check('bidi.js: a bracket whose other half stands outside a word of Latin letters is the sentence\'s, not the word\'s', () => {
  eq(apart('לשלם 120 PLN (פעם אחת)'), '120 PLN >', 'after an amount:');
  eq(apart('5% (מתוך 100 PLN)'), '5% > | 100 PLN >', 'an amount in them:');
  eq(apart('פתח ~/Documents/tax.pdf (3 עמודים)?'), '~/Documents/tax.pdf >', 'a number in them after a path:');
  eq(apart('שלום Safari [חלון חדש]'), 'Safari >', 'square ones:');
  eq(apart('פתח Safari (new חלון)'), 'Safari > | new >', 'a Latin word in them:');
  eq(apart('(גרסה v2) report.pdf שלום'), 'v2 > | report.pdf >', 'before the word:');
  eq(apart('שלום (א a) b (c ד)'), 'a > | b > | c >', 'on both sides:');
  eq(apart('הרץ rm -rf (a b) c {d} עכשיו'), 'rm -rf (a b) c {d} >', 'whole ones stay in it:');
  eq(apart('הרץ echo a) b עכשיו'), 'echo a) b >', 'one without its other half, too:');
  eq(apart('שלום Safari ( חלון'), 'Safari >', 'but not at its end:');
  eq(apart('שלום "חלון x" Safari'), 'x > | Safari >', 'quotes:');
  eq(apart('פתח "new tab" של צה"ל ב-5" Mail'), '"new tab" > | 5" Mail >', 'whole ones, an abbreviation and an inch:');
});

// (a text of 40 KB of these took ten seconds and more, and the page stood still)
await check('bidi.js: in an English line an amount between Hebrew words is one of them, and the label of an answer that was given runs its own way whole', () => {
  const ltr = (s) => apart(s, 'label');
  eq(ltr('Run 8 · מחר ב-9:00 בבוקר · Running'), 'מחר ב-9:00 בבוקר < | 9:00 >', 'a time with its prefix:');
  eq(ltr('Open בעוד 24 שעות'), 'בעוד 24 שעות <', 'a number:');
  eq(ltr('Open עוד 500 € ביום'), 'עוד 500 € ביום < | 500 € >', 'an amount:');
  eq(ltr('גדי 5, שרה 3'), 'גדי < | שרה <', 'the amount after a name stays where it is:');
  eq(ltr('Answered: תזכורת בשעה 9:00.'), 'תזכורת בשעה 9:00 < | 9:00 >', 'a label that ends with a time:');
  eq(ltr('Answered: אישור.'), 'אישור <', 'a word:');
  eq(ltr('Answered: Allow 24 h.'), '', 'a label of Latin letters:');
  eq(ltr('Answered: Send to גדי 5.'), 'גדי <', 'one with a Hebrew name:');
  eq(ltr('Allow "דוח 2"'), 'דוח 2 <', 'a name in quotes, with the number after it:');
  eq(ltr('Allow “דוח 2”'), 'דוח 2 <', 'in curly quotes:');
  eq(ltr('Move ("דוח 2") to "Reports 5"'), 'דוח 2 <', 'in brackets:');
  eq(ltr('Open "Report גדי 5" now'), 'גדי <', 'a name of Latin letters with a Hebrew one:');
  eq(ltr('Open "דו"ח 2", "צה"ל"'), 'דו"ח 2 < | צה"ל <', 'a word with such a sign in it:');
  eq(ltr('A 5" screen of דו"ח 2'), 'דו"ח <', 'an inch:');
  eq(ltr('Say "דוח 2 now'), 'דוח <', 'a quote that never closes:');
});

await check('bidi.js: in a Hebrew line an amount before "=" goes with the words before it, and what is worked out is held together', () => {
  eq(apart('50% \u05de-200 = 100'), '50% >', 'half of 200:');
  eq(apart('\u05dc\u05e9\u05dc\u05dd 10% \u05de-1,200 PLN = 120 PLN?'), '10% > | 1,200 PLN > | 120 PLN >', 'a tenth of an amount:');
  eq(apart('\u05e1\u05da 3 x 4 = 12 \u05e9\u05d5\u05e8\u05d5\u05ea'), '3 x 4 = 12 >', 'a sum worked out:');
  eq(apart('\u05dc\u05d4\u05e8\u05d9\u05e5 PORT = 8080 \u05e9\u05d5\u05d1'), 'PORT = 8080 >', 'a name with its value:');
});

await check('bidi.js: a long text of brackets, quotes, dashes or blanks takes no time', () => {
  for (const c of [' ', '.', '(', ')', '"', ' "ב', 'ב"', ' "', '“', '«', '- ', '` ', '1', '1-', 'x.', 'ב/', 'ב 1 ', 'ב-1', '1 ', '1 = ']) for (const as of [undefined, 'label', 'code', 'call']) {
    const at = performance.now();
    bidi.all('א x' + c.repeat(40000 / c.length) + 'ב', as);
    const ms = performance.now() - at;
    if (ms > 2000) throw new Error(JSON.stringify(c) + ' took ' + Math.round(ms) + ' ms');
  }
});

// (2 KB of a text is what a line of the log has at most: some 400 short lines, each one a name to look for)
await check('bidi.js, log/app.js: a text of 400 short Hebrew lines takes no time, equal ones or each its own', async () => {
  const letter = (i) => String.fromCharCode(0x5d0 + i % 22);
  for (const [what, all] of [['equal', Array.from({ length: 400 }, () => '- \u05db\u05df')], ['different', Array.from({ length: 400 }, (_, i) => '- ' + letter(i) + letter(i / 22) + letter(i / 484) + '\u05db')]]) {
    const text = all.join('\n');
    let at = performance.now();
    const said = bidi.line('Sent \u00b7 ' + text, 'label', all.concat(all));
    let ms = performance.now() - at;
    if (ms > 1000) throw new Error(what + ' ones took ' + Math.round(ms) + ' ms');
    eq(said.split('\u2067').length - 1, 400, what + ' ones, each set apart:');
    const p = await log({ lines: [L(1, { kind: 'send', event: 'sent', rid: 1, run: 'chat', by: 'owner', text })] });
    at = performance.now();
    p.type('s');
    ms = performance.now() - at;
    if (ms > 1000) throw new Error('the Log, a letter typed over ' + what + ' ones, took ' + Math.round(ms) + ' ms');
    eq(p.rows().length, 1, 'the row, ' + what + ' ones:');
  }
});

// Where a bubble of the desk names a file for more, the file is there and
// has the part it is named for.
await check("the desk's bubbles name files of docs/ that have what they are named for", () => {
  const page = readFileSync(here('../src/desk/index.html'), 'utf8');
  const parts = { whoInfo: ['agents.md', '## Persona'], micInfo: ['voice.md', '# Voice'], speakInfo: ['desk.md', '### Speech'] };
  const named = [];
  for (const [, id, words] of page.matchAll(/<div class="bubble[^>]* id="(\w+)"([^]*?)<\/div>/g)) {
    if (/README/.test(words)) throw new Error(id + ' names the README, which has no such part');
    for (const [, file] of words.matchAll(/docs\/([\w-]+\.md)/g)) {
      named.push(id);
      const [want, heading] = parts[id] || [];
      eq(file, want, id + ':');
      if (!readFileSync(here('../docs/' + file), 'utf8').split('\n').includes(heading)) throw new Error('docs/' + file + ' has no "' + heading + '"');
    }
  }
  eq(named.join(), Object.keys(parts).join(), 'the bubbles that name one:');
});

// an app in the frame of harness's page: what that page is told, and what it says
function inPage(win) {
  const told = [];
  win.parent = { postMessage: (m) => told.push(m) };
  return { told, last: () => JSON.stringify(told[told.length - 1]), say: (data, source = win.parent) => win.fire('message', { source, data }) };
}

await check('log/app.js: signed out it says so, without asking on; harness\'s page says where from after that, and it finds back by itself', async () => {
  const win = framed(), page = inPage(win), p = await log({}, '', win), says = () => plain(p.el('lost').textContent);
  p.st.down = true;
  p.press(p.runs()[1]);
  p.press(p.el('verify'));
  await p.settle();
  eq(says() + ' | ' + plain(p.el('verified').textContent), "Not opened: harness isn't answering. | Not checked: harness isn't answering.", 'gone:');
  page.say({ ended: 'signed out.' }, {});
  eq(says(), "Not opened: harness isn't answering.", 'another window\'s word is nothing:');
  page.say({ ended: 'signed out.' });
  eq(says() + ' | ' + plain(p.el('verified').textContent), 'Not opened: signed out. | Not checked: signed out.', 'as the header says it:');
  p.press(p.runs()[0]);
  await p.elapse();
  eq(says(), 'Not opened: signed out.', 'pressed after it:');
  let n = p.fetched.length;
  await p.elapse();
  await p.elapse();
  eq(p.fetched.length - n, 0, 'nothing is asked of a link that is dead:');
  p.st.down = false;
  for (const from of ['https://x.test/', '//x.test/a/', '/a/two/../', 3]) page.say({ ended: 'signed out.', from });
  page.say({ ended: '', from: '/a/two/' });
  await p.settle();
  eq(p.fetched[n].split('?')[0], '/a/two/api/log', 'asked there at once:');
  eq(says() + '|' + p.el('verified').textContent, '|', 'answered: what was said goes:');
  p.press(p.runs()[1]);
  await p.settle();
  eq(plain(p.el('title').textContent) + ' ' + p.fetched[p.fetched.length - 1], 'Run 1: Private, 412 bytes /a/two/api/log/session/1', 'and a press opens:');
  // a run that the address asks for, and a page of which nothing was read yet
  const there = framed([{ url: '#run-1', state: null }]), other = inPage(there), q = await log({ off: /session/ }, '', there);
  const line = () => plain(q.el('lost').textContent);
  eq(line(), "Not opened: harness isn't answering. Trying again…", 'asked for on and on:');
  q.st.down = true;
  other.say({ ended: 'signed out.' });
  eq(line(), 'Not opened: signed out.', 'not while signed out:');
  q.st.down = q.st.off = false;
  other.say({ ended: '', from: '/a/two/' });
  await q.settle();
  eq(line() + plain(q.el('title').textContent), 'Run 1: Private, 412 bytes', 'then it opens:');
  const new_ = framed(), third = inPage(new_), r = await log({ down: true }, '', new_);
  eq(plain(r.el('runsState').textContent), "The log didn't load: harness isn't answering. Trying again…", 'nothing read yet:');
  third.say({ ended: 'signed out.' });
  eq(plain(r.el('runsState').textContent), "The log didn't load: signed out.", 'signed out:');
});

await check("files/app.js: signed out it says so, without asking on; harness's page says where from after that, and it finds back by itself", async () => {
  const tree = { '': folder(['a.txt', 6], ['b.txt', 6]), 'a.txt': { gone: true }, 'b.txt': { kind: 'file', size: 6, text: 'bytes\n' } };
  const win = framed(), page = inPage(win), p = await files(tree, win), says = () => plain(p.el('state').textContent);
  await p.open('a.txt');
  eq(says(), "Not shown: harness isn't answering. Trying again…", 'gone:');
  page.say({ ended: 'signed out.' }, {});
  eq(says(), "Not shown: harness isn't answering. Trying again…", 'another window\'s word is nothing:');
  page.say({ ended: 'signed out.' });
  eq(says(), 'Not shown: signed out.', 'as the header says it:');
  let n = p.fetched.length;
  await p.elapse();
  await p.elapse();
  p.tick();
  eq(p.fetched.length - n, 0, 'nothing is asked of a link that is dead:');
  tree['a.txt'] = { kind: 'file', size: 9, text: 'here now\n' };
  page.say({ ended: '', from: '/a/two/' });
  await p.settle();
  eq(p.fetched[n] + ' ' + says(), '/a/two/api/files?path=a.txt 9 B · 1 line', 'there:');
  // what was open stays open
  const there = framed(), other = inPage(there), q = await files(tree, there);
  await q.open('b.txt');
  other.say({ ended: 'signed out.' });
  other.say({ ended: '', from: '/a/two/' });
  eq(plain(q.el('state').textContent), '6 B · 1 line', 'a file that is open:');
  const first = framed(), third = inPage(first), r = await files({ '': { gone: true } }, first);
  third.say({ ended: 'signed out.' });
  eq(plain(r.el('state').textContent), "The folder didn't load: signed out.", 'the first opening:');
});

await check('inbox/app.js: signed out it asks no more, and goes on from where harness\'s page says', async () => {
  const win = framed(), page = inPage(win), p = await inbox([item(10, 'open')], {}, '', { window: win, location: win.location });
  page.say({ ended: 'signed out.', place: null });
  eq(page.last(), '{"place":{"at":"","state":null}}', 'it answers:');
  const n = p.fetched.length;
  await p.poll();
  eq(p.fetched.length, n, 'nothing asked:');
  page.say({ ended: '', from: '/a/two/' });
  await p.settle();
  eq(p.fetched.slice(n).join(), '/a/two/api/inbox?state=all', 'at once from there:');
});

await check("log/app.js, files/app.js, inbox/app.js: a new address that comes with nothing before it counts, and what waits is asked there at once", async () => {
  const of = {
    log: async (win) => { const p = await log({ down: true }, '', win); p.back = () => { p.st.down = false; }; return p; },
    files: async (win) => { const tree = { '': { gone: true } }, p = await files(tree, win); p.back = () => { tree[''] = folder(['a.txt', 6]); }; return p; },
    inbox: async (win) => { const p = await inbox([item(10, 'open')], {}, '', { window: win, location: win.location }); p.back = () => {}; return p; },
  };
  const first = { log: '/a/two/api/log/runs?', files: '/a/two/api/files?path=', inbox: '/a/two/api/inbox?state=all' };
  for (const app of Object.keys(of)) {
    const win = framed(), page = inPage(win), p = await of[app](win);
    p.back();
    const n = p.fetched.length;
    page.say({ ended: '', from: '/a/two/' });
    await p.settle();
    eq(String(p.fetched[n]).startsWith(first[app]), true, app + ' asks there at once (' + p.fetched[n] + '):');
    const m = p.fetched.length;
    page.say({ ended: '', from: '/a/two/' });
    await p.settle();
    eq(p.fetched.length - m, 0, app + ', the same said again asks nothing:');
  }
});

await check("log/app.js, files/app.js, inbox/app.js: what the old link was asked in vain is asked on, and the page round it says why", async () => {
  const files_ = async (win) => { const tree = { '': folder(['a.txt', 6]), 'a.txt': { raw: OLD_LINK } }, p = await files(tree, win); await p.open('a.txt'); p.back = () => { tree['a.txt'] = { kind: 'file', size: 6, text: 'bytes\n' }; }; return p; };
  for (const [app, what, open, id] of [
    ['log', "The log didn't load", (win) => log({ old: true }, '', win), 'runsState'],
    ['files', 'Not shown', files_, 'state'],
    ['inbox', "The items didn't load", (win) => inbox([item(10, 'open')], { old: true }, '', { window: win, location: win.location }), 'state'],
  ]) {
    const win = framed(), page = inPage(win), p = await open(win), says = () => plain(p.el(id).textContent);
    eq(says(), what + ": harness isn't answering. Trying again…", app + ':');
    page.say({ ended: 'signed out.' });
    await p.settle();
    eq(says(), what + ': signed out.', app + ', signed out:');
    if (p.back) p.back();
    const n = p.fetched.length;
    page.say({ ended: '', from: '/a/two/' });
    await p.settle();
    eq(p.fetched.length > n && !says().includes(what), true, app + ', signed in again (' + says() + '):');
  }
});

await check('the fonts are loaded as the page starts, for their addresses end with this start of harness', async () => {
  for (const file of [SHELL, INBOX, FILES, LOG]) {
    const asked = [];
    // (one of them is refused: nothing is thrown for it)
    const faces = ['Chakra Petch 600', 'JetBrains Mono 400', 'JetBrains Mono 500'].map((name, i) => ({ load() { asked.push(name); return i === 1 ? Promise.reject(new Error('NetworkError')) : Promise.resolve([]); } }));
    const p = page(file, false, () => ({ items: [], lines: [], runs: [], path: '', kind: 'folder', entries: [] }), '', { ready({ document }) { document.fonts = { forEach: (fn) => faces.forEach(fn) }; } });
    eq(asked.join(), 'Chakra Petch 600,JetBrains Mono 400,JetBrains Mono 500', file + ':');
    await p.settle();
  }
});

await check("inbox/app.js: in harness's page it says a word at once, and is told what that page has to say", async () => {
  const win = framed(), page = inPage(win), p = await inbox([item(10, 'open')], { down: true }, '', { window: win, location: win.location });
  eq(JSON.stringify(page.told[0]), '{"place":null}', 'also where no answer comes:');
  eq(page.told.length, 1, 'once:');
  const alone = framed();
  alone.postMessage = () => { throw new Error('nobody is there'); };
  await inbox([item(10, 'open')], {}, '', { window: alone, location: alone.location });
});
await check("log/app.js, inbox/app.js: what they say at the foot stands above harness's page's line", async () => {
  const css = readFileSync(here('../src/apps/common/style.css'), 'utf8');
  eq(/\np\.lost \{ position: fixed; left: 0; right: 0; bottom: var\(--under, 0px\);/.test(css) && css.includes('\nbody.lost { padding-bottom: calc(84px + var(--under, 0px)); }'), true, 'the sheet:');
  for (const app of ['log', 'inbox']) {
    const win = framed(), page = inPage(win), p = app === 'log' ? await log({}, '', win) : await inbox([item(10, 'open')], {}, '', { window: win, location: win.location });
    const under = () => p.document.documentElement.style['--under'];
    page.say({ under: 32 });
    eq(under(), '32px', app + ':');
    for (const no of ['9px', -4, 1e9, NaN, null]) page.say({ under: no });
    eq(under(), '32px', app + ', what is no height:');
    page.say({ ended: '', place: null, under: 0 });
    eq(under(), '0px', app + ', gone:');
  }
});

await check("log/app.js: a load of harness's page brings the open run back, with the filter and the place", async () => {
  const win = framed(), page = inPage(win), p = await log(longLog(), '', win);
  eq(page.last(), '{"place":null}', 'it asks where it was:');
  p.type('step 18');
  await p.elapse();
  eq(page.told.length, 1, 'before that page has answered it says nothing of its own place:');
  page.say({ ended: '', place: null });
  eq(JSON.stringify(page.told[1].place), JSON.stringify({ at: '', state: { words: 'step 18', typed: '', all: false } }), 'then it does:');
  p.type('gate');
  p.press(p.el('runsMore'));
  p.press(p.runs().find((x) => x.getAttribute('data-run') === '180'));
  await p.settle();
  p.type('1');
  win.scrollTo(0, win.scrollY + 300);
  await p.elapse();
  // Back to the first address, by the browser: there it stays, whatever that page kept
  {
    const back = framed([{ url: '', state: null }]), other = inPage(back);
    back.performance = byWay('back_forward');
    const q = await log(longLog(), '', back);
    other.say({ ended: '', place: page.told[page.told.length - 1].place });
    await q.settle();
    eq(page1(q) + back.location.hash, 'All', 'come back to by the browser:');
  }
  const kept = page.told[page.told.length - 1].place, now = (p, win) => [plain(p.el('title').textContent), p.el('filter').value, win.location.hash, win.scrollY, p.runs().length].join(' | ');
  eq(kept.at + ' ' + kept.state.words + ' ' + kept.state.typed + ' ' + kept.state.all, '#run-180 1 gate true', 'told:');
  const was = now(p, win);
  // the frame has its first address again: told before anything was read, and only after
  for (const late of [false, true]) {
    const again = framed(), other = inPage(again);
    if (!late) again.parent.postMessage = (m) => { other.told.push(m); if (!m.place) other.say({ ended: '', place: kept }); };
    const q = await log(longLog(), '', again);
    if (late) other.say({ ended: '', place: kept });
    await q.settle();
    eq(now(q, again), was, (late ? 'after the first answer' : 'at once') + ':');
    eq(again.list.length, 1, 'no step more:');
    eq(!q.document.activeElement || q.document.activeElement === q.document.body, true, 'and the focus is nowhere, as after every load:');
    q.press(q.el('back'));
    await q.settle();
    eq(q.el('filter').value, 'gate', 'the filter over all lines, too:');
    // told again (that page tells it with every load): the reader is elsewhere by now
    other.say({ ended: '', place: kept });
    await q.settle();
    eq(again.location.hash, '', 'only the first word moves it:');
  }
  // the browser brought the frame's own address back (Back and Forward), or what is told is no place of Log's
  for (const [own, place, hash] of [[{ url: '#run-170', state: null }, kept, '#run-170'], [{ url: '', state: { words: 'x', typed: '', all: false } }, kept, ''], [{ url: '', state: null }, { at: 'https://x.test/', state: null }, ''], [{ url: '', state: null }, 'x', '']]) {
    const w = framed([own]), pg = inPage(w), q = await log(longLog(), '', w);
    pg.say({ ended: '', place });
    await q.settle();
    eq(w.location.hash, hash, JSON.stringify(own) + ' ' + JSON.stringify(place).slice(0, 30) + ':');
  }
});

await check("files/app.js: a load of harness's page brings the open file back, at its place", async () => {
  const tree = { '': folder(['r']), r: folder(['a b.txt', 9]), 'r/a b.txt': { kind: 'file', size: 9, text: 'here now\n' } };
  const win = framed(), page = inPage(win), p = await files(tree, win);
  eq(page.last(), '{"place":null}', 'it asks where it was:');
  page.say({ ended: '', place: null });
  await p.open('r');
  await p.open('a b.txt');
  win.scrollTo(0, 420);
  await p.elapse();
  const kept = page.told[page.told.length - 1].place;
  eq(JSON.stringify(kept), '{"at":"#r%2Fa%20b.txt","state":{"y":420}}', 'told:');
  // (loaded by itself, the frame keeps its address, and what was kept with that is gone)
  for (const url of ['', '#r%2Fa%20b.txt']) for (const late of [false, true]) {
    const again = framed([{ url, state: null }]), other = inPage(again);
    if (!late) again.parent.postMessage = (m) => { other.told.push(m); if (!m.place) other.say({ ended: '', place: kept }); };
    const q = await files(tree, again);
    if (late) other.say({ ended: '', place: kept });
    await q.settle();
    eq(q.trail() + ' ' + again.scrollY + ' ' + again.location.hash + ' ' + again.list.length, 'Workspace /r /a b.txt 420 #r%2Fa%20b.txt 1', (late ? 'after the first answer' : 'at once') + ', ' + (url || 'its first address') + ':');
  }
});

await check('a workflow is said by its name alone, without its step: the bar, the Inbox, the Log', async () => {
  const by = 'workflow:boiler/ask';
  const p = await bar([approval(11, { by, conversation: 'main' })], () => ({ took: 'taken', said: '' }));
  await p.poll();
  eq(plain(p.parts(p.rows()[0]).meta.textContent), 'Approval · started by the workflow “boiler”', 'the bar:');
  const i = await inbox([item(11, 'open', { by })], { offset: 0, conversations: [] });
  eq(plain(i.el('open').children[0].children[0].querySelector('.meta').textContent).includes('started by the workflow “boiler” · '), true, 'the Inbox:');
  const l = await log({ runs: [{ rid: 19, time: '2026-12-20T19:34:19Z', label: 'Workflow: boiler/ask', by, conversation: 'main', parent: null, steps: 1, end: 'answered', running: false }] });
  eq(plain(l.runs()[0].textContent).includes('the workflow “boiler”'), true, 'the Log:');
});

console.log(failed ? failed + ' failed' : 'all ' + n + ' ok');
process.exit(failed ? 1 : 0);
