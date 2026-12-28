// The desk: harness's own window. It draws harness's facts (GET state),
// a conversation's messages (GET history), and long-polls the events
// (GET events); it answers items, sends the owner's turns and settings
// through the desk API. The avatar's state comes from harness's facts
// (never from model text); the page adds `speaking` while its voice plays.
// The bridge tells the desk app the count of items, an urgent arrival and
// a lost session.

import "/desk/static/bidi.js";
import { createAvatar, createVoice } from "/desk/static/avatar.js";

const $ = (id) => document.getElementById(id);
const API = "/desk/api/";
const lessMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
let reducedMotion = lessMotion.matches;
lessMotion.addEventListener("change", () => { reducedMotion = lessMotion.matches; });
// the Windows desk app (its web view is WebView2) has the floating window
const canFloat = !!(window.chrome && window.chrome.webview);

const S = {
  seq: 0,
  data: null,
  live: null,
  conv: "main",
  convs: [],
  msgs: [],
  // the owner's messages on their way to harness: { n, conv, text, sent }
  pending: [],
  // the open conversation's messages: "loading" (none shown yet), "ok", or "failed"
  hist: "loading",
  histSlow: false,
  // it has messages before the ones here
  earlier: false,
  // drawn once: from then on a row of answers that appears or moves is held still for a moment
  drawn: false,
  items: [],
  closed: [],
  alerts: 0,
  runs: [],
  quiet: { now: false, hours: "" },
  settings: { avatar: "", avatars: [], speak: "off", speak_choices: ["off"], voice: false },
  // who answers: the personality harness runs with, and the ones there are
  who: { id: "", name: "", own_name: "", address: "", language: "", words: "", note: "", choices: [] },
  version: "",
  offset: 0,
  clocks: [],
  speaking: false,
  speakQueue: [],
  lastSpoken: null,
  muted: false,
  speakTurn: 0,
  seenItems: null,
  lastBadge: -1,
  lastAlerts: 0,
  avatar: null,
  avatarName: null,
  // each load's number: a load that isn't the latest is let go
  avatarGen: 0,
  avatarError: "",
  reentered: false,
};

try {
  S.muted = localStorage.getItem("desk.muted") === "1";
} catch (_) {}

// Whether the last press came from the keyboard: what a key did is drawn at
// once, with no easing colours and no gliding scroll.
let keyed = false;
addEventListener("keydown", () => { keyed = true; }, true);
addEventListener("pointerdown", () => { keyed = false; }, true);

// When each press still held began: Enter, Space, the pointer. One that began
// before what it ends on took a press isn't for it, however long it was held.
// (Not of a key with Command, nor of another button: their end isn't told.)
const pressing = new Map();
const pressOf = (e) => (e.type.startsWith("pointer") ? "pointer" : ["Enter", " "].includes(e.key) ? e.key : "");
const pressBegan = (e) => {
  if (pressOf(e) && !e.repeat && !(e.button || e.metaKey)) pressing.set(pressOf(e), Date.now());
};
// (a tap's click can come a moment after its end)
const pressOver = (e) => {
  const k = pressOf(e);
  const at = pressing.get(k);
  setTimeout(() => { if (pressing.get(k) === at) pressing.delete(k); }, 100);
};
for (const on of ["pointerdown", "keydown"]) addEventListener(on, pressBegan, true);
for (const on of ["pointerup", "pointercancel", "keyup"]) addEventListener(on, pressOver, true);
addEventListener("blur", () => { for (const k of ["Enter", " "]) pressing.delete(k); });
addEventListener("contextmenu", () => pressing.delete("pointer"), true);

// Beside it, what a click has to know of its own press: when it began (the
// left button may go down while another one is held, which is no new press of
// the pointer, and the menu key forgets one that is down), on which button,
// and for an answer whether it was out of view then, or its row held.
const begun = new Map();
let noted = false;
for (const on of ["pointerdown", "mousedown", "keydown"]) addEventListener(on, (e) => {
  const k = on === "mousedown" ? "pointer" : pressOf(e);
  // (a mousedown that belongs to the pointerdown before it, a finger's at the end of its tap too, begins nothing)
  const same = on === "mousedown" && noted;
  if (k === "pointer") noted = on === "pointerdown" && !e.button;
  if (!k || same || e.repeat || e.button || (e.metaKey && on === "keydown")) return;
  const b = e.target.closest?.("button"), row = b && b.closest(".choices"), box = row && row.closest(".item");
  if (row) moved();
  begun.set(k, { at: Date.now(), on: b, hid: !!box && !inSight(box, b), held: !!row && Date.now() - heldAt(row) < 500, over: false });
}, true);
// A press the answers were moved under gives nothing, wherever it ends: the
// line of its box says so. (Enter's is over where it begins; and nothing is
// said of one that gave nothing from its beginning, on a row still held, nor
// where there is no answer left to press again.)
for (const on of ["pointerup", "mouseup", "keyup"]) addEventListener(on, (e) => {
  const x = begun.get(on === "mouseup" ? "pointer" : pressOf(e));
  if (!x || x.over || e.button) return;
  x.over = true;
  const row = x.on && x.on.isConnected && x.on.closest(".choices");
  if (!row || x.held || e.key === "Enter") return;
  moved();
  const box = row.parentElement;
  if (x.at <= Math.max(row.movedAt || 0, row.rolledAt || 0) && link === "ok" && !box.matches(".sent, .gone")) say(box, MOVED);
}, true);
/** The beginnings of the press or presses click `e` may be the end of; none is a script's, or a screen reader's. */
const pressesOf = (e, b) => (e.detail > 0 ? ["pointer"] : ["Enter", " "].filter((k) => pressing.has(k) && begun.get(k)?.on === b)).map((k) => begun.get(k)).filter(Boolean);
let presses = [];
let byKey = false;
addEventListener("click", (e) => { presses = pressesOf(e, e.target.closest?.("button")); byKey = !e.detail; }, true);
/** When the press now at work began. */
const pressAt = () => Math.min(Date.now(), ...pressing.values(), ...presses.map((x) => x.at));
/** Whether it began less than half a second after `at`. */
const tooSoon = (at) => pressAt() - at < 500;

// A key held down presses once in the two lists: what its repeats would press
// may have come on, or under the focus, meanwhile. One held since before the
// window had the keyboard, or pressed with Command, is none of the presses
// above and gives nothing either. (In a field Space writes, and Enter sends
// with Command too.)
addEventListener("keydown", (e) => {
  if (!pressOf(e) || !(e.repeat || e.metaKey) || !e.target.closest?.("#needs, #log")) return;
  if (!e.target.closest("button") && !(e.repeat && e.key === "Enter")) return;
  e.preventDefault();
  e.stopPropagation();
}, true);
addEventListener("keyup", (e) => {
  if (e.key === " " && !pressing.has(" ") && e.target.closest?.("#needs button, #log button")) e.preventDefault();
}, true);

/**
 * The page itself puts the focus on `e`. After a press of the pointer
 * nothing is scrolled for it: what is under the hand stays there. From the
 * keyboard `e` comes into view, and every row of answers that moves by it is
 * held as any other that moves (heldRows). So does the item that is `next`
 * after one was answered with a pointer that hasn't moved since. One who has
 * gone on (`on`) is left where they are (letGo).
 */
function goTo(e, next, on) {
  e.focus({ preventScroll: true });
  if (!on && (keyed || next)) intoView(e);
}
const intoView = (e) => heldRows(() => frameOf(e).scrollIntoView({ block: "nearest" }), true);
// The last press on an item, where the pointer was at its end, whether it has
// gone on since (a hand at rest trembles by a few pixels), and whether the
// owner has scrolled since (theirs).
let rested = { it: null, at: null, gone: false, far: false };
addEventListener("click", (e) => {
  const box = e.target.closest?.(".item");
  rested = { it: box && box.it, at: pointerAt, gone: false, far: false };
  handAt = -Infinity;
}, true);
/** Whether the owner has gone on since the press on `it`: nothing moves under them as it goes. */
const goneOn = (it) => !!rested.it && keyOf(rested.it) === keyOf(it) && (rested.far || (rested.gone && !keyed));
// The item the focus went to without a scroll, the owner having gone on: it
// may stand out of view, and the next key brings it there before that does
// anything. One that scrolls or presses does only this.
let aside = "";
addEventListener("keydown", (e) => {
  if (!aside || /^(Shift|Control|Alt|Meta|CapsLock)$/.test(e.key) || e.ctrlKey || e.metaKey || e.altKey) return;
  const box = document.activeElement;
  const its = box.matches(".item") && box.it && keyOf(box.it) === aside;
  aside = "";
  if (!its) return;
  const top = box.getBoundingClientRect().top;
  intoView(box);
  if (e.key !== "Tab" && Math.abs(box.getBoundingClientRect().top - top) >= 2) e.preventDefault();
}, true);
/** What wears a field's ring: the message field's box, else the field itself. */
const frameOf = (e) => e.closest("#compose .field") ? $("compose") : e;
/**
 * A field that gets the focus or is typed into stands in view with its whole
 * ring: by itself the browser brings only its caret there. One pressed with
 * the pointer moves once the press is over, not under it. Not while the page
 * is zoomed into with two fingers (what is seen of it is the owner's then),
 * nor when the window alone gets the focus back.
 */
const FIELDS = "textarea, input:not([type=checkbox], [type=radio], [type=file], [type=range], [type=color])";
function fieldShown() {
  const e = document.activeElement;
  if (!e || !e.matches(FIELDS) || (globalThis.visualViewport && visualViewport.scale > 1.01)) return;
  const frame = frameOf(e);
  if (frame.offsetHeight > innerHeight || ringInView(frame)) return;
  // (held as the browser's own scroll to the caret is: this field's Enter goes where the letters went)
  shows();
  roomUnder(frame);
  frame.scrollIntoView({ block: "nearest" });
  moved();
}
/**
 * The long field of Settings shows with its buttons under it (desk.css). In
 * a pane too low for both the field itself comes first: else its first
 * lines, and what is typed there, would go up behind the tabs.
 */
function roomUnder(e) {
  if (!e.matches(".dlg textarea")) return;
  const pane = scroller(), css = getComputedStyle(pane);
  e.style.scrollMarginBottom = "";
  const under = parseFloat(getComputedStyle(e).scrollMarginBottom);
  const room = pane.clientHeight - (parseFloat(css.scrollPaddingTop) || 0) - (parseFloat(css.scrollPaddingBottom) || 0) - e.offsetHeight;
  if (room < under) e.style.scrollMarginBottom = `${Math.max(0, room)}px`;
}
/** Whether an item's field stands between the edges of what is seen of its list, ring and all: nothing moves for a letter typed there. */
function ringInView(e) {
  const box = e.closest(".item");
  if (!box) return false;
  const [r, clear] = [e.getBoundingClientRect(), clearOf(box)];
  return r.top - 4 >= clear.under && r.bottom + 4 <= clear.foot;
}
let fieldLeft = null;
addEventListener("blur", (e) => { if (e.target === window) fieldLeft = document.activeElement; });
addEventListener("focusin", (e) => {
  if (keyed && e.target !== fieldLeft) fieldShown();
  fieldLeft = null;
});
addEventListener("click", (e) => { if (e.target === document.activeElement) fieldShown(); });
addEventListener("input", fieldShown);

// Where the page and the log stand when Tab is pressed, for as long as that
// press is at work: what it goes to may still be folded away, and the browser
// then scrolls to where it isn't yet (a link under a message's fold).
let tabbed = null;
addEventListener("keydown", (e) => {
  if (e.key !== "Tab") return;
  tabbed = { page: scrollY, log: $("log").scrollTop };
  setTimeout(() => { tabbed = null; });
}, true);

// ---- the bridge to the desk app ----

function bridge(msg) {
  try {
    const wk = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness;
    if (wk) return wk.postMessage(msg);
    if (window.chrome && window.chrome.webview) return window.chrome.webview.postMessage(msg);
  } catch (_) {}
}

function reenter() {
  if (S.reentered) return;
  S.reentered = true;
  bridge({ reenter: true });
}

// ---- the API ----

class SignedOut extends Error {}
/** No answer came at all (harness isn't running, the computer slept): what was sent may not have got there. */
class NoAnswer extends Error {}
/** An answer had begun and broke off: what was asked for may have been done or not. Only harness's facts, read again, tell (see onceKnown). */
class BrokeOff extends NoAnswer {}

// What the page can't do without in an answer, by the path it asks; every
// other path answers that it is done. A list says it for each of its own;
// an expression is the kind of a file.
const ANSWERS = {
  state: { seq: 0, items: [{}], conversations: [{ name: "", title: "" }], settings: {}, personality: {} },
  events: { seq: 0, events: [{}] },
  history: { messages: [{}] },
  connectors: { entries: [{ name: "", title: "", about: "", state: "" }] },
  changes: { changes: [{ n: 0, at: 0, said: "" }] },
  "change-undo": { ok: true, said: "" },
  answer: { took: "", said: "" },
  press: {},
  voice: { text: "" },
  speech: /^audio\//,
};
const plainObject = (v) => !!v && typeof v === "object" && !Array.isArray(v);
const fits = (v, like) => {
  if (Array.isArray(like)) return Array.isArray(v) && v.every((x) => fits(x, like[0]));
  if (plainObject(like)) return plainObject(v) && Object.keys(like).every((k) => fits(v[k], like[k]));
  return typeof v === typeof like;
};

/** The body of `r`, whole: its "text", or as a "blob". */
async function bodyOf(r, as) {
  try {
    return await r[as]();
  } catch (_) {
    throw new BrokeOff(AWAY);
  }
}

/**
 * What `r` answers, to be used as `like` says (see ANSWERS): the one place
 * where the page reads an answer. One that harness refused is thrown in
 * harness's own words: an {"error": …}, or one plain sentence. Whatever else
 * comes (a page of something between, nothing, another shape) is said in the
 * desk's words, and nothing of it is shown.
 */
async function readAnswer(r, like = { ok: true }) {
  const type = r.headers.get("content-type") || "";
  const file = like instanceof RegExp;
  if (r.ok && file && like.test(type)) return bodyOf(r, "blob");
  const text = await bodyOf(r, "text");
  let body = null;
  try {
    body = JSON.parse(text);
  } catch (_) {}
  if (r.ok && !file && fits(body, like)) return body;
  const own = body && typeof body.error === "string" ? body.error : type.startsWith("text/plain") && /^[^<\n]{1,300}\.$/.test(text) ? text : "";
  throw Object.assign(new Error((!r.ok && own) || "It didn't work" + (r.ok ? "." : " (" + r.status + ").")), { status: r.status, own: !r.ok && !!own });
}

async function api(path, opts = {}) {
  let r;
  try {
    r = await fetch(API + path, { credentials: "same-origin", ...opts });
  } catch (_) {
    // the browser's own words for this ("Load failed") say nothing
    throw new NoAnswer(AWAY);
  }
  if (r.status === 401) {
    reenter();
    throw new SignedOut("signed out");
  }
  const now = r.headers.get("x-harness-built") || serves;
  if (now !== serves) {
    serves = now;
    renderUpdated();
  }
  return readAnswer(r, ANSWERS[path.split("?")[0]]);
}

// the page is being left: what it posts from then on must outlive it (see goOut)
let going = false;

function post(path, data) {
  return api(path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(data), keepalive: going });
}

// ---- small helpers ----

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text != null) e.textContent = text;
  // (what another direction's letters do to a line: bidi.js)
  return bidi.text(e, "label");
}

/**
 * `text` put into `e`. A character that hides or reorders text has come from
 * harness as its code, \u{202E} or \x{FF}: each stands in a marked box, typed
 * or not. The letters stay the same, for the eye, a copy and a screen reader.
 */
function spell(e, text) {
  String(text).split(/(\\[ux]\{[0-9A-Fa-f]+\})/).forEach((t, i) => { if (t) e.append(i % 2 ? el("span", "spelled", t) : t); });
  return e;
}

// (an option is never parted at its dashes, and where a path may break: bidi.js)
const paths = bidi.paths;

/** Harness's offset from UTC at `at`, in minutes: what its clocks had, or will have, then (a clock that changes says when: `S.clocks`), else today's. */
function offsetAt(at) {
  let min = S.offset;
  for (const c of S.clocks) if (Array.isArray(c) && typeof c[0] === "number" && typeof c[1] === "number" && c[0] <= at) min = c[1];
  return min;
}

function clock(at) {
  const d = new Date((at + offsetAt(at) * 60) * 1000);
  return String(d.getUTCHours()).padStart(2, "0") + ":" + String(d.getUTCMinutes()).padStart(2, "0");
}

/** The day of `at` in harness's time, as a number that grows by one a day. */
const dayOf = (at) => Math.floor((at + offsetAt(at) * 60) / 86400);

/** A time for a list: "14:02" today, "8 Dec 14:02" on any other day, in harness's time. */
function when(at) {
  return dayOf(at) === dayOf(Date.now() / 1000) ? clock(at) : dayClock(at);
}

function minutes(started) {
  const m = Math.floor((Date.now() / 1000 - started) / 60);
  const h = Math.floor(m / 60);
  if (h > 0) return h + " h" + (m % 60 ? " " + (m % 60) + " min" : "");
  return m < 1 ? "under a minute" : m + " min";
}

/** `s` as a sentence: with a full stop unless it ends one already. */
const ended = (s) => (/[.!?…]$/.test(s) ? s : s + ".");

/** What is said under the chat of a change that wasn't made (harness's own sentence may start so already). */
const notChanged = (e) => (e instanceof BrokeOff || /^Not changed\b/.test(e.message) ? e.message : "Not changed: " + ended(e.message));

/** `s` with a capital first letter. */
const capital = (s) => s.charAt(0).toUpperCase() + s.slice(1);

/** `e`'s text, written only when it differs (a live region isn't said again for the same words). `names`: the names in it that someone gave. */
function put(e, text, names) {
  if (e.textContent === text) return;
  e.textContent = text;
  bidi.text(e, "label", names);
}

/** The same for a name that has a line for itself: it runs its own way, and is cut at its own end. */
function putName(e, text) {
  if (e.textContent === text) return;
  e.textContent = text;
  bidi.name(e);
}

/** What someone wrote, put into `e`: each paragraph runs its own way. */
function putProse(e, text) {
  e.textContent = text;
  return bidi.text(e);
}

/** The page's own words `own`, and after them what someone wrote, which runs its own way; alone, the whole line does. */
function putAfter(e, own, text) {
  if (e.textContent === own + text) return;
  if (!own) return putName(e, text);
  e.removeAttribute("dir");
  e.textContent = own;
  if (text) e.append(bidi.name(el("bdi", null, text), true));
}

/** Hides or shows a control. Hidden with the focus on it, the focus goes to the message field, not to nowhere. */
function hide(e, off) {
  if (off && !e.hidden && e.contains(document.activeElement)) goTo($("msg"));
  e.hidden = off;
}

/**
 * Makes `list`'s children the `rows` ({ key, sig, make, fill }), in their
 * order, and keeps every node whose key and sig are as they were: what is
 * typed in it, its focus, its scroll and what is open in it stay. A row
 * with `fill` is changed in place; one without is made anew, and the
 * focus and the typed text go over to the new node. A node marked
 * data-hold stays as it is, whatever the rows say, until it is let go.
 */
function sync(list, rows) {
  const had = new Map();
  for (const n of list.children) had.set(n.dataset.key, n);
  const active = document.activeElement;
  const marks = (n) => [...n.querySelectorAll("button, input, a")];
  let refocus = null;
  const kept = new Set();
  const nodes = rows.map((r) => {
    const old = had.get(r.key);
    if (old && !old.dataset.hold && old.dataset.sig !== r.sig && r.fill) {
      r.fill(old);
      old.dataset.sig = r.sig;
    }
    if (old && (old.dataset.hold || old.dataset.sig === r.sig)) {
      kept.add(old);
      return old;
    }
    const made = r.make();
    made.dataset.key = r.key;
    made.dataset.sig = r.sig;
    // (another item under the old one's number gets none of its words)
    const its = (n) => (n.querySelector(".item") || n).it;
    if (old && (!its(old) || !its(made) || sameItem(its(old), its(made)))) {
      const from = [...old.querySelectorAll("input")];
      [...made.querySelectorAll("input")].forEach((x, i) => {
        if (!from[i] || !from[i].value) return;
        x.value = from[i].value;
        x.dispatchEvent(new Event("input"));
      });
      const at = old.contains(active) ? marks(old).indexOf(active) : -1;
      // (a message's own button gives way to what came of it: the focus goes to that message, and stays on it when it is drawn again)
      const own = (old === active && old.matches(".msg")) || (at >= 0 && !!old.of && !made.of && !!active.closest(".choices"));
      if (own) refocus = { made };
      else if (at >= 0) refocus = { made, at, range: active.selectionStart != null ? [active.selectionStart, active.selectionEnd] : null };
    }
    return made;
  });
  // what is gone goes first, so what stays is not moved
  for (const n of [...list.children]) if (!kept.has(n) && !n.dataset.hold) n.remove();
  let at = list.firstElementChild;
  for (const n of nodes) {
    // a held node that is in no row keeps its place
    while (at && at.dataset.hold && !kept.has(at)) at = at.nextElementSibling;
    if (n === at) at = at.nextElementSibling;
    else list.insertBefore(n, at);
  }
  if (refocus) {
    const to = refocus.at === undefined ? refocus.made : marks(refocus.made)[refocus.at];
    if (to === refocus.made) to.tabIndex = -1;
    if (to) {
      to.focus({ preventScroll: true });
      if (refocus.range && to.setSelectionRange) to.setSelectionRange(refocus.range[0], refocus.range[1]);
    }
  }
}

/**
 * The row of answers `r` takes no press for half a second (unsettled), from
 * the mouse, a finger or the keyboard alike. `shown`: its buttons are dimmed
 * meanwhile (.choices.settling), so the wait shows.
 * The half second counts from the first frame that shows the row as it is
 * now, and has no end until then (Infinity): in a hidden window, or before a
 * frame that comes late, it would run out with nothing of it seen, and the
 * next press would go to an answer the owner hasn't seen move.
 */
function hold(r, shown) {
  r.settledAt = Infinity;
  if (shown) dim(r);
  fromShown(r);
}
function dim(r) {
  r.classList.add("settling");
  if (r.settling) r.settling();
}
/**
 * `done` half a second from now: by a timer, or by the first frame after it
 * where that comes sooner (a busy browser's timers come late, and answers that
 * can be pressed again would still look held). Returns what calls it off.
 */
function halfSecond(done) {
  const from = Date.now();
  let timer = 0;
  let frame = 0;
  const off = () => {
    clearTimeout(timer);
    cancelAnimationFrame(frame);
  };
  const end = () => {
    off();
    done();
  };
  const look = () => {
    if (Date.now() - from >= 500) end();
    else frame = requestAnimationFrame(look);
  };
  timer = setTimeout(end, 500);
  frame = requestAnimationFrame(look);
  return off;
}
const unshown = new Set();
function fromShown(r) {
  unshown.add(r);
  if (unshown.size === 1) requestAnimationFrame(nowShown);
}
function nowShown() {
  const now = Date.now();
  const rows = [...unshown];
  unshown.clear();
  for (const r of rows) {
    for (const at of ["settledAt", "movedAt", "rolledAt"]) if (r[at] === Infinity) r[at] = now;
    if (r.settling) r.settling();
    r.settling = halfSecond(() => r.classList.remove("settling"));
  }
}
// (a window hidden before the half second is over: it counts anew when the
// window is seen again)
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) return;
  for (const r of document.querySelectorAll(".choices, .actions, .away, #chgList li, #chgList .armed")) {
    const young = ["settledAt", "rolledAt"].filter((at) => Date.now() - r[at] < 500);
    for (const at of young) r[at] = Infinity;
    if (!young.length) continue;
    if (S.drawn && !r.matches(".away, li")) dim(r);
    fromShown(r);
  }
});

/** The row of answers `r` was moved: held, and a press under way on it is told so at its end. */
function holdMoved(r, shown) {
  hold(r, shown);
  r.movedAt = r.settledAt;
}

/** When the row `r` was last held; `own`: for the Enter of the field the browser scrolled to (see showing). */
const heldAt = (r, own) => Math.max(r.settledAt || 0, own ? 0 : r.rolledAt || 0);

/** Whether the row of answers (or of the card's buttons) the button `b` is in was made, moved or changed less than half a second before the press at work began, or that began on something else. */
function unsettled(b) {
  const r = b && b.closest(".choices, .actions");
  // (what has moved since the last drawing too)
  moved();
  if (presses.some((x) => x.on !== b)) return true;
  const own = byKey && document.activeElement === rolledTo && b.closest(".answer")?.querySelector("input") === rolledTo;
  return !!r && tooSoon(heldAt(r, own));
}

// ---- nothing the page does by itself moves what the owner is on ----

// where the pointer is, a mouse's or a pen's (a finger leaves none behind);
// what comes under one at rest tells it too (pointerover)
let pointerAt = null;
for (const on of ["pointermove", "pointerover"]) addEventListener(on, (e) => { pointerTo(e.pointerType === "touch" ? null : [e.clientX, e.clientY]); }, true);
document.documentElement.addEventListener("pointerleave", () => pointerTo(null));
function pointerTo(at) {
  const from = rested.at;
  if (at && from ? Math.hypot(at[0] - from[0], at[1] - from[1]) > 6 : at || from) rested.gone = true;
  pointerAt = at;
  pointerLeft();
}
// When the owner's hand was last on what scrolls (a wheel, a finger, a key; to
// a scroll bar the pointer has to move), and where the page, the log and the
// side panel were scrolled when that was last looked at.
let handAt = -Infinity;
let farAt = "";
for (const on of ["wheel", "touchmove", "keydown"]) addEventListener(on, (e) => {
  if (on !== "keydown" || /^( |Page(Up|Down)|Home|End|Arrow(Up|Down))$/.test(e.key)) handAt = performance.now();
}, { capture: true, passive: true });
/** Notes a scroll of the owner's own since the last press: what the page scrolls itself is none (`own`: that is over). */
function theirs(own) {
  const at = scrolled();
  if (!own && at !== farAt && !gliding() && performance.now() - handAt < 500) rested.far = true;
  farAt = at;
}
addEventListener("scroll", () => theirs(), true);
/** Whether the pointer is over `e`. */
const under = (e) => !!pointerAt && e.contains(document.elementFromPoint(pointerAt[0], pointerAt[1]));

const CONTROLS = "button, a, input, textarea, select, summary, label, [tabindex]:not(#log, .msg, .item)";
/** What keeps its place through a change the page makes by itself: the control the focus is on, and the one under the pointer. */
function anchors() {
  const out = [];
  const a = document.activeElement;
  // (the log is no such place: its rows move in it, one that has the focus
  // too; nor is an item's box the page put the focus on after a press of the
  // mouse: nothing shows it)
  const unseen = a && a.matches(".item") && !a.matches(":focus-visible");
  if (a && a !== document.body && !a.matches("#log, .msg") && !unseen) out.push(a);
  const hit = pointerAt && document.elementFromPoint(pointerAt[0], pointerAt[1]);
  // (answers that take no press now let the pointer through: their row, or the closed item's box, is what it is on)
  // (and the text of an item that is being read is what it is on, as a control is)
  const on = hit && (hit.closest(CONTROLS) || hit.closest(".choices, .actions, .item.sent, .item.gone, .item.waits, .item.covers, .msg.sent"));
  if (on && !out.includes(on)) out.push(on);
  // (what is held at the top of its list stands for the box it is in: that is what moves)
  return out.map((e) => (e.closest(".title-foot") ? e.closest(".item") : e));
}

// The page gliding to a place the owner asked for (a conversation pressed in
// one column, "Answer under Needs you", "1 new message"): until it is there
// nothing is held in place against it (a scroll made meanwhile would stop the
// glide short), and no line that flies by is read. A slow one has two seconds
// at most (moved).
let glideUntil = 0;
let glideMost = 0;
const gliding = () => performance.now() < glideUntil;
function glide(to) {
  glideUntil = performance.now() + 900;
  glideMost = glideUntil + 1100;
  to();
}
// (there already: a scroll has ended, and nothing moves with the next frames)
const scrolled = () => [scrollY, $("log").scrollTop, document.querySelector(".side")?.scrollTop].join();
addEventListener("scrollend", () => {
  if (!gliding()) return;
  const at = scrolled();
  requestAnimationFrame(() => requestAnimationFrame(() => {
    if (at !== scrolled()) return;
    glideUntil = 0;
    lookOver();
  }));
}, true);

// the side panel's content set off from its place, in px (0: where it belongs): see steady
let sideOff = 0;
let sideTimer = 0;
function sideSet(by) {
  sideOff = by;
  document.querySelector(".side").firstElementChild.style.marginTop = by ? by + "px" : "";
}

/**
 * Runs `change`: something the page does by itself that may push a part of
 * it up or down (an item that arrives, a line that comes or goes). The
 * control the focus is on and the one under the pointer stay where they are
 * on screen: what they scroll in (their list, the log, the page) is scrolled
 * by as much as they were moved, before anything is drawn. Where no scroll
 * can make up for it, `otherwise` (the same change in a way that takes no
 * room, when the caller has one) is run and the places are put right again
 * (`first`: it is tried before the page itself is scrolled, not after);
 * and in the side panel, when it has nothing to scroll by, its content is
 * set off by what is missing (sideOff) until that can be undone unseen.
 * The rows of answers it moves are held (heldRows).
 */
function steady(change, otherwise, first) {
  heldRows(() => {
    // (what a low window alone has scrolled still belongs where it was left)
    const still = !gliding() && stepped(sideView());
    stay(change, otherwise, first);
    if (still) rest.far = sideView().far;
  }, S.drawn);
}
function stay(change, otherwise, first) {
  const a = document.activeElement;
  // (the focus holds nothing against what is being read when it is out of view, or somewhere the owner has left: keepRead)
  const left = (e) => e.contains(a) && !under(e) && (!midSeen(a) || reading(a));
  // (the item kept in view as the list was drawn stays there too as the chat over it is drawn next; it only scrolls)
  const kept = gliding() ? null : readKept;
  const held = gliding() ? [] : [...(kept ? [kept.box] : []), ...anchors()].map((e) => [e, e.getBoundingClientRect().top, !(kept && e === kept.box) && left(e)]);
  const back = (page) => {
    let off = 0;
    for (const [e, was, leaves] of held) {
      if (!e.isConnected || (leaves && readKept)) continue;
      for (let box = e.parentElement; box; box = box.parentElement) {
        const d = e.getBoundingClientRect().top - was;
        if (Math.abs(d) < 0.5) break;
        if (box === document.documentElement) {
          if (page) window.scrollBy(0, d);
        } else if (box.scrollHeight > box.clientHeight + 1 && /auto|scroll/.test(getComputedStyle(box).overflowY)) box.scrollTop += d;
      }
      const left = e.getBoundingClientRect().top - was;
      if (!off && !(kept && e === kept.box) && Math.abs(left) >= 0.5) off = left;
    }
    return off;
  };
  change();
  let off = back(!(otherwise && first));
  if (off && otherwise) {
    otherwise();
    off = back(true);
  }
  // beside the chat the page does not scroll: a side panel with nothing left to scroll by is set off instead
  const side = document.querySelector(".side");
  const lost = off ? held.find(([e, was]) => e.isConnected && !(kept && e === kept.box) && side.contains(e) && Math.abs(e.getBoundingClientRect().top - was) >= 0.5) : null;
  if (lost && window.matchMedia("(min-width: 901px)").matches) {
    sideSet(sideOff - (lost[0].getBoundingClientRect().top - lost[1]));
    off = back(true);
  }
  // put back once that moves nothing the owner is on (tried again shortly)
  clearTimeout(sideTimer);
  if (sideOff) sideTimer = setTimeout(() => steady(() => sideSet(0)), 400);
}

// The item a change of the list kept in view, till all of that is drawn: the
// one that was being read (`read`), or the next after it.
let readKept = null;
/**
 * `change`, by which items may leave the list Needs you, whoever answered
 * them. The one being read keeps its place on screen, whatever has the focus
 * and wherever the pointer is: all that went above it is scrolled away with
 * it. Being read is the one under the pointer or with the focus, else the one
 * with the most of it in view, if that is all of it or more than there was of
 * those that go. When it was one of these that was read, the next one stands
 * in its place, no higher than the top of the view: from its first line on.
 * (A list that has become too short stands at its top, and one that is there
 * shows the next by itself. `back` of stay puts right what the owner is on.)
 * One you answered here and scrolled on from since moves nothing as it goes:
 * what is under it, the next one or what comes after the list, stays
 * where it is on screen when it has more of the view than what is above it.
 */
function keepRead(list, change) {
  const v = sideView();
  const were = (v.far > 0 && !gliding() ? [...list.querySelectorAll(".item")] : []).map((box) => {
    const r = box.getBoundingClientRect();
    return { box, top: r.top, foot: r.bottom, seen: Math.min(r.bottom, v.to) - Math.max(r.top, v.top), whole: r.top >= v.top && r.bottom <= v.to, on: under(box) || box.contains(document.activeElement) };
  });
  const after = list.parentElement.nextElementSibling;
  const end = { now: after, top: topOf(after) };
  change();
  const boxes = [...list.querySelectorAll(".item")];
  for (const w of were) w.now = w.box.isConnected ? w.box : boxes.find((x) => keyOf(x.it) === keyOf(w.box.it));
  const gone = were.findIndex((w) => !w.now);
  if (gone < 0) return;
  const went = were.filter((w) => !w.now);
  const most = Math.max(...went.map((w) => w.seen));
  const read = were.filter((w) => w.now && w.seen > 0 && (w.on || w.whole || w.seen > most)).sort((a, b) => b.on - a.on || b.seen - a.seen)[0];
  // (what goes under the one being read moves nothing of it)
  if (read && were.indexOf(read) < gone) return;
  const next = were.slice(gone).find((w) => w.now);
  const past = !read && rested.far && went.some((w) => goneOn(w.box.it));
  if (past && v.to - went[went.length - 1].foot <= went[0].top - v.top) return;
  const stays = read || (past && (next || end));
  const to = stays || (most > 0 && next);
  if (!to) return;
  const top = topOf(to.now);
  const by = stays ? top - stays.top : Math.min(0, top - v.from);
  if (Math.abs(by) >= 0.5) {
    v.by ? (v.by.scrollTop += by) : window.scrollBy(0, by);
    // (the browser holds in place what a list that has just become shorter
    // showed before this scroll, and would scroll once more: not in these frames)
    const box = v.by || document.documentElement;
    box.style.overflowAnchor = "none";
    requestAnimationFrame(() => requestAnimationFrame(() => {
      box.style.overflowAnchor = "";
    }));
  }
  readKept = { box: to.now, read: !!stays };
  queueMicrotask(() => {
    readKept = null;
  });
}

/**
 * Runs `change` (a drawing of the items or the chat). Every row of answers
 * that is new after it, or at another place, is held for half a second: a
 * press already on its way can't land on another answer than the one it was
 * meant for. At the page's first drawing the hold is the same but is not
 * shown: nothing was there to aim at.
 */
function settled(change, otherwise) {
  // (the chat's other way, its log keeping its height, comes before a scroll of the page)
  steady(change, otherwise, true);
}

// The page itself or the browser has moved the lines of a text on screen, by
// `up` pixels: what it moved past the eye isn't read (judge).
function passed(seen, up) {
  if (up > 2) seen.rose = true;
  if (up < -2) seen.sank = true;
}
/**
 * `change`, by which the page itself may move lines past the eye. Every
 * heldRows is one, but for the owner's own step through a text. (An item new
 * in its list may have been there before, at another place: a conversation
 * opened again.)
 */
function passing(change) {
  const at = (box) => [box.closest("#needs, #log"), seenOf(box), box.getBoundingClientRect().top];
  const were = openItems().map(at);
  change();
  for (const box of openItems()) {
    const [list, m, top] = at(box);
    const same = were.filter((w) => w[0] === list && w[1] === m);
    for (const w of same) passed(m, w[2] - top);
    if (!same.length) m.rose = m.sank = true;
  }
}

/** `change`, and every row of answers it made or moved takes no press for half a second (`own`: the owner's step through a text, which reads it). */
function heldRows(change, shown, own) {
  moved();
  theirs();
  const was = new Map();
  for (const r of rows()) was.set(r, seenAt(r));
  const stoodAt = own ? [] : [...was.keys()].map((r) => [r, placeOf(r)]);
  const from = scrolls();
  if (own) change();
  else passing(change);
  for (const r of rows()) {
    if (!was.has(r)) hold(r, shown);
    else if (shifted(was.get(r), seenAt(r))) holdMoved(r, shown);
  }
  // (what the page scrolls itself leaves a place on screen where it was)
  const by = scrolls().map((to, i) => to - from[i]);
  theirs(!own);
  for (const x of places) x.far = x.far.map((far, i) => far + by[i]);
  holdPlaces(stoodAt.filter(([r, x]) => x && (!r.isConnected || shifted(was.get(r), seenAt(r)))).map(([, x]) => x));
  found();
  openItems().forEach(nears);
  if (S.drawn) noteSpot();
}
const rows = () => document.querySelectorAll("#needs .choices, #log .choices");

// Where answers could be seen before the page moved them or took them away,
// for half a second from the first frame without them (`at`). A press of the
// pointer on its way there was meant for them: it takes nothing else of the
// page that lies there now (a conversation, an app). What the owner scrolls
// away from there meanwhile takes its place along (`far`: how far the page,
// the log and the side panel were scrolled then).
let places = [];
const scrolls = () => [scrollY, $("log").scrollTop, document.querySelector(".side").scrollTop];
/** What can be seen of the row of answers `r`, on screen; null: nothing. */
function placeOf(r) {
  const q = r.getBoundingClientRect();
  const by = $("log").contains(r) ? $("log") : oneColumn.matches ? null : document.querySelector(".side");
  const b = by ? by.getBoundingClientRect() : { top: 0, bottom: innerHeight };
  const [top, foot] = [Math.max(q.top, b.top, 0), Math.min(q.bottom, b.bottom, innerHeight)];
  return q.width && foot > top ? { left: q.left, right: q.right, top, foot } : null;
}
function holdPlaces(more) {
  // (kept for longer than they hold: a busy page gets to a press late)
  places = places.filter((x) => Date.now() - x.at < 5000);
  if (!more.length || !S.drawn) return;
  const far = scrolls();
  for (const x of more) places.push(Object.assign(x, { far, at: Infinity }));
  requestAnimationFrame(() => {
    for (const x of more) x.at = Date.now();
  });
}
/**
 * Whether the press `e` of the pointer, which begins, is on something the
 * page has brought to such a place. It counts from when it was made, not from
 * when a busy page gets to it. (Answers have their own hold.)
 */
function strays(e) {
  const on = e.target.closest?.(CONTROLS);
  if (!on || on.closest(".choices, .actions, dialog")) return false;
  const i = $("log").contains(on) ? 1 : on.closest(".side") ? 2 : 0;
  const far = scrolls();
  const made = Date.now() - performance.now() + e.timeStamp;
  return places.some((x) => {
    const up = far[0] - x.far[0] + (i && far[i] - x.far[i]);
    return made - x.at < 500 && e.clientX >= x.left && e.clientX <= x.right && e.clientY >= x.top - up && e.clientY <= x.foot - up;
  });
}
// The press that strays: the pointer's `id`, and when it was let go or taken
// by a scroll (`up`). What comes of it does nothing, for half a second from
// then and by the events' own times, so also while the page is busy; its
// click is the last of it. (A click by another hand than the pointer's, a
// screen reader's say, counts again then.)
let straying = null;
for (const on of ["pointerdown", "pointerup", "pointercancel", "mousedown", "click"]) addEventListener(on, (e) => {
  if (on === "pointerdown" && !e.button) straying = strays(e) ? { id: e.pointerId, up: Infinity } : null;
  if (!straying) return;
  if (on === "pointerup" || on === "pointercancel") {
    if (e.pointerId === straying.id) straying.up = e.timeStamp;
    return;
  }
  if (e.button || (on === "click" && !e.detail)) return;
  if (e.timeStamp - straying.up > 500) return void (straying = null);
  if (on !== "pointerdown") e.preventDefault();
  e.stopPropagation();
  if (on === "click" && e.pointerId === straying.id) straying = null;
}, true);

/**
 * Where a row of answers is for the eye and the hand, in pixels on screen:
 * zoomed into the page with two fingers, the part of it that is seen can go
 * to another place, and every row in the page stays where it was.
 */
function seenAt(r) {
  const q = r.getBoundingClientRect();
  const v = globalThis.visualViewport || { offsetLeft: 0, offsetTop: 0, scale: 1 };
  return { x: (q.left - v.offsetLeft) * v.scale, y: (q.top - v.offsetTop) * v.scale };
}
const shifted = (a, b) => Math.max(Math.abs(a.x - b.x), Math.abs(a.y - b.y)) >= 2;

// Where the page last found each row of answers, and each open item's box (in
// one column the log's items show no answers, and their texts are read all the
// same): on screen (`seen`), in the window (`top`), and in what it is scrolled in (`at`: a scroll of the
// owner's leaves that as it is, and a pan leaves both). `foundIn`: the sizes
// it was found in; `windowIs`: the window's own among them, which no pinch
// changes.
let stood = new Map();
let foundIn = "";
let windowIs = "";
function found() {
  const [log, side, page] = [$("log"), document.querySelector(".side"), document.documentElement];
  stood = new Map([...rows(), ...openItems()].map((r) => {
    const top = r.getBoundingClientRect().top;
    return [r, { seen: seenAt(r), top, at: top + scrollY + (log.contains(r) ? log : side).scrollTop }];
  }));
  foundIn = [innerWidth, innerHeight, page.scrollHeight, ...[log, side].flatMap((e) => [e.clientHeight, e.scrollHeight])].join();
  windowIs = [page.clientWidth, page.clientHeight].join();
}
/**
 * Whatever else moves a row of answers (the window made smaller, a field that
 * grows, a line in the top bar) holds it as well: it is at another place than
 * the page last found it, and no scroll of the owner's has brought it there.
 * (Where a size has changed, what scrolls may have been moved for it. The
 * window's moves it sideways too, and the part that is seen of a page that is
 * zoomed into: there its place on screen counts as well. So it does while the
 * page glides.) Lines that went by with it or with their item's box, or with
 * what the browser scrolled or the page glides to, weren't read (judge).
 */
function moved() {
  const [was, sizes, size] = [stood, foundIn, windowIs];
  found();
  const by = sizes === foundIn ? "at" : "top";
  for (const [r, now] of stood) {
    if (!was.has(r)) continue;
    const gone = shifted(was.get(r).seen, now.seen);
    const glides = gone && gliding();
    if (glides) glideUntil = Math.min(glideMost, Math.max(glideUntil, performance.now() + 200));
    const shoved = Math.abs(was.get(r)[by] - now[by]) >= 2 || (gone && size !== windowIs) || glides;
    // (a message's own buttons stand in no item)
    const box = r.closest(".item");
    if (box && (shoved || showing || gliding())) passed(seenOf(box), was.get(r).seen.y - now.seen.y);
    if (r === box) continue;
    if (shoved) holdMoved(r, S.drawn);
    else if (showing && gone) {
      r.rolledAt = Infinity;
      rolledTo = document.activeElement;
      if (S.drawn) dim(r);
      fromShown(r);
    }
  }
}

// The browser scrolls by itself too, and pans in a page that is zoomed into:
// to the caret when something is typed, pasted or the caret is moved in a
// field that stands partly out of view, and to what the Tab key or a script
// gives the focus. The owner has scrolled nothing, so the answers it moved
// are held as after any other move, but for the Enter of the field it
// scrolled to: that goes where the letters went.
// Each such step has two frames (`showing`: those left). (A key that scrolls
// is the owner's own scroll, in a field as well.)
let showing = 0;
let rolledTo = null;
function shows() {
  moved();
  twoFrames();
}
function twoFrames() {
  if (!showing) requestAnimationFrame(eachFrame);
  showing = 2;
}
function eachFrame() {
  moved();
  showing -= 1;
  if (showing) requestAnimationFrame(eachFrame);
}
addEventListener("keydown", (e) => {
  if (e.key === "Tab" || (e.target.matches?.("input, textarea") && !/^(Page|Arrow[UD]|Home|End)/.test(e.key))) shows();
}, true);
addEventListener("beforeinput", shows, true);
// (told once the browser has gone there: the places found last are those from
// before. A press of the pointer gives the focus too, and scrolls nothing.)
addEventListener("focusin", () => { if (!pressing.has("pointer") || begun.get("pointer")?.over) twoFrames(); }, true);

function note(id, text, bad, names) {
  if (id !== "composeNote" && id !== "voiceNote") return noteNow(id, text, bad);
  overLog(() => noteNow(id, text, bad, names), $(id));
  if (bad && text.endsWith(AWAY) && !/^(Not|Recording not) sent/.test(text)) awayNote(() => { if ($(id).textContent === text) note(id, ""); });
}

/** Runs `change`, by which the sentence `line` over the log's foot comes, goes or changes (see logDrawn). */
function overLog(change, line) {
  const end = logStood();
  const [box, deny] = [$("logLines"), $("denyNote")];
  const into = denyAway && !deny.hidden ? box.scrollTop - deny.offsetTop : 0;
  settled(...logDrawn(change, () => end));
  // (in a low window its box may have room for one: the one that changed is in sight)
  if (line.id === "denyNote" || !denyAway) denyShown();
  // (the owner reads on in a sentence higher than the box: the same words stay in it)
  else if (into > 0) box.scrollTop = deny.offsetTop + into;
  if ($("denyNote").hidden && !line.hidden) $("logLines").scrollTop = line.offsetTop;
  logFoot();
}

// While Send would deny a question, the sentence that says so is the one in
// sight, whichever changed last, from its first line on. The owner can scroll
// to the others, or on in this one (`denyAway`): that holds until the next letter.
let denyAway = false;
function denyShown() {
  denyAway = false;
  if (!$("denyNote").hidden) $("logLines").scrollTop = $("denyNote").offsetTop;
}
/** Whether it is out of sight, or its first line is. */
function denyOff() {
  const box = $("logLines");
  const p = $("denyNote");
  if (p.hidden) return false;
  return p.offsetTop < box.scrollTop - 1 || p.offsetTop + Math.min(p.offsetHeight, box.clientHeight) > box.scrollTop + box.clientHeight + 1;
}

// What a press came to when harness wasn't there to take it, wherever it is
// said: true only until harness is back. Each goes with the first read of
// its facts that started after it, once there was time to read it. ("Not
// sent" stays, as the words it is about do; its reason goes: reasonOver.)
const AWAY = "harness isn't answering.";
// in the place of that reason once the session is gone: the top bar says so, and this no other thing
const GONE = "signed out.";
// in the place of either once it is over: it was refused, and nothing is said of why
const OVER = "-";
/** The reason of each refusal kept or said that is one of `from` is `to` from now on. */
function reasonNow(from, to) {
  for (const d of drafts.values()) if (from.includes(d.why)) d.why = to;
  const on = refusalOn();
  if (on && from.includes(on.why)) sayRefused(on.conv, to);
}
/**
 * harness is back: a message that wasn't sent because it was away says only
 * that it wasn't sent. (A recording's line keeps its reason: "Try again" and
 * "Dismiss" stand behind it, and must not move under a press.)
 */
function reasonOver() {
  // (away again meanwhile: once that is over)
  if (link !== "ok") return awayNote(reasonOver);
  reasonNow([AWAY, GONE], OVER);
}
let awaySaid = [];
let awayTimer = 0;
/** `clear` takes the sentence off, if it is still the one that is there. */
function awayNote(clear) {
  awaySaid.push({ at: performance.now(), clear });
  awayAsk();
}
/** The facts are asked for until they come: the feed's own request may have heard nothing of a short gap. */
function awayAsk() {
  clearTimeout(awayTimer);
  awayTimer = setTimeout(async () => {
    if (awaySaid.length && !(await loadState()) && link !== "out") awayAsk();
  }, 2000);
}
function awayOver(asked) {
  const over = awaySaid.filter((x) => x.at < asked);
  awaySaid = awaySaid.filter((x) => x.at >= asked);
  for (const x of over) setTimeout(x.clear, Math.max(0, x.at + 4000 - performance.now()));
}

function noteNow(id, text, bad, names) {
  const p = $(id);
  if (!text) {
    p.hidden = true;
    p.textContent = "";
    return;
  }
  p.hidden = false;
  p.textContent = text;
  bidi.text(p, "label", names);
  p.classList.toggle("bad", !!bad);
}

// ---- the state, from harness's facts ----

/** Whether harness clicks and types in an app now (it is over here too once its time is up). */
const liveOn = () => !!S.live && S.live.until * 1000 > Date.now();

/** The spec's table: urgent, speaking (the page's), needs you, live session, working, quiet, resting. */
function stateNow() {
  if (S.items.some((it) => it.urgent) || S.alerts > 0) return "urgent";
  if (S.speaking) return "speaking";
  if (S.items.length > 0) return "needs";
  if (liveOn()) return "live";
  if (S.runs.length > 0) return "working";
  if (S.quiet.now) return "quiet";
  return "resting";
}

const labels = { urgent: "Urgent", speaking: "Speaking", needs: "Needs you", live: "Live session", working: "Working", quiet: "Quiet hours", resting: "Resting" };

// ---- the link to harness: "ok", "lost" (it isn't answering, or answers
// with an error) or "out" (the session is gone). While it isn't ok, one line
// in the top bar says so and the card says "Not connected" in place of
// facts that may no longer hold; both go when harness answers again.
let link = "ok";
let misses = 0;
const OUT = "Signed out. Open the desk from the Gweyn Harness app.";

/** A failure's sentences in the top bar, whose height never changes: as much
    as there is room for, never cut mid-word. What the error is called goes
    first, then that it is tried again, then why a Stop was refused or what
    to open; that it was refused, or signed out, never does. Fitted anew only
    when its words or its room changed: a status is read out again whenever
    its words are written. */
function barSays(e, text) {
  const s = getComputedStyle(e);
  const room = [e.clientWidth, s.whiteSpace, s.fontSize, s.lineHeight, s.letterSpacing, s.wordSpacing].join();
  if (e.says === text && e.room === room) return;
  e.says = text;
  e.room = room;
  const brief = text.replace(/ \([^()]*\)(?=[.…])/, "");
  const ways = [text, brief, brief.replace(" Trying again…", "").replace("the desk from ", ""), brief.replace(/^(Not stopped|Signed out)\b.*$/s, "$1.")];
  for (const way of ways) {
    put(e, way);
    if (e.scrollHeight <= e.clientHeight + 1 && e.scrollWidth <= e.clientWidth) break;
  }
}

function setLink(to, why) {
  const was = link;
  link = to;
  const text = to === "ok" ? "" : to === "out" ? OUT : ended(why || "harness isn't answering") + " Trying again…";
  hide($("linkNote"), !text);
  // (the bar may have room for less of it: the whole is in its tip)
  $("linkNote").title = bidi.line(text);
  document.querySelector(".top").classList.toggle("lost", to !== "ok");
  barSays($("linkNote"), text);
  document.body.dataset.link = to;
  // No answer can be given while harness isn't there. On again, a row is as
  // a new one: a press meant for something else must not land on it.
  if ((was === "ok") !== (to === "ok")) {
    for (const r of document.querySelectorAll("#needs .choices, #log .choices")) {
      offs(r.parentNode);
      if (to === "ok") hold(r, true);
    }
    // (nor may an Enter in the message field land on what waits for words)
    if (to === "ok") meantAnew(true);
  }
  // (that it isn't answering no longer holds, wherever it is said)
  if (to === "out" && was !== "out") {
    reasonNow([AWAY], GONE);
    awayOver(performance.now());
  }
  renderOff();
  renderCard();
  renderUpdated();
}

// Harness was replaced while this page was open (an update, another build):
// the page goes on with the scripts of the files it was served. Which version
// of them that is stands in its head, and every answer tells which one harness
// has now (see api). The top bar says it, in the place of what is wrong with
// the connection and of a live session, which both go first: the bar is as
// tall with it as without, so nothing moves. The page never reloads by itself.
const BUILT = document.querySelector('meta[name="built"]')?.content || "";
let serves = BUILT;
let updatedAt = Infinity;
function renderUpdated() {
  const top = document.querySelector(".top");
  const on = !!BUILT && serves !== BUILT && link === "ok" && !top.classList.contains("live-on");
  if (on === top.classList.contains("updated")) return;
  top.classList.toggle("updated", on);
  hide($("updatedNote"), !on);
  // (words written into what is shown are read out, and once: they stay)
  if (on) put($("updatedSaid"), "harness was updated.");
  // (a press that began before it was there, or right after, was meant for something else)
  updatedAt = Infinity;
  if (on) requestAnimationFrame(() => { updatedAt = Date.now(); });
}
// (what is typed comes back after it: see `leaving`; an answer that is on its
// way is waited for, 3 s at most: the page loaded anew couldn't tell that it
// was this one's)
$("updatedBtn").addEventListener("click", () => {
  if (tooSoon(updatedAt)) return;
  const until = Date.now() + 3000;
  const go = () => {
    if (Date.now() < until && [...answered.values()].some((x) => x.at === Infinity)) setTimeout(go, 50);
    else location.reload();
  };
  go();
});

/**
 * What is off while harness isn't there. Before anything has loaded the lists
 * and the switch are not shown at all (there is nothing to say of them) and
 * Send is off; once the session is gone Send is off and the field with it.
 * What is typed stays in the field. (Harness lost in mid-session: a send is
 * still tried, and said at the field when it fails.) Stop is off as long as
 * harness isn't answering: what runs isn't known then.
 */
function renderOff() {
  document.body.classList.toggle("blank", !S.data && link !== "ok");
  $("compose").classList.toggle("off", link === "out");
  $("msg").readOnly = link === "out";
  if (link !== "ok") $("stopBtn").setAttribute("aria-disabled", "true");
  else $("stopBtn").removeAttribute("aria-disabled");
  sendOff();
}

/** Whether nothing can be sent now: the session is gone, or harness has not answered once yet. */
const noSend = () => link === "out" || (!S.data && link !== "ok");

/** Send is off (by aria-disabled: the focus stays where it is) while there is nothing to send, or nobody to take it. */
function sendOff() {
  if (noSend() || !$("msg").value.trim()) $("sendBtn").setAttribute("aria-disabled", "true");
  else $("sendBtn").removeAttribute("aria-disabled");
  sayDenies();
}

// The question that what is sent now answers: the only one in this
// conversation that is answered in words alone (`it`), once its text was read
// (`read`) and with no approval waiting beside it. `at`: since when, held for
// half a second as a new row of answers is (Infinity: no frame has shown it
// yet); then the line over the field says so, and until a frame has shown that
// line Enter sends nothing (lineDue). `came`: when it came.
let meant = { key: "", it: null, read: false, at: Infinity, came: 0 };
// The call that what is sent now denies: the only one a run waits with in this
// conversation; `at` as above, and until that is over Enter sends nothing
// (lineDue). Several of them: `it` is null, and words deny none.
let denied = { key: "", it: null, read: false, at: Infinity };
// (the one of either that was answered from here, until harness's facts say so too)
let meantSent = "";
function deniedNow(calls) {
  const it = calls.length === 1 ? calls[0] : null;
  const key = it ? keyOf(it) : calls.length ? calls.length + " open" : "";
  if (key !== denied.key) {
    denied = { key, it, read: !!key, at: Infinity };
    if (key) meantShown(denied);
  }
  denied.it = it;
}
// (what waits in this conversation, but for what is being answered on its card)
const callsHere = () => S.items.filter((it) => it.kind === "approval" && it.waiter === "run" && it.text === "reason" && it.conversation === S.conv && !answered.has(keyOf(it)));
const asksHere = () => S.items.filter((it) => it.text === "answer" && !(it.choices || []).length && it.conversation === S.conv && !answered.has(keyOf(it)));
function meantNow(approvals) {
  const open = asksHere().filter((it) => keyOf(it) !== meantSent);
  const it = !approvals && open.length === 1 ? open[0] : null;
  const key = it ? keyOf(it) : "";
  if (key !== meant.key) {
    meant = { key, it, read: false, at: Infinity, came: performance.now() };
    // (it is a moment before its text can have been read: nothing is said of that)
    if (it) setTimeout(sayDenies, 700);
  }
  meant.it = it;
  if (!it || it.secret || meant.read) return;
  meant.read = openItems().some((box) => keyOf(box.it) === key && isRead(box));
  if (meant.read) meantShown(meant);
}
// The line over words that came back (resend), once it says something else of
// them than what they were sent for. They are for their old item until that
// line has stood its half second; from then on Enter does what it says.
let turned = { key: "", read: false, at: Infinity };
// The line as it stands now, and `at`: since when a frame has shown it. `does`:
// which item (or that several) Enter answers or denies by it, "" when it only
// sends. `hold`: it stands there for an approval that has just come, or no
// longer for the item it did: then Enter sends nothing for half a second, so
// words meant as a no to a call that closed don't go on as a message. `back`:
// it is the line of words that have just come back into the field, as it was
// when they left (swapDraft); until it is known what stands there now, Enter
// sends nothing.
let lineNow = { does: "", conv: "", hold: false, at: Infinity };
/** The line's time counts from the next frame on. */
function lineAnew(hold) {
  const line = lineNow;
  if (line.back) return;
  Object.assign(line, { hold, at: Infinity });
  requestAnimationFrame(() => {
    line.at = Date.now();
  });
}
const lineStood = () => !!turned.key && !tooSoon(turned.at);
const meantShown = (m) => requestAnimationFrame(() => {
  m.at = Date.now();
  setTimeout(sayDenies, 510);
});
/** The half second counts anew, from the next frame on; `all`: of what holds already too. */
function meantAnew(all) {
  for (const m of [meant, denied, turned]) {
    if (!m.read || (!all && Date.now() - m.at >= 500)) continue;
    m.at = Infinity;
    meantShown(m);
  }
  if (all ? lineNow.does : lineNow.hold && Date.now() - lineNow.at < 500) lineAnew(true);
}
// (a window hidden before the half second is over: it counts anew)
document.addEventListener("visibilitychange", () => {
  if (document.hidden) meantAnew(false);
});

/**
 * What a message would do while something waits in this conversation for its
 * answer, said over the field before it is sent. An approval of a run: harness
 * takes the words as the reason of a no, and with several waiting it passes
 * them to none. One question in words: they answer it, but not unread, and
 * never one that asks for a secret; of several they answer none. What is sent
 * names the item the line was about; when that doesn't take it any more
 * harness refuses it (core.zig, fieldRefuses). (A command goes its own way,
 * and a recording is queued.)
 */
function sayDenies() {
  const text = noSend() ? "" : $("msg").value.trim();
  const calls = callsHere().filter((it) => keyOf(it) !== meantSent);
  const n = calls.length;
  deniedNow(calls);
  meantNow(n);
  // (words back in the field, still for the item they were sent for: said at
  // once, not only when the facts are read again, while harness would take them)
  const again = resentTo(text);
  const kept = !again ? [] : again.names.denies ? callsHere() : callsHere().length ? [] : asksHere();
  const still = kept.length === 1 && keyOf(kept[0]) === again.key;
  const asks = asksHere().filter((it) => keyOf(it) !== meantSent);
  const denies = "Sending this denies the open question." + (asks.some((it) => it.secret) ? " A password or code goes on its card." : "");
  let said = "";
  if (!text || text[0] === "/") said = "";
  else if (still) said = again.names.denies ? denies : "Sending this answers the open question.";
  else if (n > 0) said = n === 1 ? denies : "Answer the " + n + " open questions first. A message isn't passed on until then.";
  else if (asks.length > 1) said = "This answers none of the open questions. Answer each on its card.";
  else if (meant.it && meant.it.secret) said = "This doesn't answer the open question. Answer it on its card.";
  // (not before it holds)
  else if (meant.read) said = Date.now() - meant.at >= 500 ? "Sending this answers the open question." : "";
  else if (meant.it && performance.now() - meant.came > 600) said = "This doesn't answer the open question: its text isn't in view.";
  const key = again && !still && said ? [said, denied.key, meant.key].join() : "";
  if (key !== turned.key) {
    turned = { key, read: !!key, at: Infinity };
    if (key) meantShown(turned);
  } else if (lineStood()) resend = null;
  // (with no words there it says nothing, but the item it stood for may close
  // all the same, and so may a call: the no to it may be typed only then)
  const now = still ? again.key : n > 0 ? denied.key : meant.read ? meant.key : "";
  const does = said || n > 0 || now === lineNow.does ? now : "";
  const same = said === $("denyNote").textContent;
  // (words that are back, for a question that is open still: its line is to come, as is any while harness's facts are)
  const due = lineNow.back && S.conv === lineNow.conv && (!S.data || (!said && meant.key === lineNow.does));
  if (same && (due || (!lineNow.back && does === lineNow.does && S.conv === lineNow.conv))) return;
  // (one that is still held: so is the one that takes its place)
  const turns = S.conv === lineNow.conv && ((!!lineNow.does && does !== lineNow.does) || (lineNow.hold && !lineNow.back && tooSoon(lineNow.at)));
  if (!same) overLog(() => noteNow("denyNote", said), $("denyNote"));
  if (due) return;
  lineNow = { does, conv: S.conv };
  lineAnew(turns || (n > 0 && Date.now() - denied.at < 500));
}

/**
 * Whether the words `text` would go to an item (`to`, namedBy) that the line
 * over the field hasn't named yet in any frame (a question's line comes by a
 * timer, a moment after its half second or later), or would answer the question
 * whose line is still to come: its text was read less than half a second ago,
 * or it has just come and is being read, or stands there whole and the
 * browser is slow to say so; or that the line hasn't stood its half second
 * where it has to (lineNow.hold). Sent now they do nothing, not even as
 * a message: they stay in the field, the line comes, and Enter does what it says.
 */
function lineDue(text, to) {
  if (text[0] === "/") return false;
  // (words that are back are for their old item, open or not: harness takes them for that one or says that it is closed)
  const back = !!to && to === resentTo(text);
  if (back && !$("denyNote").textContent) return false;
  if (!back && lineNow.hold && tooSoon(lineNow.at)) return true;
  // (the line has to stand there, and for that item)
  if (to && !back && (lineNow.does !== to.key || !$("denyNote").textContent)) return true;
  if (to) return pressAt() < lineNow.at;
  if (!meant.it || meant.it.secret || meant.it.conversation !== S.conv) return false;
  if (meant.read) return true;
  const fresh = performance.now() - meant.came < 700;
  return openItems().some((box) => keyOf(box.it) === meant.key && (fresh ? inView(box).some((t) => t.first || t.line || t.end) : inView(box).every((t) => t.first && t.end)));
}

/** A read of harness's facts or its feed failed. */
function linkFailed(e) {
  if (e instanceof SignedOut) return setLink("out");
  misses++;
  // one miss may be the computer waking or harness starting again: said
  // from the second in a row, and at once when nothing has loaded yet
  if (misses > 1 || !S.data) setLink("lost", e && e.message);
}

/** harness answered; `asked`: when its facts were asked for, if it is they that came. */
function linkOk(asked) {
  const back = misses > 0 || link !== "ok";
  misses = 0;
  if (link !== "ok") setLink("ok");
  if (back) settingsBack(asked);
}

function quietEnd() {
  const h = S.quiet.hours || "";
  return h.includes("-") ? h.split("-")[1] : "";
}

const alertsOpen = (n) => (n === 1 ? "1 urgent alert open" : n + " urgent alerts open");
/** What to do about open alerts no item asks about yet, by their number. */
const alertsHow = (n) => (n === 1 ? "Answer it in Telegram, or under Needs you when it asks." : "Answer them in Telegram, or under Needs you when they ask.");
/** The helpers of every run, counted once: the card and the read-out say the same number. */
const helpersNow = () => {
  const n = S.runs.reduce((sum, r) => sum + (r.helpers || 0), 0);
  return n === 1 ? "1 helper" : n > 1 ? n + " helpers" : "";
};
// what the card's row of buttons showed last: a row that changes is held for a moment, as a row of answers is
let actionsShown = null;

/** The state the card shows. */
const stateShown = () => (link === "ok" ? stateNow() : "resting");

/** The portrait in the pose of that state (it has none of its own for a live session: harness is at work). */
function posed(st) {
  if (S.avatar) S.avatar.setState(st === "live" ? "working" : st);
}

function renderCard() {
  const st = stateShown();
  document.body.dataset.state = st;
  posed(st);
  put($("stateLabel"), link === "ok" ? labels[st] : link === "out" ? "Signed out" : "Not connected");
  putName($("whoShown"), S.who.name || "");
  // (a long name is cut short in the card: whole in its tip)
  $("whoShown").title = bidi.line(S.who.name, "name");
  $("whoShown").hidden = !S.who.name;
  let one = "";
  // (the names in the two lines that someone gave: each runs its own way)
  let names = [];
  let two = "";
  if (link !== "ok") {
    // the line in the top bar says what is wrong
  } else if (st === "urgent") {
    const n = S.items.filter((it) => it.urgent).length;
    one = n > 0 ? (n === 1 ? "1 urgent item" : n + " urgent items") : alertsOpen(S.alerts);
    two = n === 0 ? alertsHow(S.alerts) : S.alerts > 0 ? alertsOpen(S.alerts) : "";
  } else if (st === "speaking") {
    // the card says harness's facts only; the words are in the caption
    one = "Reading a reply aloud";
    const c = S.convs.find((x) => x.name === (S.speakingConv || S.conv));
    two = c ? "In " + c.title : "";
    names = c ? [c.title] : [];
  } else if (st === "needs") {
    one = S.items.length === 1 ? "1 open item" : S.items.length + " open items";
  } else if (st === "live") {
    // (as the floating window says it; the strip in the top bar has the rest, and Stop)
    names = [S.live.app];
    // the small portrait's one line has no room for the app's name: when it ends, whole
    one = avatarSize() === "small" ? "Until " + clock(S.live.until) : S.live.app + " until " + clock(S.live.until) + (S.live.paused ? ", paused" : "") + (S.live.dry ? ", dry run" : "");
  } else if (st === "working") {
    const r = S.runs[0];
    // (`said`: the title is the owner's own words; "Private message" and harness's own titles stand bare)
    const label = r.said ? "“" + r.label + "”" : r.label;
    // (the state above it says "Working"): how long this one has run, how many more there are, and the helpers of them all
    one = label;
    names = [r.label];
    two = [minutes(r.started), S.runs.length > 1 ? S.runs.length - 1 + " more running" : "", helpersNow()].filter(Boolean).join(" · ");
  } else if (st === "quiet") {
    // (the state above it says "Quiet hours")
    one = quietEnd() ? "Until " + quietEnd() : "";
  } else {
    one = "Nothing needs you.";
    two = S.data && S.data.next ? "Next: " + S.data.next : "";
  }
  put($("line1"), one, names);
  $("line1").classList.toggle("rtl", names.some((n) => one.includes(n) && bidi.side(n) === "rtl"));
  $("line1").title = bidi.line(one, "label", names);
  $("line1").hidden = !one;
  put($("line2"), two, names);
  // Read out when the state or this line changes; not the minutes under it, nor the words of the buttons.
  // (a live session is read out by its strip: liveHeard)
  put($("cardSaid"), st === "live" ? "" : [$("stateLabel").textContent, one].filter(Boolean).join(". "));
  $("line2").hidden = !two;
  // off in the page as served: shown once there is something to say
  $("card").hidden = false;
  // the graphics may stop or come back while the desk is open
  avatarNote();
  // one button for the reading: it stops the reply being read, or plays the last one again
  put($("replayLabel"), S.speaking ? "Stop reading" : "Play the reply");
  $("replayBtn").classList.toggle("speaking-now", S.speaking);
  hide($("replayBtn"), !(S.settings.speak !== "off" && (S.speaking || S.lastSpoken)));
  hide($("stopBtn"), S.runs.length === 0);
  const work = S.convs.find((c) => c.subject === "work");
  hide($("workBtn"), !((st === "working" || (st === "live" && S.runs.length > 0)) && work));
  const actions = $("replayBtn").parentNode;
  actions.hidden = $("replayBtn").hidden && $("workBtn").hidden;
  // a button that came, went or changed its word: no press is taken on the row for a moment
  const shown = [$("replayBtn"), $("workBtn")].map((b) => (b.hidden ? "" : b.textContent.trim())).join("|");
  if (shown !== actionsShown) {
    if (actionsShown !== null) hold(actions, S.drawn);
    actionsShown = shown;
  }
  const ro = $("readouts");
  ro.textContent = "";
  // (while harness isn't answering, what runs isn't known)
  if (S.runs.length > 0 && link === "ok") ro.append(el("span", null, [S.runs.length + " running", helpersNow()].filter(Boolean).join(" · ")));
  if (S.data) ro.append(el("span", null, "Gweyn Harness " + S.data.version));
  fitStage();
}

/**
 * What gives way on the stage. The portrait stands clear of the card's
 * place, by the frame's size alone, so no word on the card moves it: beside
 * the card, as far to the right as its face needs; in a frame too narrow for
 * both, above it. A short frame has a smaller card, without its second line
 * ("beside", "stacked", "standing" and "short" in desk.css). "Add a portrait" is not shown where the card
 * has come up to it (a short window). The caption of a reply being read
 * gets the place where a line of it can be read and lies on nothing: in the
 * middle of the frame's foot, clear of the card and the size button; else
 * between the two; else over the card. There it has as many lines, three at
 * most, as stay under what is at the frame's top; where not one does, it is
 * not shown (the reply is the chat's newest message). The small avatar has
 * no caption: the chat beside it has the words.
 */
function fitStage() {
  const frame = $("card").parentNode;
  const f = frame.getBoundingClientRect();
  const large = avatarSize() === "large";
  const [w, h] = [frame.clientWidth, frame.clientHeight];
  const beside = large && w >= 380;
  // the photo's height, and half its face: a quarter of that (see frameView in avatar.js)
  const photo = Math.min(h, (w * 9) / 16);
  const half = photo / 4;
  // the card at its widest ends here, with room before the face
  const clear = 16 + Math.min(360, 0.62 * w) + 12;
  frame.style.setProperty("--aside", (beside ? Math.max(0, Math.min(clear + half, w - half - 8) - w / 2) : 0) + "px");
  frame.classList.toggle("beside", beside);
  frame.classList.toggle("standing", beside && photo < h - 1);
  frame.classList.toggle("stacked", large && !beside && photo < h - 1);
  frame.classList.toggle("short", large && h > 0 && h < 170);
  // (the reader's own spacing: the small avatar's line may take a second row, see .spaced)
  $("card").classList.toggle("spaced", getComputedStyle($("line1")).letterSpacing !== "normal");
  // a card taller than its frame: its line on one row (whole in its tip), then as in a short frame, so that the state over it is never cut
  const over = () => large && !$("card").hidden && $("card").getBoundingClientRect().top < f.top + 2;
  $("card").classList.remove("cut");
  if (over()) $("card").classList.add("cut");
  if (over()) frame.classList.add("short");
  const card = $("card").hidden ? null : $("card").getBoundingClientRect();
  const near = (a, b, by) => a.left < b.right + by && a.right > b.left - by && a.top < b.bottom + by && a.bottom > b.top - by;
  const add = $("addPortraitBtn");
  // the outline steps aside for the card as a portrait does: its head (0.16 of its height to each side) beside the card,
  // its shoulders (0.41) within the frame; what is over it goes with it, and under the readouts where it would touch them
  const stage = $("emptyStage");
  const bust = stage.querySelector(".bust");
  const set = (name, px) => stage.style.setProperty(name, px + "px");
  const high = () => bust.getBoundingClientRect().height;
  const step = (half = 0.16 * high()) => set("--by", beside ? Math.max(0, clear + half - w / 2) : 0);
  set("--tall", beside ? Math.max(0, (w - 8 - clear) / 0.57) : h);
  set("--from", 28);
  step();
  const told = $("readouts").getBoundingClientRect();
  if (large && !add.hidden && told.height > 0 && near(add.getBoundingClientRect(), told, 8)) {
    set("--from", told.bottom - f.top + 12);
    step();
  }
  // (the button is the wider of the two: a little further where only that touches the card, and the frame has the room)
  const touches = () => large && !!card && !add.hidden && near(add.getBoundingClientRect(), card, 8);
  if (beside && touches()) {
    const half = add.offsetWidth / 2;
    if (clear + half + Math.max(half, 0.41 * high()) <= w - 8) step(half);
  }
  // (not drawn where it would be tiny, or its face behind the card)
  const head = bust.querySelector("ellipse").getBoundingClientRect();
  stage.classList.toggle("bare", large && (head.height < 40 || (!!card && near(head, card, 0) && card.top < head.bottom - head.height / 4)));
  const tight = touches();
  if (tight && document.activeElement === add) goTo($("msg"));
  stage.classList.toggle("tight", tight);
  const cap = $("caption");
  if (!$("captionText").textContent || !large || f.width === 0) {
    cap.hidden = true;
    return;
  }
  cap.hidden = false;
  cap.classList.remove("l1", "l2");
  // a line that can be read: sixteen of its letters' heights wide, about thirty letters
  const least = 16 * parseFloat(getComputedStyle(cap).fontSize);
  const afterCard = card ? card.right - f.left + 24 : 16;
  const beforeBtn = f.right - $("stageBtn").getBoundingClientRect().left + 14;
  const side = Math.max(afterCard, beforeBtn);
  let place;
  if (f.width - 2 * side >= least) place = [side, side, 16];
  else if (f.width - afterCard - beforeBtn >= least) place = [afterCard, beforeBtn, 16];
  else if (f.width - 32 >= least) place = [16, 16, (card ? f.bottom - card.top : 6) + 10];
  else {
    cap.hidden = true;
    return;
  }
  cap.style.setProperty("--cap-l", place[0] + "px");
  cap.style.setProperty("--cap-r", place[1] + "px");
  cap.style.setProperty("--cap-b", place[2] + "px");
  const above = [add, $("readouts"), $("avatarNote")].filter((e) => e.getClientRects().length > 0 && !(e === add && tight));
  for (const lines of ["", "l2", "l1"]) {
    if (lines) cap.classList.add(lines);
    const c = cap.getBoundingClientRect();
    if (c.top >= f.top + 8 && !above.some((e) => near(e.getBoundingClientRect(), c, 8))) return;
    cap.classList.remove("l1", "l2");
  }
  cap.hidden = true;
}


// A live session on a desktop (/live): the app, until when, paused or not,
// the last action in the server's words, and Stop. It goes when its time
// is over here too, whatever the server last said.
let liveTimer = 0;
// what came of a press on its Stop that didn't reach harness
let liveSaid = "";
// which session that was about, how it stood ("paused", "dry run") and when Stop was pressed
let liveWas = null;
const liveOf = (l) => [l.conv, l.desk, l.app, l.until].join("\n");
const liveHow = (l) => [l.paused ? "paused" : "", l.dry ? "dry run" : ""].filter(Boolean).join(" · ");
/** A refusal goes with its session, and when that changes state: then not before there was time to read it. */
function liveStale(l) {
  if (liveOf(l) !== liveWas.of) return true;
  liveWas.over = liveWas.over || liveHow(l) !== liveWas.how;
  return liveWas.over && performance.now() >= liveWas.at + 4000;
}
// the talk key: asked of the app, and held down now (see deskTalk)
let talkAsked = "";
let talkHeld = false;
const inMacApp = () => !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness);
function renderLive() {
  const l = S.live;
  clearTimeout(liveTimer);
  const on = liveOn();
  talkKey();
  if (!on || (liveSaid && liveStale(l))) liveSaid = "";
  if (on) {
    // harness's clock, as the messages' times are; the keys by their names
    const until = "until " + clock(l.until);
    const how = liveHow(l);
    putName($("liveApp"), l.app);
    // (a narrow window has no room for the desktop: it is in the tip and in what is read out)
    put($("liveDesk"), " on " + l.desk, [l.desk]);
    put($("liveUntil"), until);
    put($("liveDot"), how && " · ");
    put($("liveHow"), how);
    $("liveHow").parentNode.hidden = !how;
    const keys = (S.settings.hold_to_talk || "control+option+space").split("+").map(capital).join("+");
    const talk = inMacApp() && S.settings.voice ? "Hold " + keys + " to talk." : "";
    const last = liveSaid || (l.paused ? "Typing and clicks wait while you use the keyboard or mouse. Your next message lets them go on." : l.last ? "Last: " + l.last : talk);
    // (what came of a press on Stop is put there once its room is known)
    if (!liveSaid) put($("liveLast"), last);
    // (a line each, cut short when long: whole in the tip)
    $("liveWords").title = bidi.line("Live session: " + [l.app + " on " + l.desk, until, how].filter(Boolean).join(" · ") + "\n" + last, "label", [l.app, l.desk]);
    $("liveLast").classList.toggle("bad", !!liveSaid);
  }
  // It stands in the top bar's free middle, and the bar is as tall with it
  // as without: it comes and goes by itself, covers nothing and moves nothing.
  const top = document.querySelector(".top");
  // Read out: that it began, waits, is over, and a Stop that was refused; not every action.
  put($("liveHeard"), liveSaid || (on ? "Live session: " + l.app + " on " + l.desk + (l.paused ? " · paused" : "") : $("liveHeard").textContent ? "The live session ended." : ""));
  top.classList.toggle("live-on", on);
  top.classList.toggle("refused", !!liveSaid);
  hide($("liveStrip"), !on);
  renderUpdated();
  if (on) fitLive(top, l);
  if (liveSaid) barSays($("liveLast"), liveSaid);
  else $("liveLast").says = null;
  if (on) liveTimer = setTimeout(() => { renderLive(); renderCard(); }, Math.min(l.until * 1000 - Date.now() + 500, liveSaid && liveWas.over ? Math.max(0, liveWas.at + 4000 - performance.now()) : 60000));
}
/** What makes room for the app's name, in this order, until it is whole: the
    first words, the desktop, the mark, and then the bar's one line (what a
    narrow window has too). Measured as if the session were paused: whether it
    is moves nothing. */
const LIVE_GIVES = ["no-lead", "no-desk", "no-mark", "rows"];
function fitLive(top, l) {
  // (harness not answering: what the session is on isn't shown)
  if (top.classList.contains("lost")) return;
  top.classList.remove(...LIVE_GIVES);
  const slim = matchMedia("(max-width: 640px)").matches;
  top.classList.toggle("slim", slim);
  if (slim) return;
  const how = $("liveHow"), dot = $("liveDot"), is = how.textContent;
  how.textContent = liveHow({ ...l, paused: true });
  dot.textContent = " · ";
  how.parentNode.hidden = false;
  const name = $("liveApp"), words = document.createRange();
  words.selectNodeContents(name);
  for (const give of LIVE_GIVES) {
    if (words.getBoundingClientRect().width <= name.getBoundingClientRect().width + 0.1) break;
    top.classList.add(give);
  }
  how.textContent = is;
  dot.textContent = is && " · ";
  how.parentNode.hidden = !is;
}

// a press on the Deep research switch, its answer not back yet
let deepPending = false;

function renderHeader() {
  renderLive();
  const c = S.convs.find((x) => x.name === S.conv);
  // (nothing until the conversations are known: no name that may be another's)
  const title = c ? c.title : S.convs.length ? S.conv : "";
  // the conversation by its title, in the chat's heading as in Conversations (a long one is cut short: whole in its tip)
  putName($("chatTitle"), title);
  $("chatTitle").title = bidi.line(title, "name");
  newWords();
  // deep research here: harness's own setting for this conversation
  if (!deepPending) $("deepBtn").setAttribute("aria-checked", String(!!(c && c.deep)));
  // when quiet hours start; while they run the card says when they end
  const q = $("quietFact");
  q.textContent = S.quiet.hours ? "Quiet from " + S.quiet.hours.split("-")[0] : "";
  q.hidden = !S.quiet.hours || S.quiet.now;
  const sp = $("speakFact");
  sp.hidden = S.settings.speak === "off";
  sp.textContent = S.muted ? "Reading aloud muted" : "Reading aloud on";
  sp.classList.toggle("fact-on", !S.muted);
  // Mute is there while replies are read aloud; its name stays, pressed says whether it is on
  hide($("muteBtn"), S.settings.speak === "off");
  $("muteBtn").setAttribute("aria-pressed", String(S.muted));
  hide($("micBtn"), !S.settings.voice);
  // (in a narrow window the buttons go under the field then: desk.css)
  $("compose").classList.toggle("voiced", !!S.settings.voice);
  // the floating window: the Windows desk app's (its web view is WebView2)
  $("floatBtn").hidden = !canFloat;
  $("floatBtn").setAttribute("aria-pressed", String(!!S.settings.float));
  msgPlaceholder();
  // where a recording goes, in sight while the microphone is offered
  const vp = S.settings.voice_provider || "";
  const vh = S.settings.voice_host || "";
  $("micWhere").textContent = S.settings.voice ? "Recordings are sent to " + (vp ? providerName(vp) : "the transcription provider") + (vh ? " (" + vh + ")" : "") + " to be transcribed." : "";
  $("micWhere").hidden = !S.settings.voice;
}

// ---- items: Needs you and the chat's buttons ----

// The lists are changed in place (sync): an item's box stays the same node
// while the item does, so what is typed in it and the focus stay. A row of
// answers that appears or moves is held still for a moment (settled).

/** The row of its list (an item's box under Needs you, a message in the chat) that `box` is, or is in. */
const rowOf = (box) => box.closest("[data-key]") || box;

/**
 * What came of an answer, in its box: the line under the row of answers,
 * whose room is always there, so its words move nothing (the same form as
 * in the bar and the floating window); a sentence of more than one line is
 * a change like any other (settled). A refusal is in the error colour. No
 * text empties the line.
 */
function say(box, text, bad) {
  const p = saidOf(box);
  if (!p) return;
  settled(() => put(p, text || ""));
  p.classList.toggle("bad", !!text && !!bad);
  if ([UNREACHED, UNPRESSED, AWAY].includes(text)) awayNote(() => { if (p.textContent === text) say(box, ""); });
}
const UNREACHED = "The answer didn't reach harness.";
const UNPRESSED = "The press didn't reach harness.";

/** The line of a box that has answers (see say): there from the start, empty. */
const saidOf = (box) => [...box.children].find((x) => x.classList.contains("said"));
function saidLine() {
  const p = el("p", "said");
  p.setAttribute("role", "status");
  return p;
}

/**
 * A box's answers off while one is on its way, `pressed` staying lit, or on
 * again. Off by aria-disabled, not the attribute: the focus stays on the
 * button that was pressed.
 */
function still(box, off, pressed) {
  box.classList.toggle("sent", off);
  for (const b of box.querySelectorAll(".choices button")) b.classList.toggle("pressed", off && b === pressed);
  for (const i of box.querySelectorAll(".choices input")) i.readOnly = off;
  offs(box);
  if (!off) worded(box);
}

/**
 * Which answers of `box` (an item's, or a message with buttons) are off:
 * every one, once one is on its way and while harness isn't answering; all
 * but the field's own, while it holds text; those that allow something, until
 * what they allow has been read (itemTexts), which they say.
 */
function offs(box) {
  const all = link !== "ok" || box.classList.contains("sent");
  const words = box.classList.contains("worded");
  for (const b of box.querySelectorAll(".choices > button, .choices > .answer > button")) {
    const unseen = box.classList.contains("waits") && b.classList.contains("allows");
    if (all || unseen || (words && !b.closest(".answer"))) b.setAttribute("aria-disabled", "true");
    else b.removeAttribute("aria-disabled");
    if (unseen) b.title = "Its text isn't in view";
    else b.removeAttribute("title");
  }
}

const UNSEEN = "Its text isn't in view.";
const UNSIGHTED = "The answer wasn't in view.";
const MOVED = "The answers moved. Press again.";
// (the two that go with the next read, or with "Show all")
const TOLD = [UNSEEN, MOVED];
// The key an input method takes to finish or drop a word is no Enter and no
// Escape of ours. WebKit before April 2026 sends it after the word, with
// isComposing already false: its keyCode, 229, still says it.
const composing = (e) => e.isComposing || e.keyCode === 229;

// The answers that allow nothing, by the key harness gives them: they stay
// on whatever has been read. Any other one, also one this page doesn't know,
// allows something.
const REFUSING = ["deny", "drop", "later", "no", "never", "dismiss", "skip", "cancel", "stop"];

const WORDED = "Send your words, or clear the field to use the other answers.";
/**
 * While the field of a box holds text, its own button is the lit answer and the
 * others are off (aria-disabled): a press on one says why, in the box's
 * line, and answers nothing (see answer). The words belong to the item: the
 * other list's drawing of it has the others off too. Emptied again, all are
 * as before, the rows held as new ones are.
 */
function worded(box) {
  for (const x of [box, ...twins(box)]) {
    if (!x.querySelector(".answer input") || x.classList.contains("sent")) continue;
    const [was, on] = [x.classList.contains("worded"), hasWords(x)];
    x.classList.toggle("typed", typed(x));
    x.classList.toggle("worded", on);
    offs(x);
    if (on) continue;
    if (was) hold(x.querySelector(".choices"), S.drawn);
    // (the sentence goes with what it was said of)
    const line = saidOf(x);
    if (line && line.textContent === WORDED) say(x, "");
  }
}

/** Whether words were typed for the item of `box`, in it or in its other drawing. */
const hasWords = (box) => [box, ...twins(box).filter((x) => sameItem(x.it, box.it))].some(typed);

/** The other drawings of the item `box` shows (Needs you and the chat each have one). */
const twins = (box) => [...document.querySelectorAll('.item[data-item="' + box.dataset.item + '"]:not(.gone)')].filter((x) => x !== box);

/**
 * The box's row let go and the lists drawn again: an answered item's box
 * goes. Had it the focus, the focus goes to the box of the open item that
 * took its place (never to one of its answers: a key already on its way
 * presses nothing), to a closed one only when no other is there, to the
 * "Needs you" heading when none is left, or, from the chat, to the message
 * field. The item comes into view with it, but not when the pointer that
 * answered has gone on, or the owner has scrolled on since: then nothing
 * moves under them (goTo).
 */
function letGo(box) {
  const row = rowOf(box);
  const list = row.parentNode;
  const had = row.contains(document.activeElement);
  // (a box that has closed meanwhile has another key, and is the same item)
  const boxes = () => (list ? [...list.children].filter((x) => x.it) : []);
  const above = boxes().slice(0, Math.max(0, boxes().indexOf(row))).map((x) => keyOf(x.it));
  // An item harness still has is drawn anew, here and in the other list: its
  // answers are a new row, held as every new row is (settled).
  for (const r of [row, ...twins(box).map(rowOf).filter((x) => !x.dataset.hold)]) r.dataset.sig = "";
  delete row.dataset.hold;
  // (the focus is on what was pressed: it must not be carried over to an answer of the box made anew)
  if (had) document.activeElement.blur();
  const on = goneOn(box.it);
  renderNeeds();
  const read = readKept && readKept.read ? readKept.box : null;
  renderChat();
  if (!had) return;
  let next = null;
  if (list === $("needs")) {
    const all = boxes();
    const same = row.isConnected ? row : all.find((x) => x.dataset.key === row.dataset.key);
    // (closed boxes above it may have gone with it)
    const at = all.filter((x) => above.includes(keyOf(x.it))).length;
    const near = [...all.slice(at), ...all.slice(0, at).reverse()];
    next = same || near.find((x) => !x.matches(".gone")) || near[0];
  }
  if (next) next.tabIndex = -1;
  // (the one being read stays where it is)
  if (next && next === read) next.focus({ preventScroll: true });
  else goTo(next || (list === $("needs") ? $("needsH") : $("msg")), !!next, on);
  aside = next && on ? keyOf(next.it) : "";
}

/**
 * The item is closed (answered elsewhere, or no longer there): its box stays
 * until it is put away. Where its answers were, and as tall as they were,
 * what harness said; where the line under them was, "Dismiss": nothing
 * under the box moves. With words in its field the answers stay, off, and
 * the line under them says it: the words are there to select.
 */
function gone(box, text) {
  const row = [...box.children].find((x) => x.classList.contains("choices"));
  const line = saidOf(box);
  if (!row || !line) return;
  const had = box.contains(document.activeElement);
  box.classList.add("gone");
  const away = dismissBtn(box);
  if (typed(box)) {
    say(box, text, true);
    line.append(away);
    if (had) goTo(away);
    return;
  }
  const closed = el("div", "ended");
  closed.style.minHeight = row.offsetHeight + "px";
  const words = el("p", "said bad", text);
  words.setAttribute("role", "status");
  closed.append(words);
  row.replaceWith(closed);
  line.replaceWith(away);
  if (had) goTo(away);
}

/** Whether `a` and `b` are one item: a number may come again after harness started again, for something else. */
const sameItem = (a, b) => ["id", "created", "title", "body", "draft", "text", "choices", "conversation"].every((k) => JSON.stringify(a[k]) === JSON.stringify(b[k]));

/** Whether there are words in the field of `box`. */
function typed(box) {
  const input = box.querySelector(".answer input");
  return !!input && !!input.value.trim();
}

/** "Dismiss" of a closed box. It takes no press in its first half second: a key held down on the answer must not put the line away unread. */
function dismissBtn(box) {
  const away = el("button", "link away", "Dismiss");
  away.type = "button";
  hold(away);
  away.addEventListener("click", () => {
    if (tooSoon(away.settledAt)) return;
    letGo(box);
  });
  return away;
}

// The answers given here, by item (its number and when it was made): when
// harness took one (`at`; Infinity: it is on its way) and what the item's
// boxes say of it. While one is on its way every box of the item has its
// answers off, one that is drawn meanwhile too: there are never two. One that
// was taken stays so ("Answered: …", its answers off) until a read of
// harness's facts that started after the answer: by that one the item is
// gone, or it is open after all. A read that fails, or that was already on
// its way, says nothing of the answer.
const answered = new Map();
const keyOf = (it) => it.id + " " + it.created;
const wasTaken = (it) => answered.has(keyOf(it)) && answered.get(keyOf(it)).at < Infinity;

/** The boxes `it` stands in, one that another item has under its number not among them. */
const copies = (it) => [...document.querySelectorAll('.item[data-item="' + it.id + '"]:not(.gone)')].filter((x) => keyOf(x.it) === keyOf(it));

/** The box says its item was answered, with nothing in it to press. */
function tookIt(box, said) {
  still(box, true, box.querySelector(".choices button.pressed"));
  say(box, said);
}

/** harness's facts, asked for at `asked`, are in: the boxes of the answers they know of go (the line has a moment to be read first). */
function answersOver(asked) {
  for (const [key, a] of answered) {
    if (asked <= a.at || performance.now() < a.at + 1600) continue;
    answered.delete(key);
    // (one that is closed with words in it waits for its "Dismiss")
    const box = [a.box, ...copies(a.box.it)].find((x) => !x.classList.contains("gone"));
    if (box) letGo(box);
  }
}

/**
 * The words in the field of `box` were sent, as the answer to a question for
 * a secret: from then on they don't stand in clear. `ms`: nobody said what
 * came of them, harness's facts do, asked for that much later (withheldOver).
 */
function withhold(box, ms) {
  const i = box.it.secret && box.querySelector(".answer input");
  if (!i) return;
  i.classList.add("withheld");
  if (!ms) return;
  i.known = performance.now() + ms;
  setTimeout(() => link === "ok" && loadState(), ms + 10);
}
/** Nothing came of them, or they are in another field now: this one shows what is in it. */
function inClear(box) {
  const i = box.querySelector(".answer input.withheld");
  if (i) i.classList.remove("withheld");
}
/** The question for a secret is closed: what was typed for it is kept in none of its boxes, sent or not. */
function forget(it) {
  if (!it.secret) return;
  for (const box of copies(it)) {
    const i = box.querySelector(".answer input");
    if (!i) continue;
    i.value = "";
    inClear(box);
    worded(box);
  }
}
/** harness's facts, asked for at `asked`, are in: what is still open wasn't answered. */
function withheldOver(asked) {
  for (const i of document.querySelectorAll(".item:not(.sent):not(.gone) .answer input.withheld")) if (asked >= i.known) i.classList.remove("withheld");
  for (const w of leftOnWay.filter((x) => asked >= x.known)) {
    leftOnWay.splice(leftOnWay.indexOf(w), 1);
    for (const box of copies(w.it)) if (!box.classList.contains("sent")) say(box, UNREACHED, true);
  }
}
// the answers to questions for a secret that were on their way when the page
// was loaded anew: { it, known }. Their words were left nowhere (leaving):
// the box says what came of them once harness's facts asked for at `known` do
const leftOnWay = [];

/**
 * Closed, but not by a press on this box (answered in Telegram, in the
 * terminal, in the bar; or run out): a box with typed text or the focus in
 * it, or with the pointer on its answers, does not go by itself: another
 * item's answers would come under the hand without a word. It stays as it
 * is, its answers off, the text still there to select, and its line says
 * so, with "Dismiss"; one that only the pointer held (.hovered) goes when
 * that has left it (pointerLeft). One that lies between two the owner is on
 * (.between) stays as well, until he is on neither side of it: gone, it
 * would move the one or the other. Every other one goes with its item.
 * `stays`: whether the box is still in its list.
 */
function keepUsed(list, stays) {
  // (the chat hears that an item closed from its message, before harness's list says how)
  for (const box of list.querySelectorAll(".item.gone")) {
    const p = saidOf(box);
    if (p && p.firstChild.data === "It is closed.") p.firstChild.data = closedSaid(box.it, box.unsure ? "It is closed." : "");
  }
  for (const box of list.querySelectorAll(".item.between")) {
    if (stands(box)) continue;
    rowOf(box).dataset.sig = "";
    delete rowOf(box).dataset.hold;
  }
  // (harness's facts came before its reply: the words stay until that says which were taken)
  for (const box of list.querySelectorAll(".item.sent:not(.gone)")) {
    if (stays(box)) continue;
    forget(box.it);
    if (typed(box) && answered.has(keyOf(box.it)) && !wasTaken(box.it)) rowOf(box).dataset.hold = "1";
  }
  for (const box of list.querySelectorAll(".item:not(.gone):not(.sent)")) {
    if (stays(box)) continue;
    forget(box.it);
    const had = box.contains(document.activeElement);
    const used = had || typed(box);
    const between = !used && sides(box).every(Boolean);
    if (!between && !inUse(box)) continue;
    const line = saidOf(box);
    // (the chat's copy that only points to Needs you has nothing to keep: the focus goes to the message field)
    if (!line || !line.getClientRects().length) {
      if (had) goTo($("msg"));
      continue;
    }
    rowOf(box).dataset.hold = "1";
    box.classList.toggle("hovered", !used && !between);
    box.classList.toggle("between", between);
    // (an answer from here that got no reply may have been the one)
    closeBox(box, closedSaid(box.it, box.unsure ? "It is closed." : ""));
  }
}

/** Whether the owner is on `box`: words are in its field, the focus is in it, or the pointer is on its answers (on a closed one: anywhere). One that is let go doesn't count. */
function inUse(box) {
  const shut = box.matches(".sent, .gone");
  if (shut && !rowOf(box).dataset.hold) return false;
  const row = shut ? box : box.querySelector(".choices");
  return box.contains(document.activeElement) || typed(box) || (!!row && under(row));
}

/** Whether the owner is on a box above `box` in its list, and whether on one below it. */
function sides(box) {
  const all = [...rowOf(box).parentNode.querySelectorAll(".item")];
  const at = all.indexOf(box);
  return [all.slice(0, at).some(inUse), all.slice(at + 1).some(inUse)];
}

/** Whether a closed box that is .hovered or .between stays where it is. */
const stands = (box) => under(box) || box.contains(document.activeElement) || (box.classList.contains("between") && sides(box).some(Boolean));

/** A closed box that only the pointer held goes once that has left it, unless the focus has come into it since; one between two others with what held it there. What comes after it is held as every new row is. */
function pointerLeft() {
  for (const box of document.querySelectorAll(".item.hovered, .item.between")) {
    // (all that waited go in the drawing of the first)
    if (box.isConnected && !stands(box)) letGo(box);
  }
}
document.addEventListener("focusout", () => setTimeout(pointerLeft));

/** How the item `it` closed, as harness says it among those closed last; of one it doesn't name, only that it is closed. `own`: what is said of one that was answered, when that may have been here. */
function closedSaid(it, own) {
  const c = S.closed.find((x) => x.id === it.id && x.created === it.created);
  return !c ? "It is closed." : (c.said === "Answered elsewhere." && own) || c.said;
}

/** The answers of `box` go off, the text in its field staying; its line says why, with "Dismiss". */
function closeBox(box, said) {
  const had = document.activeElement && document.activeElement.matches(".review");
  still(box, true);
  box.classList.add("gone");
  say(box, said);
  saidOf(box).append(dismissBtn(box));
  // (a closed item has no review: its link goes)
  if (had && box.contains(document.activeElement)) goTo(box.querySelector(".away"));
}

/**
 * Sends an answer to the item `it`. The pressed button stays lit and the
 * rest of the row goes off at once; an answer that takes a while says
 * "Sending…". The box then says what came of it, in its line: "Answered:
 * LABEL." when harness took it, until its facts say so too (answersOver)
 * and the box goes; harness's
 * own sentence when it didn't, the answers on again, until the item is
 * answered again; and when the item is closed, until it is dismissed.
 */
async function answer(box, it, key, text, pressed) {
  if (link !== "ok" || box.classList.contains("sent") || answered.has(keyOf(it)) || unsettled(pressed)) return;
  // the field holds text: only its own button answers
  if (key && hasWords(box)) return say(box, WORDED);
  // nothing is allowed unread, nor by an answer that is out of sight, or was when the press began: that is brought into view instead
  if (pressed.classList.contains("allows")) {
    const here = inSight(box, pressed) && !presses.some((x) => x.hid);
    box.far = !here;
    if (!here || !isRead(box)) say(box, isRead(box) ? UNSIGHTED : UNSEEN);
    if (!here) {
      // (the sentence lies over the list's foot: the answer comes above it)
      itemTexts();
      heldRows(() => pressed.scrollIntoView({ block: "nearest" }), true);
      hold(pressed.closest(".choices"), true);
      // (the text's last line can come into view with it: gate says then what stays true)
      itemTexts();
    }
    if (!here || !isRead(box)) return;
  }
  // (each box of the item that stands says it: one of them may be made anew, or go, while the answer is on its way)
  const sent = { at: Infinity, box, said: "" };
  const all = (text, bad) => copies(it).forEach((x) => say(x, text, bad));
  answered.set(keyOf(it), sent);
  sayDenies();
  for (const x of copies(it)) {
    still(x, true, pressed);
    // (what is typed in the other one may be the same)
    if (text && typed(x)) withhold(x);
  }
  all("");
  rowOf(box).dataset.hold = "1";
  // a slow answer says it is on its way
  const slow = setTimeout(() => {
    sent.said = "Sending…";
    all(sent.said);
  }, 300);
  let d = null;
  let why = UNREACHED;
  let unsure = false;
  try {
    d = await post("answer", { id: it.id, created: it.created, key, text });
  } catch (e) {
    // (only harness's own words say that nothing came of it)
    unsure = !(e instanceof SignedOut) && !e.own;
    if (e instanceof SignedOut) why = refusal(e, "Not answered. ");
    else if (e instanceof NoAnswer) {
      // (harness had begun to say what came of it: it did get there)
      if (e instanceof BrokeOff) why = AWAY;
    }
    // harness answered, with an error: its own sentence
    else why = "Not answered: " + ended(e.message);
  }
  clearTimeout(slow);
  // the box that was pressed went with its conversation: what came of it stays in the one under Needs you
  if (!box.isConnected) sent.box = box = copies(it).pop() || box;
  const row = rowOf(box);
  if (d && d.took === "taken") {
    // harness's words where it has any; else which answer it was. Its box stays, its answers off, while the line is read
    const label = pressed.textContent.trim();
    sent.said = d.said || (key ? "Answered: " + ended(label) : "Answered.");
    sent.at = performance.now();
    forget(it);
    for (const x of copies(it)) {
      const other = typed(x) && x.querySelector(".answer input").value.trim() !== (text || "").trim();
      // (words that aren't the ones sent stay, closed, until they are put away)
      if (other) closeBox(x, sent.said);
      else tookIt(x, sent.said);
      if (other || x === box) rowOf(x).dataset.hold = "1";
      else delete rowOf(x).dataset.hold;
    }
    // (while the link is lost poll asks anew by itself)
    const ask = async () => {
      if (answered.get(keyOf(it)) === sent && (link !== "ok" || !(await loadState()))) setTimeout(ask, 2000);
    };
    setTimeout(ask, 1650);
    return;
  }
  answered.delete(keyOf(it));
  sayDenies();
  if (d && (d.took === "closed" || d.took === "unknown")) {
    forget(it);
    row.dataset.hold = "1";
    gone(box, d.said || "It is closed.");
  } else {
    // still open: the answers are on again, the focus where it was
    all(d ? d.said || "It is still open." : why, true);
  }
  for (const x of copies(it)) {
    delete rowOf(x).dataset.hold;
    x.unsure = unsure;
    still(x, false);
    if (!unsure) inClear(x);
    else if (x.querySelector(".answer input.withheld")) withhold(x, 2000);
  }
  // (unless harness has closed it meanwhile: its number may be another
  // item's by now, which these answers must not reach)
  if (!S.items.some((x) => sameItem(x, it))) {
    renderNeeds();
    renderChat();
  }
  soon();
}

/**
 * An item's text (`draft`: the words that would be sent, ruled at the left).
 * An open item's is always there whole. `shut`, the key of a closed one's:
 * past twelve lines it scrolls, its foot fades while more is below (fade),
 * and "Show all" shows the whole of it in its place; one that is open stays
 * open when its box is drawn again.
 */
function itemText(text, draft, shut, under) {
  const d = bidi.text(paths(spell(el("div", draft ? "body draft" : "body"), text), true), under);
  if (!shut) return [d];
  d.classList.add("folds");
  d.addEventListener("scroll", () => fade(d));
  const more = el("button", "link more");
  more.type = "button";
  d.classList.toggle("whole", shownWhole.has(shut));
  more.addEventListener("click", () => {
    const whole = !shownWhole.has(shut);
    if (whole) shownWhole.add(shut);
    else shownWhole.delete(shut);
    const flip = () => {
      d.classList.toggle("whole", whole);
      fade(d);
    };
    const change = () => {
      if (whole) return flip();
      // shut by the owner's own press: its button stays where it is as far as
      // a scroll can do that (the side panel isn't set off for it), and the
      // item's top is brought into view where it isn't
      steady(flip);
      if (sideOff) sideSet(0);
      more.scrollIntoView({ block: "nearest" });
      d.closest(".item").firstElementChild.scrollIntoView({ block: "nearest" });
    };
    // the answers under it moved: no press is taken on them for a moment
    heldRows(change, true);
  });
  return [d, more];
}

function fade(d) {
  const whole = d.classList.contains("whole");
  const over = !whole && d.scrollHeight - d.clientHeight > 1;
  const more = d.nextElementSibling;
  more.hidden = !over && !whole;
  put(more, whole ? "Show less" : "Show all");
  more.setAttribute("aria-expanded", String(whole));
  // (it scrolls only where it is too long: a box that doesn't is no stop for the keyboard)
  d.classList.toggle("scrolls", over);
  d.classList.toggle("more", over && d.scrollHeight - d.scrollTop - d.clientHeight > 1);
  // the keyboard can scroll it, where it scrolls
  if (over) d.tabIndex = 0;
  else d.removeAttribute("tabindex");
}

/** What started an item's run, in words: "you", "the schedule “month-end”". */
function starter(by) {
  if (by === "owner") return "you";
  const colon = by.indexOf(":");
  return colon < 0 ? by : "the " + by.slice(0, colon) + " “" + by.slice(colon + 1).split("/")[0] + "”";
}

/**
 * An item's title and the text under it, no word twice. A body starts with
 * its title's own line. Harness cuts a title at 200 bytes: where the line
 * goes on, the title ends at its last whole word (at harness's cut when there
 * is no blank in its last 60 letters) with "…", and the text goes on from there.
 */
function titled(title, body) {
  if (!title || !body.startsWith(title)) return [title, body];
  const on = body.slice(title.length);
  if (!on || on[0] === "\n") return [title, on.replace(/^\n+/, "")];
  // (a shorter title is whole: the body only begins with the same words)
  if (new TextEncoder().encode(title).length < 197) return [title, body];
  const word = (title + on[0]).search(/\s+\S*$/);
  const at = word < title.length - 60 ? title.length : word;
  return [title.slice(0, at) + "…", "…" + body.slice(at)];
}

/** The item's box. `inChat`: the chat's copy, which points to Needs you where that is in the same column. `shut`: drawn closed. */
function itemBox(it, inChat, shut) {
  const box = el("div", "item " + (it.urgent ? "urgent" : "open"));
  box.it = it;
  box.dataset.item = String(it.id);
  // (one with no title is titled by its kind, as in the bar and the Inbox)
  const kind = capital(String(it.kind || "item"));
  const [title, body] = titled(it.title, it.body || "");
  const head = bidi.text(paths(spell(el("div", "title"), title || kind)), bidi.call(title));
  // (its last line ends on the left then: "Show all" stands there, desk.css)
  if (bidi.side(head.textContent) === "rtl") head.dir = "rtl";
  box.append(head);
  box.append(titleFoot(box));
  if (body) box.append(...itemText(body, false, shut && "text " + it.id, bidi.call(title, body)));
  if (it.draft) box.append(...itemText(it.draft, true, shut && "draft " + it.id));
  // an app's save: its review page (a link, no answer; only an open item has one)
  if (/^[0-9a-f]{16}$/.test(it.review)) {
    const every = el("a", "link review", "Review every file");
    every.href = "/desk/apps/review/" + it.review;
    box.append(every);
  }
  // the conversation by its title, as everywhere
  const conv = S.convs.find((c) => c.name === it.conversation);
  const where = it.conversation && it.conversation !== "main" ? "in " + (conv ? conv.title : it.conversation) : "";
  // what it is, in one line, as the apps' list and the Inbox say it: "Urgent · Approval · started by you · in Work"
  const facts = [kind, it.by ? "started by " + starter(it.by) : "", where].filter(Boolean).join(" · ");
  const meta = el("div", "meta");
  if (it.urgent) meta.append(el("span", "urg", "Urgent"), facts ? " · " : "");
  meta.append(facts);
  meta.title = "Item " + it.id;
  if (meta.textContent) box.append(bidi.text(meta, "label", [where.slice(3)]));
  // an answer its channel did not take: which one, and whether it is tried again
  if (it.note) box.append(el("div", "undelivered", it.note));
  const row = el("div", "choices");
  (it.choices || []).forEach((c) => {
    const b = bidi.apart(spell(el("button", "cut-s" + (REFUSING.includes(c.key) ? "" : " allows")), c.label || ""));
    b.type = "button";
    b.addEventListener("click", () => answer(box, it, c.key, null, b));
    row.append(b);
  });
  if (it.text && it.text !== "none") {
    const wrap = el("div", "answer");
    const input = el("input");
    input.type = "text";
    input.dir = "auto";
    input.placeholder = it.text === "reason" ? "Deny, and say why" : it.text === "draft" ? "Your own version" : "Your answer";
    input.setAttribute("aria-label", input.placeholder);
    // (a password or a code: the browser keeps, corrects and capitalises none)
    if (it.secret) for (const [k, v] of Object.entries({ autocomplete: "off", spellcheck: "false", autocapitalize: "off" })) input.setAttribute(k, v);
    // (a reason goes with "Deny")
    const send = el("button", "cut-s" + (it.text === "reason" ? "" : " allows"), it.text === "answer" ? "Answer" : "Send");
    send.type = "button";
    send.addEventListener("click", () => {
      if (input.value.trim()) answer(box, it, "", input.value, send);
      else goTo(input);
    });
    // Enter sends, as in the message field
    input.addEventListener("keydown", (e) => {
      if (e.key === "Enter" && !composing(e)) send.click();
    });
    input.addEventListener("input", () => worded(box));
    wrap.append(input, send);
    row.append(wrap);
  }
  if (row.childNodes.length) box.append(row, saidLine());
  if (inChat && row.childNodes.length) {
    const to = el("button", "link to-needs", "Answer under Needs you");
    to.type = "button";
    to.addEventListener("click", () => {
      const at = $("needs").querySelector('[data-item="' + it.id + '"]');
      if (!at) return;
      // the list moves under the pointer, and the focus goes to the item's box,
      // never to one of its answers: a second press on its way answers nothing
      for (const r of $("needs").querySelectorAll(".choices")) hold(r, true);
      if (keyed || reducedMotion) passing(() => at.scrollIntoView({ block: "center" }));
      else glide(() => at.scrollIntoView({ block: "center", behavior: "smooth" }));
      at.tabIndex = -1;
      // (which box was meant shows while the focus is on it, from the mouse too)
      at.classList.add("aimed");
      at.addEventListener("blur", () => at.classList.remove("aimed"), { once: true });
      at.focus({ preventScroll: true });
    });
    box.append(to);
  }
  // answered already, as far as this page knows, or on its way
  const a = answered.get(keyOf(it));
  if (a) tookIt(box, a.said);
  else offs(box);
  return box;
}

// ---- an open item's text is read before what allows is taken ----

// An answer that allows something is taken only once each of the item's
// texts (title, body, draft) was in view with its first line and with its
// last, since the item came with these words. In view is what stood in the
// part of the window the owner can see, in a frame that was drawn (lookOver). What
// was, over every drawing, text by text: how far down from its first line,
// with none left out (`to`, 0 to 1), whether its last line (`end`), how far up
// from that (`up`), and whether "Show all" has been pressed for it (`asked`);
// and which way the text was moved past the eye since it was last looked at
// (`rose`, `sank`: passed). The parts are those of the text as it wrapped then
// (`size`: its width and height); wrapped otherwise, they are found again by
// its letters: how many lie before the first one not seen on the way down
// (`next`), and before the first one seen on the way up (`past`). Each list
// counts for itself (`other`: the one `box` isn't in): the first line seen in one and the
// last in the other is no text read. What was read in one is read in both.
const read = new Map();
function seenOf(box, other) {
  const key = JSON.stringify([$("log").contains(box) !== !!other, ...["id", "created", "kind", "title", "body", "draft"].map((k) => box.it[k])]);
  if (!read.has(key)) read.set(key, texts(box).map(() => ({ to: 0, end: false, up: 1, asked: false })));
  return read.get(key);
}
const texts = (box) => [...box.children].filter((x) => x.matches(".title, .body"));
const isRead = (box) => [false, true].some((other) => seenOf(box, other).every((m) => m.to && m.end));
const openItems = () => [...document.querySelectorAll("#needs .item:not(.gone), #log .item:not(.gone)")];

/** Zoomed into with two fingers: a box at its end then lets the view move (--ends in desk.css). */
function zoomed() {
  document.documentElement.classList.toggle("zoomed", visualViewport.scale > 1.01);
  holdPane();
}
if (globalThis.visualViewport) {
  visualViewport.addEventListener("resize", zoomed);
  zoomed();
}

/** The part of the window the owner can see: less than all of it while the page is zoomed into, or a keyboard lies over it. */
function pane() {
  const v = globalThis.visualViewport;
  return v ? { top: v.offsetTop, foot: v.offsetTop + v.height, left: v.offsetLeft, right: v.offsetLeft + v.width } : { top: 0, foot: innerHeight, left: 0, right: innerWidth };
}

/**
 * Where a box is read: `by`, what scrolls it (null: the page), which goes
 * from `at` to `rest` on screen (the fades at the foot, the lines over the
 * log's and the window's own end taken off); of that `top` to `foot` and
 * `left` to `right` can be seen (pane). `edge`: how far under `at` its title
 * is held (in a low window the page scrolls too, and `at` may be above it);
 * `pad`: the padding that `top` of desk.css is counted from. `low`: `foot`
 * for an answer, that is in view in the upper half of the fade too, which
 * covers less than half of what lies under it. No letter is read there.
 */
function viewOf(box) {
  const log = $("log").contains(box);
  const by = log ? $("log") : window.matchMedia("(max-width: 900px)").matches ? null : document.querySelector(".side");
  const v = pane();
  const r = by ? by.getBoundingClientRect() : { top: 0, left: 0, right: innerWidth };
  const fade = !by ? 0 : log ? 16 : 28;
  const over = (fades) => (!by ? innerHeight : Math.min(innerHeight, log ? r.top + logRoom() : Infinity, r.bottom - fades));
  const rest = over(fade);
  return {
    by, at: r.top, rest, low: Math.min(over(fade / 2), v.foot),
    top: Math.max(r.top, v.top), foot: Math.min(rest, v.foot), left: Math.max(r.left, v.left), right: Math.min(r.right, v.right),
    edge: (log ? 16 : 13) + Math.max(0, -r.top), pad: !by ? 0 : log ? 14 : 20,
  };
}

/** Between which edges on screen the text and the answers of `box` are in view: under its title (`under`; `covers`: some of the text is behind that) and the window's top (`top`), over what is said at its foot (`foot`; for the answers `low`). */
function clearOf(box) {
  const { by, at, top, foot, low, left, right } = viewOf(box);
  const said = saidOf(box);
  const [title, body] = texts(box).map((d) => d.getBoundingClientRect());
  const covers = !!body && body.top < title.bottom - 2;
  const from = Math.max(top, by === $("log") ? at + 16 : at);
  const line = said && said.textContent ? said.getBoundingClientRect().top : Infinity;
  return { top: from, under: Math.max(from, title.bottom + (covers ? 12 : 0)), foot: Math.min(foot, line), low: Math.min(low, line), left, right, covers };
}

// What is no letter: space, and the characters that show nothing. (Of an
// item's text harness sends most of those as their codes, which stand there
// to be read: see spell.)
const BLANK = /[\s\u0000-\u001f\u007f-\u009f\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180f\u200b-\u200f\u2028-\u202e\u2060-\u206f\u2800\u3164\ufe00-\ufe0f\ufeff\uffa0\ufff9-\ufffb\u{1bca0}-\u{1bca3}\u{1d173}-\u{1d17a}\u{e0000}-\u{e007f}\u{e0100}-\u{e01ef}]/u;

/** The first and the last letter in the text `d` (blank lines before and after its words are none of it), or nothing where it has none. */
function ends(d) {
  if (d.ends) return d.ends;
  const walk = document.createTreeWalker(d, NodeFilter.SHOW_TEXT);
  let first = null;
  let last = null;
  while (walk.nextNode()) {
    const t = walk.currentNode;
    let at = 0;
    for (const c of t.data) {
      if (!BLANK.test(c)) {
        last = [t, at, at + c.length];
        first = first || last;
      }
      at += c.length;
    }
  }
  return (d.ends = first ? [first, last].map(([t, from, to]) => {
    const g = document.createRange();
    g.setStart(t, from);
    g.setEnd(t, to);
    return g;
  }) : []);
}

/** Every letter of the text `d`, in order: which of its `nodes` (`n`) it stands in, and where in that (`at`). */
function lettersOf(d) {
  if (d.letters) return d.letters;
  const walk = document.createTreeWalker(d, NodeFilter.SHOW_TEXT);
  const all = { nodes: [], n: [], at: [] };
  while (walk.nextNode()) {
    let at = 0;
    for (const c of walk.currentNode.data) {
      if (!BLANK.test(c)) {
        all.n.push(all.nodes.length);
        all.at.push(at);
      }
      at += c.length;
    }
    all.nodes.push(walk.currentNode);
  }
  return (d.letters = all);
}
/** For the text `d` as it is wrapped now: from where to where the line of its letter `i` goes, in pixels from its top. */
function lineOf(d) {
  const { nodes, n, at } = lettersOf(d);
  const top = d.getBoundingClientRect().top;
  const line = parseFloat(getComputedStyle(d).lineHeight);
  const g = document.createRange();
  return (i) => {
    const t = nodes[n[i]];
    g.setStart(t, at[i]);
    g.setEnd(t, at[i] + String.fromCodePoint(t.data.codePointAt(at[i])).length);
    const q = g.getBoundingClientRect();
    const mid = (q.top + q.bottom) / 2 - top;
    return [mid - line / 2, mid + line / 2];
  };
}
/** Notes by its letters how far the text `d` was read (`m`): a line that wasn't in view whole wasn't. */
function noteLetters(m, d) {
  const count = lettersOf(d).at.length;
  const line = lineOf(d);
  const high = d.getBoundingClientRect().height;
  const first = (is) => {
    let lo = 0;
    for (let hi = count; lo < hi; ) {
      const i = (lo + hi) >> 1;
      if (is(line(i))) hi = i;
      else lo = i + 1;
    }
    return lo;
  };
  m.next = m.to ? first(([, till]) => till > m.to * high + 1.5) : 0;
  m.past = m.end ? first(([from]) => from >= m.up * high - 0.01) : count;
}
/** The text `d` is wrapped otherwise than when that was noted: the same letters are read, and a line of which one wasn't is still to be read. */
function wrapAnew(m, d) {
  const count = lettersOf(d).at.length;
  if (!count) return void Object.assign(m, { to: 0, end: false, up: 1 });
  const line = lineOf(d);
  const high = d.getBoundingClientRect().height;
  if (m.to) m.to = m.next >= count ? 1 : line(m.next)[0] > line(0)[0] + 1 ? line(m.next)[0] / high : 0;
  if (m.end) {
    const till = m.past ? line(m.past - 1)[1] : 0;
    if (till > line(count - 1)[0] + 1) [m.end, m.up] = [false, 1];
    else m.up = till / high;
  }
}

/** Where the first and the last line with words of the text `d` begin on screen; one with no words at all is its own line. */
function linesOf(d) {
  const r = d.getBoundingClientRect();
  const line = parseFloat(getComputedStyle(d).lineHeight);
  const [a, z] = ends(d).map((g) => {
    const q = g.getBoundingClientRect();
    return Math.min(Math.max(r.top, (q.top + q.bottom - line) / 2), r.bottom - line);
  });
  return a === undefined ? [r.top, r.bottom - line] : [a, z];
}

/** What lies on top at `x`, `y`. The part in view of a page that is zoomed into has scroll bars of its own, over its right and its lower edge: there it is asked beside them, but not left of `l` nor over `t`. */
function topAt(x, y, l, t) {
  const v = window.visualViewport;
  if (!v || v.scale <= 1.01) return document.elementFromPoint(x, y);
  return document.elementFromPoint(Math.max(l, Math.min(x, v.offsetLeft + v.width - 17)), Math.max(t, Math.min(y, v.offsetTop + v.height - 17)));
}

/** What is in view of each text of `box` as it stands now: its `first` and its last line with words (`end`), and which part of its height (`from`, `to`; `line`: with nothing over it), and where its last line with words ends (`last`). */
function inView(box) {
  const { top, under, foot, left, right } = clearOf(box);
  return texts(box).map((d, i) => {
    const r = d.getBoundingClientRect();
    const line = parseFloat(getComputedStyle(d).lineHeight);
    const [first, end] = linesOf(d);
    const letters = ends(d).map((g) => g.getBoundingClientRect());
    const from = Math.max(first, i ? under : top);
    const [l, e] = [Math.max(r.left, left), Math.min(r.right, right)];
    // (the line at the height `y` is in view, its letter `q` too, and nothing lies over it: no dialog, no bubble, no button)
    const shown = (y, q) => y >= from - 1.5 && y + line <= foot + 1.5 && e - l > 4 && (!q || (q.height > 0 && q.left >= left - 1 && q.right <= right + 1)) && [l + 2, (l + e) / 2, e - 2, ...(q ? [(q.left + q.right) / 2] : [])].every((x) => {
      const on = topAt(x, y + line / 2, l + 2, y + 2);
      return !!on && (d.contains(on) || on.closest(".title-foot") === (d.nextElementSibling || box));
    });
    return { size: [r.width, r.height], first: shown(first, letters[0]), end: shown(end, letters[1]), line: shown(from), from: (from - r.top - 1.5) / r.height, to: (Math.min(r.bottom, foot) - r.top) / r.height, last: (end + line - r.top - 1.5) / r.height };
  });
}

/** The part of the answer `b` that is in view by its place, on screen; null: less than half of it. */
function partOf(box, b) {
  const { under, low, left, right } = clearOf(box);
  const r = b.getBoundingClientRect();
  const from = Math.max(under, r.top);
  const till = Math.min(low, r.bottom);
  const l = Math.max(left, r.left);
  const e = Math.min(right, r.right);
  // (one larger than its list can show: half of that)
  return till - from >= Math.min(r.height, low - under) / 2 && e - l >= Math.min(r.width, right - left) / 2 ? { from, till, l, e } : null;
}

/** Whether at least half of the answer `b` is in view, with nothing over it. */
function inSight(box, b) {
  const p = partOf(box, b);
  return !!p && [0.1, 0.5, 0.9].every((x) => {
    const on = topAt(p.l + (p.e - p.l) * x, (p.from + p.till) / 2, p.l + 1, p.from + 1);
    return !!on && b.closest(".choices").contains(on);
  });
}

/** An answer that allows something and isn't in view by its place takes no press (answer), and doesn't look as if it did. */
function nears(box) {
  const sent = box.classList.contains("sent");
  for (const b of box.querySelectorAll(".choices .allows")) b.classList.toggle("far", !sent && !partOf(box, b));
}

// Lines are noted as seen (seenOf) once a frame, never in the middle of a
// drawing: where they stand when everything of it is done, and still stand
// once it is on screen, twice in a row (a frame that the next one replaces at
// once is no sight). Not while the page glides: nobody reads what flies by. Nor
// while it finds its place again in a window of another size (toSpot).
let looking = false;
// what was in view of each box with the last look, and with the one before it
let looked = new Map();
let before = looked;
// (`toJudge`: the last look wasn't judged yet. A busy browser hands that
// message out late: then the next frame has it judged, or what was in view
// for a few frames would be lost)
let toJudge = false;
const onScreen = new MessageChannel();
onScreen.port1.onmessage = () => { if (toJudge) judge(); };
function lookOver() {
  if (looking || document.hidden) return;
  looking = true;
  requestAnimationFrame(() => {
    looking = false;
    if (toJudge) judge();
    moved();
    before = looked;
    looked = new Map(openItems().map((box) => [box, isRead(box) || gliding() || performance.now() < spotEnd ? [] : inView(box)]));
    toJudge = true;
    onScreen.port2.postMessage(0);
    requestAnimationFrame(() => { if (toJudge) judge(); });
  });
}
const otherSize = (a, b) => a.size.some((n, i) => Math.abs(n - b.size[i]) >= 1);
function judge() {
  toJudge = false;
  if (document.hidden) return;
  const boxes = [...looked.keys()].filter((box) => box.isConnected && !box.classList.contains("gone"));
  const now = boxes.map((box) => (looked.get(box).length ? inView(box) : []));
  let more = false;
  boxes.forEach((box, n) => {
    const seen = seenOf(box);
    seen.drawn = true;
    now[n].forEach((v, i) => {
      const m = seen[i];
      // (a text that is read has nothing left)
      if (m.to && m.end) return;
      // (`had`: whether it was with the look before, too; if not, there is another)
      const was = looked.get(box)[i];
      let had = (before.get(box) || [])[i];
      if (!had || otherSize(had, v)) had = { from: 1, to: 0 };
      if (otherSize(was, v)) return void (more = true);
      // (wrapped otherwise than when its parts were noted; what isn't where it was then was moved by the browser)
      const d = texts(box)[i];
      const other = !!m.size && otherSize(m, v);
      if (other) wrapAnew(m, d);
      m.size = v.size;
      const noted = [m.to, m.end, m.up].join();
      const [from, till] = [Math.max(v.from, was.from), Math.min(v.to, was.to)];
      // (lines the page itself or the browser moved past the eye, down the text or up it: it is begun anew)
      if (m.end && till < m.up) m.end = !seen.sank && !other;
      else if (m.end && v.line && was.line) {
        if (had.line && had.to >= m.up) m.up = Math.min(m.up, Math.max(from, had.from));
        if (from < m.up - 0.001) more = true;
      }
      if (m.to && m.to < v.last && from > m.to) m.to = seen.rose || other ? 0 : m.to;
      else {
        const k = m.to ? "line" : "first";
        const to = v[k] && was[k] ? till : 0;
        if (to > m.to + 0.001) {
          if (had[k] && (!m.to || had.from <= m.to)) m.to = Math.max(m.to, Math.min(to, had.to));
          if (to > m.to + 0.001) more = true;
        }
      }
      if (v.end && was.end && !m.end) {
        if (had.end) [m.end, m.up] = [true, Math.max(from, had.from)];
        else more = true;
      }
      if (other || noted !== [m.to, m.end, m.up].join()) noteLetters(m, d);
    });
    if (looked.get(box).length) seen.rose = seen.sank = false;
  });
  for (const box of boxes) gate(box);
  if (meant.it && !meant.read) sayDenies();
  if (more) lookOver();
}

/**
 * The title of every open item stays at the top of its list while the rest of
 * its box scrolls under it, so its answers are never in view without it; one
 * so long, or a window so low, that there was no room below it lets go, its
 * last lines last (`--stay`; `--over`: where it ends): room for an answer,
 * and over a text for its last line after a notch of the wheel (12 px fade,
 * 60 and a line). Not so in the log: it opens at its end, and a title let go
 * there would keep its first line out of view. What is in view then is looked
 * for with the next frame.
 */
let textsTimer = 0;
function itemTexts() {
  const boxes = openItems();
  for (const box of boxes) {
    const { at, rest, edge, pad } = viewOf(box);
    const high = box.firstElementChild.offsetHeight;
    const said = saidOf(box);
    // (UNSEEN goes as the text is read: were its room counted, the title would come back over the line just read)
    const room = box.parentElement === $("needs") && texts(box)[1] ? 96 : 44;
    const stay = Math.min(edge, rest - at - high - room - (said && !["", ...TOLD].includes(said.textContent) ? said.offsetHeight : 0)) - pad;
    for (const [k, v] of [["--stay", stay + "px"], ["--over", stay + high + "px"]]) if (box.style.getPropertyValue(k) !== v) box.style.setProperty(k, v);
  }
  for (const box of boxes) {
    // (its other drawing, with the words in it, came or went)
    if (!box.classList.contains("sent") && hasWords(box) !== box.classList.contains("worded")) worded(box);
    gate(box);
  }
  lookOver();
  // what else may bring a line into view (a dialog that closes) is looked for while one waits
  clearTimeout(textsTimer);
  if (boxes.some((box) => box.classList.contains("waits"))) textsTimer = setTimeout(itemTexts, 500);
}

/**
 * What the owner has seen of the open item `box`, as it shows: while lines of
 * the text are behind the title its foot fades (.covers). Until the item
 * is read (seenOf) its answers that allow something are off (.waits, offs),
 * and "Show all" stands beside the title's last line, from the first frame
 * that has shown it unread. Then they are held as a new row is.
 */
function gate(box) {
  box.classList.toggle("covers", clearOf(box).covers);
  nears(box);
  const waits = !isRead(box) && [...box.querySelectorAll(".allows")].some((b) => b.getClientRects().length > 0);
  const all = box.querySelector(".title-foot > .link");
  // (the focus doesn't go with it, and stays with what was read)
  if (!waits && document.activeElement === all) {
    box.tabIndex = -1;
    box.focus({ preventScroll: true });
  }
  all.hidden = !waits || !seenOf(box).drawn;
  if (waits === box.classList.contains("waits")) return;
  box.classList.toggle("waits", waits);
  offs(box);
  if (waits) return;
  hold(box.querySelector(".choices"), S.drawn);
  // (the sentence goes with what it was said of; that the answer itself was out of view stays true)
  const line = saidOf(box).textContent;
  if (TOLD.includes(line)) say(box, line === UNSEEN && box.far ? UNSIGHTED : "");
}

/**
 * What stands at the foot of an open item's title: a short fade and "Show
 * all" (itemTexts). That brings the first line not yet seen under the title,
 * and pressed again the last one, with the answers where they have the room.
 * It lies over the title, so it takes no room when it comes and goes.
 */
function titleFoot(box) {
  const foot = el("div", "title-foot");
  const all = el("button", "link", "Show all");
  all.type = "button";
  all.hidden = true;
  all.addEventListener("click", (e) => {
    const i = seenOf(box).findIndex((m) => !m.to || !m.end);
    // (a double click is one press)
    if (i < 0 || e.detail > 1) return;
    if (TOLD.includes(saidOf(box).textContent)) say(box, "");
    // the focus goes to the item's box, never to one of its answers; from the keyboard it stays while the button does
    if (!keyed) {
      box.tabIndex = -1;
      box.focus({ preventScroll: true });
    }
    const m = seenOf(box)[i];
    const d = texts(box)[i];
    const r = d.getBoundingClientRect();
    const line = parseFloat(getComputedStyle(d).lineHeight);
    const view = viewOf(box);
    const held = view.at + view.pad + parseFloat(box.style.getPropertyValue("--stay"));
    // (zoomed in, the list's top may be out of view)
    const top = Math.max(view.at + view.edge, view.top + 4);
    const [first, end] = linesOf(d);
    const last = m.to && m.asked;
    const down = !i && last ? end - r.top : m.to ? Math.floor((m.to * r.height + 1) / line) * line : first - r.top;
    let by;
    // (the title's own place in the box, where it isn't held: no line of it goes behind the text)
    const own = box.getBoundingClientRect().top + 15;
    if (!i) by = Math.min(own - held, own + down - top);
    else {
      const from = Math.max(held + box.firstElementChild.offsetHeight, top) + (i > 1 || down ? 12 : 6);
      by = last ? Math.min(end - from, box.querySelector(".choices").getBoundingClientRect().bottom + 8 - view.foot) : r.top + down - from;
    }
    m.asked = true;
    heldRows(() => {
      (view.by || window).scrollBy({ top: by, behavior: "instant" });
      if (globalThis.visualViewport && visualViewport.scale > 1) panTo(d, last ? end - r.top : down, last ? 1 : 0);
    }, true, true);
    // (up to its first line: what lies between that and an end seen before is still to be read)
    if (!m.to) seenOf(box).sank = true;
    logFoot();
  });
  foot.append(all);
  return foot;
}

/**
 * Zoomed in, a list that stands at its end can still have its last line out
 * of view: the part of the window that is seen goes to the line of `d` that
 * is `down` from its top (and to its first letter, or its last: `at`). Only
 * scrollIntoView moves that part, so something has to stand there for it.
 */
function panTo(d, down, at) {
  const r = d.getBoundingClientRect();
  const letter = ends(d)[at];
  // (the title's foot is held as the title is: a place in it is one on screen)
  const foot = d.parentNode.querySelector(".title-foot");
  const from = foot.getBoundingClientRect();
  const mark = el("span", "pan-mark");
  mark.style.top = r.top + down - from.top + "px";
  mark.style.left = (letter ? letter.getBoundingClientRect().left : r.left) - from.left + "px";
  mark.style.height = getComputedStyle(d).lineHeight;
  foot.append(mark);
  mark.scrollIntoView({ block: "nearest", inline: "nearest" });
  mark.remove();
}

/** What an item's box is drawn from: the item, and its conversation's title. */
function itemSig(it) {
  const conv = S.convs.find((c) => c.name === it.conversation);
  return JSON.stringify([it, conv ? conv.title : ""]);
}

function renderNeeds() {
  const list = $("needs");
  settled(() => keepRead(list, () => {
    keepUsed(list, (box) => S.items.some((it) => sameItem(it, box.it)));
    // (a box that stays though its item is gone leaves the number to the item that has it now)
    for (const box of list.querySelectorAll(".item.gone")) if (!S.items.some((it) => sameItem(it, box.it))) apart(box);
    sync(list, S.items.map((it) => ({ key: String(it.id), sig: itemSig(it), make: () => itemBox(it, false) })));
    if (S.data) giveWords(list);
    // The line under the list comes and goes with its last box, in the same
    // change: what is under the pointer or has the focus is put right for both.
    // (With alerts open and no item yet, it says what the card says.)
    put($("needsEmpty"), S.alerts > 0 ? alertsOpen(S.alerts) + ". " + alertsHow(S.alerts) : "Nothing needs you.");
    // (a box may still be there, saying what came of its answer)
    $("needsEmpty").hidden = list.childElementCount > 0;
    for (const d of list.querySelectorAll(".body.folds")) fade(d);
  }));
  // (what was read of an item is kept for as long as it is open)
  const open = new Set([...S.items, ...openItems().map((box) => box.it)].map((it) => it.id));
  for (const key of read.keys()) if (!open.has(JSON.parse(key)[1])) read.delete(key);
  itemTexts();
  const n = S.items.length;
  // the count is of the boxes in the list: one just answered is counted until it goes; one that is gone is not
  const boxes = [...list.children].filter((b) => !b.classList.contains("gone")).length;
  $("needsCount").textContent = boxes > 0 ? String(boxes) : "";
  $("needsCount").classList.toggle("urgent", S.items.some((it) => it.urgent));
  // the colour of what waits, only while something does
  $("needsH").classList.toggle("on", boxes > 0 || S.alerts > 0);
  skipWord();
  if (n !== S.lastBadge) {
    S.lastBadge = n;
    bridge({ badge: n });
  }
}

let aparts = 0;
/** A closed item's box that stays is a row of its own, no longer the one of its item's number. */
function apart(box) {
  box.dataset.key = box.dataset.item = "closed " + ++aparts;
}

/**
 * The words of items that came with the tab (takeBack), or whose row has
 * gone from the log (renderChat). Each goes back into
 * the field of the very same item and nowhere else; when that is closed or
 * its number is another item's, they stand in a box of their own, closed as
 * one is whose item was answered elsewhere (keepUsed). Nothing is answered
 * or focused by it, and the row is a new one: held as every new row is.
 */
function giveWords(list) {
  for (const w of wordsLeft.splice(0)) {
    const box = !w.said && [...list.children].find((b) => !b.classList.contains("gone") && sameItem(b.it, w.it));
    const input = box && box.querySelector(".answer input");
    if (input && w.held && !w.words) {
      leftOnWay.push({ it: w.it, known: performance.now() + 5000 });
      setTimeout(() => link === "ok" && loadState(), 5010);
      continue;
    }
    if (input) {
      input.value = (input.value ? input.value + " " : "") + w.words;
      // (sent before the page was loaded anew, or on their way still)
      if (w.held) withhold(box, 5000);
      worded(box);
      continue;
    }
    // (closed: nothing is kept of a secret)
    if (w.it.secret) continue;
    const old = itemBox(w.it, false, true);
    if (!old.querySelector(".answer input")) continue;
    old.querySelector(".answer input").value = w.words;
    old.dataset.hold = "1";
    apart(old);
    list.append(old);
    // (its own answer was on its way when the page was left: not said to be another's)
    closeBox(old, w.said || closedSaid(w.it, w.sent ? "Answered." : ""));
  }
}

// ---- conversations, apps and Lately ----

function renderTopics() {
  // folded away, news still shows on the heading
  $("topicsH").classList.toggle("news", S.convs.some((c) => c.news && c.name !== S.conv));
  steady(() => sync($("topics"), S.convs.map((c) => {
    const on = c.name === S.conv;
    const news = !!c.news && !on;
    // a refused message waits in it (drafts): said until it is opened
    const unsent = !on && ((drafts.has(c.name) && drafts.get(c.name).why !== null) || recUnsent(c.name));
    // (harness writes its line to follow a title: here it stands alone, with a capital)
    const own = on ? "Open now" : (unsent ? "Not sent" + (news || c.line ? " · " : "") : "") + (news ? "New since you looked" + (c.line ? " · " : "") : "");
    const said = on ? "" : news ? c.line || "" : capital(c.line || "");
    // a topic's button is changed in place: the focus and the pointer stay on it
    const fill = (li) => {
      const b = li.firstChild;
      if (on) b.setAttribute("aria-current", "true");
      else b.removeAttribute("aria-current");
      b.querySelector(".news-dot").classList.toggle("on", news);
      putName(b.querySelector(".name"), c.title);
      putAfter(b.querySelector(".line"), own, said);
      b.querySelector(".line").hidden = !own && !said;
    };
    const make = () => {
      const li = el("li");
      const b = el("button");
      b.type = "button";
      const dot = el("span", "news-dot");
      dot.setAttribute("aria-hidden", "true");
      const names = el("span", "names");
      names.append(el("span", "name"), el("span", "line"));
      b.append(dot, names);
      b.addEventListener("click", () => openConv(c.name, true));
      li.append(b);
      fill(li);
      return li;
    };
    return { key: c.name, sig: JSON.stringify([c.title, on, news, own, said]), make, fill };
  })));
}

function renderApps() {
  const all = (S.data && S.data.apps) || [];
  steady(() => sync($("apps"), all.map((app) => {
    // two of one title have their names beside them, as on the page of apps (one that changed has its name for a title)
    const twin = !app.changed && all.some((x) => x.name !== app.name && x.title.toLowerCase() === app.title.toLowerCase());
    return {
      key: app.name,
      sig: JSON.stringify([app.title, !!app.changed, twin]),
      make: () => {
        const li = el("li");
        const link = el("a");
        link.append(bidi.name(el("span", null, app.title)));
        // (its files changed outside harness: it isn't served, and the page behind its link says why)
        if (app.changed) link.append(" ", el("small", null, "changed"));
        else if (twin) link.append(" ", el("small", null, app.name));
        link.href = "/desk/apps/" + encodeURIComponent(app.name);
        li.append(link);
        return li;
      },
    };
  })));
}

/**
 * Lately, newest first. Every row has its time of day, at one width; the day
 * is said once, on a line of its own over the first row of each day that
 * isn't today. With nothing in it, and no conversation but the first one,
 * there is nothing it could tell apart from the chat: it isn't there.
 */
function renderLately() {
  const list = (S.data && S.data.lately) || [];
  const seen = new Map();
  const rows = [];
  let day = dayOf(Date.now() / 1000);
  for (const l of list) {
    if (dayOf(l.at) !== day) {
      day = dayOf(l.at);
      const name = dayName(l.at);
      rows.push({ key: "day " + day, sig: name, make: () => el("li", "day", name) });
    }
    // two lines alike are two rows
    const same = l.at + " " + l.text;
    const nth = (seen.get(same) || 0) + 1;
    seen.set(same, nth);
    const at = clock(l.at);
    rows.push({
      key: same + " " + nth,
      sig: at,
      make: () => {
        const li = el("li");
        // (a message of harness's: it runs as it does in the chat)
        li.append(el("span", "at", at), putProse(el("span", "did"), l.text));
        return li;
      },
    });
  }
  steady(() => {
    sync($("lately"), rows);
    $("latelyEmpty").hidden = list.length > 0;
    // (never from under the focus: it goes once that has gone on)
    const fold = $("foldLately");
    fold.hidden = !list.length && !S.convs.some((c) => c.name !== "main") && !fold.contains(document.activeElement);
  });
}
$("foldLately").addEventListener("focusout", () => setTimeout(() => { if (S.data) renderLately(); }));

// ---- the forms in a reply ----
//
// What src/markdown.zig reads, read here with the same rules, so that the desk
// shows what Telegram shows: **bold**, *italic* or _italic_, `code`, ``` code
// blocks ```, "# " lines (bold) and [text](https://address); plain http(s)
// addresses are links too. The text comes from a language model that may have
// read hostile pages: elements are made of text only, and anything that does
// not read as one of these stays as it was typed.

const MARKS = "*_`[]()#\\";
const alnum = (c) => c !== undefined && /[0-9A-Za-z]/.test(c);
// marks inside marks to this depth; deeper ones stay as typed
const DEEPEST = 20;

/** The address `s` as the browser reads it, or null: http and https with a host only. */
function readUrl(s) {
  try {
    const u = new URL(s);
    return /^https?:$/.test(u.protocol) && u.host ? u : null;
  } catch (_) {
    return null;
  }
}

/** Where the code block opened before `from` ends: { body: the end of its text, after }. null: never closed. */
function fenceEnd(src, from) {
  for (let i = from; i < src.length;) {
    const nl = src.indexOf("\n", i);
    const eol = nl < 0 ? src.length : nl;
    const next = nl < 0 ? eol : eol + 1;
    if (/^ *```/.test(src.slice(i, eol))) return { body: i, after: next };
    i = next;
  }
  return null;
}

/** Whether a single * or _ at `i` can open: no space after it, not doubled, and a _ not inside a word. */
function opens(s, i) {
  if (i + 1 >= s.length || s[i + 1] === " " || s[i + 1] === s[i] || s[i - 1] === s[i]) return false;
  return s[i] !== "_" || !alnum(s[i - 1]);
}

/**
 * For every place in `s` the next one where `mark` (single or double) closes,
 * or -1: not after a space, a _ not inside a word. Read once, from the end:
 * looking anew from every mark takes seconds on a long line of them.
 */
function closers(s, mark) {
  const at = new Int32Array(s.length + 2).fill(-1);
  const c = mark[0];
  for (let j = s.length - 1; j >= 0; j--) {
    if (mark.length > 1) at[j] = s[j] === c && s[j + 1] === c && s[j - 1] !== " " && s[j - 1] !== "\\" ? j : at[j + 1];
    else if (s[j] === "\\" || (s[j] === c && s[j + 1] === c)) at[j] = at[j + 2];
    else at[j] = s[j] === c && s[j - 1] !== " " && !(c === "_" && alnum(s[j + 1])) ? j : at[j + 1];
  }
  return at;
}

/** The link [text](address) at `i`, or null. */
function linkAt(s, i) {
  const close = s.indexOf("]", i + 1);
  if (close <= i + 1 || s[close + 1] !== "(") return null;
  const end = s.indexOf(")", close + 2);
  if (end < 0) return null;
  const to = s.slice(close + 2, end);
  if (!/^https?:\/\//.test(to) || /[ \t]/.test(to)) return null;
  const url = readUrl(to);
  return url && { text: s.slice(i + 1, close), url, after: end + 1 };
}

const formText = (parts) => parts.map((x) => (typeof x === "string" ? x : formText(x.parts))).join("");

/** One line's parts, added to `out`: strings, and { tag, parts, url } for a form. */
function readLine(s, out, depth) {
  let text = "";
  const close = {};
  const closing = (mark, from) => (close[mark] ||= closers(s, mark))[from];
  const flush = () => { if (text) out.push(text); text = ""; };
  const form = (tag, inner, url) => {
    const parts = tag === "code" ? [inner] : readLine(inner, [], depth + 1);
    if (!formText(parts)) return;
    flush();
    out.push({ tag, parts, url });
  };
  for (let i = 0; i < s.length;) {
    const c = s[i];
    if (c === "\\" && i + 1 < s.length && MARKS.includes(s[i + 1])) {
      text += s[i + 1];
      i += 2;
      continue;
    }
    if (depth < DEEPEST) {
      if (c === "`") {
        const end = s.indexOf("`", i + 1);
        if (end > i + 1) {
          form("code", s.slice(i + 1, end));
          i = end + 1;
          continue;
        }
      }
      if ((c === "*" || c === "_") && s[i + 1] === c && i + 2 < s.length && s[i + 2] !== " ") {
        const end = closing(c + c, i + 3);
        if (end >= 0) {
          form("strong", s.slice(i + 2, end));
          i = end + 2;
          continue;
        }
      }
      if ((c === "*" || c === "_") && opens(s, i)) {
        const end = closing(c, i + 1);
        if (end >= 0) {
          form("em", s.slice(i + 1, end));
          i = end + 1;
          continue;
        }
      }
      if (c === "[") {
        const l = linkAt(s, i);
        if (l) {
          form("a", l.text, l.url);
          i = l.after;
          continue;
        }
      }
    }
    text += c;
    i++;
  }
  flush();
  return out;
}

/** A reply's parts: strings, and { tag, parts, url } for a form (strong, em, code, pre, a). */
function readForms(src) {
  const out = [];
  for (let i = 0; i < src.length;) {
    const nl = src.indexOf("\n", i);
    const eol = nl < 0 ? src.length : nl;
    const next = nl < 0 ? eol : eol + 1;
    const line = src.slice(i, eol);
    const fence = /^ *```/.test(line) ? fenceEnd(src, next) : null;
    if (fence) {
      const body = src.slice(next, fence.body).replace(/[\r\n]+$/, "");
      // (the line break after the block is in it: beside it, it would show as an empty line)
      const br = src[fence.after - 1] === "\n" ? "\n" : "";
      if (body) out.push({ tag: "pre", parts: [body + br] });
      else if (br) out.push(br);
      i = fence.after;
      continue;
    }
    const title = /^#{1,6} [ \r]*([^ \r].*)$/s.exec(line);
    if (title) {
      let to = title[1].length;
      while (" \r".includes(title[1][to - 1])) to--;
      const parts = readLine(title[1].slice(0, to), [], 1);
      if (formText(parts)) out.push({ tag: "strong", parts });
    } else readLine(line, out, 0);
    if (nl >= 0) out.push("\n");
    i = next;
  }
  // strings beside each other are one: an address may hold an escaped mark
  return out.reduce((all, x) => {
    if (typeof x === "string" && typeof all[all.length - 1] === "string") all[all.length - 1] += x;
    else all.push(x);
    return all;
  }, []);
}

/** `src` without its marks: what is said of a reply, and read aloud. */
const plainText = (src) => formText(readForms(src));

/** Whether `text` itself shows the host the link goes to: it starts with it (and "https://"), in letters that can't be taken for others. */
function showsHost(text, url) {
  if (!/^[!-~]+$/.test(text)) return false;
  const t = text.toLowerCase().replace(/^https?:\/\//, "");
  return t.startsWith(url.host) && (t.length === url.host.length || "/?#".includes(t[url.host.length]));
}

/** A link, opened in the browser. Its real host stands after it unless its text is that host. */
function drawLink(url, parts, cls) {
  const a = el("a", cls);
  a.href = url.href;
  a.target = "_blank";
  a.rel = "noopener noreferrer";
  drawParts(a, parts, true);
  return showsHost(formText(parts), url) ? [a] : [a, " ", el("span", "host", "(" + url.host + ")")];
}

/** Where the address at the start of `s` ends: before what closes the sentence, and a bracket that was opened before it. */
function addressEnd(s) {
  const opener = { ")": "(", "]": "[", "}": "{" };
  const n = {};
  for (const c of s) n[c] = (n[c] || 0) + 1;
  let end = s.length;
  for (; end > 0; end--) {
    const c = s[end - 1];
    if (opener[c] && n[c] > (n[opener[c]] || 0)) n[c]--;
    else if (!".,;:!?'*_".includes(c)) break;
  }
  return end;
}

/** Plain text, the http(s) addresses in it as links. `last`: nothing follows it; an address a form runs into stays as typed. */
function drawText(to, text, last) {
  let from = 0;
  // (an address starts after no letter, taken along here: a lookbehind is a
  // syntax error in an older WebKit. It ends at a space, a quote, or a
  // character that turns the writing around)
  for (const m of text.matchAll(/(^|[^\p{L}\p{N}])(https?:\/\/[^\s<>"\u201c\u201d\u2018\u2019\u200b-\u200f\u202a-\u202e\u2060-\u2069]+)/gu)) {
    if (!last && m.index + m[0].length === text.length) break;
    const s = m[2].slice(0, addressEnd(m[2]));
    const url = readUrl(s);
    if (!url) continue;
    const at = m.index + m[1].length;
    to.append(text.slice(from, at), ...drawLink(url, [s], "bare"));
    from = at + s.length;
  }
  if (from < text.length) to.append(text.slice(from));
}

/** A link's words. The unseen marks that turn the letters after them around have no say in them: the words read as written, and the site after them stays beside them. */
function linkWords(to, s) {
  s.split(/([\u202a-\u202e\u2066-\u2069]+)/).forEach((x, i) => {
    if (i % 2 === 0) return x && to.append(x);
    const mark = el("span", "", x);
    mark.style.display = "inline-block";
    to.append(mark);
  });
}

function drawParts(to, parts, inLink) {
  parts.forEach((x, i) => {
    if (typeof x === "string") return inLink ? linkWords(to, x) : drawText(to, x, i === parts.length - 1);
    if (x.tag === "a") return to.append(...drawLink(x.url, x.parts));
    const e = el(x.tag);
    if (x.tag !== "code" && x.tag !== "pre") drawParts(e, x.parts, inLink);
    else if (inLink) linkWords(e, formText(x.parts));
    else e.textContent = formText(x.parts);
    to.append(e);
  });
}

/** A message's text, in its words, its code and its blocks alike: no option is parted at its dashes (paths). */
function optionsWhole(text) {
  for (const e of [text, ...text.querySelectorAll("*")]) paths(e, true);
  return text;
}

/** A reply as the chat shows it. */
function drawForms(src) {
  const out = document.createDocumentFragment();
  drawParts(out, readForms(src), false);
  return out;
}

// ---- the chat ----

/** Whether the message is harness's own words, drawn with their forms. An item's are not: the owner approves exactly the characters shown. */
const formed = (m) => m.from === "harness" && !m.item && !m.plain;
/** A message's words without the marks of its forms. */
const words = (m) => (formed(m) ? plainText(m.text) : m.text);
/** What is read aloud of it, and stands in the caption. */
const spoken = (m) => m.say || words(m);

function msgItem(m) {
  if (!m.item) return null;
  return S.items.find((it) => it.id === m.item) || null;
}

// A message about an item is drawn as the item, whose facts come a moment
// after it: until they are here (or a second is over) neither it nor what
// came in behind it is drawn, so its bare words never stand there first.
const early = new Set();
let unsaid = [];
/** The open conversation's messages as far as they can be drawn. */
function msgsNow() {
  const at = early.size ? S.msgs.findIndex((m) => early.has(m.id) && m.item && !msgItem(m)) : -1;
  return at < 0 ? S.msgs : S.msgs.slice(0, at);
}
/** `m` came before its item's facts: they are asked for at once. */
function awaitItem(m) {
  early.add(m.id);
  clearTimeout(stateTimer);
  const over = () => {
    if (!early.delete(m.id)) return;
    renderChat();
    sayNew();
  };
  setTimeout(over, 1000);
  loadState().then(over);
}
/** The messages that came in are read out once they are drawn. */
function sayNew() {
  if (msgsNow() === S.msgs) for (const m of unsaid.splice(0)) announce(m);
}

// the long replies and items' texts opened with "Show all": they stay open when their message or box is drawn again
const shownWhole = new Set();

function msgEl(m) {
  const li = el("li", "msg " + m.from + (m.urgent ? " urgent" : ""));
  const who = m.from === "you" ? "You" + (m.via === "telegram" ? " in Telegram" : m.via === "terminal" ? " in the terminal" : "") : S.who.name || "Gweyn Harness";
  // the time, with its day when that isn't today
  li.append(el("span", "who", who + ", " + when(m.at)));
  const open = msgItem(m);
  if (open) li.append(itemBox(open, true));
  else {
    const text = el("div", "text");
    text.append(formed(m) ? drawForms(m.text) : m.text);
    li.append(bidi.text(optionsWhole(text)));
    // a long reply shows its start; the rest is one press away
    if (m.from === "harness" && !m.urgent && (m.text.length > 1400 || m.text.split("\n").length > 18)) {
      const more = el("button", "link more");
      more.type = "button";
      const show = (whole) => {
        text.classList.toggle("clamp", !whole);
        more.textContent = whole ? "Show less" : "Show all";
        more.setAttribute("aria-expanded", String(whole));
      };
      show(shownWhole.has(m.id));
      // (answers further down move by it: held)
      const fold = (whole, then) => heldRows(() => {
        if (whole) shownWhole.add(m.id);
        else shownWhole.delete(m.id);
        show(whole);
        then();
      }, true);
      more.addEventListener("click", () => {
        const whole = !shownWhole.has(m.id);
        fold(whole, () => {
          // folded, its start and the button are in view, not what happened to come after it
          if (whole) return;
          li.firstChild.scrollIntoView({ block: "nearest" });
          more.scrollIntoView({ block: "nearest" });
        });
      });
      // Folded, it shows its start and nothing else: it isn't scrolled in
      // itself, and the focus on a link under the fold opens it as "Show all" does.
      const start = () => { if (text.classList.contains("clamp")) text.scrollTop = 0; };
      text.addEventListener("scroll", start);
      text.addEventListener("focusin", (e) => {
        start();
        const on = e.target;
        if (!text.classList.contains("clamp") || on.getBoundingClientRect().bottom <= text.getBoundingClientRect().bottom) return;
        const was = tabbed;
        fold(true, () => {
          // from where the page and the log stood, no further than the link takes
          if (was) {
            scrollTo({ top: was.page, behavior: "instant" });
            $("log").scrollTop = was.log;
          }
          on.scrollIntoView({ block: "nearest" });
        });
      });
      li.append(more);
    }
  }
  // a message's own buttons: a run's Undo; on the desk alone also quick replies and Taken
  if (!open && m.buttons && m.buttons.length) {
    const row = el("div", "choices");
    m.buttons.forEach((label, n) => {
      const b = el("button", "cut-s", label);
      b.type = "button";
      b.addEventListener("click", () => press(m, n, b));
      row.append(b);
    });
    li.append(row, saidLine());
    li.of = buttonsOf(m);
    // pressed already: on its way or taken; or refused while its conversation wasn't open, which is said now
    const p = pushed.get(li.of);
    if (p) say(li, p.said, p.back);
    else if (idlePress && idlePress.id === m.id) say(li, idlePress.text, true);
    if (p && !p.back) still(li, true, row.children[p.n]);
    else offs(li);
    if (p && p.back) pushed.delete(li.of);
  } else if (!open && idlePress && idlePress.id === m.id) {
    li.append(saidLine());
    say(li, idlePress.text, true);
  }
  if (m.note && !(open && open.note)) li.append(el("div", "undelivered", m.note));
  return li;
}

// The presses of messages' own buttons, by message as harness wrote it
// (buttonsOf): the button `n`, what its line says, and `back` when it was
// refused while the message wasn't there to say it.
const pushed = new Map();
const buttonsOf = (m) => JSON.stringify([m.id, m.at, m.text, m.buttons]);

// The last press that did nothing: its message, why (as harness said it) and
// the newest message then. It stands under that message, also when the row is
// drawn anew or has lost its buttons, until the next press or a new message.
let idlePress = null;
const lastMsg = () => (S.msgs.length ? S.msgs[S.msgs.length - 1].id : 0);
function idlePressOver() {
  if (!idlePress) return;
  const row = [...$("log").children].find((x) => x.of && x.dataset.key === "m" + idlePress.id);
  idlePress = null;
  // (a row without buttons is drawn again without it, see renderChat)
  if (row) say(row, "");
}

const msgRow = (id) => [...$("log").children].find((x) => x.dataset.key === "m" + id);

/** Whether the owner still has the pressed row of the message in `li` before them: it is in view, or the log went on by itself to stay at its end (`sent`: the press). */
function pressSeen(li, sent) {
  if (gliding()) return false;
  const [r, l, v] = [(li.querySelector(":scope > .choices") || li.lastElementChild).getBoundingClientRect(), $("log").getBoundingClientRect(), pane()];
  return (sent.end && logNear()) || (r.bottom > Math.max(l.top + 16, v.top) && r.top < Math.min(l.top + logRoom(), v.foot));
}

/**
 * What came of a press on a message's own button, `what` (an element or a
 * range), comes into view whole, or from its start where the log is lower
 * than it: in the log, and in one column in the window.
 */
function outcomeShown(what) {
  const log = $("log");
  const off = (top, foot) => {
    const r = what.getBoundingClientRect();
    return Math.min(Math.max(0, r.bottom - foot), r.top - top);
  };
  heldRows(() => {
    const l = log.getBoundingClientRect();
    log.scrollTop += off(l.top + 16, Math.min(l.top + logRoom(), l.bottom - 16));
    const v = pane();
    window.scrollBy(0, off(v.top + 8, v.foot - 8));
  }, true);
}

/** Where the words stand in `li` that the message `m` has now and didn't have as `was`. */
function wordsNew(li, m, was) {
  const now = words(m), before = words({ ...m, text: was });
  let n = 0;
  while (n < before.length && before[n] === now[n]) n++;
  let left = now.slice(n).replace(/\s/g, "").length;
  const range = document.createRange(), texts = [];
  range.selectNodeContents(li.querySelector(".text"));
  const all = document.createTreeWalker(range.startContainer, NodeFilter.SHOW_TEXT);
  while (all.nextNode()) texts.push(all.currentNode);
  // (counted from the end: the marks of its forms aren't drawn)
  for (let i = texts.length - 1; i >= 0 && left > 0; i--) {
    for (let at = texts[i].data.length - 1; at >= 0 && left > 0; at--) if (/\S/.test(texts[i].data[at]) && --left === 0) range.setStart(texts[i], at);
  }
  return range;
}

/**
 * A message's own button. The pressed one stays lit and the row goes off
 * until harness changes the message (its outcome takes the buttons' place),
 * drawn again meanwhile too; when the press didn't get there the row is on
 * again.
 */
async function press(m, n, pressed) {
  const of = buttonsOf(m);
  if (link !== "ok" || pushed.has(of) || unsettled(pressed)) return;
  const sent = { n, said: "", back: false, was: m.text, end: logStood() };
  const conv = S.conv;
  let last = lastMsg();
  if (idlePress) {
    idlePressOver();
    renderChat();
  }
  // (the message as it stands now: its conversation may be another one's turn)
  const row = () => [...$("log").children].find((x) => x.of === of);
  const tell = (text, bad) => {
    sent.said = text;
    if (row()) say(row(), text, bad);
  };
  pushed.set(of, sent);
  still(row(), true, pressed);
  tell("");
  const slow = setTimeout(() => tell("Sending…"), 300);
  let said = "";
  try {
    said = (await post("press", { id: m.id, n })).said || "";
    if (S.conv === conv && S.hist === "ok") last = lastMsg();
    if (said) idlePress = { id: m.id, conv, text: said, last };
  } catch (e) {
    said = e instanceof SignedOut ? refusal(e, "Not pressed. ") : e instanceof BrokeOff ? AWAY : e instanceof NoAnswer ? UNPRESSED : "Not pressed: " + ended(e.message);
  }
  clearTimeout(slow);
  const li = S.conv === conv && msgRow(m.id);
  const seen = !!li && pressSeen(li, sent);
  tell(said, true);
  // (taken: the row stays off until harness changes the message)
  if (!said) return;
  // refused, or not got there: said in the message's line, its buttons on again
  if (!row()) {
    sent.back = true;
    // (its message was changed meanwhile and has no button any more: under it as it is now)
    if (idlePress && S.conv === conv && S.msgs.some((x) => x.id === m.id && buttonsOf(x) !== of)) {
      pushed.delete(of);
      renderChat();
      if (seen && msgRow(m.id)) outcomeShown(saidOf(msgRow(m.id)));
      announce({ from: "harness", text: said });
    }
    return;
  }
  if (seen) outcomeShown(saidOf(row()));
  pushed.delete(of);
  still(row(), false);
}

// The conversation stays on its newest message when the window changes size:
// a smaller window makes the log shorter and its lines wrap, which would leave
// the newest one below the edge.
let logAtEnd = true;
// how far down it stood when that was found
let logAt = 0;
// messages that came in below while older ones were being read: a button over the log's foot says so and goes to them
let unread = 0;
// the newest message drawn (null: none yet of this conversation)
let newest = null;
/**
 * Where the log stands while nobody has scrolled it away: at its end, or at
 * the title of its newest entry when that is an item too tall to be seen
 * whole, so nobody is shown the answers without what they answer.
 */
function logPlace() {
  const log = $("log");
  const end = log.scrollHeight - log.clientHeight;
  const box = log.lastElementChild && log.lastElementChild.querySelector(".item");
  if (!box) return end;
  // (the box's own edge lies in the fade: its title is clear of it)
  return Math.min(end, Math.max(0, box.getBoundingClientRect().top - log.getBoundingClientRect().top + log.scrollTop - 2));
}
// how far above that place it stands
const logFar = () => logPlace() - $("log").scrollTop;
/** Whether it stands there, or nearly: further down in an item too tall for it, that is being read. */
const logNear = () => logFar() < 40 && (logFar() > -40 || $("log").scrollHeight - $("log").scrollTop - $("log").clientHeight < 2);
// The same as it is now: what was found last holds while nothing has scrolled
// it since (the browser tells of a scroll only with its next frame).
const logStood = () => ($("log").scrollTop === logAt ? logAtEnd : logNear());
// the height the log shows its messages in: the lines over its foot take theirs from it
const logRoom = () => $("log").clientHeight - (parseFloat($("log").style.paddingBottom) || 0);

// Where it stands: its width, and the first row in view under the fade at its
// top, with how far that is down, or how much of it has gone over the top.
let logHeld = null;
function logHold() {
  const log = $("log"), rows = log.children, top = log.getBoundingClientRect().top;
  if (!log.clientWidth) return null;
  let a = 0, b = rows.length;
  while (a < b) {
    const mid = (a + b) >> 1;
    if (rows[mid].getBoundingClientRect().bottom > top + 24) b = mid;
    else a = mid + 1;
  }
  const row = rows[a], r = row && row.getBoundingClientRect();
  return { width: log.clientWidth, row, down: r ? r.top - top : 0, gone: r && r.top < top ? (top - r.top) / r.height : 0 };
}

/** The log's foot: it fades while more is below; the button for new messages, in the head's row, is there while there are any. */
function logFoot() {
  itemTexts();
  logAt = $("log").scrollTop;
  // (just made wider or narrower, it isn't back at its place yet: what it was before holds)
  if (!logHeld || logHeld.width === $("log").clientWidth) {
    logAtEnd = logNear();
    if (logAtEnd) unread = 0;
    logHeld = logHold();
  }
  $("log").classList.toggle("below", $("log").scrollHeight - $("log").scrollTop - $("log").clientHeight > 1);
  // the box of the lines over it, the same way: it scrolls where it is too long for a low window
  const lines = $("logLines");
  lines.classList.toggle("below", lines.scrollHeight - lines.scrollTop - lines.clientHeight > 1);
  if (lines.scrollHeight > lines.clientHeight + 1) lines.tabIndex = 0;
  else if (document.activeElement !== lines) lines.removeAttribute("tabindex");
  // the keyboard can scroll it, where it scrolls
  if ($("log").scrollHeight > $("log").clientHeight + 1) $("log").tabIndex = 0;
  else if (document.activeElement !== $("log")) $("log").removeAttribute("tabindex");
  hide($("newBtn"), unread === 0);
  newWords();
}

/**
 * The button for new messages in the words there is room for beside the
 * conversation's name: how many new messages, "N new" in a narrow window,
 * and the number alone where the name would have less than its own words or
 * 96 px. A screen reader has the whole of it at any width.
 */
function newWords() {
  if (!unread) return;
  const n = unread > 99 ? "99+" : String(unread);
  const all = n + (unread === 1 ? " new message" : " new messages");
  $("newBtn").setAttribute("aria-label", all);
  const words = document.createRange();
  words.selectNodeContents($("chatTitle"));
  const name = Math.min(words.getBoundingClientRect().width, 96);
  for (const what of matchMedia("(max-width: 480px)").matches ? [n + " new", n] : [all, n + " new", n]) {
    put($("newCount"), what);
    if ($("chatTitle").getBoundingClientRect().width > name - 0.5) break;
  }
}
{
  const log = $("log");
  log.addEventListener("scroll", logFoot);
  $("logLines").addEventListener("scroll", () => {
    denyAway = denyOff();
    logFoot();
  });
  if (globalThis.ResizeObserver) {
    new ResizeObserver(() => {
      const was = logHeld && logHeld.width !== log.clientWidth ? logHeld : null;
      heldRows(() => {
        if (logAtEnd) {
          if (logFar() > 0) log.scrollTop = logPlace();
        } else if (was && was.row && was.row.parentNode === log) {
          // its lines have wrapped anew: the same words stay at the top
          const r = was.row.getBoundingClientRect();
          log.scrollTop += r.top - log.getBoundingClientRect().top - (was.gone ? -was.gone * r.height : was.down);
        }
      }, S.drawn);
      if (was) logHeld = null;
      logFoot();
    }).observe(log);
    // (a phone's keyboard comes: its box is lower)
    new ResizeObserver(() => {
      if (!denyAway) denyShown();
      logFoot();
    }).observe($("logLines"));
    new ResizeObserver(newWords).observe(document.querySelector(".chat-head"));
    const sizes = new ResizeObserver(itemTexts);
    for (const e of [".side", ".side > :first-child", ".chat", ".cols", ".top"]) sizes.observe(document.querySelector(e));
  }
  // (Needs you scrolls in the side panel, in one column with the page)
  for (const at of [document.querySelector(".side"), window]) at.addEventListener("scroll", itemTexts);
  addEventListener("resize", itemTexts);
  // (zoomed into the page, or a keyboard over it)
  for (const on of ["scroll", "resize"]) if (globalThis.visualViewport) visualViewport.addEventListener(on, itemTexts);
  $("newBtn").addEventListener("click", () => {
    // (what it brings under the pointer takes no second press, and what it passes isn't read)
    if (keyed || reducedMotion) heldRows(() => log.scrollTo({ top: logPlace(), behavior: "auto" }), true);
    else glide(() => log.scrollTo({ top: logPlace(), behavior: "smooth" }));
    unread = 0;
    // (the button goes: the focus to the message field)
    hide($("newBtn"), true);
  });
}

// The log's box keeps its height while a sentence or two lie over its foot (the
// log is padded inside by as much, so its end stays clear of them),
// and while growing would move what the owner is on (the chat's heading, a
// button on the stage): then it scrolls instead, and takes its height once
// that moves nothing. Also while a conversation loads in one column, where
// the message field and all of the page under it would go up and down with
// it: the log keeps the height it had, at the first load the most it takes
// (.first in desk.css), and gets its own together with the messages. Gives
// the change as steady() takes it: [the change, the same with the box held].
let logTimer = 0;
function logDrawn(change, stick) {
  const log = $("log");
  const h = log.getBoundingClientRect().height;
  clearTimeout(logTimer);
  const loads = S.hist === "loading";
  const keeps = loads && !log.classList.contains("first") && matchMedia("(max-width: 900px)").matches;
  const draw = (held) => {
    // (in the change itself: taken off before, what the owner is on would be measured where it never stood, and the page scrolled for it)
    if (!loads) log.classList.remove("first");
    change();
    const lines = $("logLines");
    lines.hidden = [...lines.children].every((p) => p.hidden);
    log.style.height = held || keeps || !lines.hidden ? h + "px" : "";
    log.style.paddingBottom = lines.hidden ? "" : lines.offsetHeight + 8 + "px";
    // (never up: what the owner has scrolled on to stays)
    if (stick() && logFar() > 0) log.scrollTop = logPlace();
    clearTimeout(logTimer);
    if (held) logTimer = setTimeout(renderChat, 400);
  };
  return [() => draw(false), () => draw(true)];
}

/** How the message `x` on its way reads in the chat: as harness's row of it will. (Withheld once it stays so: the answer itself closes the question.) */
const shownOf = (x) => (x.shown = x.shown && x.shown !== x.text ? x.shown : withoutSecret(x.text));

/** A message on its way to harness: the owner's row, marked, at the log's end. */
function pendingEl(p) {
  const li = el("li", "msg you pending");
  li.append(el("span", "who", "You, sending…"), bidi.text(optionsWhole(el("div", "text", shownOf(p)))));
  return li;
}

/** In the log while the conversation didn't load: that it didn't, and the way to ask again. */
function failedRow() {
  const li = el("li", "empty failed", "This conversation didn't load.");
  const again = el("button", "link", "Try again");
  again.type = "button";
  again.addEventListener("click", async () => {
    const had = document.activeElement === again;
    await loadHistory(true);
    // the button went with the line: the focus goes to the new one, or to the message field
    if (had && !again.isConnected) goTo($("log").querySelector(".failed button") || $("msg"));
  });
  li.append(again);
  return li;
}

/**
 * The log, changed in place: a message's row stays the same node until the
 * message changes, so a reply opened with "Show all" stays open and the
 * place read at stays. While the conversation loads the log is empty (and
 * says so when it takes a while), never another conversation's messages.
 * The owner's messages still on their way are its last rows, also while the
 * conversation loads or didn't load. `mine`: the
 * owner has just sent one, so the log goes to its end; else it stays at its
 * end when it was there, and says so over its foot when a message came in
 * below what is being read.
 */
function renderChat(mine) {
  const log = $("log");
  if (idlePress && idlePress.conv === S.conv && S.hist === "ok" && idlePress.last !== lastMsg()) idlePressOver();
  const atEnd = logNear();
  // the log isn't scrolled away from an item at its end that isn't read yet
  const tail = log.lastElementChild;
  const box = tail && tail.querySelector(".item:not(.gone)");
  const unseen = !!box && !isRead(box);
  const one = (sig, make) => [{ key: "state", sig, make }];
  const today = dayOf(Date.now() / 1000);
  const msgs = msgsNow();
  // what came of a press here, in place of the button: it comes into view, and doesn't lie in the fold of a long reply
  const came = S.hist !== "ok" ? [] : msgs.flatMap((m) => {
    const li = pushed.size ? msgRow(m.id) : null;
    const sent = li && li.of && li.of !== buttonsOf(m) && pushed.get(li.of);
    return sent && !sent.back && m.text !== sent.was && pressSeen(li, sent) ? [[m, sent.was]] : [];
  });
  for (const [m] of came) shownWhole.add(m.id);
  const waiting = S.pending.filter((x) => x.conv === S.conv).map((x) => ({ key: "p" + x.n, sig: shownOf(x), make: () => pendingEl(x) }));
  const rows = (S.hist === "loading" ? (S.histSlow ? one("loading", () => el("li", "empty", "Loading…")) : [])
    : S.hist === "failed" ? one("failed", failedRow)
    : msgs.length + waiting.length === 0 ? one("none", () => el("li", "empty", "No messages yet."))
    : (S.earlier ? [{ key: "earlier", sig: "", make: () => el("li", "empty", "Earlier messages aren't shown.") }] : []).concat(msgs.map((m) => {
      const it = msgItem(m);
      // (why its button did nothing: said in the line its buttons have, drawn with the row without them)
      const why = idlePress && idlePress.id === m.id && !(m.buttons && m.buttons.length) ? idlePress.text : "";
      return { key: "m" + m.id, sig: JSON.stringify([m, it ? itemSig(it) : "", S.who.name, today, when(m.at), why]), make: () => msgEl(m) };
    }))).concat(waiting);
  settled(...logDrawn(() => {
    // (only a message that is here still and has its outcome now: not one that scrolled out of the last fifty, nor another conversation's)
    if (S.hist === "ok") keepUsed(log, (box) => {
      const m = S.msgs.find((x) => "m" + x.id === rowOf(box).dataset.key);
      return !m || (!!msgItem(m) && sameItem(msgItem(m), box.it));
    });
    // The words typed in a row that goes now (another conversation is opened,
    // its message is out of the last fifty) are the item's: they go into its
    // field under Needs you, in this same task, so its other answers are
    // never on in between.
    const keys = new Set(rows.map((r) => r.key));
    const going = [...log.children].filter((li) => !li.dataset.hold && !keys.has(li.dataset.key));
    wordsLeft.push(...wordsOf(going.flatMap((li) => [...li.querySelectorAll(".item")])));
    sync(log, rows);
  }, () => mine === true || (atEnd && !(unseen && tail.isConnected && tail.nextSibling))));
  for (const [m, was] of came) outcomeShown(wordsNew(msgRow(m.id), m, was));
  if (wordsLeft.length && S.data) renderNeeds();
  // what came in below the place being read
  const last = S.hist === "ok" && msgs.length ? msgs[msgs.length - 1].id : null;
  if (newest !== null && last !== null && !logNear()) unread += msgs.filter((m) => m.id > newest && m.from !== "you").length;
  if (S.hist === "ok") newest = last === null ? 0 : Math.max(last, newest || 0);
  logFoot();
}

// In one column the chat's copy of an item has no field (desk.css): the words
// typed in it go into the one under Needs you as the window is made narrow.
function handWords() {
  const boxes = [...$("log").querySelectorAll(".item")].filter(typed);
  if (!boxes.length) return;
  wordsLeft.push(...wordsOf(boxes));
  for (const box of boxes) {
    box.querySelector(".answer input").value = "";
    inClear(box);
    // (a closed one stood for its words alone)
    if (!box.classList.contains("gone")) continue;
    rowOf(box).dataset.sig = "";
    delete rowOf(box).dataset.hold;
  }
  renderNeeds();
  renderChat();
}
// Nor has it its answers there: the focus goes from one of them, or from the
// field, to the same control under Needs you, or to the card's "Answer under
// Needs you" where there is none. Wide again that link goes, and the focus
// goes from it to the card. What came from the card goes back to it while the
// focus is still on it, and with it the words that stand in the field by then,
// typed before or since (`carried`: the control it went to, which of its
// item's that is, and where the side panel stood).
let carried = null;
let sideAt = 0;
const controls = (box) => [...box.querySelectorAll(".choices button, .choices input, .said .away")];
const boxesOf = (list, it) => [...list.querySelectorAll(".item")].filter((x) => keyOf(x.it) === keyOf(it));
// (the browser may let go of a control that the new layout doesn't draw
// before the page hears of that layout, by as much as a slow frame: `lost`)
const narrow = matchMedia("(max-width: 900px)");
let wasNarrow = narrow.matches; // what the page has heard of
let lost = null;
addEventListener("focusin", () => { lost = null; }, true);
addEventListener("focusout", (e) => { lost = narrow.matches !== wasNarrow && !e.target.getClientRects().length ? e.target : null; }, true);
// (there and back within that frame: it never hears of it)
addEventListener("resize", () => {
  if (lost && document.activeElement === document.body && lost.getClientRects().length) carry(lost);
});
/** The page's new layout takes the focus to `to`: it is in view, the caret where it was in its words, and its row is held as one that moved. */
function carry(to, caret) {
  const row = to.closest(".choices");
  to.focus({ preventScroll: true });
  if (caret) to.setSelectionRange(...caret);
  spot = { a: to, e: to, at: null, gone: 0, top: topOf(to) };
  toSpot();
  if (row) holdMoved(row, S.drawn);
}
narrow.addEventListener("change", (e) => {
  // (there and back within a frame: the browser tells once more of the layout it told of last)
  if (e.matches === wasNarrow) return;
  const on = document.activeElement;
  const had = on && on !== document.body ? on : lost;
  wasNarrow = e.matches;
  lost = null;
  const box = had && had.closest("#needs .item, #log .item");
  const nth = box ? controls(box).indexOf(had) : -1;
  const caret = nth >= 0 && had.matches("input") ? [had.selectionStart, had.selectionEnd, had.selectionDirection] : null;
  const came = carried;
  carried = null;
  if (!e.matches) {
    if (had && had.matches("#log .to-needs")) {
      box.tabIndex = -1;
      return carry(box);
    }
    if (!came || came.to !== had) return;
    const card = boxesOf($("log"), box.it).find((x) => !x.classList.contains("gone"));
    const to = card && controls(card)[came.nth];
    // (the card's own words are never written over)
    if (!to || typed(card)) return;
    const [from, field] = [box, card].map((x) => x.querySelector(".answer input"));
    if (from && field) {
      field.value = from.value;
      from.value = "";
      if (from.matches(".withheld")) withhold(card, 2000);
      inClear(box);
      worded(card);
    }
    heldRows(() => { document.querySelector(".side").scrollTop = came.side; }, S.drawn);
    return carry(to, caret);
  }
  const card = nth >= 0 && $("log").contains(box);
  const [shut, words, long] = card ? [box.classList.contains("gone"), typed(box), caret && had.value.length] : [];
  const there = () => card && boxesOf($("needs"), box.it).find((x) => x.classList.contains("gone") === shut);
  const own = there() && typed(there());
  handWords();
  if (!card) return;
  const to = there() && controls(there())[nth];
  if (!to) {
    const link = boxesOf($("log"), box.it).map((x) => x.querySelector(".to-needs")).find((x) => x && x.getClientRects().length);
    return carry(link || $("needsH"));
  }
  // (its words stand behind those that were in the field already, and so does the next letter)
  const by = caret ? to.value.length - (words ? long : 0) : 0;
  carry(to, caret && [caret[0] + by, caret[1] + by, caret[2]]);
  if (!shut && !own) carried = { to, nth, side: sideAt };
});

// The newest messages kept in the log (as many as harness gives of a
// conversation), and the most while older ones are being read: what is read
// is not dropped under the owner's eyes.
const KEPT = 50;
const MOST = 200;
function trimMsgs() {
  const over = S.msgs.length - (logStood() ? KEPT : MOST);
  if (over <= 0) return;
  S.msgs.splice(0, over);
  S.earlier = true;
}

/**
 * The open conversation's messages. `anew`: none of its messages are
 * showing (another conversation was open, or the page has just started), so
 * the log is emptied first, and says so if the load fails.
 */
async function loadHistory(anew) {
  const conv = S.conv;
  let slow = 0;
  if (anew) {
    S.msgs = [];
    S.earlier = false;
    S.hist = "loading";
    S.histSlow = false;
    newest = null;
    unread = 0;
    for (const li of $("log").children) delete li.dataset.hold;
    note("chatNote", "");
    renderChat();
    // a quick load shows nothing in between; a slow one says it is loading
    slow = setTimeout(() => {
      if (conv !== S.conv || S.hist !== "loading") return;
      S.histSlow = true;
      renderChat();
    }, 300);
  }
  try {
    const h = await api("history?conv=" + encodeURIComponent(conv));
    if (conv !== S.conv) return;
    const list = h.messages || [];
    // asked for again while older ones are being read: those stay before the new ones
    const same = S.hist === "ok" && !logStood() && list.length ? S.msgs.findIndex((m) => m.id === list[0].id && m.at === list[0].at && m.text === list[0].text) : -1;
    S.earlier = list.length >= KEPT || (same >= 0 && S.earlier);
    S.msgs = same > 0 ? S.msgs.slice(0, same).concat(list) : list;
    trimMsgs();
    S.hist = "ok";
    // a message harness has by now is its own row, not one still on its way
    for (const x of S.pending.filter((x) => x.sent && x.conv === conv)) {
      const m = S.msgs.slice(-8).find((m) => isRow(x, m));
      if (!m) continue;
      ownRow(x, m);
      S.pending = S.pending.filter((y) => y !== x);
    }
    note("chatNote", h.note || "");
    renderChat();
  } catch (e) {
    if (conv !== S.conv) return;
    if (e instanceof SignedOut) setLink("out");
    // messages already showing stay; with none, the log says it didn't load
    if (S.hist !== "ok") {
      S.hist = "failed";
      renderChat();
    }
  } finally {
    clearTimeout(slow);
    if (S.data) S.drawn = true;
  }
}

let seenTimer = 0;
function markSeen() {
  clearTimeout(seenTimer);
  const conv = S.conv;
  seenTimer = setTimeout(() => post("seen", { conv }).catch(() => {}), 400);
}

// ---- what is typed and not sent ----
//
// A draft for each conversation, in memory while the page is open (it is
// private text; how it goes with the tab: leaving, takeBack): the
// open one's is the message field itself, the others' wait here, as
// { text, head, why, does }. `head`: the refused messages the text starts with,
// in the order they were sent. `why`: the reason the last one was refused ("":
// none to say); null: nothing in it was refused. `does`: what the line over the
// field said that Enter answers or denies with it, as it left the field (or was
// sent); "": nothing.
const drafts = new Map();
// the open conversation's `head`
let fieldHead = "";
// the refusal said under the chat, { conv, why, said }: with another conversation opened it names its own
let refused = null;

function sayRefused(conv, why) {
  refused = { conv, why, said: "Not sent" + (conv === S.conv ? "" : " to " + titleOf(conv)) + (why === OVER ? "." : ": " + ended(why)) };
  note("composeNote", refused.said, true, [titleOf(conv)]);
  if (why === AWAY || why === GONE) awayNote(reasonOver);
}

/** The message field's text is `text` from now on. */
function setField(text) {
  $("msg").value = text;
  fieldHeight();
  sendOff();
}

/** The refusal that is said under the chat now, if one is. */
const refusalOn = () => (refused && $("composeNote").textContent === refused.said ? refused : null);

/** What the message field holds, as the draft of the open conversation `conv`; null: nothing. */
function openDraft(conv) {
  const on = refusalOn();
  // (that line may just have gone, and its half second not be over)
  const does = lineNow.conv !== conv ? "" : lineNow.does || (lineNow.hold && tooSoon(lineNow.at) ? "closed" : "");
  return $("msg").value.trim() ? { text: $("msg").value, head: fieldHead, why: on && on.conv === conv ? on.why : null, does } : null;
}

/** The conversation `was` was open, another is now: the field's text is kept for `was`, and the field has the open one's own. */
function swapDraft(was) {
  const own = openDraft(was);
  const on = refusalOn();
  const its = on && on.conv === was;
  if (own) drafts.set(was, own);
  const d = drafts.get(S.conv) || { text: "", head: "", why: null };
  drafts.delete(S.conv);
  fieldHead = d.head;
  // (words that had such a line go nowhere for half a second when it is another one now, or none)
  if (d.does) lineNow = { does: d.does, conv: S.conv, hold: true, at: Infinity, back: true };
  setField(d.text);
  if (d.why) sayRefused(S.conv, d.why);
  // (a refused text cleared by hand: nothing more to say of it)
  else if (its && !own) note("composeNote", "");
  else if (on) sayRefused(on.conv, on.why);
}

/** `text`, refused, back in `now`: after the refused ones it starts with, before what was typed since, each on a line of its own. */
function putBack(text, now, head) {
  const h = head && (now + "\n").startsWith(head + "\n") ? head + "\n" : "";
  const since = now.slice(h.length);
  return { head: h + text, text: h + text + (since ? "\n" + since : ""), at: h.length };
}

/** A message to `conv` was not sent: `text` goes back to that conversation's own draft, never into another's field. `does`: the item it was for, if it was for one. */
function unsent(conv, text, why, does) {
  const f = $("msg");
  if (conv === S.conv) {
    const typing = document.activeElement === f;
    const sel = [f.selectionStart, f.selectionEnd];
    const d = putBack(text, f.value, fieldHead);
    fieldHead = d.head;
    const since = !!f.value;
    // (they are back under a line that says what they do now: an Enter on its
    // way isn't for that, whatever opened while they were gone)
    meantAnew(true);
    setField(d.text);
    // (a second Enter right after it doesn't make a message of a no)
    if (does) lineAnew(true);
    // the caret stays in what is being typed
    if (typing && since) f.setSelectionRange(...sel.map((n) => (n < d.at ? n : n + text.length + 1)));
  } else if (S.data && !listed(conv)) {
    return showLost(conv, text);
  } else {
    const had = drafts.get(conv) || { text: "", head: "" };
    drafts.set(conv, { ...putBack(text, had.text, had.head), why, does: does || had.does });
    renderTopics();
  }
  if (why) sayRefused(conv, why);
}

/** Whether harness has the conversation `conv` ("main" always is there). */
const listed = (conv) => conv === "main" || S.convs.some((c) => c.name === conv);

// the conversations' titles, also of the ones that are gone
const titles = new Map();
const titleOf = (conv) => titles.get(conv) || conv;

/** The drafts of conversations that are gone are put under the chat. */
function lostDrafts() {
  for (const [conv, d] of drafts) {
    if (listed(conv)) continue;
    drafts.delete(conv);
    showLost(conv, d.text);
  }
}

/** What was typed to a conversation that is gone: under the chat, to read and to copy, until it is dismissed. */
function showLost(conv, text) {
  const box = $("stray");
  const row = el("div");
  row.lost = { conv, text };
  const words = putProse(el("div", "words"), text);
  const acts = el("div", "actions");
  const b = el("button", "link", "Dismiss");
  b.type = "button";
  acts.append(b);
  const why = el("p");
  put(why, "Not sent to " + titleOf(conv) + ": no conversation has that name now.", [titleOf(conv)]);
  row.append(why, words, acts);
  // (the rows move: a press already on its way must not put another one away)
  const still = () => { for (const r of box.querySelectorAll(".actions")) hold(r, true); };
  b.addEventListener("click", () => {
    if (unsettled(b)) return;
    goTo($("msg"));
    settled(() => {
      row.remove();
      box.hidden = !box.childElementCount;
    });
    still();
  });
  settled(() => {
    box.append(row);
    box.hidden = false;
  });
  // the keyboard can scroll a long one
  if (words.scrollHeight > words.clientHeight + 1) words.tabIndex = 0;
  still();
}

// What is typed and not sent goes with the tab. The page is loaded anew after
// an app was open and, in the desk app, after harness started again: as it is
// left it puts the drafts, what stands under the chat, the words in the
// fields of items, "Your own words" of Settings not saved and a recording
// that was refused in sessionStorage, under this one key, and only when
// there are any. The next desk in the tab takes them back and the key is
// gone at once. Never in localStorage, and never while the page is open;
// what is typed on the card of a question for a secret never at all.
// (An app's frame has no origin and can't read it.)
const LEFT = "desk.unsent";
// The conversation the tab was on, for "Desk" in an app's header (shell.js:
// deskLink): its name alone, put there as the page is left.
const CAME = "desk.conv";
// the words of items that came with the tab, until harness's facts say what became of the items, and those of rows that have just gone from the log: { it, words, said, sent, held }
const wordsLeft = [];
/** The words typed in the fields of `boxes`, as wordsLeft has them: `said`, what a closed box's line says; `held`, sent and withheld. */
function wordsOf(boxes) {
  const closed = (box) => box.classList.contains("gone");
  // (harness has taken it: nothing is unsent)
  return [...boxes].filter((box) => typed(box) && (closed(box) || !wasTaken(box.it)))
    .map((box) => ({ it: box.it, words: box.querySelector(".answer input").value, said: closed(box) ? saidOf(box).firstChild.data : "", sent: box.classList.contains("sent"), held: !!box.querySelector(".answer input.withheld") }));
}
// what this page itself has put under the key, as it was left last
let putAway = null;
// the page is about to be loaded anew for what is under the key now
let stale = false;

function leaving() {
  if (stale) return;
  try { sessionStorage.setItem(CAME, S.conv); } catch (_) {}
  const open = openDraft(S.conv);
  const texts = {
    drafts: [...(open ? [[S.conv, open]] : []), ...drafts].map(([conv, d]) => [conv, titleOf(conv), d]),
    lost: [...$("stray").children].map((row) => [row.lost.conv, titleOf(row.lost.conv), row.lost.text]),
    // (of an answer to a question for a secret: only that it was on its way)
    items: [...wordsLeft, ...wordsOf(document.querySelectorAll("#needs .item, #log .item"))].map((w) => (w.it.secret ? { ...w, words: "" } : w)).filter((w) => w.words || w.held),
    own: ownLeft(),
    // (on their way: whether harness has them isn't known here)
    way: S.pending.filter((x) => !x.sent).map((x) => [x.conv, titleOf(x.conv), x.text, x.after, shownOf(x), x.does]),
  };
  const r = recKept && recKept.why && recKept.data ? recKept : null;
  const rec = r && { conv: r.conv, title: titleOf(r.conv), type: r.type, full: r.full, why: r.why, data: r.data };
  putAway = null;
  if (rec && keepLeft({ ...texts, rec })) return;
  // (without the recording: there is none, or no room for it)
  if (texts.drafts.length + texts.lost.length + texts.items.length + texts.way.length || texts.own !== null) keepLeft(texts);
}

/** False: the browser's storage is full, or there is none. */
function keepLeft(what) {
  try {
    const text = JSON.stringify(what);
    sessionStorage.setItem(LEFT, text);
    putAway = text;
    return true;
  } catch (_) {
    return false;
  }
}

/** What the last desk in this tab was left with, back in its places. It sends, answers and focuses nothing. */
function takeBack() {
  try {
    const text = sessionStorage.getItem(LEFT);
    sessionStorage.removeItem(LEFT);
    const left = JSON.parse(text);
    if (!left) return;
    // (an app's page that put its words there writes only the lists it knows: shell.js, unsent)
    const list = (name) => Array.isArray(left[name]) ? left[name] : [];
    for (const [conv, title, d] of list("drafts")) {
      titles.set(conv, title);
      drafts.set(conv, d);
    }
    // (typed before this script ran: after what comes back)
    const early = $("msg").value;
    setField("");
    swapDraft("");
    const own = $("msg").value;
    if (early && early !== own) setField(own ? own + "\n" + early : early);
    for (const [conv, title, lost] of list("lost")) {
      titles.set(conv, title);
      showLost(conv, lost);
    }
    for (const [conv, title, text, after, shown, does] of list("way")) {
      titles.set(conv, title);
      S.pending.push({ n: ++pendingN, conv, text, after, shown, does, sent: false, left: true });
    }
    if (list("way").length) setTimeout(wayLooked, 1500, 4);
    wordsLeft.push(...list("items").filter((w) => w.it.id && (w.words || w.held)));
    if (typeof left.own === "string") ownBack = left.own;
    if (!left.rec) return;
    const { title, ...r } = left.rec;
    titles.set(r.conv, title);
    recKept = { ...r, blob: new Blob([Uint8Array.from(atob(r.data), (c) => c.charCodeAt(0))], { type: r.type }) };
    recSay();
  } catch (_) {}
}

// whether the items seen here ask for a secret, by their numbers (harness says it of open ones only)
const secrets = new Map();
/** What stands behind `/answer` in `text`, also where no blank does; null: another command, or none. */
function behindAnswer(text) {
  const m = /^\/answer(?:@\S*)?([^]*)$/i.exec(text);
  return m && m[1].trim();
}

/**
 * The message `text` as harness will keep it: of an answer by command to a
 * question for a secret no more than "/answer 14 (withheld)". While such a
 * question is open, what no open item has as its number may be the secret,
 * or a part of it: "/answer (withheld)"; so may what follows a slip in the
 * command's name: "/anser (withheld)". What isn't known here is withheld as
 * well, until harness's own row says: which other commands there are, and
 * what a number this page hasn't seen asked for.
 */
function withoutSecret(text) {
  if (text[0] !== "/") return text;
  const waits = !S.data || S.items.some((it) => it.secret), behind = behindAnswer(text);
  if (behind === null) {
    const word = /^\/[a-z]*/i.exec(text)[0];
    return waits && word !== text ? word + " (withheld)" : text;
  }
  const [, first, rest] = /^(\S*)\s*([^]*)$/.exec(behind);
  if (!first) return text;
  // (digits are the number also before what doesn't end one for harness, as a blank, a wide or a no-break space does)
  const slip = /^(\+?\d+)[^\d \t\r\n\u00a0\u2000-\u200a\u202f\u3000]/.exec(behind)?.[1];
  if (waits && !S.items.some((it) => String(it.id) === (slip || first))) return "/answer (withheld)";
  const asks = slip && (waits || secrets.get(Number(slip)));
  if (slip && asks !== false) return asks ? "/answer " + slip + " (withheld)" : "/answer (withheld)";
  // (harness reads "014", "+14" and "1_4" as 14)
  const id = /^\+?\d[\d_]*$/.test(first) ? Number(first.replace(/\D/g, "")) : null;
  if (id === null || !rest || secrets.get(id) === false) return text;
  return secrets.get(id) ? "/answer " + first + " (withheld)" : "/answer (withheld)";
}

/**
 * Whether `row`, a message as harness keeps it, is the one sent as `text`:
 * it keeps the first 16 KB, a stored secret in it as [secret:NAME], and of
 * what may answer a question for a secret no more than the command's word
 * and the item's number: "/answer 14 (withheld)", "/anser (withheld)".
 */
function sameWords(row, text) {
  if (row === text) return true;
  const withheld = /^(\/[a-z]*)(?: (\S+))? \(withheld\)$/i.exec(row);
  if (withheld) {
    const behind = behindAnswer(text);
    if (behind === null) return !withheld[2] && /^(\/[a-z]*)?/i.exec(text)[0] === withheld[1];
    return withheld[1] === "/answer" && (!withheld[2] || [behind.split(/\s+/)[0], /^\+?\d*/.exec(behind)[0]].includes(withheld[2]));
  }
  const cut = row.length > 4000 && new TextEncoder().encode(row).length > 16380;
  const parts = row.split(/\[secret:[^\]\s]+\]/);
  if (!text.startsWith(parts[0])) return false;
  let at = parts[0].length;
  for (const [i, part] of parts.entries()) {
    if (!i) continue;
    // (the last piece is the text's end, unless that is cut off)
    const next = i === parts.length - 1 && !cut ? text.length - part.length : text.indexOf(part || " ", at + 1);
    if (next <= at || !text.startsWith(part, next) || /\s/.test(text.slice(at, next))) return false;
    at = next + part.length;
  }
  return cut || at === text.length;
}

// Whether harness's row `m` is the message `x`: one it had before `x` was sent is another.
const isRow = (x, m) => m.from === "you" && (x.row ? m.id === x.row : m.id > (x.after || 0)) && sameWords(m.text, x.text);

/** It is: another one still on its way with the same words is a later one. */
function ownRow(x, m) {
  x.row = m.id;
  for (const y of S.pending) if (y !== x && y.conv === x.conv && shownOf(y) === shownOf(x) && !(y.after >= m.id)) y.after = m.id;
}

/**
 * What became of the messages that were on their way as the last desk in
 * this tab was left: its own request ended with it, so harness's history
 * says; as of an answer that is withheld, when the reply to it was lost. One
 * that isn't there after `looks` looks was not sent: back in its field or
 * draft. (Harness writes a message down before it says it has it.)
 */
async function wayLooked(looks) {
  const mine = S.pending.filter((x) => x.left);
  if (!mine.length) return;
  let all = link === "ok" && S.drawn;
  const out = [];
  for (const conv of all ? new Set(mine.map((x) => x.conv)) : []) {
    let has = [];
    if (listed(conv)) {
      try {
        has = (await api("history?conv=" + encodeURIComponent(conv))).messages.filter((m) => m.from === "you");
      } catch (_) {
        all = false;
        continue;
      }
    }
    for (const x of mine.filter((x) => x.conv === conv)) {
      // one it had before is another message, and two alike are two (null: what it had wasn't known here)
      const i = has.findIndex((m) => isRow(x, m));
      if (i >= 0) ownRow(x, has.splice(i, 1)[0]);
      if (i < 0) out.push(x);
      else if (conv === S.conv) x.sent = true;
      else S.pending = S.pending.filter((y) => y !== x);
    }
  }
  if (mine.some((x) => x.sent && S.pending.includes(x))) loadHistory(false);
  if (all && looks <= 1) {
    for (const x of out) {
      // (its own row has come meanwhile)
      if (!S.pending.includes(x)) continue;
      S.pending = S.pending.filter((y) => y !== x);
      renderChat();
      unsent(x.conv, x.text, x.why || "the page was reloaded before harness had it", x.does);
    }
  } else setTimeout(wayLooked, 2000, all ? looks - 1 : looks);
}

addEventListener("pagehide", leaving);

// The browser may keep the page whole and show it again (Back). Its words are
// in it still, and the key is removed; unless another desk had them meanwhile
// (they are sent by now, or there are more of them): then it is loaded anew.
addEventListener("pageshow", (e) => {
  if (!e.persisted) return;
  let now = null;
  try {
    now = sessionStorage.getItem(LEFT);
    if (now === putAway) sessionStorage.removeItem(LEFT);
  } catch (_) {}
  if (now === putAway) return;
  stale = true;
  location.reload();
});

// Only a recording can't always go with the tab: while one runs, and with a
// refused one that is too big, the browser asks before the page is left.
addEventListener("beforeunload", (e) => {
  if (!recNow && !(recKept && recKept.why && !recKept.data)) return;
  e.preventDefault();
  e.returnValue = "";
});

/** The page's address names the open conversation. */
function address() {
  try {
    history.replaceState(null, "", "#" + encodeURIComponent(S.conv));
  } catch (_) {}
}

// Another one named in the address of the open page: it is opened, as from
// the list. One that isn't there leaves the open one, and its name there.
// (The browser goes to the part of the page with such an id, where there is
// one: the page and its side panel are put back, and in one column a
// conversation that opens is in sight.)
const placeWas = { side: 0, page: 0 };
function inPlace() {
  document.querySelector(".side").scrollTop = placeWas.side;
  window.scrollTo(0, placeWas.page);
}
addEventListener("popstate", () => {
  placeWas.side = document.querySelector(".side").scrollTop;
  placeWas.page = window.scrollY;
  requestAnimationFrame(inPlace);
});
addEventListener("hashchange", () => {
  inPlace();
  if (window.matchMedia("(max-width: 900px)").matches) {
    placeWas.page = 0;
    toFirstScreen();
  }
  let to = "";
  try {
    to = decodeURIComponent(location.hash.slice(1)) || "main";
  } catch (_) {}
  if (to && to !== S.conv && (!S.data || listed(to))) openConv(to);
  else address();
});

/** The page goes to its first screen at once, by itself: what that passes isn't read, and the answers it moves are held. */
const toFirstScreen = () => heldRows(() => window.scrollTo(0, 0), true);

/** Opens the conversation `name`. `fromList`: pressed under Conversations. */
async function openConv(name, fromList) {
  // In one column the chat is above the lists, out of sight from them: the
  // page goes back to its first screen (the avatar, the chat, the message
  // field) and the focus to the chat's heading.
  if (fromList && window.matchMedia("(max-width: 900px)").matches) {
    if (keyed || reducedMotion) toFirstScreen();
    else glide(() => window.scrollTo({ top: 0, behavior: "smooth" }));
    $("chatTitle").focus({ preventScroll: true });
  } else if (fromList && !keyed && window.matchMedia("(pointer: fine)").matches) {
    // pressed with the mouse beside the chat: what is typed next is for it, as
    // after Send. (From the keyboard the focus stays in the list; a finger's
    // press brings no keyboard up over the page.)
    goTo($("msg"));
  }
  // the one that is open, and shown: nothing more to do
  if (name === S.conv && S.hist === "ok") return;
  const was = S.conv;
  S.conv = name;
  if (was !== name) swapDraft(was);
  recSay();
  address();
  const c = S.convs.find((x) => x.name === name);
  if (c) c.news = false;
  renderHeader();
  renderTopics();
  await loadHistory(true);
  markSeen();
}

/** The field's placeholder names who is written to where that fits on the field's one line; else it is "Message". */
let ruler = null;
function msgPlaceholder() {
  const f = $("msg");
  const whole = S.who.name ? "Message " + S.who.name : "Message";
  const s = getComputedStyle(f);
  ruler = ruler || document.createElement("canvas").getContext("2d");
  ruler.font = s.fontWeight + " " + s.fontSize + " " + s.fontFamily;
  const to = !f.clientWidth || ruler.measureText(whole).width <= f.clientWidth ? whole : "Message";
  if (f.placeholder !== to) f.placeholder = to;
}
if (globalThis.ResizeObserver) new ResizeObserver(msgPlaceholder).observe($("msg"));

// The message field: one line, growing with its lines to five whole ones (its
// greatest height, also in desk.css; then it scrolls). Enter sends,
// Shift+Enter starts a new line; the line breaks of what is typed or pasted
// are sent as they are.
const FIELD_MAX = 130;
function fieldHeight() {
  const f = $("msg");
  // (in one column what is under it moves with it)
  heldRows(() => {
    f.style.height = "";
    if (f.scrollHeight > f.clientHeight + 1) f.style.height = Math.min(f.scrollHeight, FIELD_MAX) + "px";
  }, S.drawn);
}
// (a button that comes or goes beside it, or the window, makes it narrower or wider)
if (globalThis.ResizeObserver) {
  let width = $("msg").clientWidth;
  new ResizeObserver(() => {
    if ($("msg").clientWidth === width) return;
    width = $("msg").clientWidth;
    requestAnimationFrame(fieldHeight);
  }).observe($("msg"));
}
$("msg").addEventListener("input", () => {
  fieldHeight();
  // typed at the end: to the very end, so the first line in view is a whole one
  if ($("msg").selectionStart === $("msg").value.length) $("msg").scrollTop = $("msg").scrollHeight;
  sendOff();
  if (denyAway) denyShown();
});
$("msg").addEventListener("keydown", (e) => {
  if (e.key !== "Enter" || e.shiftKey || composing(e)) return;
  e.preventDefault();
  // (a key still held down from a button that has just gone, its focus now here, sends nothing)
  if (e.repeat) return;
  // (this key is the press, not the last click: that one may have been long before)
  presses = [];
  sendMessage();
});
addEventListener("resize", fieldHeight);

$("compose").addEventListener("submit", (e) => {
  e.preventDefault();
  sendMessage();
  // (a press on Send leaves the focus on it: back to the field, for the next message)
  goTo($("msg"));
});

let pendingN = 0;
// Words for an item that harness may have taken (its answer was lost), back in
// the field: { conv, text, to }. The same words sent again are for that item
// and no other: harness takes them or says that it is closed. So until the
// line over the field has said for its half second what else they do (turned).
let resend = null;
/** The item `text` was for when its reply was lost, exactly as it was sent; null: other words, or another conversation. */
const resentTo = (text) => (resend && resend.conv === S.conv && resend.text === text ? resend.to : null);
/** The item the words `text`, sent now, are for, as the line over the field says it: its { key } and what names it, { denies | answers, created }; null: a message. */
function namedBy(text) {
  if (text[0] === "/") return null;
  const again = resentTo(text);
  if (again && !lineStood()) return again;
  const by = (m) => !!m.it && m.read && m.it.conversation === S.conv && !tooSoon(m.at);
  if (by(denied)) return { key: denied.key, names: { denies: denied.it.id, created: denied.it.created } };
  if (by(meant)) return { key: meant.key, names: { answers: meant.it.id, created: meant.it.created } };
  return null;
}

/**
 * Sends what is in the message field. It is in the chat at once, marked as
 * on its way, until harness has it (its own row then takes the marked one's
 * place). Not sent, it is back in its own conversation's field or draft,
 * before anything typed since, and the reason is said (unsent).
 */
async function sendMessage() {
  const input = $("msg");
  const text = input.value.trim();
  if (!text || noSend()) return;
  const to = namedBy(text);
  if (lineDue(text, to)) return;
  fieldHead = "";
  setField("");
  note("composeNote", "");
  note("voiceNote", "");
  if (to) {
    meantSent = to.key;
    // (its line went with these words: the next ones are held by none)
    lineNow = { does: "", conv: S.conv, hold: false, at: 0 };
  }
  resend = null;
  const mine = { n: ++pendingN, conv: S.conv, text, after: S.hist === "ok" ? (S.msgs.at(-1) || { id: 0 }).id : null, does: to ? to.key : "", sent: false };
  S.pending.push(mine);
  renderChat(true);
  const drop = () => {
    const i = S.pending.indexOf(mine);
    if (i >= 0) S.pending.splice(i, 1);
    return i >= 0;
  };
  let unmade = false;
  try {
    await post("send", { conv: mine.conv, text, ...(to && to.names) });
    mine.sent = true;
    // harness's own row comes with the feed; should the feed be slow, the history has it
    setTimeout(() => {
      if (S.pending.includes(mine)) loadHistory(false).then(() => drop() && renderChat());
    }, 3000);
  } catch (err) {
    // (signed out: the bar says why)
    const out = err instanceof SignedOut;
    // (the words of an answer that is withheld don't come back while harness may have them: its history says)
    if (!out && !err.own && shownOf(mine) !== text) {
      Object.assign(mine, { left: true, why: err.message });
      setTimeout(wayLooked, 500, 2);
      return;
    }
    drop();
    renderChat();
    // (only harness's own words say that nothing came of it)
    if (to && !out && !err.own) resend = { conv: mine.conv, text, to };
    unsent(mine.conv, text, out ? "" : err.message, mine.does);
    if (out) setLink("out");
    unmade = err.status === 409;
  }
  // (still open by the facts read after it: it is answered as before. Refused:
  // something opened or closed that the page didn't know of)
  if (to || unmade) loadState().then(() => {
    if (to && meantSent === to.key) meantSent = "";
    sayDenies();
  });
}
// The floating window ([desk] float): opened by the app when the page
// says so, at each load of the page and at each press. Closed by its own
// button or Alt+F4, the app tells this page (deskFloat), which writes it.
let floatSaid = null;
// (closed there while harness still has it on: what harness says of it opens nothing, until it has it off or the button is pressed)
let floatShut = false;
function sayFloat() {
  const on = !!S.settings.float;
  if (!canFloat || floatSaid === on) return;
  floatSaid = on;
  bridge({ float: on });
}
$("floatBtn").addEventListener("click", async () => {
  const on = !S.settings.float;
  S.settings.float = on;
  renderHeader();
  sayFloat();
  try {
    await inTurn("float", () => post("settings", { float: on }));
    floatShut = false;
  } catch (err) {
    // (not kept: the button and the window are as they were; broken off, the next facts say)
    if (!(err instanceof BrokeOff)) S.settings.float = !on;
    renderHeader();
    sayFloat();
    if (!(err instanceof SignedOut)) note("composeNote", notChanged(err), true);
  }
});
window.deskFloat = (on) => {
  S.settings.float = !!on;
  floatSaid = !!on;
  renderHeader();
  inTurn("float", () => post("settings", { float: !!on })).then(() => {
    floatShut = false;
  }, (err) => {
    floatShut = !on;
    // (the button was pressed since: what comes of that counts)
    if (!(err instanceof SignedOut) && !queues.has("float")) note("composeNote", notChanged(err), true);
  });
};

// off in the page as served: before this script ran, the form would have
// gone to the server and the text been lost
$("sendBtn").disabled = false;
sendOff();

/**
 * Runs `job` for a press on the button `b`; presses meanwhile are let go.
 * Off by aria-disabled, not the attribute: the focus stays on the button.
 */
async function once(b, job) {
  if (b.getAttribute("aria-disabled") === "true") return;
  b.setAttribute("aria-disabled", "true");
  try {
    await job();
  } finally {
    b.removeAttribute("aria-disabled");
    renderOff();
  }
}

// Stop: what /stop does, from the button beside Send while anything runs.
// (`control`: a button's command, not the owner's words; harness answers it
// in the chat and leaves the command itself out of it.)
$("stopBtn").addEventListener("click", () => once($("stopBtn"), async () => {
  note("composeNote", "");
  try {
    await post("send", { conv: S.conv, text: "/stop", control: true });
  } catch (err) {
    if (err instanceof SignedOut) setLink("out");
    else note("composeNote", "Not stopped: " + ended(err.message), true);
  }
}));

// Deep research: /deep on or /deep off in the open conversation;
// harness's answer comes into the chat and the state brings the switch's
// place back from harness's own setting. One press at a time; the switch
// keeps the focus while harness answers.
$("deepBtn").addEventListener("click", async () => {
  if (deepPending) return;
  const b = $("deepBtn");
  const on = b.getAttribute("aria-checked") !== "true";
  deepPending = true;
  b.setAttribute("aria-checked", String(on));
  note("composeNote", "");
  try {
    await post("send", { conv: S.conv, text: on ? "/deep on" : "/deep off", control: true });
  } catch (err) {
    // (nothing was changed: it goes back at once, whether harness's facts can be read or not)
    deepPending = false;
    renderHeader();
    if (err instanceof SignedOut) setLink("out");
    else note("composeNote", notChanged(err), true);
  }
  deepPending = false;
  loadState();
});

// What Deep research does is behind the "i" beside the switch. Its bubble
// lies over the log, under the head's row, and is shut as Settings' are
// (Escape, a press or the focus elsewhere); only its place is its own, so
// this takes the press before the listener that places the dialog's.
$("deepInfoBtn").addEventListener("click", (e) => {
  e.stopImmediatePropagation();
  const b = $("deepInfoBtn");
  const open = bubbleOf === b;
  closeBubble();
  if (open) return;
  const bubble = $("deepInfo");
  bubble.hidden = false;
  b.setAttribute("aria-expanded", "true");
  bubbleOf = b;
  // from the pointer it grows from its "i"; from the keyboard it is there at once
  const box = bubble.getBoundingClientRect();
  const from = b.getBoundingClientRect();
  bubble.style.transformOrigin = Math.round(from.left + from.width / 2 - box.left) + "px 0";
  // (in a low window its place is under the edge)
  if (box.bottom > innerHeight) heldRows(() => bubble.scrollIntoView({ block: "nearest" }), true);
  bubble.classList.toggle("pop", e.detail > 0);
});

// The link is there while something waits; one that has the focus stays until
// the focus has left it, or the keyboard would stand nowhere.
function skipWord() {
  const e = $("skipNeeds");
  e.hidden = !S.items.length && document.activeElement !== e;
}
$("skipNeeds").addEventListener("blur", () => setTimeout(skipWord, 0));
// past the top bar and the chat, to what waits: the heading, never an answer
$("skipNeeds").addEventListener("click", (e) => {
  e.preventDefault();
  heldRows(() => $("needsH").scrollIntoView({ block: "start" }), true);
  $("needsH").focus({ preventScroll: true });
});

// A screen reader hears a new reply once, whole and without its marks, when it
// arrives; the log itself says nothing. Replies that come together are said
// together, in order.
let arrived = [];
function announce(m) {
  const p = $("said");
  const text = words(m);
  arrived.push((S.who.name || "Gweyn Harness") + " said: " + (text.length > 600 ? text.slice(0, 600) + "…" : text));
  if (arrived.length > 1) return;
  p.textContent = "";
  setTimeout(() => {
    p.textContent = arrived.join("\n");
    arrived = [];
  }, 60);
}

// ---- the voice: speaking replies, and the microphone ----

// spoken by the avatar, or with none chosen by a voice alone
const plainVoice = createVoice();
const voice = () => S.avatar || plainVoice;

function speakable(m, live) {
  if (!live || m.from !== "harness" || S.muted) return false;
  if (S.settings.speak === "off" || speakHas === "off") return false;
  if (m.urgent) return true;
  if (S.quiet.now) return false;
  return true;
}

async function speakNext() {
  // (nothing is read into an open microphone: what waits is read once the recording has ended)
  if (S.speaking || opening || recorder) return;
  // (nor while who reads is being changed: harness's answer goes on with it, or "Off" ends it)
  if (speakSent.length > 0) return;
  const m = S.speakQueue.shift();
  if (!m) return;
  await speakMsg(m, m.conv);
  speakNext();
}

async function speakMsg(m, conv) {
  // muting, or a later reply, ends this one even while its voice is still on the way
  const turn = ++S.speakTurn;
  S.speaking = true;
  S.lastSpoken = m;
  if (conv) S.speakingConv = conv;
  putProse($("captionText"), spoken(m));
  renderCard();
  try {
    if (S.settings.speak === "browser") {
      await voice().speak({ text: spoken(m), browser: true });
    } else {
      const r = await fetch(API + "speech", { method: "POST", credentials: "same-origin", headers: { "content-type": "application/json" }, body: JSON.stringify({ id: m.id }) }).catch(() => {
        // (the browser's own words for this say nothing)
        throw new NoAnswer(AWAY);
      });
      if (r.status === 401) {
        reenter();
        throw new SignedOut("signed out");
      }
      // (it may be "Off", chosen in another window or answered a moment later: then there is nothing to say)
      if (r.status === 409 && turn === S.speakTurn) await loadState();
      const audio = await readAnswer(r, ANSWERS.speech);
      if (turn !== S.speakTurn) return;
      // the audio itself: the page may fetch only harness, not a blob: address
      await voice().speak({ text: spoken(m), audio });
    }
    if ($("voiceNote").textContent.startsWith("Not read aloud: ")) note("voiceNote", "");
  } catch (err) {
    // said under the chat, in the provider's words as harness put them, on a line of its own: "Not sent" stays
    if (turn === S.speakTurn && !(err instanceof SignedOut)) note("voiceNote", "Not read aloud: " + ended((err && err.message) || "the voice didn't play."), true);
  } finally {
    if (turn === S.speakTurn) {
      S.speaking = false;
      $("captionText").textContent = "";
      renderCard();
    }
  }
}

/** Ends the reading of the reply being read (not of the ones after it). */
function stopReading() {
  S.speakTurn++;
  plainVoice.stop();
  if (S.avatar) S.avatar.stop();
  S.speaking = false;
  $("captionText").textContent = "";
  renderCard();
}

/** harness has "Off", chosen here or in another window: what is read ends, what waits is dropped, and what was said of a reading goes. */
function readingOff() {
  S.speakQueue = [];
  if (S.speaking) stopReading();
  if ($("voiceNote").textContent.startsWith("Not read aloud: ")) note("voiceNote", "");
}

// The card's button for the reading. While a reply is read: "Stop reading",
// which ends that reply only (the next one waiting is read; Mute is for all
// of them). Else "Play the reply": the last one read, from its start.
$("replayBtn").addEventListener("click", () => {
  if (unsettled($("replayBtn"))) return;
  if (S.speaking) {
    stopReading();
    return void speakNext();
  }
  if (!S.lastSpoken) return;
  voice().stop();
  speakMsg(S.lastSpoken).then(speakNext);
});

// Stop on the strip: /live stop, said in the session's conversation. When
// it didn't get there the strip says so, in place of the last action.
$("liveStop").addEventListener("click", () => once($("liveStop"), async () => {
  if (!S.live) return;
  const was = { of: liveOf(S.live), how: liveHow(S.live), at: performance.now(), over: false };
  liveSaid = "";
  try {
    await post("send", { conv: S.live.conv, text: "/live stop", control: true });
  } catch (err) {
    if (err instanceof SignedOut) setLink("out");
    else {
      const said = liveSaid = "Not stopped: " + ended(err.message);
      liveWas = was;
      if (err instanceof NoAnswer) awayNote(() => { if (liveSaid === said) { liveSaid = ""; renderLive(); } });
    }
  }
  renderLive();
}));

$("muteBtn").addEventListener("click", () => {
  S.muted = !S.muted;
  try {
    localStorage.setItem("desk.muted", S.muted ? "1" : "0");
  } catch (_) {}
  if (S.muted) {
    S.speakQueue = [];
    // not left waiting on a voice that was stopped
    stopReading();
  }
  renderHeader();
});

let recorder = null;
// the microphone is being opened
let opening = false;
// the recording running now: { conv, brief, started }
let recNow = null;
// the last recording harness has not taken yet: { conv, blob, type, full, why }
// (`why`: it was refused, else it is on its way), until harness has it,
// another is started or it is dismissed. In memory while the page is open;
// refused, it goes with the tab (leaving) as `data`, if that is 2 MB or less.
let recKept = null;
const REC_MOST = 2 * 1024 * 1024;
/** Whether a recording for `conv` was refused and waits. */
const recUnsent = (conv) => !!recKept && !!recKept.why && recKept.conv === conv;

/** The refused recording `r` as text, made now: there is no time for it as the page is left. */
function recText(r) {
  if (r.data || Math.ceil(r.blob.size / 3) * 4 > REC_MOST) return;
  const file = new FileReader();
  file.addEventListener("load", () => { r.data = file.result.slice(file.result.lastIndexOf(",") + 1); });
  file.readAsDataURL(r.blob);
}
const NO_MIC = "The microphone isn't available.";

/** The recording's own line over the log's foot (no other sentence clears it): what runs, is sent or was refused, and for which conversation unless that is the open one. */
function recSay() {
  const p = $("recNote");
  const r = recNow || recKept;
  const other = r && r.conv !== S.conv ? titleOf(r.conv) : "";
  const text = !r ? ""
    : recNow ? "Recording" + (other && " for " + other) + (r.brief ? " while the key is held…" : "…")
    : r.why ? "Recording not sent" + (other && " to " + other) + ": " + ended(r.why)
    : (r.full ? "Stopped at 2 minutes. " : "") + "Transcribing" + (other && " for " + other) + "…";
  if (p.dataset.text === text) return;
  p.dataset.text = text;
  // (its button went: the focus to the message field)
  if (p.contains(document.activeElement)) goTo($("msg"));
  overLog(() => {
    noteNow("recNote", text, !recNow && !!r && !!r.why);
    if (recNow) p.append(recTime());
    if (!recNow && r && r.why) p.append(recActions(r));
  }, p);
  // (its conversation's row says it too)
  renderTopics();
}

/** The time a recording has run: beside the words, and not read out second by second. */
function recTime() {
  const time = el("span");
  time.id = "recTime";
  time.setAttribute("aria-hidden", "true");
  recTick(time);
  return time;
}
function recTick(time) {
  const sec = recNow ? Math.floor((Date.now() - recNow.started) / 1000) : 0;
  if (time) time.textContent = " " + Math.floor(sec / 60) + ":" + String(sec % 60).padStart(2, "0");
}

/** For a recording that was refused: sending the same one again, or letting it go. */
function recActions(r) {
  const row = el("span", "actions");
  for (const [label, does] of [["Try again", () => sendRecording(r)], ["Dismiss", () => { recKept = null; recSay(); }]]) {
    const b = el("button", "link", label);
    b.type = "button";
    b.addEventListener("click", () => { if (!unsettled(b)) does(); });
    row.append(b);
  }
  hold(row, true);
  return row;
}

/** Sends the recording `r` to be transcribed, to the conversation it was started in. */
async function sendRecording(r) {
  r.why = "";
  recSay();
  try {
    await api("voice?conv=" + encodeURIComponent(r.conv), { method: "POST", headers: { "content-type": r.type }, body: r.blob });
    if (recKept === r) recKept = null;
    recSay();
    if (!r.full) return;
    const sent = "Sent after 2 minutes.";
    note("voiceNote", sent);
    setTimeout(() => { if ($("voiceNote").textContent === sent) note("voiceNote", ""); }, 4000);
  } catch (err) {
    r.why = err.message;
    if (err instanceof SignedOut) setLink("out");
    // sent again it would be refused again (no words in it, no such conversation), or another recording has its place
    if (recKept === r && (err.status === 422 || !listed(r.conv))) recKept = null;
    if (recKept === r) recText(r);
    recSay();
    if (recKept !== r) note("composeNote", "Recording not sent" + (r.conv === S.conv ? "" : " to " + titleOf(r.conv)) + ": " + ended(r.why), true, [titleOf(r.conv)]);
  }
}

// Records a message for the conversation `conv` until stopRecording (or two
// minutes); what was recorded is sent to be transcribed. `brief`: the talk
// key's recording, where one let go at once was a slip and is not sent.
// The reading of a reply ends at the press; the replies after it wait until
// the recording has ended (speakNext).
async function startRecording(conv, brief) {
  if (recorder || opening) return;
  opening = true;
  if (S.speaking) stopReading();
  let stream;
  try {
    stream = await navigator.mediaDevices.getUserMedia({ audio: true });
  } catch (_) {
    opening = false;
    note("composeNote", NO_MIC, true);
    speakNext();
    return;
  }
  opening = false;
  // let go while the microphone was being opened
  if (brief && !talkHeld) {
    stream.getTracks().forEach((t) => t.stop());
    speakNext();
    return;
  }
  const chunks = [];
  const started = Date.now();
  let limit = 0;
  let ticking = 0;
  // ended by the two-minute limit, not by the owner
  let full = false;
  const idle = () => {
    clearTimeout(limit);
    clearInterval(ticking);
    stream.getTracks().forEach((t) => t.stop());
    recorder = null;
    recNow = null;
    $("micBtn").setAttribute("aria-pressed", "false");
    speakNext();
  };
  let rec;
  try {
    rec = new MediaRecorder(stream);
  } catch (_) {
    // no recorder here, or none for this microphone: the microphone is let go
    idle();
    note("composeNote", NO_MIC, true);
    return;
  }
  recorder = rec;
  rec.addEventListener("dataavailable", (e) => chunks.push(e.data));
  rec.addEventListener("stop", () => {
    const type = rec.mimeType || "audio/webm";
    idle();
    if (brief && Date.now() - started < 400) return recSay();
    const blob = new Blob(chunks, { type });
    if (blob.size > 10 * 1024 * 1024) {
      recSay();
      return note("composeNote", "That recording is over 10 MB.", true);
    }
    recKept = { conv, blob, type, full, why: "" };
    sendRecording(recKept);
  });
  try {
    rec.start();
  } catch (_) {
    idle();
    note("composeNote", NO_MIC, true);
    return;
  }
  $("micBtn").setAttribute("aria-pressed", "true");
  if ($("composeNote").textContent === NO_MIC) note("composeNote", "");
  // Said in words, not by the button's colour alone, with the time it has run
  recKept = null;
  recNow = { conv, brief, started };
  recSay();
  ticking = setInterval(() => recTick($("recTime")), 1000);
  // two minutes at most, as for Telegram's voice notes; dropped when the
  // recording ends sooner, so it never stops the next one
  limit = setTimeout(() => {
    if (rec.state !== "recording") return;
    full = true;
    rec.stop();
  }, 120000);
}

function stopRecording() {
  if (recorder) recorder.stop();
}

$("micBtn").addEventListener("click", () => {
  if (recorder) return stopRecording();
  startRecording(S.conv, false);
});

// ---- the talk key (the Mac desk app): [desk] hold_to_talk, control+option+space
// unless set, from any app. Held, it records for the live session's
// conversation; let go, the recording is sent. The app has the key only
// while this page asks for it, and the page asks only while a live session
// runs and recordings can be transcribed. A key changed in the settings
// while one runs is asked for anew.
function talkKey() {
  const on = !!(S.live && S.live.until * 1000 > Date.now() && S.settings.voice);
  const mods = S.settings.talk_mods || 3;
  const code = S.settings.talk_code || 0;
  const want = on ? mods + "/" + code : "";
  if (want === talkAsked) return;
  talkAsked = want;
  if (!on) talkHeld = false;
  bridge(on ? { talk: true, talk_mods: mods, talk_code: code } : { talk: false });
}
window.deskTalk = (down) => {
  if (!down) {
    if (talkHeld) stopRecording();
    talkHeld = false;
    return;
  }
  if (!talkAsked || !S.live || talkHeld) return;
  talkHeld = true;
  startRecording(S.live.conv, true);
};

// The Mac app's window closed. The page stays loaded there, so harness
// cannot tell by itself: a live session started in this window ends.
window.deskClosed = () => {
  if (S.live) post("closed", {}).catch(() => {});
};

// ---- the avatar ----

/**
 * The chosen avatar when its pack is there; otherwise (none chosen, its
 * folder gone, or it won't load) the empty stage: an outline and the way
 * to add a portrait. Tried once per name; runFit asks again.
 */
async function ensureAvatar() {
  const name = (S.settings.avatars || []).includes(S.settings.avatar) ? S.settings.avatar : "";
  if (S.avatarName === name) return;
  const gen = ++S.avatarGen;
  if (S.avatar) S.avatar.dispose && S.avatar.dispose();
  S.avatar = null;
  S.avatarName = name;
  S.avatarError = "";
  $("avatar").textContent = "";
  emptyStage(!name);
  avatarNote();
  if (!name) return;
  try {
    const av = await createAvatar($("avatar"), "/desk/avatars/" + encodeURIComponent(name) + "/");
    // another load started meanwhile (another choice, or a fit's reload)
    if (gen !== S.avatarGen) {
      if (av.dispose) av.dispose();
      return;
    }
    S.avatar = av;
    posed(stateShown());
    addPortrait(false);
    $("emptyStage").hidden = true;
  } catch (e) {
    if (gen !== S.avatarGen) return;
    S.avatar = null;
    $("avatar").textContent = "";
    emptyStage(true);
    const why = String((e && e.message) || e);
    S.avatarError = /^The portrait didn't load/.test(why) ? why : "The portrait didn't load: " + why;
  }
  avatarNote();
}

/** Why the chosen avatar isn't drawn, or is drawn as its portrait only. */
function avatarNote() {
  const text = S.avatarError || (S.avatar && S.avatar.problem) || "";
  put($("avatarNote"), text);
  $("avatarNote").hidden = !text;
}

/** The outline shows until an avatar draws; the button once there is none. */
function emptyStage(none) {
  $("emptyStage").hidden = false;
  addPortrait(none);
}

/** "Add a portrait" comes or goes: with the focus on it (Settings, opened from it, gives it back), that goes to "Settings". */
function addPortrait(on) {
  const b = $("addPortraitBtn");
  if (!on && document.activeElement === b) $("settingsBtn").focus({ preventScroll: true });
  b.hidden = !on;
}

// ---- loading and the long-poll ----

function take(d) {
  S.data = d;
  S.items = d.items || [];
  for (const it of S.items) secrets.set(it.id, !!it.secret);
  S.closed = d.closed || [];
  S.alerts = d.alerts || 0;
  S.runs = d.runs || [];
  S.quiet = d.quiet || { now: false, hours: "" };
  S.live = d.live || null;
  S.convs = d.conversations || [];
  for (const c of S.convs) titles.set(c.name, c.title);
  S.settings = d.settings || S.settings;
  S.who = d.personality || S.who;
  S.version = d.version || "";
  S.offset = d.utc_offset || 0;
  S.clocks = Array.isArray(d.utc_changes) ? d.utc_changes : [];
  const open = S.conv;
  if (!listed(open)) {
    S.conv = "main";
    swapDraft(open);
  }
  lostDrafts();
  recSay();
  // an urgent item or alert that wasn't there: the desk app asks for attention once
  const ids = new Set(S.items.map((it) => it.id));
  if (S.seenItems) {
    const fresh = S.items.filter((it) => !S.seenItems.has(it.id));
    if (fresh.length && S.avatar) S.avatar.arrive();
    if (fresh.some((it) => it.urgent) || S.alerts > S.lastAlerts) bridge({ attention: "urgent" });
  }
  S.seenItems = ids;
  S.lastAlerts = S.alerts;
}

/**
 * harness's facts, asked for and drawn. Never throws: when harness doesn't
 * answer the page says so (linkFailed) and what is drawn stays. True when
 * it answered.
 */
async function loadState() {
  let d;
  const asked = performance.now();
  try {
    d = await api("state");
  } catch (e) {
    linkFailed(e);
    factsWhy = e instanceof SignedOut ? OUT : ended(e.message);
    renderFacts();
    return false;
  }
  // asked for before harness had this window's last change of the look: the look stays as set here
  if (d.settings && (lookBusy > 0 || asked < lookSettled)) {
    d.settings.theme = themeSet();
    d.settings.avatar_size = avatarSize();
  }
  keepAnswered(d, asked);
  const was = S.conv;
  take(d);
  if (speakHas === "off") readingOff();
  else speakNext();
  // the open conversation is gone (archived elsewhere): main's messages,
  // not the gone one's under main's name
  const moved = S.conv !== was && S.hist !== "loading";
  if (S.conv !== was) address();
  if (!S.seq) S.seq = d.seq;
  linkOk(asked);
  renderHeader();
  renderNeeds();
  renderTopics();
  renderLately();
  renderApps();
  renderChat();
  sayDenies();
  renderCard();
  renderSettings();
  bringPortrait();
  ensureAvatar();
  sayFloat();
  answersOver(asked);
  withheldOver(asked);
  awayOver(asked);
  if (moved) loadHistory(true).then(markSeen);
  return true;
}

let stateTimer = 0;
function soon() {
  clearTimeout(stateTimer);
  stateTimer = setTimeout(loadState, 150);
}

function onEvent(ev) {
  switch (ev.type) {
    case "message": {
      const m = ev.msg;
      // already here (the history was loaded after it was written)
      if (ev.conv === S.conv && S.msgs.some((x) => x.id === m.id)) break;
      if (ev.conv === S.conv) {
        S.msgs.push(m);
        trimMsgs();
        // the owner's own message, sent from here: harness's row takes the place of the one marked as on its way
        const mine = m.from === "you" ? S.pending.findIndex((x) => x.conv === ev.conv && isRow(x, m)) : -1;
        if (mine >= 0) ownRow(S.pending[mine], m);
        // (while the conversation loads there is no such row yet: the marked one stays until there is, see loadHistory)
        if (mine >= 0 && S.hist !== "ok") S.pending[mine].sent = true;
        else if (mine >= 0) S.pending.splice(mine, 1);
        // (what the owner sent is never kept back, whatever it stands behind)
        if (m.from === "you") early.clear();
        else if (m.item && !msgItem(m) && S.hist === "ok") awaitItem(m);
        renderChat(mine >= 0);
        if (m.from === "harness") unsaid.push(m);
        sayNew();
        if (!document.hidden) markSeen();
      } else {
        const c = S.convs.find((x) => x.name === ev.conv);
        if (c && m.from === "harness") {
          c.news = true;
          renderTopics();
        }
      }
      if (m.urgent) bridge({ attention: "urgent" });
      if (speakable(m, true) && (ev.conv === S.conv || m.urgent)) {
        m.conv = ev.conv;
        S.speakQueue.push(m);
        speakNext();
      }
      break;
    }
    case "edit": {
      // a message's outcome in place of its buttons
      const i = ev.conv === S.conv ? S.msgs.findIndex((x) => x.id === ev.msg.id) : -1;
      if (i >= 0) {
        S.msgs[i] = ev.msg;
        renderChat();
      }
      break;
    }
    case "runs":
      S.runs = ev.runs || [];
      renderCard();
      break;
    case "moment":
      if (S.avatar && (ev.moment === "smile" || ev.moment === "concern")) S.avatar.moment(ev.moment);
      break;
    case "items":
    case "topics":
    case "facts":
      soon();
      listAgain();
      break;
  }
}

const pause = (ms) => new Promise((ok) => setTimeout(ok, ms));

/**
 * Follows harness's feed for as long as the page is open. While nothing has
 * loaded yet, or harness stopped answering, it asks for everything anew
 * every few seconds; once harness answers the page is whole again and the
 * line that said so is gone.
 */
async function poll() {
  for (;;) {
    if (!S.data || link !== "ok") {
      if (!(await loadState())) {
        await pause(link === "out" ? 5000 : 2000);
        continue;
      }
      await loadHistory(S.hist !== "ok");
      listAgain();
      if (!document.hidden) markSeen();
    }
    try {
      const r = await api("events?after=" + S.seq + "&wait=25");
      linkOk();
      if (r.reset) {
        S.seq = r.seq;
        await loadState();
        await loadHistory(S.hist !== "ok");
        listAgain();
        continue;
      }
      S.seq = r.seq;
      for (const ev of r.events || []) onEvent(ev);
    } catch (e) {
      linkFailed(e);
      await pause(2000);
    }
  }
}

// ---- settings ----

const AVATAR_NAME = /^[a-z0-9-]{1,32}$/;

// ---- what came of a change is said at its setting, inside the dialog. A
// refusal stays until the next attempt there, in the room kept under the
// setting, so its coming moves nothing. "Saving…" (a save that takes over
// 300 ms) and "Saved." (gone after a while) are a tag on the thing itself.
const SAVING = "Saving…";
const saidTimers = new Map();
function tell(id, text, bad, later) {
  clearTimeout(saidTimers.get(id));
  const p = $(id);
  p.classList.remove("whole", "todo", "cut");
  p.removeAttribute("aria-live"); // (see cut)
  note(id, text, bad);
  p.classList.toggle("ok", !!text && !bad);
  place(p);
  if (text && bad) cut(p);
  if (text && !bad && text !== SAVING) saidTimers.set(id, setTimeout(() => tell(id, ""), 4000));
  if (bad && text) return;
  // a new attempt here, or a change taken: what the desk says of the last one no longer holds
  // (`later`: that harness was away for a press in the top bar since is there to be read, see awayOver)
  if (deskStands() && deskSaid.own && deskSaid.at === id && !(later && deskSaid.raw === AWAY)) sayLeft();
  if (unseen.delete(id)) lookAgain();
}

// harness was away for something asked here. The feed, asked for before
// that, may not know it for a while: the facts are asked for until they come,
// and what was said only because of it goes then (settingsBack)
let backTimer = 0;
function askBack() {
  clearTimeout(backTimer);
  backTimer = setTimeout(async () => {
    misses = Math.max(misses, 1);
    if (!(await loadState()) && link !== "out") askBack();
  }, 2000);
}

// An answer that broke off (BrokeOff) leaves open whether the change was
// made. Until harness's facts, asked for after that (`brokeAt`), have come,
// nothing says it was or wasn't, and what was set here stays; `unknown` is
// what is to be done then.
let brokeAt = 0;
let unknown = [];
function onceKnown(f) {
  brokeAt = performance.now();
  unknown.push(f);
  askBack();
}
/** `what` says that a change wasn't made; nothing does when that isn't known. */
const unless = (e, what) => (e instanceof BrokeOff ? "" : what);

/**
 * Why harness didn't take a change, as a sentence for its setting. With the
 * session gone the bar says so at once, and the line in the bar's words,
 * after what came of the change (`what`).
 */
function refusal(e, what = "Not saved. ") {
  if (e instanceof BrokeOff) brokeAt = performance.now();
  if (e instanceof NoAnswer) askBack();
  if (!(e instanceof SignedOut)) return e.message;
  setLink("out");
  return what + OUT;
}

// The refusals in Settings that nobody can have read yet, by the line they
// stand in, the latest last: its pane isn't the one that shows, the line is
// out of the pane's view or lies under a bubble, or it came a moment before
// Settings was closed. Each marks its pane's tab until the line was in view
// for a second. `behind` is a field not sent only because of that refusal;
// `told`: the desk's sentence was drawn with it.
const unseen = new Map();
let unseenTimer = 0;
const READ = 1000;

// What the desk's line under the chat says of changes not taken. It is drawn
// from `unseen` each time that list changes, until none is left in it: the
// latest one, and how many more there are. `own` is one made from the top
// bar: no line in Settings says it, and an older one at its line stays what
// it is.
let deskSaid = null;
let drawnOf = ""; // the list it was drawn from last
const listOf = () => JSON.stringify([...unseen].map(([id, u]) => [id, u.what, u.text]));
// (the page may have said something else there since, or taken it away)
const deskStands = () => !!deskSaid && !$("composeNote").hidden && $("composeNote").textContent === deskSaid.text;

/** Says under the chat that the change at `at` wasn't taken, and how many more stand in Settings; no `text` takes that away. */
function sayOnDesk(at, text, what = "Not saved: ", own = false) {
  const stood = deskStands();
  const others = unseen.size - (!own && unseen.has(at) ? 1 : 0);
  // (harness's own sentence may begin so already)
  const said = text && (/^Not /.test(text) ? "" : what) + ended(text) + (others ? " " + others + " more in Settings." : "");
  const same = stood && deskSaid.text === said;
  deskSaid = text ? { at, raw: text, what, own, text: said } : null;
  drawnOf = listOf();
  for (const u of unseen.values()) u.told = true;
  if (text ? !same : stood) note("composeNote", said, true);
}

/** The latest of what is left in the list, said on the desk; nothing, when none is. */
function sayLeft() {
  const [at, u] = [...unseen].pop() || ["", { text: "" }];
  sayOnDesk(at, u.text, u.what);
}

/** The refusal `text` stands in the line `at` (`here`: not of a press in the top bar, which no line says). Settings closed, the desk says it now. */
function alsoOnDesk(at, text, what = "Not saved: ", here = true) {
  const own = !here || $(at).hidden || !$(at).classList.contains("bad");
  if (!own) {
    unseen.delete(at);
    unseen.set(at, { text, what, since: 0, told: false, behind: null });
  }
  const fold = $(at).closest("details");
  if (!own && fold && !fold.open) unfold(fold);
  if (!$("settings").open) sayOnDesk(at, text, what, own);
  lookAgain();
}

// A photo refused with "Your own portrait" shut opens it: the last thing in
// its pane, so nothing else moves. A press on its way then was meant for the
// line that opens it, or for nothing: it does nothing for half a second.
let unfolded = 0;
function unfold(fold) {
  fold.open = true;
  unfolded = Date.now();
}
$("ownAvatar").addEventListener("click", (e) => {
  if (!tooSoon(unfolded)) return;
  e.preventDefault();
  e.stopPropagation();
}, true);
// (shut at the pane's foot, the pane is shorter and what is in view moves
// down once. The browser remembers where it was and would put it back there,
// under the pointer, as the fold opens: a step of the page's own ends that)
$("ownAvatar").addEventListener("toggle", () => {
  const box = scroller();
  const at = box.scrollTop;
  if ($("ownAvatar").open || !at) return;
  box.scrollTop = at - 1;
  box.scrollTop = at;
});

/** What a pane shows its lines in: under the tabs, to the dialog's foot. */
function paneView() {
  const view = scroller().getBoundingClientRect();
  return { top: Math.max(view.top, $("settings").querySelector(".tabs").getBoundingClientRect().bottom), bottom: view.bottom };
}

/**
 * Whether nothing lies over the words of the line `p`: no bubble, no other
 * dialog. Each line of them is asked for at its ends and its middle. Of a
 * text that is cut ("Show all") those the box shows are: one with less than
 * half its height in it is one the cut leaves out.
 */
function uncovered(p, view) {
  const words = document.createRange();
  words.selectNodeContents(p);
  const box = p.getBoundingClientRect();
  const own = p.closest(".setting, #chgList li") || p;
  for (const r of words.getClientRects()) {
    if (Math.min(r.bottom, box.bottom) - Math.max(r.top, box.top) < r.height / 2) continue;
    const [left, right] = [Math.max(r.left, box.left) + 2, Math.min(r.right, box.right) - 2];
    const y = (Math.max(r.top, box.top, view.top) + Math.min(r.bottom, box.bottom, view.bottom)) / 2;
    if (right < left || y < box.top || y > box.bottom || y < view.top || y > view.bottom) continue;
    for (const x of [left, (left + right) / 2, right]) {
      // (the line itself takes no press: what is hit is its setting, or what that lies in)
      const hit = document.elementFromPoint(x, y);
      if (!hit || !(own.contains(hit) || hit.contains(p))) return false;
    }
  }
  return true;
}

/** Goes over `unseen`: what no longer stands or was read goes, and the tabs, and the desk where it says so, say what is left. */
function lookAgain() {
  clearTimeout(unseenTimer);
  const now = performance.now();
  const open = $("settings").open;
  const view = unseen.size && open && !document.hidden && paneView();
  for (const [id, u] of unseen) {
    const p = $(id);
    // (or its setting isn't there any more, and the owner is where it was)
    const gone = view && p && p.closest("[hidden]");
    if (!p || p.hidden || !p.classList.contains("bad") || (gone && !gone.classList.contains("pane"))) {
      unseen.delete(id);
      continue;
    }
    const r = view && p.getClientRects().length ? p.getBoundingClientRect() : null;
    const there = r && r.top >= view.top - 1 && (r.bottom <= view.bottom + 1 || (r.height > view.bottom - view.top && r.top < view.bottom - 20)) && uncovered(p, view);
    if (!there) u.since = 0;
    else if (!u.since) u.since = now;
    else if (now - u.since >= READ) wasRead(id, u);
  }
  const words = new Map();
  for (const [id, u] of unseen) if (!u.since) words.set($(id).closest(".pane").id, !u.what ? "No answer" : u.what.startsWith("Not undone") ? "Not undone" : "Not saved");
  const told = [];
  for (const x of tabs) {
    const word = words.get(x.getAttribute("aria-controls"));
    x.classList.toggle("unseen", !!word);
    if (!word) x.removeAttribute("title");
    else {
      x.title = word;
      told.push(x.textContent + ": " + word.toLowerCase());
    }
  }
  put($("tabSaid"), told.join("; "));
  if (deskStands() && listOf() !== drawnOf) {
    if (deskSaid.own) sayOnDesk(deskSaid.at, deskSaid.raw, deskSaid.what, true);
    else sayLeft();
  }
  if (unseen.size && open) unseenTimer = setTimeout(lookAgain, 250);
}

/** The refusal `u` in the line `id` was read. Where only that harness was away was the reason of it, and that is over, the line goes a while later (see settingsBack). */
function wasRead(id, u) {
  unseen.delete(id);
  if (!u.over) return;
  const p = $(id);
  const said = p.textContent;
  setTimeout(() => { if ($(id) === p && p.textContent === said && !unseen.has(id)) u.over(); }, 3000);
}

/** Settings has closed: what it didn't show long enough is said on the desk. */
function sayUnseen() {
  for (const [id, u] of unseen) {
    if (u.since && performance.now() - u.since >= READ) wasRead(id, u);
    u.since = 0;
  }
  // (what the desk said before, and says no more, is not said again; what was said there since of something else stays then)
  const news = [...unseen.values()].some((u) => !u.told);
  if (news || (unseen.size && listOf() !== drawnOf && $("composeNote").hidden)) sayLeft();
  lookAgain();
}

/**
 * A change harness didn't take: said at its setting, and on the desk when
 * Settings is closed. One not sent only because another was refused (see
 * ofProvider) leaves that one's reason there, for as long as it stands at
 * its own setting (`e.cause`).
 */
function notSaved(at, e, what = "Not saved: ") {
  tell(at, refusal(e), true);
  const first = e.cause && $(e.cause);
  if (!first || first.hidden || !first.classList.contains("bad")) return alsoOnDesk(at, refusal(e, ""), unless(e, what));
  // (the reason, unread, marks the tab for both, and is what the desk says)
  if (!unseen.has(e.cause)) {
    if ($("settings").open) return alsoOnDesk(at, refusal(e, ""), unless(e, what));
    alsoOnDesk(e.cause, first.firstChild.textContent);
  }
  unseen.get(e.cause).behind = at;
}

// a choice harness didn't take, by its line: the value, how to ask what harness has, and what it had then
const wanted = new Map();
// ... and the lines of those whose answer broke off
const brokeOff = new Set();
/** The choice `to` was not taken: `e` says why in the line `at`. `has` is what harness has. */
function notTaken(at, e, to, has) {
  wanted.set(at, { to, has, had: has() });
  if (e instanceof BrokeOff) brokeOff.add(at);
  else brokeOff.delete(at);
}

/** The line `id` stands until it was read from now on, and a while more; then `over`. Until it is read the desk says it of `name`. */
function untilRead(id, name, what, over) {
  if (!unseen.has(id)) unseen.set(id, { told: false, behind: null });
  Object.assign(unseen.get(id), { text: name + ", in Settings", what, since: 0, over });
}

/** What the setting with the line `p` is called. */
function nameOf(p) {
  const list = p.parentElement.querySelector("select, textarea, input:not([type=radio])");
  if (list && list.labels.length) return list.labels[0].textContent;
  const legend = p.closest("fieldset").querySelector("legend");
  return (legend.querySelector("span[id]") || legend).textContent;
}

/**
 * harness answers again. What it was away for is still not saved, or not
 * undone, and that stays: at a field until it is, and at a choice or a
 * change until it was seen from now on, or is tried again. Only the reason
 * goes, as does what is said of anything else because harness was away; a
 * list that didn't load, and is being looked at, is asked for again. Where
 * an answer broke off, all of it waits for facts asked for (`asked`) after it.
 */
function settingsBack(asked = 0) {
  if (asked < brokeAt) return askBack();
  brokeAt = 0;
  clearTimeout(backTimer);
  const known = unknown;
  unknown = [];
  for (const f of known) f();
  const only = (text) => text === AWAY || text === AWAY + " Not saved." || text.endsWith(OUT);
  const kept = (id) => document.querySelector('#settings [aria-invalid="true"][aria-describedby~="' + id + '"]');
  for (const p of document.querySelectorAll("#settings .outcome.bad:not([hidden]):not(.failed)")) {
    const id = p.id;
    const li = p.closest("#chgList li");
    if (!p.firstChild || !only((li ? p.lastChild : p.firstChild).textContent)) continue;
    const photo = id === "upOutcome" || id === "fitOutcome";
    // (a field with no refused value in it shows what harness has: nothing is said there)
    const choice = wanted.has(id) && !kept(id);
    if (id === "whoWordsOutcome") {
      wordsRefused = "Not saved.";
      wordsSaid();
    } else if (li) {
      // (whether that one was undone is being asked)
      if (!undoLost.has(Number(li.dataset.n))) notUndone(li);
      continue;
    } else if (choice ? !brokeOff.has(id) && wanted.get(id).has() !== wanted.get(id).to : kept(id) || photo) tell(id, "Not saved.", true);
    else {
      tell(id, "");
      continue;
    }
    // (the field whose value isn't saved, where there is one)
    const had = unseen.get(id);
    const field = kept(id) || (had && had.behind && kept(had.behind));
    const name = field ? field.labels[0].textContent : photo ? "Portrait" : nameOf(p);
    if (choice) untilRead(id, name, "Not saved: ", () => tell(id, ""));
    else if (had) Object.assign(had, { text: name + ", in Settings", since: 0 });
  }
  // (of a press in the top bar: that harness was away goes by itself once it was there to read, see awayOver)
  if (deskStands() && deskSaid.own && only(deskSaid.raw) && !deskSaid.text.endsWith(AWAY)) sayLeft();
  lookAgain();
  for (const id of ["connAgain", "chgAgain"]) if ($(id).getClientRects().length) $(id).click();
}

/**
 * Where a setting is a choice among options, its tag goes to the chosen
 * one: on a card's corner, under an option's words in a row. (A field's
 * tag is on the field's own corner, by desk.css.)
 */
function place(p) {
  p.style.left = p.style.right = p.style.top = "";
  const box = p.parentElement;
  if (!p.classList.contains("ok") || !box.classList.contains("setting")) return;
  const on = box.querySelector(".who-choices input:checked, .choices-row input:checked");
  if (!on) return;
  const lab = on.closest("label").getBoundingClientRect();
  const at = box.getBoundingClientRect();
  if (box.classList.contains("pick")) {
    p.style.left = Math.round(lab.left - at.left) + 28 + "px";
    p.style.top = Math.round(lab.bottom - at.top) - 13 + "px";
  } else {
    p.style.right = Math.round(at.right - lab.right) + 8 + "px";
    p.style.top = Math.round(lab.top - at.top) - 9 + "px";
  }
}

/**
 * A refusal longer than the room under its setting is cut there, with
 * "Show all": the owner's press may move what is under the line; the
 * line's coming never does. Called again (`again`) when that room may be
 * another one: the button is there while something is cut and only then.
 * Its coming and going is not read out, and a line the owner opened stays
 * open.
 */
function cut(p, again) {
  if (!p.parentElement.classList.contains("setting") || p.classList.contains("whole")) return;
  let more = p.querySelector(".more");
  p.classList.remove("cut");
  const fits = p.scrollHeight <= p.clientHeight + 1;
  if (!fits) p.classList.add("cut");
  if (fits === !more) return;
  if (again) p.setAttribute("aria-live", "off");
  if (fits) {
    const had = more === document.activeElement;
    more.remove();
    // (the keyboard stays at the setting)
    const field = p.parentElement.querySelector("input:checked, input:not([type=radio]), select, textarea");
    if (had && keyed && field) field.focus({ preventScroll: true });
    return;
  }
  more = el("button", "link more", "Show all");
  more.type = "button";
  more.addEventListener("click", () => {
    p.style.minHeight = "";
    more.textContent = p.classList.toggle("whole") ? "Show less" : "Show all";
    cut(p, true);
  });
  p.append(more);
}

/** The refusals in the pane that shows, cut to the room they have now. */
function cutAgain() {
  for (const p of $("settings").querySelectorAll(".pane:not([hidden]) .setting > .bad:not([hidden])")) cut(p, true);
}

/** Settings, or the pane in it, has another size: the refusals in it have another room, and so has an open bubble. */
function roomAgain() {
  if (!$("settings").open) return;
  cutAgain();
  bubbleAgain();
}
// (a line that keeps its height has it for one width only)
addEventListener("resize", () => { $("sysNoKey").style.minHeight = ""; roomAgain(); });
if (globalThis.ResizeObserver) {
  const room = new ResizeObserver(roomAgain);
  for (const e of [$("settings"), ...$("settings").querySelectorAll(".pane")]) room.observe(e);
}

// Saves at one setting may overlap: only the latest one's answer says
// anything there, marks it or puts it back. `turnAt` begins one, and
// returns whether it still is the latest.
const turns = new Map();
function turnAt(at) {
  const mine = (turns.get(at) || 0) + 1;
  turns.set(at, mine);
  return () => turns.get(at) === mine;
}

/** A save that takes more than 300 ms says so where "Saved." will be, while it is the latest there. The call it returns ends that. */
function slow(at, last) {
  const t = setTimeout(() => { if (last()) tell(at, SAVING); }, 300);
  return () => {
    clearTimeout(t);
    if (last() && $(at).textContent === SAVING) tell(at, "");
  };
}

/** `p`'s words, the commands among them set as commands: every second part is one. */
function withCommands(p, parts) {
  p.textContent = "";
  parts.forEach((part, i) => p.append(i % 2 ? el("span", "mono", part) : part));
}

// the choices being saved now: the page leaves them as the owner set them meanwhile
const saving = new Map();
const busy = (at) => (saving.get(at) || 0) > 0;

// What is posted of one thing of harness's (`what`) reaches it in the order
// it was chosen here: each goes out once the one before it is answered,
// taken or not. The last one is then the one that stands.
const queues = new Map();
const answeredAt = new Map();
function inTurn(what, send) {
  const before = queues.get(what);
  const sent = before && !going ? after(before, send) : send();
  const over = () => {
    answeredAt.set(what, performance.now());
    if (queues.get(what) === mine) queues.delete(what);
  };
  const mine = sent.then(over, over);
  queues.set(what, mine);
  return sent;
}

// what goes out once the post before it is answered
const held = new Set();

/** Sends `send` once `before` is answered. When the page is left first it goes out then. */
function after(before, send) {
  return new Promise((done) => {
    const go = () => { if (held.delete(go)) done(send()); };
    held.add(go);
    before.then(go);
  });
}

/** The page is left (loaded anew, closed): no answer comes here any more, and no timer ends. Every choice made goes out now, in the order it was made. */
function goOut() {
  going = true;
  for (const go of [...held]) go();
  saveWaiting();
  keepBringing();
}
addEventListener("pagehide", goOut);
// (the browser may keep the page whole and show it again)
addEventListener("pageshow", () => { going = false; });

/**
 * A state (`d`) asked for before harness answered the last change of a
 * thing may be from before that change: what is known of the thing stays.
 */
function keepAnswered(d, asked) {
  // (who reads replies aloud, as harness says it: the line that says where they go is never behind that)
  if (d.settings && asked >= speakHasAt) {
    speakHas = d.settings.speak;
    speakHasAt = asked;
  }
  const old = (what) => queues.has(what) || asked < (answeredAt.get(what) || 0);
  const keep = (to, from, keys) => { if (to && from) for (const k of keys) to[k] = from[k]; };
  if (old("who")) keep(d.personality, S.who, ["id"]);
  if (old("whoName")) keep(d.personality, S.who, ["name", "own_name"]);
  if (old("whoAddress")) keep(d.personality, S.who, ["address"]);
  if (old("whoLanguage")) keep(d.personality, S.who, ["language"]);
  if (old("whoWords")) keep(d.personality, S.who, ["words"]);
  if (old("quiet")) keep(d.quiet, S.quiet, ["hours"]);
  if (d.settings && old("avatar")) keep(d.settings, S.settings, ["avatar"]);
  if (d.settings && old("speak")) keep(d.settings, S.settings, ["speak", "speak_model", "speak_voice"]);
  if (d.settings && old("system")) keep(d.settings.system, S.settings.system, ["provider", "model", "worker_model", "memory_model", "waits"]);
  if (d.settings && !d.settings.float && !old("float")) floatShut = false;
  if (d.settings && (old("float") || floatShut)) keep(d.settings, S.settings, ["float"]);
  // (what became of a change whose answer never came is known now)
  if (d.settings && !old("speak")) speakSent = speakSent.filter((x) => !x.lost || asked <= x.lost);
}

/**
 * A choice (radios, a list) saved as it is made; what came of it goes in the
 * line `at`. `send` posts it and notes it in S (true: it waits, and that is
 * said for as long as it does, see waitsUnder); refused, `back` shows what
 * harness has again. Said is only what is true of the choice that `stands`.
 * When the answer broke off the choice stays until harness says which it has.
 */
async function saveChoice(at, send, back, stands = () => true) {
  const last = turnAt(at);
  tell(at, "");
  saving.set(at, (saving.get(at) || 0) + 1);
  const done = slow(at, last);
  let refused = false;
  try {
    const waits = await send();
    done();
    if (last() && stands() && waits !== true) tell(at, "Saved.");
  } catch (e) {
    done();
    refused = true;
    if (last()) notSaved(at, e);
    if (e instanceof BrokeOff) return onceKnown(() => saving.set(at, saving.get(at) - 1));
  }
  saving.set(at, saving.get(at) - 1);
  if (refused && last() && stands()) back();
  await loadState();
}

/** The value a list or a group of options stands at. */
const standsAt = (of) => (of.tagName === "SELECT" ? of.value : (of.querySelector("input:checked") || {}).value);

/**
 * The choice the list or the group of options `of` stands at, saved with
 * saveChoice. It is compared with the one asked for last, not with the one
 * harness had before that: chosen and chosen back, both are sent, in that
 * order. `has` is what harness has.
 */
const askedOf = new Map();
function saveList(of, at, has, send, back) {
  const to = standsAt(of);
  const on = askedOf.get(of);
  // walked through the options and back to where it was: nothing to save
  if (to === (on ? on.to : has())) return;
  const mine = { to, lost: false };
  const over = () => { if (askedOf.get(of) === mine) askedOf.delete(of); };
  askedOf.set(of, mine);
  saveChoice(at, async () => {
    try {
      return await send(to);
    } catch (e) {
      // (harness may have it: the one from before, chosen again, is a change)
      mine.lost = e instanceof BrokeOff;
      if (mine.lost) onceKnown(over);
      notTaken(at, e, to, has);
      throw e;
    } finally {
      if (!mine.lost) over();
    }
  }, back, () => standsAt(of) === to);
}

/**
 * Sends the field `id`, which belongs to the provider the list `sel` stands
 * at, in its turn. One typed behind a choice of the provider that harness
 * then didn't take is not sent: it was typed for that one. `has` is the
 * provider harness has (undefined: none that has such a field).
 */
const typedFor = new Map(); // field: the provider its value was typed for and not sent to
const begunFor = new Map(); // field: the provider that was on its way when its value was typed, until it is sent
function ofProvider(what, sel, id, has, send) {
  const on = askedOf.get(sel);
  const to = on ? on.to : begunFor.has(id) ? begunFor.get(id) : has();
  begunFor.delete(id);
  return inTurn(what, async () => {
    if (to === undefined || has() !== to) {
      if (to !== undefined) typedFor.set(id, to);
      // (whether it was changed isn't known: the field is still to be sent)
      if (on && on.lost) throw new NoAnswer(AWAY);
      throw new Error("Not saved: the provider wasn't changed.", { cause: what === "system" ? "sysProviderOutcome" : "speakOutcome" });
    }
    typedFor.delete(id);
    return send();
  });
}

/** Notes what is typed in the field `id` while a choice in the list `sel` is on its way: it is for that one (see ofProvider). Before savedOnChange, which ends an edit. */
function begins(id, sel) {
  $(id).addEventListener("input", () => {
    // (the first key since the page filled it, or since it was sent: another value)
    if (filled.has($(id))) begunFor.delete(id);
    const on = askedOf.get(sel);
    if (on) begunFor.set(id, on.to);
  });
}

/** The provider is now `to`: what was typed for it in the field `id` and not sent stays there, still to be saved; what was refused for the one before goes. */
function providerTaken(id, at, to) {
  if (typedFor.get(id) === to && $(id).getAttribute("aria-invalid") === "true") return tell(at, "Not saved.", true);
  typedFor.delete(id);
  dropRefused(id, at);
}

// the fields whose value is on its way to harness, or taken and not yet in the state
const underway = new Set();

// What the page put last in each single-line field, for as long as the owner
// changes nothing there. Such a field follows the state also with the focus
// in it, and Enter in it, or leaving it, sends nothing.
const filled = new Map();
const edited = (input) => !filled.has(input) || input.value !== filled.get(input);

/** A field the page leaves as it is: the owner is changing it, its value is on its way, or it holds a refused one still to be corrected. */
const leftAlone = (input) => (document.activeElement === input && edited(input)) || underway.has(input) || input.getAttribute("aria-invalid") === "true";

/** The single-line field `input` shows `value`, what harness has. Selected whole (Tab does that), it stays selected whole. */
function fill(input, value) {
  if (input.value !== value) {
    const whole = document.activeElement === input && input.selectionStart === 0 && input.selectionEnd === input.value.length;
    input.value = value;
    if (whole) input.select();
  }
  filled.set(input, input.value);
  gauge(input);
}

/** A value longer than its field is cut with an ellipsis; its tooltip then holds it whole, of a pasted book the first 999 letters (an emoji is one). */
const cutTitle = (input) => {
  const first = [...input.value.slice(0, 2001)];
  input.title = document.activeElement !== input && input.scrollWidth > input.clientWidth + 1 ? (first.length > 1000 ? first.slice(0, 999).join("") + "…" : input.value) : "";
};

// The most letters harness takes in a field, counted as it counts them (an
// emoji is one). No field cuts what is typed or pasted: the hint says the
// most while there are more, and harness's own answer comes with the refusal.
const most = { whoName: 40, whoAddress: 40 };
function gauge(input) {
  const n = most[input.id];
  if (!n) return;
  const v = input.value.trim();
  $(input.id + "Hint").hidden = v.length <= n || (v.length <= 2 * n && [...v].length <= n);
}

/** The refused value of the field `id`, and what is said of it at `at`, are no longer to be corrected: another value takes its place. (Not while the owner is in the field.) */
function dropRefused(id, at) {
  if ($(id).getAttribute("aria-invalid") !== "true" || document.activeElement === $(id)) return;
  fill($(id), "");
  $(id).removeAttribute("aria-invalid");
  tell(at, "");
}

// Each single-line field of Settings: how to give up the edit in it (Escape)
const dropOf = new Map();

// ... and, with the line under it, how to ask what harness has
const hasOf = new Map();
/**
 * A refused value that harness has by now, given to it elsewhere, isn't
 * refused any more. (Not while the provider it was typed for is on its way.)
 * Where a choice was refused and harness has another value now than it had
 * then, what is said of it goes once it was seen.
 */
function nowTaken() {
  const moving = $("sysProvider").value !== ((S.settings.system || {}).provider || "");
  for (const [input, [at, now]] of hasOf) {
    if (input.getAttribute("aria-invalid") !== "true" || input.value.trim() !== now()) continue;
    if (moving && sysFields.some(([id]) => id === input.id)) continue;
    input.removeAttribute("aria-invalid");
    tell(at, "");
  }
  for (const [at, { to, has, had }] of wanted) {
    const now = has();
    // (of one whose answer broke off harness's facts say what it has, see settingsBack)
    if (!$(at).classList.contains("bad") || brokeOff.has(at) || (now === had && now !== to)) continue;
    const u = unseen.get(at);
    const goes = () => tell(at, "", false, true);
    if (now !== to && u) {
      u.over = goes;
      continue;
    }
    // (a field typed for that provider and not sent with it is still to be saved)
    if (now === to) for (const [id, line] of at === "sysProviderOutcome" ? sysFields : at === "speakOutcome" ? speakFields : []) {
      if (typedFor.get(id) !== to || $(id).getAttribute("aria-invalid") !== "true") continue;
      providerTaken(id, line, to);
      if (u && u.behind === line) untilRead(line, $(id).labels[0].textContent, "Not saved: ", null);
    }
    goes();
  }
}

/**
 * A single-line field. It is saved when it is left by Tab or the pointer,
 * or on Enter: `now` is what harness has, `send` posts the new value.
 * Refused, what was typed stays in the field, marked, with harness's
 * sentence under it, until the next attempt. Escape is no way of saving:
 * it drops what was typed since (dropEdit), and from then until the field
 * has the focus again nothing it fires posts anything, in whatever order a web
 * view sends blur, change and the dialog's cancel; only Enter does, where
 * Settings stayed open (for words on their way). A value typed while
 * another is on its way is saved after it, also when it is the one from
 * before; the answer to the last one is the one that counts. When that
 * broke off the value counts as on its way until harness says what it has,
 * which the field then shows; it can be sent again until then.
 */
function savedOnChange(id, at, now, send) {
  const input = $(id);
  let dropped = false;
  let going = null; // the value on its way to harness, or taken and not yet in the state
  let lost = false; // the answer to it broke off
  let refused = null; // the value harness refused last
  const commit = async () => {
    const v = input.value.trim();
    if (dropped || (v === going && !lost)) return;
    // as the page filled it: no change (a refused value is sent again)
    if (!edited(input) && !lost && input.getAttribute("aria-invalid") !== "true") return;
    filled.set(input, input.value);
    tell(at, "");
    input.removeAttribute("aria-invalid");
    // what harness has is there already, unless another value is on its way
    if (going === null && v === now()) return;
    going = v;
    lost = false;
    underway.add(input);
    const last = turnAt(at);
    const done = slow(at, last);
    const arrived = () => {
      going = null;
      lost = false;
      underway.delete(input);
    };
    try {
      const waits = await send(v);
      done();
      if (last() && input.value.trim() === v && waits !== true) tell(at, "Saved.");
    } catch (e) {
      done();
      if (!last()) return;
      lost = e instanceof BrokeOff;
      if (lost) onceKnown(() => { if (last()) arrived(); });
      else {
        arrived();
        refused = v;
        input.setAttribute("aria-invalid", "true");
      }
      return notSaved(at, e);
    }
    const drawn = await loadState();
    if (!last()) return;
    arrived();
    // (as harness wrote it down)
    if (drawn) renderSettings();
  };
  input.addEventListener("change", commit);
  input.addEventListener("keydown", (e) => {
    if (e.key !== "Enter" || composing(e)) return;
    dropped = false;
    commit();
  });
  input.addEventListener("focus", () => { dropped = false; input.title = ""; });
  input.addEventListener("blur", () => cutTitle(input));
  // typing again takes "Saved." away; a refusal stays to be read
  input.addEventListener("input", () => {
    dropped = false;
    filled.delete(input);
    if ($(at).classList.contains("ok")) tell(at, "");
  });
  hasOf.set(input, [at, now]);
  // (refused as it stands there, it is no edit to give up: it stays to be put right, as after Close)
  dropOf.set(input, () => {
    dropped = true;
    if (input.value.trim() === refused) filled.set(input, input.value); // (typed back to what was refused: as if left alone)
    if (!edited(input) && input.getAttribute("aria-invalid") === "true") return;
    input.value = now();
    input.removeAttribute("aria-invalid");
    // one on its way can't be called back: the field shows that one
    if (going !== null) input.value = going;
    else tell(at, "");
    filled.set(input, input.value);
    gauge(input);
  });
}

/**
 * Escape in a field of Settings means cancel: the edit in progress in the
 * field `at` is given up (it shows what harness has again), and a list
 * changed with the keyboard and not yet saved goes back too.
 */
function dropEdit(at) {
  const drop = dropOf.get(at) || (waiting.get(at) || {}).drop;
  if (drop) drop();
}

// A choice walked to with the keys and not saved yet, by its list or its group of options: its timer, and how to save it (or drop it, see dropEdit)
const waiting = new Map();
const saveWaiting = () => { for (const w of [...waiting.values()]) w.fire(); };
let arrowed = false; // the last key pressed in the group that has the focus was an arrow

/**
 * A choice saved as it is made in `of`, a list or a group of options: `go`
 * saves it, `drop` shows what harness has again. Changed with the keyboard
 * it is saved 600 ms after the last change, on Enter (in a group Space
 * too), or when it is left: an arrow key in a group, and on a closed list
 * (Windows, Linux), chooses each option on the way, and one that was only
 * passed is never saved. `at` is its line: "Saved." there is not said of
 * the next one. True when the choice waits.
 */
function listChanged(of, at, go, drop) {
  const had = waiting.get(of);
  if (had) clearTimeout(had.timer);
  waiting.delete(of);
  // (in a group only the arrows pass options: Space, and a press by a screen reader, choose one)
  if (!keyed || (of.tagName !== "SELECT" && !arrowed)) {
    go();
    return false;
  }
  if ($(at).classList.contains("ok")) tell(at, "");
  const w = { drop: () => { clearTimeout(w.timer); waiting.delete(of); drop(); } };
  w.fire = () => {
    clearTimeout(w.timer);
    if (waiting.get(of) !== w) return;
    waiting.delete(of);
    go();
  };
  w.timer = setTimeout(w.fire, 600);
  waiting.set(of, w);
  return true;
}
const themes = document.querySelector('input[name="theme"]').closest(".choices-row");
for (const of of [$("sysProvider"), $("speakSel"), $("whoChoices"), $("avatarChoices"), themes]) {
  const group = of.tagName !== "SELECT";
  const fire = () => { const w = waiting.get(of); if (w) w.fire(); };
  of.addEventListener("keydown", (e) => {
    arrowed = group && e.key.startsWith("Arrow");
    if (e.key === "Enter" || (group && e.key === " ")) fire();
  });
  // It is left when the focus goes elsewhere on the page. Not with the window (the browser takes the focus so too as it leaves the page: see goOut),
  // nor by a press on another option's words, which takes it away until the button is up.
  of.addEventListener("focusout", (e) => { if (document.hasFocus() && !of.contains(e.relatedTarget) && !(group && of.matches(":active"))) { arrowed = false; fire(); } });
  // a press on the option the arrows came to changes nothing there: it is chosen now (on another one, that one's change comes first)
  if (group) of.addEventListener("click", () => { const w = waiting.get(of); if (w && !keyed) setTimeout(w.fire); });
}

/** Builds a list of choices only when what it lists changed, and never while the focus is in it. True when it is to be filled. */
const built = new Map();
function rebuilt(box, lists) {
  const sig = JSON.stringify(lists);
  if (built.get(box) === sig || box.contains(document.activeElement)) return false;
  built.set(box, sig);
  box.textContent = "";
  return true;
}

// ---- theme: system, bright or dark. The page carries the choice in
// data-theme from its first byte (harness writes it there); a change shows
// at once, is kept by harness ([desk] theme), and the app's window is told.
const lightScheme = window.matchMedia("(prefers-color-scheme: light)");
const themeChoice = () => { const v = document.documentElement.dataset.theme; return v === "bright" || v === "dark" ? v : "system"; };
const themeShown = () => { const c = themeChoice(); return c === "system" ? (lightScheme.matches ? "bright" : "dark") : c; };

function renderTheme() {
  const to = themeShown() === "bright" ? "Dark theme" : "Bright theme";
  $("themeBtn").setAttribute("aria-label", to);
  $("themeBtn").title = to;
  for (const r of document.querySelectorAll('input[name="theme"]')) r.checked = r.value === themeChoice();
}

// The page's colours ease, and every press is taken meanwhile (a view
// transition would lie over the page and take them). At once when the change
// came from the keyboard, or with reduced motion.
let easing = 0;
function showTheme(choice) {
  const root = document.documentElement;
  if (root.dataset.theme === choice) return renderTheme();
  const before = themeShown();
  root.dataset.theme = choice;
  const eases = !keyed && !window.matchMedia("(prefers-reduced-motion: reduce)").matches && themeShown() !== before;
  clearTimeout(easing);
  root.classList.toggle("theme-shift", eases);
  if (eases) easing = setTimeout(() => root.classList.remove("theme-shift"), 320);
  renderTheme();
  bridge({ theme: choice });
}

// The look (theme, avatar size) set in this window: how many changes are on
// their way to harness, and when the last one was answered. A state asked
// for before that may still carry the look from before the change, and is
// not let to flip the page back and forth (see loadState).
let lookBusy = 0;
let lookSettled = 0;

/** Sends one change of the look and waits for its answer. */
async function look(send) {
  lookBusy++;
  try {
    await send();
  } finally {
    lookBusy--;
    lookSettled = performance.now();
  }
}

// (while a change is on its way or waits for the last arrow, the choice harness has: a refusal goes back to that; and the one asked for last)
let themeHad = null;
let themeAsked = null;
// the theme as set, with none the arrows only pass (they show it, see listChanged)
const themeSet = () => (waiting.has(themes) ? themeAsked || themeHad : themeChoice());

async function setTheme(choice) {
  if (themeHad === null) themeHad = themeChoice();
  themeAsked = choice;
  const inside = $("settings").open;
  const last = turnAt("themeOutcome");
  const sent = look(() => inTurn("theme", () => post("settings", { theme: choice })));
  showTheme(choice);
  const done = $("settings").open ? slow("themeOutcome", last) : () => {};
  try {
    await sent;
    done();
    if (themeHad !== null) themeHad = choice;
    if (!last()) return;
    if (S.settings) S.settings.theme = choice;
    // (the arrows have gone on from it: what is shown is another one)
    if (!waiting.has(themes)) tell("themeOutcome", $("settings").open ? "Saved." : "");
  } catch (e) {
    done();
    if (!last()) return;
    // (an answer that broke off: the one chosen stays until harness says which it has)
    if (e instanceof BrokeOff) themeHad = choice;
    if (!waiting.has(themes)) showTheme(themeHad);
    if (S.settings) S.settings.theme = themeHad;
    // said where the press was: in Settings, open still or shut meanwhile, or under the chat
    const here = inside || $("settings").open;
    if (here) {
      tell("themeOutcome", refusal(e), true);
      notTaken("themeOutcome", e, choice, () => S.settings && S.settings.theme);
    }
    alsoOnDesk("themeOutcome", refusal(e, ""), unless(e, "Not saved: "), here);
  }
  themeAsked = null;
  if (!waiting.has(themes)) themeHad = null;
}

/** The theme chosen in Settings: saved, unless the arrows came back to where they began. Then what harness has is shown. */
function pickTheme(choice) {
  if (choice !== (themeAsked || themeHad)) return setTheme(choice);
  showTheme((!themeAsked && S.settings && S.settings.theme) || choice);
  if (!themeAsked) themeHad = null;
}

$("themeBtn").addEventListener("click", () => setTheme(themeShown() === "bright" ? "dark" : "bright"));
for (const r of themes.querySelectorAll("input")) {
  r.addEventListener("change", () => {
    if (!r.checked) return;
    if (themeHad === null) themeHad = themeChoice();
    // walked to, it shows at once
    if (listChanged(themes, "themeOutcome", () => pickTheme(r.value))) showTheme(r.value);
  });
}
lightScheme.addEventListener("change", renderTheme);
renderTheme();
bridge({ theme: themeChoice() });

// ---- the avatar's size: large above the chat, or small in the lower
// right corner with the chat taking the room. Kept by harness like the theme.
const avatarSize = () => (document.documentElement.dataset.avatar === "small" ? "small" : "large");

function renderStageBtn() {
  // the size it changes to, in Settings' words
  const to = avatarSize() === "small" ? "Large portrait" : "Small portrait";
  $("stageBtn").setAttribute("aria-label", to);
  $("stageBtn").title = to;
}

// (at once: an effect over the page would take the next press)
function showAvatarSize(size) {
  if (avatarSize() === size) return renderStageBtn();
  // the log stays at its end if it was there; a place being read further up stays
  const atEnd = logStood();
  // (and the button that was pressed stays under the hand, where the page is scrolled)
  steady(() => {
    document.documentElement.dataset.avatar = size;
    renderStageBtn();
    // (its line about a live session is another at each size)
    if (S.data) renderCard();
    if (atEnd && logFar() > 0) $("log").scrollTop = logPlace();
    fitStage();
  });
}

let sizeHad = null;

async function setAvatarSize(size) {
  if (sizeHad === null) sizeHad = avatarSize();
  const inside = $("settings").open;
  const last = turnAt("sizeOutcome");
  const sent = look(() => inTurn("size", () => post("settings", { avatar_size: size })));
  showAvatarSize(size);
  const done = $("settings").open ? slow("sizeOutcome", last) : () => {};
  try {
    await sent;
    done();
    if (sizeHad !== null) sizeHad = size;
    if (!last()) return;
    if (S.settings) S.settings.avatar_size = size;
    renderSizeChoice();
    tell("sizeOutcome", $("settings").open ? "Saved." : "");
  } catch (e) {
    done();
    if (!last()) return;
    // (as the theme)
    if (e instanceof BrokeOff) sizeHad = size;
    showAvatarSize(sizeHad);
    if (S.settings) S.settings.avatar_size = sizeHad;
    renderSizeChoice();
    // said where the press was: in Settings, open still or shut meanwhile, or under the chat
    const here = inside || $("settings").open;
    if (here) {
      tell("sizeOutcome", refusal(e), true);
      notTaken("sizeOutcome", e, size, () => S.settings && S.settings.avatar_size);
    }
    alsoOnDesk("sizeOutcome", refusal(e, ""), unless(e, "Not saved: "), here);
  }
  sizeHad = null;
}

$("stageBtn").addEventListener("click", () => setAvatarSize(avatarSize() === "small" ? "large" : "small"));
renderStageBtn();
const renderSizeChoice = () => { for (const r of document.querySelectorAll('input[name="avatarSize"]')) r.checked = r.value === avatarSize(); };
for (const r of document.querySelectorAll('input[name="avatarSize"]')) r.addEventListener("change", () => { if (r.checked) setAvatarSize(r.value); });

// ---- Settings' tabs: one pane shown; arrows move between tabs
const tabs = [...document.querySelectorAll('.tabs [role="tab"]')];

/**
 * What scrolls in Settings: the pane's box under the tabs; in a short
 * window (desk.css: under 480 px high) the dialog itself, with only the
 * tabs staying put.
 */
const scroller = () => (getComputedStyle($("settingsBody")).overflowY === "visible" ? $("settings") : $("settingsBody"));

function showTab(tab, focus) {
  closeBubble();
  wordsLeave = false;
  for (const x of tabs) {
    const on = x === tab;
    x.setAttribute("aria-selected", String(on));
    x.tabIndex = on ? 0 : -1;
    $(x.getAttribute("aria-controls")).hidden = !on;
  }
  // (a field's width is known only once its pane shows: a value cut there gets its tooltip now, a line cut there its "Show all")
  for (const f of $(tab.getAttribute("aria-controls")).querySelectorAll('input[type="text"]')) cutTitle(f);
  cutAgain();
  // a pane opens at its top
  $("settingsBody").scrollTop = 0;
  if (scroller() === $("settings")) $("settings").scrollTop = Math.min($("settings").scrollTop, $("settings").querySelector(".dlg-head").offsetHeight + 24);
  if (focus) tab.focus();
  lookAgain();
  renderFacts();
  if (tab.id === "tabConn") loadConnectors();
  if (tab.id === "tabChanges") loadChanges();
}
for (const [i, x] of tabs.entries()) {
  x.addEventListener("click", () => showTab(x));
  x.addEventListener("keydown", (e) => {
    // in a narrow window the tabs are in rows: up and down move between the rows
    const perRow = tabs.findIndex((t) => t.offsetTop > tabs[0].offsetTop);
    const row = (by) => (perRow > 0 && tabs[i + by] ? i + by : i);
    const to = { ArrowRight: i + 1, ArrowLeft: i - 1, Home: 0, End: tabs.length - 1, ArrowDown: row(perRow), ArrowUp: row(-perRow) }[e.key];
    if (to === undefined) return;
    // (an arrow that leads nowhere is taken too: it must not scroll what is behind the tabs)
    e.preventDefault();
    if (to !== i) showTab(tabs[(to + tabs.length) % tabs.length], true);
  });
}

// Until harness's facts were read once, Personality, Voice and System show
// none (they would be guesses): "Loading…", or why the facts didn't load,
// with "Try again". Appearance is on the page from its first byte and stays;
// Connectors and Changes ask for their own lists, and say so themselves.
let factsWhy = ""; // why the last read of the facts failed
function renderFacts() {
  const tab = tabs.find((x) => x.getAttribute("aria-selected") === "true");
  const on = !S.data && tab.id !== "tabConn" && tab.id !== "tabChanges";
  $("settingsBody").classList.toggle("no-facts", !S.data);
  // gone with the focus on "Try again", the focus goes to the pane's tab
  if (!on && document.activeElement === $("setAgain")) tab.focus();
  $("setLoading").hidden = !on || !!factsWhy;
  loadFailed($("setFailed"), on && factsWhy ? "Settings didn't load: " + factsWhy : "");
}
$("setAgain").addEventListener("click", () => once($("setAgain"), loadState));

// ---- the personality: which one, and the owner's additions (persona.md)
const whoLabel = (w) => w.name || w.title || w.id;

function renderWho() {
  const w = S.who;
  const box = $("whoChoices");
  // the cards stay the elements they are: a state load never takes one from under the pointer or the focus
  if (rebuilt(box, [w.choices, w.default])) {
    for (const c of w.choices || []) {
      const lab = el("label");
      const r = el("input");
      r.type = "radio";
      r.name = "who";
      r.value = c.id;
      r.addEventListener("change", () => { if (r.checked) listChanged(box, "whoPickOutcome", () => pickWho(c)); });
      const words = el("span");
      const kind = [c.name && c.title ? c.title : "", c.own ? "yours" : "", c.id === w.default ? "default" : ""].filter(Boolean).join(", ");
      words.append(bidi.name(el("span", "name", whoLabel(c))), el("span", "kind", kind.charAt(0).toUpperCase() + kind.slice(1)));
      lab.append(r, words);
      box.append(lab);
    }
  }
  if (!busy("whoPickOutcome") && !waiting.has(box)) for (const r of box.querySelectorAll("input")) r.checked = r.value === w.id;
  const now = (w.choices || []).find((c) => c.id === w.id);
  $("whoText").hidden = !(now && now.text);
  putProse($("whoTextBody"), now ? now.text : "");
  note("whoNote", w.note || "", true);
  $("whoNote").hidden = !w.note;
  // never under the owner's typing, nor over a refused value still to be corrected
  for (const [id, , , has] of whoFields) {
    if (!leftAlone($(id))) fill($(id), w[has] || "");
  }
  $("whoName").placeholder = now && now.name ? now.name : "No name";
  // the owner's words: harness's, until the owner changes what is in the field
  const field = $("whoWords");
  // (typed in this tab before the page was loaded anew: they stand as not saved, unless harness has them by now)
  if (ownBack !== null && S.data) {
    if (ownBack.trim() !== (w.words || "").trim()) {
      oneWay(ownBack.length);
      field.value = ownBack;
      wordsPut = w.words || "";
    }
    ownBack = null;
  }
  if (!leftAlone(field) && (wordsPut === null || field.value === wordsPut)) {
    oneWay((w.words || "").length);
    field.value = w.words || "";
    wordsPut = field.value;
  }
  wordsBtn();
  wordsSaid();
}

// each field of Details: its line, the POST's name for it, the state's
const whoFields = [["whoName", "whoOutcome", "name", "own_name"], ["whoAddress", "whoAddressOutcome", "address", "address"], ["whoLanguage", "whoLanguageOutcome", "language", "language"]];
for (const [id, at, key, has] of whoFields) {
  savedOnChange(id, at, () => S.who[has] || "", (v) => inTurn(id, async () => {
    await post("personality", { [key]: v });
    S.who[has] = v;
    // (with no name of its own it has the personality's)
    if (has === "own_name") S.who.name = v || ((S.who.choices || []).find((c) => c.id === S.who.id) || {}).name || "";
  }));
}
for (const id of Object.keys(most)) {
  // (letters being composed are counted once they are done)
  $(id).addEventListener("input", (e) => { if (!e.isComposing) gauge($(id)); });
  $(id).addEventListener("compositionend", () => gauge($(id)));
}

/** Another personality answers; its portrait comes with it, where that portrait is installed (bringPortrait). */
function pickWho(c) {
  saveList($("whoChoices"), "whoPickOutcome", () => S.who.id, async () => {
    const mine = { who: c.id, at: Date.now(), turn: turns.get("avatarOutcome") };
    bringing.push(mine);
    try {
      await inTurn("who", async () => {
        await post("personality", { personality: c.id });
        S.who.id = c.id;
      });
    } catch (e) {
      // (with no answer, the next state tells whether harness took it)
      if (!(e instanceof NoAnswer)) bringing = bringing.filter((x) => x !== mine);
      throw e;
    }
  }, renderWho);
}

// The personalities chosen here whose portrait was not asked for yet: `who`,
// when, and the last choice of a portrait then (`turn`). As the page is left
// they go with the tab, under this key: the next desk in it asks.
const BRINGS = "desk.brings";
let bringing = [];
try {
  bringing = JSON.parse(sessionStorage.getItem(BRINGS)) || [];
  sessionStorage.removeItem(BRINGS);
} catch (_) {}

function keepBringing() {
  const left = bringing.filter((x) => x.turn === turns.get("avatarOutcome")).map((x) => ({ who: x.who, at: x.at, left: true }));
  try {
    if (left.length) sessionStorage.setItem(BRINGS, JSON.stringify(left));
    else sessionStorage.removeItem(BRINGS);
  } catch (_) {}
}

/**
 * The portrait of the personality that stands, once no choice of one is on
 * its way: harness takes any portrait, so one asked for before that would
 * stay when its personality is refused. It is a change of its own
 * (pickAvatar): what came of it is said under Portrait. It isn't asked for
 * when a portrait was chosen meanwhile, nor after a minute.
 */
function bringPortrait() {
  if (queues.has("who")) return;
  bringing = bringing.filter((x) => Date.now() - x.at < 60000);
  const at = bringing.map((x) => x.who).lastIndexOf(S.who.id);
  // (chosen after it on the page left: harness may take that one yet)
  if (at < 0 || bringing.slice(at + 1).some((x) => x.left)) return;
  const { who, turn } = bringing[at];
  bringing = [];
  if (turn !== turns.get("avatarOutcome") || waiting.has($("avatarChoices"))) return;
  const { avatar } = (S.who.choices || []).find((x) => x.id === who) || {};
  if (avatar && avatar !== avatarNow() && (S.settings.avatars || []).includes(avatar)) pickAvatar(avatar);
}

// What the page last put in "Your own words". The field is filled from
// harness only while it still holds that, so the saved words show and what
// the owner types is never written over.
let wordsPut = null;
// words typed there and not saved that came with the tab (takeBack), until harness's are known; and the ones to go with it (leaving)
let ownBack = null;
const ownLeft = () => (ownBack !== null ? ownBack : S.data && wordsChanged() ? $("whoWords").value : null);
const wordsChanged = () => $("whoWords").value.trim() !== (S.who.words || "").trim();
// "Save words" pressed and harness not answered yet; harness's refusal of the
// words in the field; Settings asked to close with words not saved, or while
// they are on their way (it then closes when they are taken); the press whose
// answer broke off: whether harness has those words isn't known
let wordsGoing = false;
let wordsRefused = "";
let wordsLost = null;
let wordsAsked = false;
let wordsLeave = false;

/**
 * "Save words" is on while the field differs from what harness has. Turned
 * off while it has the focus, it keeps the focus (a disabled button loses
 * it) and lets presses go; it is disabled once the focus has left it.
 */
function wordsBtn() {
  const b = $("whoWordsBtn");
  const off = !wordsChanged();
  const held = off && document.activeElement === b;
  b.disabled = off && !held;
  if (held) b.setAttribute("aria-disabled", "true");
  else if (!wordsGoing) b.removeAttribute("aria-disabled");
}

/**
 * The words are several lines, so they are saved with a button, and the
 * line by it says where they stand: "Not saved" while the field differs
 * from what harness has (with "Discard" beside "Save words"), harness's
 * sentence when it refused them, and why Settings did not close when that
 * was asked with words not saved. "Saving…" and "Saved." are tell()'s;
 * while the words are on their way there is nothing to discard. Refused
 * words are marked as a refused field is, until they are sent again,
 * discarded, or what harness has.
 */
function wordsSaid() {
  const p = $("whoWordsOutcome");
  const changed = wordsChanged();
  if (changed && wordsRefused && !wordsLost) $("whoWords").setAttribute("aria-invalid", "true");
  else $("whoWords").removeAttribute("aria-invalid");
  const drop = $("whoWordsDrop");
  // gone with the focus on it, the focus goes to the words
  if (!changed && document.activeElement === drop) $("whoWords").focus();
  drop.hidden = !changed;
  if (wordsGoing) return drop.setAttribute("aria-disabled", "true");
  drop.removeAttribute("aria-disabled");
  if (!changed) {
    wordsRefused = "";
    wordsLost = null;
    wordsAsked = false;
    if (!p.classList.contains("ok")) tell("whoWordsOutcome", "");
    return;
  }
  // (asked to close, that is answered first; harness's refusal is there again at the next keystroke)
  const text = wordsAsked ? (wordsLost ? AWAY : "Not saved.") + " Save or discard first." : wordsRefused || "Not saved";
  if (p.textContent === text) return;
  tell("whoWordsOutcome", wordsRefused || wordsAsked ? text : "", true);
  if (wordsRefused || wordsAsked) return;
  note("whoWordsOutcome", text);
  p.classList.add("todo");
}

// Each paragraph has its own direction. A browser finds it anew for every
// line, which takes seconds for a pasted book: more than 100,000 letters have
// the direction of the first one.
const oneWay = (letters) => $("whoWords").classList.toggle("long", letters > 100000);
$("whoWords").addEventListener("beforeinput", (e) => { if (e.data && e.data.length > 1000) oneWay($("whoWords").value.length + e.data.length); });
$("whoWords").addEventListener("input", () => {
  oneWay($("whoWords").value.length);
  wordsAsked = false;
  wordsBtn();
  wordsSaid();
});
$("whoWordsBtn").addEventListener("blur", wordsBtn);
$("whoWordsBtn").addEventListener("click", () => once($("whoWordsBtn"), async () => {
  const field = $("whoWords");
  const words = field.value.trim();
  wordsGoing = true;
  wordsRefused = "";
  wordsLost = null;
  wordsAsked = false;
  // (what the page put there is these words now: the ones from before, typed again meanwhile, are the owner's)
  const put = wordsPut;
  wordsPut = field.value;
  underway.add(field);
  wordsSaid();
  // a press on a button is answered at once
  tell("whoWordsOutcome", SAVING);
  try {
    await inTurn("whoWords", () => post("personality", { words }));
  } catch (e) {
    wordsGoing = wordsLeave = false;
    wordsPut = put;
    underway.delete(field);
    tell("whoWordsOutcome", "");
    // refused: what was typed stays, with harness's sentence beside the button
    wordsRefused = refusal(e);
    if (e instanceof BrokeOff) {
      const mine = (wordsLost = {});
      onceKnown(() => {
        if (wordsLost !== mine) return;
        wordsLost = null;
        wordsRefused = "";
        wordsBtn();
        wordsSaid();
      });
    }
    wordsSaid();
    return alsoOnDesk("whoWordsOutcome", refusal(e, ""), unless(e, "Not saved: "));
  }
  wordsGoing = false;
  S.who.words = words;
  // what the field holds is what harness has now
  if (field.value.trim() === words) wordsPut = field.value;
  tell("whoWordsOutcome", "Saved.");
  wordsSaid();
  // Close or Escape came while they were on their way
  if (wordsLeave) closeSettings();
  await loadState();
  underway.delete(field);
}).then(wordsBtn));
// going on in Settings takes back the wish to close it
$("settings").addEventListener("input", () => { wordsLeave = false; });
// Discard: the field holds what harness has again
$("whoWordsDrop").addEventListener("click", () => {
  if (wordsGoing) return;
  const field = $("whoWords");
  field.value = S.who.words || "";
  oneWay(field.value.length);
  wordsPut = field.value;
  wordsRefused = "";
  wordsLost = null;
  wordsAsked = false;
  field.focus();
  wordsBtn();
  wordsSaid();
});

// The providers harness knows by name, written as their makers write them
// (the setup page's list, desk-app/src/setup.zig, and Gemini); any other
// shows as it is named in config.ini. What is sent stays the name.
const PROVIDERS = { anthropic: "Anthropic", openai: "OpenAI", openrouter: "OpenRouter", opencode: "opencode", venice: "Venice", omnigate: "omnigate", gemini: "Gemini" };
const providerName = (name) => PROVIDERS[name] || name;

// Each provider keeps its models, as on the setup pages: the ones last used
// with it on this page (`kept`), else its usual ones, which harness names. A
// model with none to take its place stays, and the line under it says whose
// it is (`setFor`) until it is changed.
const kept = {};
const setFor = {};
/** A value that names its provider itself: "omnigate:claude-haiku" (and not "llama3.1:8b"). */
const namesOwn = (v) => v.includes(":") && (S.settings.system.providers || []).some((p) => p.name === v.slice(0, v.indexOf(":")));
function keepModels() {
  const sys = S.settings.system || {};
  // (while a provider is being saved the models may still be the ones before)
  if (!sys.provider || busy("sysProviderOutcome")) return;
  const had = (kept[sys.provider] = kept[sys.provider] || {});
  for (const [, , key] of sysFields) {
    const left = setFor[key];
    if (left && (left.value !== sys[key] || left.of === sys.provider)) delete setFor[key];
    if (sys[key] && !setFor[key]) had[key] = sys[key];
  }
}

/** What choosing the provider `to` sends: its name, and the models that come with it. */
function withModels(to) {
  const sys = S.settings.system || {};
  const usual = (sys.providers || []).find((p) => p.name === to) || {};
  const sent = { provider: to };
  for (const [id, , key] of sysFields) {
    const v = underway.has($(id)) ? $(id).value.trim() : sys[key] || "";
    // Helpers' or Memory's not set stays so, and one that names its provider stays
    if (key !== "model" && (!v || namesOwn(v))) continue;
    const m = (kept[to] || {})[key] || usual[key];
    if (m) sent[key] = m;
  }
  return sent;
}

/**
 * Posts a change of System, made in the field `id`; true when it waits: while
 * harness works it is saved and applies later (`waits` in the answer, and in
 * the state until then).
 */
async function postSystem(sent, id) {
  const r = await post("system", sent);
  const waits = !!(r && r.waits);
  if (S.settings.system) S.settings.system.waits = waits;
  if (waits) waitsUnder(id);
  return waits;
}

/** That a change waits is said once, under the field changed last (Provider, when it was not changed on this page): its line goes there. */
function waitsUnder(id) {
  const line = $("sysWaits");
  const from = line.parentElement.querySelector("select, input");
  if (from === $(id)) return;
  put(line, "");
  line.hidden = true;
  $(id).parentElement.append(line);
  from.setAttribute("aria-describedby", from.getAttribute("aria-describedby").replace(" sysWaits", ""));
  $(id).setAttribute("aria-describedby", $(id).getAttribute("aria-describedby") + " sysWaits");
}

function renderSystem() {
  const sys = S.settings.system || {};
  keepModels();
  $("sysVersion").textContent = S.version || "";
  $("sysHome").textContent = sys.home || "";
  bidi.text($("sysHome"), "code");
  $("sysWorkspace").textContent = sys.workspace || "";
  bidi.text($("sysWorkspace"), "code");
  $("sysWorkspace").hidden = $("sysWorkspace").previousElementSibling.hidden = !sys.workspace;
  const sel = $("sysProvider");
  // the list is the elements it is until the providers change; never built under the focus
  if (rebuilt(sel, sys.providers || [])) {
    for (const p of sys.providers || []) {
      const o = el("option", null, providerName(p.name) + (p.address !== false ? (p.key ? "" : " (no key)") : p.key ? " (no address)" : " (no key or address)"));
      o.value = p.name;
      sel.append(o);
    }
    sel.value = sys.provider || "";
  }
  if (!busy("sysProviderOutcome") && !waiting.has(sel) && sel.value !== (sys.provider || "")) sel.value = sys.provider || "";
  // never under the owner's typing, nor over a refused value still to be corrected
  for (const [id, , key] of sysFields) {
    if (!leftAlone($(id))) {
      fill($(id), sys[key] || "");
      cutTitle($(id));
    }
  }
  const under = (id, text) => {
    put($(id), text);
    $(id).hidden = !text;
  };
  for (const [id, , key] of sysFields) {
    const left = setFor[key];
    under(id + "For", left && left.value === sys[key] && left.of !== sys.provider ? "This model was set for " + providerName(left.of) + "." : "");
  }
  // (it has the room under its field; whose model that is comes after it)
  const waits = sys.waits === true;
  if (!waits) waitsUnder("sysProvider");
  under("sysWaits", waits ? "Saved. It applies when the work under way ends." : "");
  const beside = $("sysWaits").parentElement.querySelector(".hint");
  if (waits && beside.id.endsWith("For")) under(beside.id, "");
  // the provider harness runs with has no key or no address: said in the room under the list (how they are set is behind the "i")
  const now = (sys.providers || []).find((p) => p.name === sys.provider);
  const missing = !now ? "" : now.address !== false ? (now.key ? "" : "key is stored") : now.key ? "address is set" : "key is stored and no address is set";
  // (one room for both: what is refused is said first there, and a cut takes the rest)
  const both = !!missing && waits && $("sysWaits").parentElement === sel.parentElement;
  if (both) under("sysWaits", "");
  const lacks = missing ? "No " + providerName(now.name) + " " + missing + ": model calls are refused." + (both ? " Saved. It applies when the work under way ends." : "") : "";
  const said = $("sysNoKey");
  if ((said.dataset.said || "") !== lacks) {
    // (read whole, it keeps its room when only "It applies ..." goes)
    const whole = lacks && said.classList.contains("whole") && said.dataset.said.startsWith(lacks);
    said.style.minHeight = whole ? said.offsetHeight + "px" : "";
    said.dataset.said = lacks;
    if (whole) said.firstChild.nodeValue = lacks;
    else {
      said.classList.remove("whole", "cut");
      said.textContent = lacks;
      said.hidden = !lacks;
      cut(said);
    }
  }
  const hours = S.quiet && S.quiet.hours ? S.quiet.hours : "";
  if (!leftAlone($("sysQuietIn"))) fill($("sysQuietIn"), hours);
  put($("sysQuiet"), hours ? (S.quiet.now ? "Quiet now." : "Not quiet now.") : "Off.");
  // the microphone: a fact, set in config.ini. Where recordings go stays in sight
  const vp = S.settings.voice_provider || "";
  const vh = S.settings.voice_host || "";
  put($("micProvider"), S.settings.voice ? (vp ? providerName(vp) + (vh ? " (" + vh + ")" : "") : "Set") : "None. The microphone is off.");
  put($("micFact"), S.settings.voice ? "Recordings are sent to " + (vp ? "this provider" : "the transcription provider") + " to be transcribed." : "");
  $("micFact").hidden = !S.settings.voice;
}

// each field of System: its line, and its name in the POST and in the state
const sysFields = [["sysModelIn", "sysOutcome", "model"], ["sysWorker", "sysWorkerOutcome", "worker_model"], ["sysMemory", "sysMemoryOutcome", "memory_model"]];

// ---- Connectors: harness's directory, what is connected here, and how
// to change it (each is the owner's to turn on, on the computer harness runs on)
let connectors = null;

/**
 * A list of Settings that didn't load says so in `line`, with "Try again"
 * beside the sentence; no `text` takes the line away.
 */
function loadFailed(line, text) {
  put(line.firstElementChild, text || "");
  line.hidden = !text;
}

/** "Try again" (the button `id`) asks with `load`; when its line goes with the answer, the focus goes to the pane's tab. */
function retry(id, load, tab) {
  $(id).addEventListener("click", () => once($(id), async () => {
    const had = document.activeElement === $(id);
    await load();
    if (had && $(id).parentElement.hidden) $(tab).focus();
  }));
}

// The list of the tab that is open (Connectors, Changes) is read again by
// itself (`quiet`) as harness's facts change and as the window is seen again:
// a connector is signed in from a terminal, a change undone in the chat. One
// reading at a time, and none while an Undo is on its way (`listAsks`): what
// changed meanwhile is read after it (`listStale`). An answer that is the one
// shown draws nothing, and a reading that fails says nothing.
let listAsks = 0;
let listStale = false;
let connAsked = 0;
function listAgain() {
  if (listAsks) return void (listStale = true);
  listStale = false;
  if (!$("settings").open || document.hidden) return;
  if ($("tabConn").getAttribute("aria-selected") === "true") loadConnectors(true);
  if ($("tabChanges").getAttribute("aria-selected") === "true") loadChanges(true);
}
function listAnswered() {
  if (--listAsks === 0 && listStale) listAgain();
}
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);

async function loadConnectors(quiet) {
  // until the first answer; a later load keeps the list that is there
  if (!connectors && !quiet) note("connCount", "Loading…");
  const mine = ++connAsked;
  let read = null;
  let failed = "";
  listAsks++;
  try {
    const got = await api("connectors");
    read = got;
    // (a note and no list: it didn't load, and what was there stays)
    if (got.note && !(got.entries || []).length) failed = got.note;
  } catch (e) {
    // (read by itself: nothing is said of it)
    if (quiet) failed = "no list";
    else failed = refusal(e, "");
  }
  // (asked for again meanwhile: that answer is the newer one)
  const old = mine !== connAsked || (quiet && (failed || (same(read, connectors) && $("connFailed").hidden)));
  // (nothing new: an older answer that waits to be drawn is let go)
  if (old && !failed && mine === connAsked) listWaits.delete($("connList"));
  if (!old) drawList($("connList"), quiet, () => {
    if (!failed) connectors = read;
    if (read) note("connNote", failed || !read.note ? "" : ended(read.note), true);
    loadFailed($("connFailed"), failed && "The connectors didn't load: " + ended(failed));
    renderConnectors();
  });
  listAnswered();
}
retry("connAgain", loadConnectors, "tabConn");

// each state: what it is called, and how to change it, as a sentence with
// its command (every second part is a command)
const connStates = {
  // (some services take no registration: the command says which client of the owner's to make first)
  off: ["Not connected", (c) => ["", "harness connect " + c.name, c.needs_client ? " says what it needs: a client of your own." : " turns it on."]],
  on: ["Connected", (c) => ["", "harness disconnect " + c.name, " turns it off."]],
  signed_in: ["Connected, signed in", (c) => ["", "harness disconnect " + c.name, " turns it off."]],
  not_signed_in: ["In mcp.ini, not signed in", (c) => ["", "/connect " + c.name, " in the chat, or ", "harness mcp login " + c.name, ", signs it in."]],
  token_stored: ["Connected, token stored", (c) => ["", "harness disconnect " + c.name, " turns it off."]],
  no_token: ["In mcp.ini, token not stored", (c) => ["", "harness secret add " + (c.token || c.name), " stores the token."]],
};
/** A line of facts, `parts`, in `e`: each whole, and with its dot before it (a second line begins with one, none ends on one). */
function putParts(e, parts) {
  if (e.textContent === parts.join(" · ")) return;
  e.textContent = "";
  parts.forEach((p, i) => e.append(i ? " " : "", el("span", "part", (i ? "· " : "") + p)));
}

// in mcp.ini but not finished: a sign-in or a token is still to come
const connTodo = ["not_signed_in", "no_token"];

function renderConnectors() {
  const all = connectors ? connectors.entries || [] : [];
  // the filter is there when there is a list to filter
  $("connFind").hidden = all.length === 0;
  $("connEmpty").hidden = true;
  if (!connectors) return note("connCount", "");
  // as their rows say it: one that is not finished is not connected
  const todo = all.filter((c) => connTodo.includes(c.state)).length;
  const on = all.filter((c) => c.state !== "off").length - todo;
  putParts($("connCount"), all.length === 0 ? [] : [all.length + (all.length === 1 ? " connector" : " connectors"), on + " connected"].concat(todo ? todo + " not signed in or without a token" : []));
  $("connCount").hidden = all.length === 0;
  const words = [...new Set($("connFind").value.trim().toLowerCase().split(/\s+/))];
  // the connected first, each state's by title
  // (each word by itself: "google cloud" finds Google's Cloud SQL)
  const shown = all.filter((c) => {
    const said = (c.name + " " + c.title + " " + c.about).toLowerCase();
    return words.every((w) => said.includes(w));
  });
  shown.sort((x, y) => (x.state === "off") - (y.state === "off") || x.title.localeCompare(y.title, "en", { sensitivity: "base", numeric: true }));
  putRows($("connList"), shown, (c) => c.name, JSON.stringify, (c) => {
    const [said, how] = connStates[c.state] || connStates.off;
    const li = el("li", c.state === "off" ? null : connTodo.includes(c.state) ? "todo" : "on");
    const head = el("div", "conn-head");
    head.append(bidi.name(el("span", "name", c.title)), el("span", "conn-state", said));
    const line = el("p", "conn-how");
    withCommands(line, how(c));
    li.append(head, el("p", "fine", c.about + (c.local ? " Runs on this computer." : "")), line);
    return li;
  });
  const none = all.length === 0 ? "No connectors yet." : shown.length === 0 ? "No connector matches." : "";
  put($("connEmpty"), none);
  // ("didn't load" stands there instead)
  $("connEmpty").hidden = !none || (all.length === 0 && !$("connFailed").hidden);
}

$("connFind").addEventListener("input", renderConnectors);

// ---- Changes: what the agent changed about its own setup, and Undo where
// harness can put it back exactly (what was written stays in the chat's
// /change N)
let changes = null;

// the changes whose Undo is on its way, by number: a row drawn anew meanwhile says so too, and takes no press
const undoing = new Set();

/** The list again: when its pane is opened, and by itself (`quiet`, see listAgain). An Undo changes only its own row (undoSaid). */
async function loadChanges(quiet) {
  // until the first answer; a later load keeps the list that is there
  if (!changes && !quiet) note("chgCount", "Loading…");
  const mine = ++changesAsked;
  let got = null;
  let failed = "";
  listAsks++;
  try {
    got = await api("changes");
    // (as the connectors)
    if (got.note && !(got.changes || []).length) failed = got.note;
  } catch (e) {
    // (read by itself: nothing is said of it)
    if (quiet) failed = "no list";
    else failed = refusal(e, "");
  }
  // (asked for again meanwhile, or an Undo pressed: that answer is the newer one)
  const old = mine !== changesAsked || (quiet && (failed || (same(got, changes) && $("chgFailed").hidden)));
  if (old && !failed && mine === changesAsked) listWaits.delete($("chgList"));
  if (!old) drawList($("chgList"), quiet, () => {
    // (undone elsewhere: its row says so as after its own Undo, at the height it has)
    if (quiet) for (const c of (changes && changes.changes) || []) {
      const now = c.undone_at ? null : got.changes.find((x) => x.n === c.n);
      if (now && now.undone_at) undoSaid(c.n, "", true, now.undone_at);
    }
    if (got && !failed) changes = got;
    // (an Undo refused in a row that is gone stands there until it was read)
    if (got && (!failed && got.note || !unseen.has("chgFail"))) note("chgFail", failed || !got.note ? "" : ended(got.note), true);
    loadFailed($("chgFailed"), failed && "The changes didn't load: " + ended(failed));
    renderChanges(quiet);
  });
  listAnswered();
}
let changesAsked = 0;

// What a new answer changes in a list waits while a press is down on it,
// and while an Undo asks in a list too short to scroll: no row moves from
// under the hand. A row that moved all the same, or is new in the list, takes
// no press for half a second (hold).
const listWaits = new Map();
let listPressed = false;
const chgRow = (n) => $("chgList").querySelector('li[data-n="' + n + '"]');

/**
 * Draws what has come for `list` (`draw`). The row whose Undo asks, or that
 * has the focus, stays where it is, and in a list that is scrolled the first
 * one in view: what comes above it is scrolled past. Read by itself
 * (`quiet`) the list keeps the row under the pointer too, and the first one
 * in view wherever it stands; of those one that is as it was, while there is
 * one: a row that changed may have another place in the list now. But what
 * the reader is at over the list stays first of all (overList).
 */
function drawList(list, quiet, draw) {
  const pane = scroller();
  const asks = list.querySelector(".armed");
  const waits = listPressed || (asks && pane.scrollHeight <= pane.clientHeight);
  if (waits && list.getClientRects().length) return listWaits.set(list, () => drawList(list, quiet, draw));
  listWaits.delete(list);
  const view = paneView();
  const were = new Map([...list.children].map((li) => [li, li.getBoundingClientRect().top]));
  const seen = [...were.keys()].filter((li) => li.getBoundingClientRect().bottom > view.top);
  const own = (asks || document.activeElement).closest("li");
  const on = quiet && seen.find(under);
  const first = quiet || list.getBoundingClientRect().top < view.top ? seen : [];
  const at = overList(list);
  const stood = pane.scrollTop;
  const was = at && at.getBoundingClientRect().top;
  draw();
  const now = (li) => (li.isConnected ? li : rowIn(list, li.dataset.n));
  const held = were.has(own) && now(own) ? own : [on, ...first].find((li) => li && li.isConnected) || first.find(now);
  if (held && now(held).getClientRects().length) pane.scrollTop += now(held).getBoundingClientRect().top - were.get(held);
  // (a field that sticks under the tabs stays there while the row under it is held)
  if (at && at.getClientRects().length && Math.abs(at.getBoundingClientRect().top - was) >= 1) {
    pane.scrollTop = stood;
    pane.scrollTop += at.getBoundingClientRect().top - was;
  }
  if (were.size) for (const li of list.children) if (!were.has(li) || Math.abs(li.getBoundingClientRect().top - were.get(li)) > 1) hold(li);
}
/** What the reader is at over the rows of `list`, in its pane: the "i" of an open explanation, else the control with the focus, when it is in view. */
function overList(list) {
  const its = list.closest(".pane");
  const at = document.activeElement;
  if (its.contains(bubbleOf)) return bubbleOf;
  return its.contains(at) && !list.contains(at) && at.getClientRects().length && !outOfView(at) ? at : null;
}
const rowIn = (list, n) => [...list.children].find((li) => li.dataset.n === String(n));
/** The rows of `list`, one for each of `all` (`key`: which it is, `from`: what it is drawn from, `make`: draws it). One that is the same stays the element it is. */
function putRows(list, all, key, from, make) {
  const had = new Map([...list.children].map((li) => [li.dataset.n, li]));
  const rows = all.map((c) => {
    const li = had.get(String(key(c)));
    if (li && drawnFrom.get(li) === from(c)) return li;
    const row = make(c, li);
    row.dataset.n = key(c);
    drawnFrom.set(row, from(c));
    return row;
  });
  const stay = new Set(rows);
  for (const li of had.values()) if (!stay.has(li)) li.remove();
  let next = list.firstElementChild;
  for (const li of rows) {
    if (li === next) next = li.nextElementSibling;
    else list.insertBefore(li, next);
  }
}
function listStill() {
  setTimeout(() => { for (const draw of [...listWaits.values()]) draw(); }, 0);
}
for (const id of ["connList", "chgList"]) $(id).addEventListener("pointerdown", () => { listPressed = true; });
for (const on of ["pointerup", "pointercancel"]) addEventListener(on, () => {
  listPressed = false;
  listStill();
}, true);
retry("chgAgain", loadChanges, "tabChanges");

/**
 * What came of the Undo of change `n` is said in its own row, in the small
 * line over the change's words, which stand. The row keeps its height: no
 * row moves, however long the sentence. Undone, the line says when, and the
 * row's words have the button's room too (the change the Undo made is listed
 * when the pane is opened next). Refused, it says "Not undone" and why, cut
 * to the room there is with "Show all" (cutRow). When the answer broke off
 * (`ok` is null) only that stands there, until the list says it (undoAsk).
 * A change the list has as undone stays so, whatever comes after.
 */
function undoSaid(n, said, ok, at = Date.now() / 1000) {
  const c = changes && (changes.changes || []).find((x) => x.n === n);
  // (a list read since the press may say so already)
  const known = !!c && !!c.undone_at;
  if (known && !ok) [said, ok] = ["Undone.", true];
  if (ok && c && !known) c.undone_at = at;
  const li = chgRow(n);
  if (ok && c && li) drawnFrom.set(li, changeFrom(c));
  // its change is not in the list any more: said above it
  if (!li) note("chgFail", ended(said), !ok);
  if (!li && !ok) alsoOnDesk("chgFail", said, ok === null ? "" : "Not undone: ");
  if (!li) return;
  undoClear(li);
  const b = li.querySelector("button.btn");
  const facts = li.querySelector(".chg-meta");
  const p = $("chgSaid" + n);
  // (in a row drawn anew since the press too)
  const tag = li.querySelector(".ask");
  put(tag, "");
  tag.hidden = true;
  if (b) b.removeAttribute("aria-disabled");
  p.classList.toggle("sr", !!ok);
  if (!ok) {
    undoWhy(li, ok === null ? "·" : "· Not undone:", ended(said));
    return alsoOnDesk(p.id, said, ok === null ? "" : "Not undone: ");
  }
  note(p.id, said);
  // (a line too narrow for it breaks before it, at its dot: a part is never broken)
  if (!known) facts.append(el("span", "came", " "), el("span", "came part", "· Undone " + when(at)));
  facts.title = bidi.line(said);
  // the button goes; the focus stays with the row when it was here
  if (document.activeElement === b) {
    facts.tabIndex = -1;
    facts.focus({ preventScroll: true });
  }
  li.classList.add("undone");
  // (taken after all: what the desk says of it no longer holds)
  lookAgain();
}

/** The small line of the row `li` says `what` (a part, never broken) and `why`. */
function undoWhy(li, what, why) {
  const p = $("chgSaid" + li.dataset.n);
  p.hidden = false;
  p.classList.add("bad");
  p.replaceChildren(el("span", "part", what));
  if (why) p.append(" ", bidi.text(el("span", null, why), "label"));
  li.classList.add("refused");
  const b = li.querySelector("button.btn");
  if (b) b.setAttribute("aria-describedby", "chgWhat" + li.dataset.n + " " + p.id);
  cutRow(li);
}

/** The change of the row `li` wasn't undone, and what harness was away for is over: only that stands, until it was read or Undo is pressed again. */
function notUndone(li) {
  const n = li.dataset.n;
  undoClear(li);
  undoWhy(li, NOT_UNDONE);
  untilRead("chgSaid" + n, "Change " + n, "Not undone: ", () => undoClear(chgRow(n)));
}
const NOT_UNDONE = "· Not undone";

// the changes whose Undo broke off, by number, until harness's list says what came of it
const undoLost = new Set();
/** The Undo of change `n` broke off. Once harness is back its list is asked, and only this row says what is in it. */
function undoAsk(n) {
  undoLost.add(n);
  onceKnown(async () => {
    let c = null;
    try {
      c = (await api("changes")).changes.find((x) => x.n === n);
    } catch (e) {
      if (e instanceof NoAnswer && undoLost.has(n)) return undoAsk(n);
    }
    // (pressed again meanwhile: what comes of that is said)
    if (!undoLost.delete(n)) return;
    const li = chgRow(n);
    // (the list that is shown may be newer than this answer)
    const at = [c, ...((changes && changes.changes) || [])].map((x) => x && x.n === n && x.undone_at).find(Boolean);
    if (li && at) undoSaid(n, "Undone.", true, at);
    else if (li && c) notUndone(li);
    else if (li) undoClear(li);
    lookAgain();
  });
}

/** Nothing is said in the row `li` of its Undo. The row keeps the height it has, a greater one with all its words shown ("Show less") too: no row moves until the list is drawn anew. (What `unseen` has of it goes with lookAgain.) */
function undoClear(li) {
  if (li.offsetHeight) li.style.height = li.offsetHeight + "px";
  if (rowWords) rowWords.observe(li.querySelector(".chg-text"));
  li.classList.remove("refused", "whole");
  for (const e of li.querySelectorAll(".more")) e.remove();
  const p = $("chgSaid" + li.dataset.n);
  p.classList.remove("cut");
  note(p.id, "");
  const b = li.querySelector("button.btn");
  if (b) b.setAttribute("aria-describedby", "chgWhat" + li.dataset.n);
}

/**
 * A refused row whose words, all of them, need more than its height: what is
 * said of its Undo is cut to one line, with "Show all" at the line's end, or
 * under Undo where the line is short, which gives the row the height it
 * needs. (In a pane that doesn't show the row has no height to keep.)
 */
function cutRow(li) {
  if (!li.offsetHeight) return freeRow(li);
  const text = li.querySelector(".chg-text");
  // (a pixel of air at either end)
  if (text.offsetHeight <= li.clientHeight - 2) return;
  const p = $("chgSaid" + li.dataset.n);
  p.classList.add("cut");
  // (the reader's own spacing leaves no room for a line)
  if (text.offsetHeight > li.clientHeight) return freeRow(li);
  const held = li.style.height;
  // (166: "· Not undone" and the button; 94: Undo, with the button under it)
  li.classList.toggle("tight", text.clientWidth < 166 && li.clientHeight >= 94);
  const more = el("button", "link more", "Show all");
  more.type = "button";
  more.addEventListener("click", () => {
    const whole = li.classList.toggle("whole");
    p.classList.toggle("cut", !whole);
    more.textContent = whole ? "Show less" : "Show all";
    li.style.height = whole ? "" : held;
  });
  p.after(" ", more);
}
/** The row `li` has the height its words need again, with all of them. */
function freeRow(li) {
  li.style.height = "";
  li.classList.toggle("whole", li.classList.contains("refused"));
  $("chgSaid" + li.dataset.n).classList.remove("cut");
  for (const e of li.querySelectorAll(".more")) e.remove();
}
// in a window of another width a row's words need another height
let chgWidth = window.innerWidth;
window.addEventListener("resize", () => {
  if (window.innerWidth === chgWidth) return;
  chgWidth = window.innerWidth;
  for (const li of $("chgList").querySelectorAll('li[style*="height"]')) freeRow(li);
});
// and so they do with the reader's own spacing
const rowWords = globalThis.ResizeObserver && new ResizeObserver((all) => {
  for (const { target } of all) {
    const li = target.closest("li");
    if (!li || !li.style.height || !li.offsetHeight) continue;
    const [row, words] = [li.getBoundingClientRect(), target.getBoundingClientRect()];
    if (words.top < row.top - 1 || words.bottom > row.bottom + 1) freeRow(li);
  }
});

// the Undo that asked and waits for its second press: how to let it go (Escape, or leaving it)
let armedUndo = null;

const monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

/** "8 Dec", in harness's time; with its year, "19 Nov 2024", in another year than today and more than 180 days from it. */
function dayName(at) {
  const now = Date.now() / 1000;
  const [d, today] = [at, now].map((s) => new Date((s + offsetAt(s) * 60) * 1000));
  const far = d.getUTCFullYear() !== today.getUTCFullYear() && Math.abs(dayOf(now) - dayOf(at)) > 180;
  return d.getUTCDate() + " " + monthNames[d.getUTCMonth()] + (far ? " " + d.getUTCFullYear() : "");
}

/** "8 Dec 14:02", in harness's time. */
function dayClock(at) {
  return dayName(at) + " " + clock(at);
}

/**
 * Undo for change `c` (`what` is the change's sentence in its row). The
 * first press asks: the button is marked and a tag on the row's corner,
 * over it, says "Press again to undo."; nothing in the list moves or
 * changes its size. The second press undoes, from half a second after the
 * first frame with the question (the button is dimmed until then): a double
 * click, or Enter held down, is no answer to it. The same half second counts
 * anew where the button is moved by anything but the owner's own scroll (a
 * new size of the window). Leaving the button, or
 * Escape, takes the question back. The button is never disabled (it would
 * lose the focus): presses while the answer is on its way are let go.
 */
function undoButton(c, what) {
  const b = el("button", "btn cut-s", "Undo");
  b.type = "button";
  // each Undo is named by its change, and described by the change's sentence
  b.setAttribute("aria-label", "Undo change " + c.n);
  b.setAttribute("aria-describedby", what.id);
  let armed = false;
  let place = null;
  // where the button is on screen, and in what it is scrolled in, with the sizes that count for it
  const placed = () => {
    const seen = seenAt(b);
    const { left, top } = b.getBoundingClientRect();
    const at = { x: left, y: top };
    const sizes = [innerWidth, innerHeight];
    for (let e = b.parentElement; e; e = e.parentElement) {
      at.x += e.scrollLeft;
      at.y += e.scrollTop;
      sizes.push(e.clientWidth, e.clientHeight, e.scrollHeight);
    }
    return { seen, at, sizes: sizes.join() };
  };
  // (as in moved: a scroll of the owner's leaves `at` and every size as they are)
  const shoved = () => {
    const was = place;
    place = placed();
    const by = place.sizes === was.sizes ? "at" : "seen";
    if (shifted(place[by], was[by])) hold(b, true);
  };
  const watch = () => {
    if (!armed || !b.isConnected) return;
    shoved();
    requestAnimationFrame(watch);
  };
  const off = () => ask(false);
  const ask = (on, going) => {
    armed = on;
    b.classList.toggle("armed", on);
    if (b.settling) b.settling();
    b.classList.remove("settling");
    if (on) {
      hold(b, true);
      place = placed();
      requestAnimationFrame(watch);
    }
    const tag = b.closest("li") && b.closest("li").querySelector(".ask");
    if (tag) {
      put(tag, on ? "Press again to undo." : going ? "Undoing…" : "");
      tag.hidden = !on && !going;
    }
    if (on) armedUndo = off;
    else if (armedUndo === off) armedUndo = null;
    if (!on) listStill();
  };
  b.addEventListener("keydown", (e) => { if (e.repeat && e.key === "Enter") e.preventDefault(); });
  b.addEventListener("click", (e) => once(b, async () => {
    // (a pointer's press, on its way as the rows moved, was meant for another)
    if (!armed && e.detail && tooSoon(b.closest("li").settledAt)) return;
    if (!armed) {
      if ($("chgSaid" + c.n).textContent === NOT_UNDONE) {
        undoClear(b.closest("li"));
        lookAgain();
      }
      return ask(true);
    }
    // on its way before the question was there, or was where it is now
    shoved();
    if (tooSoon(b.settledAt)) return;
    // a press on a button is answered at once
    undoing.add(c.n);
    undoLost.delete(c.n);
    // (what a reading under way will bring is older than this press, and so
    // is a list that waits to be drawn: it is read again)
    changesAsked++;
    listStale = listWaits.delete($("chgList")) || listAsks > 0;
    listAsks++;
    ask(false, true);
    let outcome = null;
    try {
      const d = await post("change-undo", { n: c.n });
      outcome = { said: d.said, ok: d.ok };
    } catch (e) {
      outcome = { said: refusal(e, ""), ok: e instanceof BrokeOff ? null : false };
    }
    ask(false);
    undoing.delete(c.n);
    listAnswered();
    undoSaid(c.n, outcome.said, outcome.ok);
    if (outcome.ok === null) undoAsk(c.n);
  }));
  // leaving it takes the question back
  b.addEventListener("blur", () => { if (armed) ask(false); });
  return b;
}

// what each row of a list was drawn from
const drawnFrom = new WeakMap();
const changeFrom = (c) => JSON.stringify([c.said, when(c.at), c.undone_at ? when(c.undone_at) : "", !c.undone_at && !!c.undo]);

/** The list as harness has it. A row that is the same stays the element it is: its question, what came of its Undo, the focus and picked words stay with it. (The focus in a row drawn anew, or gone: see "the focus in a pane".) */
function renderChanges(quiet) {
  const list = $("chgList");
  $("chgEmpty").hidden = true;
  if (!changes) return note("chgCount", "");
  const all = changes.changes || [];
  // a count, and the order
  putParts($("chgCount"), all.length === 0 ? [] : [all.length >= 100 ? "Latest 100 changes" : all.length + (all.length === 1 ? " change" : " changes"), "newest first"]);
  $("chgCount").hidden = all.length === 0;
  // ("didn't load" stands there instead)
  $("chgEmpty").hidden = all.length > 0 || !$("chgFailed").hidden;
  // (undone here: its row has kept the height it had; the pane opened anew draws it as any other)
  if (!quiet) for (const li of list.querySelectorAll("li.undone")) drawnFrom.delete(li);
  const refused = [];
  putRows(list, all, (c) => c.n, changeFrom, (c, li) => {
    const row = changeRow(c);
    if (li && li.matches(".refused") && row.querySelector("button.btn")) refused.push([row, $("chgSaid" + c.n)]);
    return row;
  });
  // (what came of its Undo still holds)
  for (const [row, p] of refused) undoWhy(row, ...[...p.children].map((e) => e.textContent));
  if (armedUndo && !list.querySelector(".armed")) armedUndo = null;
}

/** The row of change `c`. */
function changeRow(c) {
  const li = el("li");
  li.dataset.n = c.n;
  const head = el("div", "conn-head");
  // its number, as harness's sentences name it, its time, and when it was undone: facts in a row over the sentence
  const facts = el("span", "chg-meta");
  const made = el("span", "part", "· ");
  made.append(el("span", "at", when(c.at)));
  facts.append(el("span", "part", "Change " + c.n), " ", made);
  if (c.undone_at) {
    const undone = el("span", "part", "· Undone ");
    undone.append(el("span", "at", when(c.undone_at)));
    facts.append(" ", undone);
  }
  const what = el("span", "chg-what", /[.!?]$/.test(c.said) ? c.said : c.said + ".");
  what.id = "chgWhat" + c.n;
  // what came of its Undo (undoSaid) is the last of the facts; what its Undo asks is a tag on the row's corner
  const said = el("span", "outcome");
  said.id = "chgSaid" + c.n;
  facts.append(" ", said);
  const tag = el("p", "ask");
  const words = el("div", "chg-text");
  words.append(facts, what);
  head.append(words);
  if (!c.undone_at && c.undo) head.append(undoButton(c, what));
  for (const p of [said, tag]) {
    p.setAttribute("role", "status");
    p.hidden = true;
  }
  // its Undo is on its way: this row says so as the one before did, and takes no press
  const b = undoing.has(c.n) && head.querySelector("button.btn");
  if (b) {
    put(tag, "Undoing…");
    tag.hidden = false;
    b.setAttribute("aria-disabled", "true");
  }
  li.append(head, tag);
  return li;
}

// ---- System: each change is posted by itself; what came of it goes beside its field
$("sysProvider").addEventListener("change", () => {
  const sel = $("sysProvider");
  const has = () => (S.settings.system || {}).provider || "";
  const back = () => { sel.value = has(); };
  listChanged(sel, "sysProviderOutcome", () => {
    saveList(sel, "sysProviderOutcome", has, (to) => inTurn("system", async () => {
      const sent = withModels(to);
      const waits = await postSystem(sent, "sysProvider");
      const sys = S.settings.system;
      if (!sys) return waits;
      const of = sys.provider;
      for (const [id, at, key] of sysFields) {
        if (sent[key] || typedFor.has(id)) providerTaken(id, at, to);
        if (sent[key]) delete setFor[key];
        else if (sys[key] && !setFor[key] && !namesOwn(sys[key])) setFor[key] = { value: sys[key], of };
      }
      Object.assign(sys, sent);
      renderSystem();
      return waits;
    }), back);
  }, back);
});
for (const [id, at, key] of sysFields) {
  begins(id, $("sysProvider"));
  savedOnChange(id, at, () => (S.settings.system || {})[key] || "", (v) => ofProvider("system", $("sysProvider"), id, () => (S.settings.system || {}).provider || "", async () => {
    const sys = S.settings.system || {};
    const waits = await postSystem({ [key]: v }, id);
    if (v && sys.provider) (kept[sys.provider] = kept[sys.provider] || {})[key] = v;
    if (S.settings.system) S.settings.system[key] = v;
    renderSystem();
    return waits;
  }));
}
savedOnChange("sysQuietIn", "sysQuietOutcome", () => (S.quiet && S.quiet.hours) || "", (v) => inTurn("quiet", async () => {
  await post("system", { quiet: v });
  if (S.quiet) S.quiet.hours = /^off$/i.test(v) ? "" : v;
}));

// ---- what folds: the side's lists, as left (this window's storage)
for (const d of document.querySelectorAll(".side details.fold")) {
  try { const v = localStorage.getItem("desk." + d.id); if (v) d.open = v === "open"; } catch (_) {}
  d.addEventListener("toggle", () => { try { localStorage.setItem("desk." + d.id, d.open ? "open" : "shut"); } catch (_) {} });
}

// ---- the focus in a pane. What harness says next may hide the control
// that has it (Model and Voice, once replies aren't read aloud any more) or
// take it out of the page ("Show all" of a refused Undo, a change's row): in
// the list of changes that change's Undo has it then, or its facts; else the
// nearest control above it that is there, else the pane's tab, never
// nothing. Keys still meant for the one that went do nothing there, until
// half a second went by without one.
{
  const dlg = $("settings");
  const there = (e) => e.isConnected && !e.matches(":disabled") && e.getClientRects().length > 0 && getComputedStyle(e).visibility === "visible";
  let had = null; // the control of a pane that has the focus, the change it is of, and those above it, the nearest first
  let handed = null;
  let handedAt = 0;
  dlg.addEventListener("focusin", (e) => {
    const pane = e.target.closest(".pane");
    if (!pane) return void (had = null);
    const all = [...pane.querySelectorAll("button, input, select, textarea, summary, a[href]")];
    const row = e.target.closest("#chgList li");
    had = { on: e.target, change: row && row.dataset.n, above: all.filter((x) => x.tabIndex >= 0 && e.target.compareDocumentPosition(x) & Node.DOCUMENT_POSITION_PRECEDING).reverse() };
  });
  // (left by the owner, seen before the control hears of it: "Save words" is
  // off then; not when the window loses the keyboard)
  dlg.addEventListener("blur", (e) => {
    if (!had || !document.hasFocus() || !there(e.target)) return;
    const left = had;
    had = null;
    // (one that is being taken out of the page hears of it while it is still in it: that one wasn't left)
    queueMicrotask(() => {
      if (had || left.on.isConnected || document.activeElement !== document.body) return;
      had = left;
      handOn();
    });
  }, true);
  const handOn = () => {
    const at = document.activeElement;
    if (!had || !dlg.open || there(had.on) || (at !== had.on && at !== document.body)) return;
    const li = had.change && chgRow(had.change);
    const facts = li && li.querySelector(".chg-meta");
    // (of options the chosen one, as Tab goes there)
    const to = [li && li.querySelector("button.btn"), facts].find((x) => x && there(x)) || had.above.find((x) => there(x) && (x.type !== "radio" || x.checked)) || tabs.find((x) => x.getAttribute("aria-selected") === "true");
    if (to === facts) to.tabIndex = -1;
    handed = to;
    handedAt = performance.now();
    to.focus({ preventScroll: true });
  };
  new MutationObserver(handOn).observe(dlg, { subtree: true, childList: true, attributes: true, attributeFilter: ["hidden", "disabled", "open", "class"] });
  dlg.addEventListener("keydown", (e) => {
    if (e.target !== handed || performance.now() - handedAt > 500 || e.key === "Tab" || e.key === "Escape") return;
    handedAt = performance.now();
    e.preventDefault();
    e.stopPropagation();
  }, true);
}

function renderSettings() {
  nowTaken();
  renderFacts();
  renderWho();
  renderSystem();
  if (S.settings.avatar_size && S.settings.avatar_size !== avatarSize()) showAvatarSize(S.settings.avatar_size);
  // another window changed it
  if (S.settings.theme && S.settings.theme !== themeChoice() && !waiting.has(themes)) showTheme(S.settings.theme);
  renderSizeChoice();
  // the portraits and the list of voices stay the elements they are until
  // what they list changes: a state load takes nothing from under the focus
  const box = $("avatarChoices");
  const names = S.settings.avatars || [];
  // (a portrait just uploaded may begin a row of cards: the button pressed under them keeps its place)
  const held = $("settings").open ? anchors()[0] : null;
  const was = held ? held.getBoundingClientRect().top : 0;
  $("avatarNone").hidden = names.length > 0;
  box.parentElement.hidden = names.length === 0;
  // each by its folder's name; under it whose portrait it is, where a personality brings it
  const whose = (name) => (S.who.choices || []).find((c) => c.avatar === name);
  const shown = names.map((name) => (whose(name) ? whoLabel(whose(name)) + "'s" : ""));
  if (rebuilt(box, [names, shown])) {
    // "none" is no folder's name: harness lists none so called
    for (const [i, name] of ["none", ...names].entries()) {
      const lab = el("label");
      const r = el("input");
      r.type = "radio";
      r.name = "avatar";
      r.value = name;
      r.addEventListener("change", () => { if (r.checked) listChanged(box, "avatarOutcome", () => pickAvatar(name)); });
      const words = el("span");
      words.append(bidi.name(el("span", "name", name === "none" ? "None" : name)));
      if (shown[i - 1]) words.append(el("span", "kind", shown[i - 1]));
      lab.append(r, words);
      box.append(lab);
    }
  }
  if (held && held.isConnected && $("settingsBody").contains(held)) scroller().scrollTop += held.getBoundingClientRect().top - was;
  const chosen = avatarDrawn(S.settings.avatar);
  if (!busy("avatarOutcome") && !waiting.has(box)) for (const r of box.querySelectorAll("input")) r.checked = r.value === chosen;
  const sel = $("speakSel");
  const voices = S.settings.speak_choices || ["off"];
  if (rebuilt(sel, voices)) {
    // Off and Browser are the desk's own words; the rest are the owner's providers, by their names
    let group = null;
    for (const v of voices) {
      const o = el("option", null, v === "off" ? "Off" : v === "browser" ? "Browser" : providerName(v));
      o.value = v;
      if (v === "off" || v === "browser") sel.append(o);
      else {
        if (!group) {
          group = sel.appendChild(el("optgroup"));
          group.label = "Providers";
        }
        group.append(o);
      }
    }
    sel.value = S.settings.speak;
  }
  if (!busy("speakOutcome") && !waiting.has(sel) && sel.value !== S.settings.speak) sel.value = S.settings.speak;
  speakWhere();
  fitFiles();
  // the answer about a portrait that is no longer the one harness has
  if (photoTaken && !fitting && S.settings.avatar !== photoTaken.name) photoClear(photoTaken.at);
  gateUploads();
}

/** Without the fit files a photo can't be fitted: said, with their folder, and the upload off. */
function fitFiles() {
  const fit = S.settings.fit_files !== false;
  $("fitMissing").hidden = fit;
  $("fitDir").textContent = S.settings.fit_dir || "desk-assets/";
  $("upControls").disabled = !fit;
  $("closedControls").disabled = !fit;
}

// The changes of who reads replies aloud that are with harness, not answered
// yet: { to, lost }. One whose answer never came (`lost`: when) may have been
// taken, and stays until a state asked for after it says what harness has.
let speakSent = [];
// Who reads them as harness said it last (a state, or its answer to a choice
// made here), and since when that is known. S.settings.speak is what the list
// goes by: while a choice made here is on its way it stays the one before.
let speakHas = "";
let speakHasAt = 0;
let speakLoose = false; // the line that says where may take another height now (speakWhere)

/** Sends the choice `to`: from here until its answer harness may be using it. */
async function postSpeak(to) {
  const mine = { to, lost: 0 };
  speakSent.push(mine);
  speakWhere();
  const over = () => { speakSent = speakSent.filter((x) => x !== mine); };
  try {
    await post("settings", { speak: to });
    // (as harness does: the model and the voice of another kind of provider go)
    const kind = (name) => ((S.settings.speakers || []).find((x) => x.name === name) || {}).api;
    if (kind(to) && kind(to) !== kind(S.settings.speak)) S.settings.speak_model = S.settings.speak_voice = "";
    S.settings.speak = speakHas = to;
    speakHasAt = performance.now();
    over();
    if (to === "off") readingOff();
  } catch (e) {
    if (e instanceof NoAnswer) mine.lost = performance.now();
    else over();
    throw e;
  } finally {
    speakWhere();
    renderHeader();
    renderCard();
    speakNext();
  }
}

/**
 * A provider reads replies aloud: where they go (or the key it lacks), its
 * model and voice with the kind's defaults greyed in, and, whenever a
 * Gemini-format voice is offered, its free tier's data use, all inline.
 * Where they go is what harness does, not only what the list stands at:
 * while a change is on its way the provider before it is named too.
 */
function speakWhere() {
  const all = S.settings.speakers || [];
  const find = (name) => all.find((x) => x.name === name);
  const v = $("speakSel").value || S.settings.speak;
  const has = speakHas;
  const sp = find(v);
  const p = $("speakWhere");
  // where replies would go (the provider and its host) is said before a
  // provider is chosen: choosing applies at once
  const at = (x) => providerName(x.name) + (x.host ? " (" + x.host + ")" : "");
  const before = all.length === 0 ? "" : "Choosing " + (all.length === 1 ? at(all[0]) : "a provider (" + all.map(at).join(", ") + ")") + " sends replies to it to be read aloud.";
  /** What is said with the list at `v` and replies going to any of `names`; returns the line's height. */
  const say = (v, names) => {
    const x = find(v);
    const noKey = !!x && !x.key;
    const to = [...new Set(names)].map(find).filter((x) => x && x.key).map(at);
    const sent = to.length === 0 ? "" : (speakSent.some((x) => x.lost) ? "Replies may be sent to " : "Replies are sent to ") + to.join(" or ") + " to be read aloud.";
    if (noKey) withCommands(p, [(sent ? sent + " " : "") + "No " + providerName(v) + " key is stored (", "harness secret add " + x.secret, ")."]);
    else put(p, sent || before);
    p.classList.toggle("bad", noKey);
    p.hidden = !p.textContent;
    return p.offsetHeight;
  };
  // What is under the line moves with the owner's own choice only: it has
  // the room of what may stand there once harness has answered, and keeps it
  // (a refused choice takes it away again, see the list's `back`).
  const held = speakLoose ? 0 : p.offsetHeight;
  p.style.minHeight = "";
  const room = Math.max(held, ...(v !== has || speakSent.length > 0 ? [say(v, [v]), say(has, [has])] : []));
  if (say(v, [has, ...speakSent.map((x) => x.to), v]) < room) p.style.minHeight = room + "px";
  // (with none chosen they stay while one holds what was typed for a provider harness then didn't take)
  $("speakTune").hidden = !sp && !speakFields.some(([id]) => leftAlone($(id)));
  if (sp) {
    // what's written is the chosen provider's; another shows its defaults
    const mine = v === S.settings.speak;
    for (const [id, key, def] of [["speakModel", "speak_model", sp.model], ["speakVoice", "speak_voice", sp.voice]]) {
      const input = $(id);
      input.placeholder = def;
      // never under the owner's typing, nor over a refused value still to be corrected
      if (!leftAlone(input)) fill(input, mine ? S.settings[key] || "" : "");
    }
  }
  // seen before choosing, not only once chosen; it names the choice it is about
  put($("speakFreeWho"), all.filter((x) => x.api === "gemini").map((x) => providerName(x.name)).join(", "));
  $("speakFree").hidden = !(S.settings.speakers || []).some((x) => x.api === "gemini");
}

// the portrait asked for last, until harness has answered: a choice is
// compared with that one, not with the one harness had before it
let avatarAsked = null;
const avatarNow = () => (avatarAsked ? avatarAsked.name : S.settings.avatar);
// one that isn't there is drawn as no portrait
const avatarDrawn = (name) => ((S.settings.avatars || []).includes(name) ? name : "none");
async function postAvatar(name) {
  const mine = (avatarAsked = { name });
  try {
    await inTurn("avatar", async () => {
      await post("settings", { avatar: name });
      S.settings.avatar = name;
    });
  } finally {
    if (avatarAsked === mine) avatarAsked = null;
  }
}

/** Another portrait on the stage. */
function pickAvatar(name) {
  // (a personality brings it too: its card is the chosen one from here on)
  for (const r of $("avatarChoices").querySelectorAll("input")) r.checked = r.value === name;
  saveList($("avatarChoices"), "avatarOutcome", () => avatarDrawn(avatarNow()), () => postAvatar(name), renderSettings);
}

$("speakSel").addEventListener("change", () => {
  const sel = $("speakSel");
  const p = $("speakWhere");
  const back = () => {
    sel.value = S.settings.speak;
    // the pane is as it was before the choice, unless something under the line has the pointer or the focus
    const under = (e) => !!e && (p.compareDocumentPosition(e) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0;
    speakLoose = !under(document.activeElement) && !under([...document.querySelectorAll(":hover")].pop());
    speakWhere();
    speakLoose = false;
  };
  // where replies go is said at once: the choice applies at once
  speakLoose = true;
  speakWhere();
  speakLoose = false;
  listChanged(sel, "speakOutcome", () => saveList(sel, "speakOutcome", () => S.settings.speak, (to) => inTurn("speak", async () => {
    await postSpeak(to);
    // a model or a voice refused for the one before is none of this one's
    for (const [id, at] of speakFields) providerTaken(id, at, to);
  }), back), back);
});

/** The provider that reads replies aloud; undefined with Off or the browser's voice, which have no such field. */
const readsAloud = () => ((S.settings.speakers || []).some((x) => x.name === S.settings.speak) ? S.settings.speak : undefined);
const speakFields = [["speakModel", "speakModelOutcome", "speak_model"], ["speakVoice", "speakVoiceOutcome", "speak_voice"]];
for (const [id, at, key] of speakFields) {
  begins(id, $("speakSel"));
  // (they are the provider's the list stands at: another one's than harness has shows none)
  savedOnChange(id, at, () => ($("speakSel").value === S.settings.speak && S.settings[key]) || "", (v) => ofProvider("speak", $("speakSel"), id, readsAloud, async () => {
    await post("settings", { [key]: v });
    S.settings[key] = v;
  }));
}

function targetName() {
  const typed = $("upName").value.trim();
  const own = (name) => name !== "butler" && name !== "none";
  if (typed) return AVATAR_NAME.test(typed) && own(typed) ? typed : "";
  return own(S.settings.avatar) ? S.settings.avatar : "";
}

/** What a button waits for, as a sentence: "Needs a name, a photo and the tick." */
const needs = (list) => (list.length === 0 ? "" : "Needs " + (list.length === 1 ? list[0] : list.slice(0, -1).join(", ") + " and " + list[list.length - 1]) + ".");

/**
 * Uploads need the fit files, the consent line ticked, a name of the
 * owner's own, and a photo. While "Upload" or "Add the photo" is off, the
 * line beside it says what it waits for; a name that can't be one is
 * marked, with the reason under it. "Fit again" has its place always.
 */
function gateUploads() {
  const fit = S.settings.fit_files !== false;
  const typed = $("upName").value.trim();
  const name = targetName();
  const ticked = $("upConsent").checked;
  const refused = !!typed && !name;
  $("upDir").textContent = "avatars/" + (name || "NAME") + "/";
  if (refused) $("upName").setAttribute("aria-invalid", "true");
  else $("upName").removeAttribute("aria-invalid");
  // the photo of a portrait that is there is lost with an upload: said before it
  const there = (S.settings.avatars || []).includes(name);
  const replaces = there && !!typed;
  put($("upNameHint"), replaces ? typed + " is there already: Upload replaces it." : typed === "butler" ? "“butler” is the built-in portrait's name." : typed === "none" ? "“none” means no portrait." : "a-z, 0-9 and -." + (typed.length > 32 ? " Up to 32 characters." : ""));
  $("upNameHint").classList.toggle("bad", refused);
  $("upNameHint").classList.toggle("there", replaces);
  const photo = (id) => ($(id).files.length === 1 ? "" : "a photo");
  const upNeeds = fit ? [typed && name ? "" : "a name", photo("upFile"), ticked ? "" : "the tick"].filter(Boolean) : ["the fit files"];
  const closedNeeds = fit ? [there ? "" : "a portrait of your own", photo("closedFile"), ticked ? "" : "the tick above"].filter(Boolean) : ["the fit files"];
  for (const [b, why, list] of [["upBtn", "upWhy", upNeeds], ["closedBtn", "closedWhy", closedNeeds]]) {
    $(b).disabled = list.length > 0;
    $(b).setAttribute("aria-describedby", b === "upBtn" && replaces ? why + " upNameHint" : why);
    put($(why), needs(list));
    waitsFor(b, fitting);
  }
  // "Fit again" is for the photo the last Upload tried, while that is still what stands here
  waitsFor("fitBtn", fitting || upNeeds.length > 0 || !again || again.name !== name || again.photo !== $("upFile").files[0]);
  // each chosen photo, by its file's name
  for (const [file, shown] of [["upFile", "upFileName"], ["closedFile", "closedFileName"]]) {
    putName($(shown), $(file).files.length === 1 ? $(file).files[0].name : "No photo chosen.");
  }
}
for (const id of ["upName", "upFile", "upConsent", "closedFile"]) {
  $(id).addEventListener("input", gateUploads);
  $(id).addEventListener("change", gateUploads);
}
// the browser's own file control is not shown: a button of the desk's opens its chooser
for (const [pick, file] of [["upPick", "upFile"], ["closedPick", "closedFile"]]) {
  $(pick).addEventListener("click", () => $(file).click());
}

/** Off by aria-disabled: the button keeps the focus, and its presses are let go. */
function waitsFor(id, off) {
  if (off) $(id).setAttribute("aria-disabled", "true");
  else $(id).removeAttribute("aria-disabled");
}

function checkPhoto(file) {
  if (!file) return "Choose a photo.";
  if (!/^image\/(jpeg|png)$/.test(file.type)) return "A photo is a JPEG or PNG.";
  if (file.size > 10 * 1024 * 1024) return "That photo is over 10 MB.";
  return "";
}

async function uploadPart(name, part, data, type) {
  const q = "upload?avatar=" + encodeURIComponent(name) + "&part=" + part + (part === "still" || part === "closed" ? "&consent=yes" : "");
  return api(q, { method: "POST", headers: { "content-type": type || "application/octet-stream" }, body: data });
}

// the front photo the fit, or harness, didn't take last, and its name: what "Fit again" tries
let again = null;
// one of Upload, "Fit again" and "Add the photo" is at work
let fitting = false;
// the portrait that came of the last of them, and the line that says so: { at, name }
let photoTaken = null;
/** The line `at` of a photo button is emptied; the room it has taken stays, so nothing moves. */
function photoClear(at) {
  if (photoTaken && photoTaken.at === at) photoTaken = null;
  tell(at, "");
  $(at).classList.remove("bad");
  $(at).hidden = !$(at).classList.contains("room");
}
// another photo chosen, or the choice taken back: why the last one was refused is no longer of use
for (const [file, at] of [["upFile", "upOutcome"], ["closedFile", "fitOutcome"]]) {
  $(file).addEventListener("change", () => { if (!fitting && $(at).classList.contains("bad") && !(photoTaken && photoTaken.at === at)) photoClear(at); });
}
let fitMisses = 0;

function asBlob(v) {
  if (!v) return null;
  if (v instanceof Blob) return v;
  return new Blob([v]);
}

/** The front photo of the portrait `name`, as harness keeps it. */
async function frontOf(name) {
  const get = async (file) => {
    const r = await fetch("/desk/avatars/" + encodeURIComponent(name) + "/" + file, { credentials: "same-origin", cache: "no-cache" }).catch(() => {
      throw new NoAnswer(AWAY);
    });
    if (r.status === 401) throw new SignedOut("signed out");
    return r.ok ? r : null;
  };
  const ini = await get("avatar.ini");
  const still = ini && ((await bodyOf(ini, "text")).match(/^still\s*=\s*(\S+)/m) || [])[1];
  const photo = still && (await get(still));
  if (!photo) throw new Error("The portrait didn't load: its photo isn't in avatars/" + name + "/.");
  return bodyOf(photo, "blob");
}

/** The line `at`, where a press will be answered, comes into view: gliding, but at once after a key and with reduced motion. */
function toView(at) {
  const still = keyed || matchMedia("(prefers-reduced-motion: reduce)").matches;
  $(at).scrollIntoView({ block: "nearest", behavior: still ? "auto" : "smooth" });
}

/** A photo not taken: why, in the line `at`; once Settings is closed also under the chat. (`part`: harness has the new photo, and only its fit is missing.) */
function photoRefused(at, e, part) {
  const why = refusal(e, part ? "" : undefined);
  tell(at, part || e instanceof SignedOut ? why : ended(why) + unless(e, " Not saved."), true);
  photoUnknown(at, e);
  alsoOnDesk(at, refusal(e, ""), unless(e, "Portrait not saved: "));
}

/** The answer to a photo broke off: that goes from the line `at` once harness is back, and nothing is said of what came of it. */
function photoUnknown(at, e) {
  if (e instanceof BrokeOff) onceKnown(() => { if (!fitting && $(at).textContent === AWAY) photoClear(at); });
}

/** The fit's files didn't come. Is harness there at all? If it isn't, that is what is said. */
async function noFit(e) {
  try {
    await api("state");
  } catch (x) {
    if (x instanceof NoAnswer || x instanceof SignedOut) return x;
  }
  return e;
}

/**
 * Runs the fit (fit.js) and keeps what it made; says what it found in the
 * line `at`, the one under the button that was pressed. `photo` is the
 * front photo, `fresh` when it isn't in avatars/NAME/ yet; `closed` is the
 * eyes-closed one to go with it: it belongs to this front photo only, so a
 * new one is fitted without any. A new portrait is fitted here first and
 * saved only when the fit takes it, so a refused one never reaches harness.
 */
async function runFit(name, at, photo, closed, fresh) {
  let res;
  let mod = null;
  try {
    // (a web view may keep a load that failed under its address: the next try has one of its own)
    mod = await import("/desk/static/fit.js" + (fitMisses ? "?" + fitMisses : ""));
    res = await mod.fit(photo, closed);
  } catch (e) {
    if (!mod) fitMisses++;
    if (mod && e.code !== "assets") return photoRefused(at, e.message ? e : new Error("It couldn't be fitted."));
    return photoRefused(at, await noFit(mod ? e : new Error("Fitting couldn't start.")));
  }
  let part = false;
  try {
    if (fresh) {
      await uploadPart(name, "still", photo, photo.type);
      part = true;
    }
    for (const k of ["head", "eyes", "eyemask"]) {
      const v = asBlob((res && res[k]) || (res && res.files && res.files[k]));
      if (v) await uploadPart(name, k, v, k === "head" ? "application/octet-stream" : "image/png");
    }
    // the eyes-closed photo is kept only once the fit has taken it, so a refused one never reaches the pack
    if (res && res.closed === true && closed) await uploadPart(name, "closed", closed, closed.type);
  } catch (e) {
    return photoRefused(at, e, part);
  }
  if (fresh) again = null;
  const lines = fresh ? ["Uploaded."] : [];
  const width = (res && res.face && res.face.width) || (res && res.faceWidth);
  if (width) lines.push("The face is " + Math.round(width) + " px wide.");
  const warns = [].concat((res && (res.warnings || res.warning)) || []);
  for (const w of warns) lines.push(w);
  const used = res && (res.closed === true || res.closedUsed === true || (closed && res.closed !== false));
  lines.push(used ? "An eyes-closed version is in use." : "No eyes-closed version: closed eyes are drawn.");
  note(at, lines.join(" "), warns.length > 0);
  // the fitted portrait goes on the stage; refused, harness's sentence takes the line
  try {
    await postAvatar(name);
    photoTaken = { at, name };
    await loadState();
  } catch (e) {
    notSaved(at, e, "Portrait not saved: ");
    photoUnknown(at, e);
  }
  S.avatarName = null;
  ensureAvatar();
}

// Upload, "Fit again" and "Add the photo": one works at a time. None is
// disabled while one does (a disabled button loses the focus); presses
// meanwhile are let go. Without a name, a photo or the tick they are off, and
// the line beside them says what they wait for (gateUploads); a photo of
// another kind or size is refused here. The line of the pressed one has room
// for all it may say from the press on (desk.css), and is in view: what
// comes of the fit moves nothing.
function photoPress(id, at, file, job) {
  $(id).addEventListener("click", async () => {
    if ($(id).getAttribute("aria-disabled") === "true") return;
    const name = targetName();
    const photo = $(file).files[0];
    if (!name || !$("upConsent").checked) return;
    fitting = true;
    gateUploads();
    // one answer about the portrait stands at a time
    for (const x of ["upOutcome", "fitOutcome"]) photoClear(x);
    $(at).classList.add("room");
    note(at, "Fitting…");
    toView(at);
    try {
      const why = checkPhoto(photo);
      if (why) throw new Error(why);
      await job(name, photo);
    } catch (e) {
      photoRefused(at, e);
    }
    fitting = false;
    gateUploads();
  });
}
for (const id of ["upBtn", "fitBtn"]) {
  photoPress(id, "upOutcome", "upFile", (name, photo) => {
    again = { name, photo };
    return runFit(name, "upOutcome", photo, null, true);
  });
}
photoPress("closedBtn", "fitOutcome", "closedFile", async (name, photo) => runFit(name, "fitOutcome", await frontOf(name), photo, false));

// ---- the "i" bubbles: one open at a time, lying over its part of the
// dialog. Escape shuts it first (the dialog only then), as does a press or
// the focus anywhere else, another tab, and the dialog closing.
let bubbleOf = null; // the "i" whose bubble is open

/**
 * A bubble lies in its pane, so what it can't use of a move goes to the
 * pane, and only what that can't use to the view. Zoomed in the move is the
 * view's: the pane holds still for as long as a bubble in it is open
 * (desk.css), and keeps the width its scrollbar takes.
 */
function holdPane() {
  const dlg = $("settings");
  // (`open` first: the page is zoomed into before anything here is set)
  const on = dlg.open && document.documentElement.classList.contains("zoomed") && dlg.contains(bubbleOf);
  if (on === dlg.classList.contains("held")) return;
  const box = scroller();
  const wide = box.clientWidth;
  dlg.classList.remove("gutter");
  dlg.classList.toggle("held", on);
  dlg.classList.toggle("gutter", on && box.clientWidth !== wide);
}

function closeBubble(back) {
  const b = bubbleOf;
  if (!b) return;
  bubbleOf = null;
  holdPane();
  unplace($(b.getAttribute("aria-controls")));
  b.setAttribute("aria-expanded", "false");
  if (back) b.focus();
}

/** Out of view, with nothing left of the place it had. */
function unplace(bubble) {
  bubble.hidden = true;
  bubble.classList.remove("pop", "more");
  bubble.style.marginTop = "";
  bubble.style.maxHeight = "";
  bubble.style.minHeight = "";
  bubble.style.transformOrigin = "";
  bubble.removeAttribute("tabindex");
  bubble.removeAttribute("aria-label");
  bubble.onscroll = null;
}

/**
 * Opens the bubble of the "i" `b` inside the dialog's box and inside what
 * the pane holds (a bubble that made the pane longer would move it when it
 * shut, under the pointer that shut it). Under the line its "i" is on;
 * above that line when there is no room under it; else the pane scrolls by
 * what is missing, the "i" staying in view. A bubble taller than any room
 * there is scrolls in itself: its foot fades while more is below, and the
 * keyboard can reach it. Its edge lies between two lines where that costs
 * little (snapBubble). Opened with the pointer it grows from its "i"
 * (`grow`); from the keyboard it is there at once.
 */
function openBubble(b, grow) {
  closeBubble();
  placeBubble(b);
  $(b.getAttribute("aria-controls")).classList.toggle("pop", grow);
}

const roomNow = () => [window.innerWidth, window.innerHeight, $("settings").offsetWidth, $("settings").offsetHeight].join();
let bubbleRoom = ""; // the window's and the dialog's size the open bubble was placed in

function placeBubble(b) {
  bubbleRoom = roomNow();
  const dlg = scroller();
  // (its "i" is in view: a press or the focus has brought it there; anything else that opens it does so first)
  b.scrollIntoView({ block: "nearest" });
  const bubble = $(b.getAttribute("aria-controls"));
  const view = dlg.getBoundingClientRect();
  // where the pane's own content ends and how much further it scrolls, before the bubble is in it
  let end = view.top + dlg.clientTop + dlg.scrollHeight - dlg.scrollTop;
  const further = dlg.scrollHeight - dlg.clientHeight - dlg.scrollTop;
  const stood = dlg.scrollTop;
  bubble.hidden = false;
  // (a pane that gets longer again goes back in Chromium to where the bubble's last opening had moved it)
  dlg.scrollTop = stood;
  b.setAttribute("aria-expanded", "true");
  bubbleOf = b;
  holdPane();
  // the room there is: from under the tabs to the dialog's foot
  const roof = () => Math.max(view.top, $("settings").querySelector(".tabs").getBoundingClientRect().bottom) + 8;
  const top = roof();
  const low = view.bottom - 12;
  // (in a short window the heading over the tabs goes up with the pane first: that much more room there is over the line)
  const head = dlg === $("settings") ? -parseFloat(getComputedStyle(dlg.querySelector(".dlg-top")).top) : 0;
  const up = Math.max(0, head - dlg.scrollTop);
  const line = bubble.previousElementSibling.getBoundingClientRect();
  let box = bubble.getBoundingClientRect();
  const need = box.bottom - low; // what is missing under the line, in the dialog's box
  const inPane = box.bottom <= end - 8; // whether the pane has that much under the line at all
  const lack = top - (line.top - 6 - box.height); // what is missing above the line
  let above = false;
  if (inPane && need <= 0) above = false;
  else if (lack <= 0) above = true;
  else if (inPane && need <= Math.min(further, line.top - top + up)) dlg.scrollTop += need;
  else if (lack <= Math.min(dlg.scrollTop - head, low - line.bottom)) {
    dlg.scrollTop -= lack;
    above = true;
  } else {
    // whole neither way: under its line with the pane as high as it goes, and scrolling in itself
    // (the line right under the tabs where not even the least height is left)
    const least = 96;
    const was = dlg.scrollTop;
    const by = Math.max(0, Math.min(need, line.top - top + up));
    dlg.scrollTop += by + Math.min(8, Math.max(0, least - (low - box.top + by)));
    end -= dlg.scrollTop - was;
    box = bubble.getBoundingClientRect();
    // (in the smallest window the least height is what is left, with its edge in sight)
    scrollsInItself(bubble, b, Math.max(Math.min(least, Math.max(56, view.bottom - 4 - box.top)), Math.min(low, end - 8) - box.top));
  }
  if (above) {
    const at = bubble.previousElementSibling.getBoundingClientRect();
    box = bubble.getBoundingClientRect();
    bubble.style.marginTop = parseFloat(getComputedStyle(bubble).marginTop) + (at.top - 6 - box.height - box.top) + "px";
  }
  snapBubble(bubble, b, above, roof(), Math.min(low, end - 8));
  box = bubble.getBoundingClientRect();
  const from = b.getBoundingClientRect();
  bubble.style.transformOrigin = Math.round(from.left + from.width / 2 - box.left) + "px " + (above ? "100%" : "0");
}

/**
 * The window or the dialog has another size: the open bubble is placed in
 * it as one that opens there would be, at the line it was read to and with
 * the focus it had. When its "i" is no longer in view it is shut; but with
 * the focus on either, that comes back into view (toSpot), so it stays.
 */
function bubbleAgain() {
  const b = bubbleOf;
  if (!b || !$("settings").contains(b) || bubbleRoom === roomNow()) return;
  const bubble = $(b.getAttribute("aria-controls"));
  const read = bubble.contains(document.activeElement);
  if (read || b === document.activeElement) b.scrollIntoView({ block: "nearest" });
  if (outOfView(b)) {
    closeBubble();
    if (read) b.focus({ preventScroll: true });
    return;
  }
  const at = bubble.scrollTop;
  unplace(bubble);
  placeBubble(b);
  if (bubble.onscroll) {
    bubble.scrollTop = at;
    bubble.onscroll();
  }
  // (one that shows whole takes no focus)
  if (read) (bubble.onscroll ? bubble : b).focus({ preventScroll: true });
}

/** The bubble of the "i" `b` is `height` high and scrolls in itself: its foot fades while more is below, and the keyboard can reach it. */
function scrollsInItself(bubble, b, height) {
  bubble.style.maxHeight = height + "px";
  bubble.tabIndex = 0;
  bubble.setAttribute("aria-label", b.getAttribute("aria-label"));
  const more = () => bubble.classList.toggle("more", bubble.scrollTop + bubble.clientHeight < bubble.scrollHeight - 1);
  bubble.onscroll = more;
  bubble.scrollTop = 0;
  more();
}

/**
 * A bubble's free edge, with the band of ground round it (desk.css), lies in
 * the air between two lines or rows where that is near. One that shows all
 * its words goes out to there (its top up when it is above its "i", else
 * its foot down) when at most 24 px are then left empty under them, and
 * between `top` and `low`; else it keeps the height of its words, and the
 * edge crosses what is under it. One that scrolls in itself gives up at
 * most 24 px of its height for it.
 */
function snapBubble(bubble, b, above, top, low) {
  const pane = bubble.closest(".pane");
  if (!pane) return;
  const first = bubble.getBoundingClientRect();
  // what the edge at `y` would run through: [the highest top, the lowest foot] of them, or null
  const cutAt = (y, box) => {
    let hit = null;
    for (const e of pane.querySelectorAll("legend, .headed, summary, label, p, li, dt, dd, textarea, button, .lab, .setting")) {
      if (bubble.contains(e) || e.contains(bubble)) continue;
      // a field and the line under it are one thing (its .setting); a group of options is its options
      const group = e.closest(".setting");
      if (group && (group === e) === !!group.querySelector("label")) continue;
      const r = e.getBoundingClientRect();
      // (a field's box is cut by an edge anywhere in it; of anything else the outer 3 px are its own air)
      const air = group === e ? 0 : 3;
      if (r.height < 8 || r.right <= box.left || r.left >= box.right || r.top + air >= y || r.bottom - air <= y) continue;
      hit = hit ? [Math.min(hit[0], r.top), Math.max(hit[1], r.bottom)] : [r.top, r.bottom];
    }
    return hit;
  };
  const scrolls = !!bubble.style.maxHeight;
  const band = above ? -6 : 6;
  const from = above ? first.top : first.bottom;
  // in steps, past each thing the outer edge of the band would cut
  let to = from + band;
  for (let pass = 0; pass < 4; pass++) {
    const hit = cutAt(to, first);
    if (!hit) break;
    to = above !== scrolls ? hit[0] - 1 : hit[1] + 1;
  }
  if (cutAt(to, first)) return;
  to -= band;
  const by = Math.abs(to - from);
  if (by < 1) return;
  if (scrolls) {
    if (by <= 24 && first.height - by >= 96) scrollsInItself(bubble, b, first.height - by);
    return;
  }
  if (by > 24 - parseFloat(getComputedStyle(bubble).paddingBottom) || (above ? to < top : to > low)) return;
  if (above) bubble.style.marginTop = parseFloat(getComputedStyle(bubble).marginTop) - by + "px";
  bubble.style.minHeight = first.height + by + "px";
}

for (const b of document.querySelectorAll(".info > button")) {
  // a click from the keyboard has no count of presses
  b.addEventListener("click", (e) => (bubbleOf === b ? closeBubble() : openBubble(b, e.detail > 0)));
}
const outsideBubble = (e) => {
  if (!bubbleOf) return;
  const bubble = $(bubbleOf.getAttribute("aria-controls"));
  // (a press on the bubble's words gives the focus to the dialog around it: its words are there to be picked and copied)
  if (e.type === "focusin" && e.target.contains(bubble)) return;
  if (!bubbleOf.contains(e.target) && !bubble.contains(e.target)) closeBubble();
};
document.addEventListener("pointerdown", outsideBubble);
document.addEventListener("focusin", outsideBubble);
// What the keyboard comes to in the pane shows whole, with the room kept
// under it (a text field alone would show only as far as its caret). A
// press with the pointer scrolls nothing: nothing shifts under it.
$("settingsBody").addEventListener("focusin", (e) => {
  if (!keyed || !e.target.matches("input, select, textarea, button, summary")) return;
  roomUnder(e.target);
  e.target.scrollIntoView({ block: "nearest" });
  // (a card with its name in two rows, not its mark alone)
  const card = e.target.closest(".who-choices label");
  if (card && card.offsetHeight < scroller().clientHeight / 2) card.scrollIntoView({ block: "nearest" });
});
// In a short window "Close" goes up with the pane, in a heading that sticks:
// the browser would scroll towards where the heading is now, and stop with
// "Close" still over the edge. (Not when the window itself gets the focus back.)
$("settingsClose").addEventListener("focus", (e) => {
  if (keyed && e.target !== fieldLeft) $("settings").scrollTop = 0;
});
// a bubble whose "i" has been scrolled out of the pane's view is shut: Escape then has nothing unseen to shut first
for (const s of [$("settings"), $("settingsBody")]) {
  s.addEventListener("scroll", () => {
    if (bubbleOf && $("settings").contains(bubbleOf) && outOfView(bubbleOf) && !pickedIn($(bubbleOf.getAttribute("aria-controls")))) closeBubble();
  }, { passive: true });
}
/** Whether words are picked in `bubble`: a drag to the pane's edge scrolls the bubble along, out of view too, and keeps what it picks. */
function pickedIn(bubble) {
  const picked = getSelection();
  return !!picked && !picked.isCollapsed && bubble.contains(picked.anchorNode);
}
/** Whether the "i" `b` of a pane has left the pane's view. */
function outOfView(b) {
  const view = paneView();
  const at = b.getBoundingClientRect();
  return at.bottom - 9 < view.top || at.top + 9 > view.bottom;
}

/**
 * Close, Escape, or a press beside the dialog: Settings closes. Not while
 * words typed in "Your own words" are not saved: then it stays, shows them,
 * and the line by "Save words" says why, with "Discard" beside it. While
 * they are on their way it shows that line ("Saving…"), and closes when
 * harness has taken them; refused, it stays. True when it closed.
 */
function closeSettings() {
  if (!wordsChanged() && !wordsGoing) {
    $("settings").close();
    return true;
  }
  wordsAsked = !wordsGoing;
  if ($("tabWho").getAttribute("aria-selected") !== "true") showTab($("tabWho"));
  wordsLeave = wordsGoing;
  wordsBtn();
  wordsSaid();
  $("whoWordsBtn").scrollIntoView({ block: "center" });
  if (!wordsGoing) $("whoWordsBtn").focus({ preventScroll: true });
  return false;
}

/**
 * Escape lets go of one thing at a time: an open bubble (the focus back on
 * its "i"), a filter's words, an Undo that asked. Then it means cancel: the
 * edit in progress in the field the focus is in is dropped (the field
 * shows what harness has again, and nothing is posted; one harness refused
 * stays, as with Close), and Settings closes.
 */
function escapeSettings() {
  if (bubbleOf) {
    // (one out of view, kept for the words picked in it, isn't what Escape is meant for)
    const [view, r] = [paneView(), $(bubbleOf.getAttribute("aria-controls")).getBoundingClientRect()];
    const seen = r.bottom - 9 > view.top && r.top + 9 < view.bottom;
    closeBubble(seen);
    if (seen) return;
  }
  const at = document.activeElement;
  if (at === $("connFind") && at.value) {
    at.value = "";
    return renderConnectors();
  }
  if (armedUndo) return armedUndo();
  dropEdit(at);
  closeSettings();
}
// Escape is taken at the key, before the web view does anything with it:
// the field is marked dropped before it can lose the focus, and a dialog's
// own cancel can be refused only a few times (Chromium's close watcher
// allows it twice). Where the key's default can't be refused, or a web view
// sends cancel without the key, the cancel is refused and answered the same
// way, once.
let escapeAt = 0;
document.addEventListener("keydown", (e) => {
  if (e.key !== "Escape" || composing(e) || !(bubbleOf || $("settings").open)) return;
  e.preventDefault();
  escapeAt = performance.now();
  if ($("settings").open) escapeSettings();
  else closeBubble(true);
}, true);
$("settings").addEventListener("cancel", (e) => {
  e.preventDefault();
  if (performance.now() - escapeAt > 250) escapeSettings();
});
$("settings").addEventListener("close", () => {
  saveWaiting();
  sayUnseen();
  closeBubble();
  document.documentElement.classList.remove("modal", "gutter");
  // What opened it may be gone by now ("Add a portrait", once there is one):
  // the focus is then nowhere, or for a frame more in the dialog that has shut.
  const at = document.activeElement;
  if (at === document.body || $("settings").contains(at)) $("settingsBtn").focus({ preventScroll: true });
});
// a press that starts and ends beside the dialog closes it as Close does (one that shuts a bubble does only that)
{
  const dlg = $("settings");
  const beside = (e) => {
    const r = dlg.getBoundingClientRect();
    return e.target === dlg && (e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom);
  };
  let from = false;
  dlg.addEventListener("pointerdown", (e) => { from = beside(e) && !bubbleOf; });
  dlg.addEventListener("click", (e) => {
    if (from && beside(e)) closeSettings();
    from = false;
  });
}

function openSettings() {
  closeBubble();
  renderSettings();
  if (!$("settings").open) {
    // the page behind the dialog is held still: no wheel, finger or key scrolls it
    // (where its scrollbar takes room, that room is kept: the page does not get wider under the dialog)
    document.documentElement.classList.toggle("gutter", window.innerWidth > document.documentElement.clientWidth);
    document.documentElement.classList.add("modal");
    $("settings").showModal();
    $("settingsBody").scrollTop = 0;
    $("settings").scrollTop = 0;
    for (const f of $("settings").querySelectorAll('.pane:not([hidden]) input[type="text"]')) cutTitle(f);
    // (refused after it was closed)
    cutAgain();
    lookAgain();
  }
  if ($("tabConn").getAttribute("aria-selected") === "true") loadConnectors();
  if ($("tabChanges").getAttribute("aria-selected") === "true") loadChanges();
  // a folder put in avatars/ since the page loaded is among the choices
  loadState();
}

$("settingsBtn").addEventListener("click", openSettings);

// the avatar part of Settings, ready for a photo (or saying what's missing)
$("addPortraitBtn").addEventListener("click", () => {
  openSettings();
  showTab($("tabWho"));
  $("ownAvatar").open = true;
  const fit = S.settings.fit_files !== false;
  // the dialog opens on this part, from its title: nothing glides in a dialog that has just come
  $("ownAvatar").scrollIntoView({ block: "start" });
  (fit ? $("upName") : $("fitMissing")).focus({ preventScroll: true });
});
$("settingsClose").addEventListener("click", closeSettings);

$("workBtn").addEventListener("click", () => {
  if (unsettled($("workBtn"))) return;
  const work = S.convs.find((c) => c.subject === "work");
  if (work) openConv(work.name);
});

document.addEventListener("visibilitychange", () => {
  if (document.hidden) return;
  markSeen();
  itemTexts();
  listAgain();
});
// (a window beside it, a terminal's, had the keyboard)
addEventListener("focus", () => listAgain());

// What is over the two columns (the top bar) is as tall as its words make
// it, and so is what the chat holds besides its log (its heading, the
// message field, the line under it). The narrow layout needs
// both heights (--above and --chat-rest in desk.css): there the avatar and
// the chat share what is left of the first screen.
{
  const cols = document.querySelector(".cols");
  const chat = document.querySelector(".chat");
  // (counted from its lowest row, with the room under that one: while the chat
  // is longer than its box, scrollHeight leaves that room out)
  const rest = () => {
    const box = chat.getBoundingClientRect();
    const rows = [...chat.children].filter((e) => e.offsetHeight && getComputedStyle(e).position !== "absolute");
    const low = Math.max(...rows.map((e) => e.getBoundingClientRect().bottom));
    return Math.ceil(low - box.top + chat.scrollTop + parseFloat(getComputedStyle(chat).paddingBottom) - document.querySelector(".log-box").getBoundingClientRect().height);
  };
  const above = () => heldRows(() => {
    document.documentElement.style.setProperty("--above", cols.offsetTop + "px");
    document.documentElement.style.setProperty("--chat-rest", rest() + "px");
  }, S.drawn);
  above();
  // (a low window has less room round the chat)
  addEventListener("resize", above);
  if (globalThis.ResizeObserver) {
    const seen = new ResizeObserver(above);
    for (const e of [document.querySelector(".top"), $("compose"), $("stray"), $("micWhere"), document.querySelector(".chat-head")]) seen.observe(e);
    // the stage's frame or its card changed size: the caption's place is found again
    const stage = new ResizeObserver(fitStage);
    for (const e of [$("card").parentNode, $("card"), $("stateLabel")]) stage.observe(e);
    // the bar or its buttons take more room, or less: what the live session is on is fitted in again
    const bar = new ResizeObserver(renderLive);
    for (const e of [document.querySelector(".top"), document.querySelector(".facts")]) bar.observe(e);
    const failed = new ResizeObserver(() => { if (link !== "ok") barSays($("linkNote"), $("linkNote").says); });
    failed.observe($("linkNote"));
    bar.observe($("liveLast"));
  } else addEventListener("resize", () => { above(); fitStage(); renderLive(); if (link !== "ok") barSays($("linkNote"), $("linkNote").says); });
  if (document.fonts) document.fonts.ready.then(renderLive);
}

// Where the owner is in the page: what has the focus, if it is in view, else
// what stands at the top of what is scrolled (`e`), with how far down that is
// (`at`), or how much of it has gone over the top (`gone`). That is the place
// as well when the side panel was the last thing scrolled or touched
// (`handInSide`) and what has the focus is outside it: a press on Settings or
// in the message field made before is not where one reads. (A focus that
// comes since, by Tab or by the page itself, is.) When the window
// changes its size (a phone turned, an edge dragged, one column for two) the
// page is laid out anew, and what scrolls keeps only its number of pixels:
// that comes back here, as near as the window has room. It holds through a
// whole row of changes, so a window made small and large again shows what it
// did before; what the owner scrolls, presses or types makes it another.
let spot = null;
let spotEnd = 0;
let spotSize = "";
let handInSide = false;
const oneColumn = matchMedia("(max-width: 900px)");
const windowSize = () => [innerWidth, innerHeight].join();
const topOf = (e) => e.getBoundingClientRect().top;
/** Whether the middle of `e` is in view, in all that it scrolls in. */
function midSeen(e) {
  const r = e.getBoundingClientRect();
  const y = (r.top + r.bottom) / 2;
  if (!r.height || y < 0 || y > innerHeight) return false;
  for (let box = e.parentElement; box && box !== document.body; box = box.parentElement) {
    if (getComputedStyle(box).overflowY === "visible") continue;
    const q = box.getBoundingClientRect();
    if (y < q.top || y > q.bottom) return false;
  }
  return true;
}
/** What scrolls the side panel (null: the page, in one column), and between which edges what it shows is to stand. */
function sideView() {
  const side = document.querySelector(".side");
  if (oneColumn.matches) return { by: null, top: 0, from: 8, to: innerHeight - 8, far: scrollY };
  const r = side.getBoundingClientRect();
  return { by: side, top: r.top, from: r.top + 8, to: Math.min(r.bottom, innerHeight) - 28, far: side.scrollTop };
}
// Where the owner left what scrolls, the top like any other place: `by` as in
// sideView, `home` the place, `wide` and `high` the window it was left in
// (0: the page put it there itself), and `far` where the page or a letter has
// put it since, to keep what has the focus in view in a low window (a phone's
// keyboard). It belongs at `home` still, until the owner scrolls or asks for
// what is shown.
let rest = null;
let stepAt = 0;
const resting = (v) => !!rest && rest.by === v.by && Math.abs(v.far - rest.far) < 2;
const stepped = (v) => resting(v) && rest.far > rest.home;
function noteRest() {
  const v = sideView();
  if (resting(v)) return;
  if (v.far > 0 && rest && rest.far > rest.home && rest.by === v.by && !gliding() && performance.now() - stepAt < 300) rest.far = v.far;
  else rest = { by: v.by, home: v.far, wide: innerWidth, high: innerHeight, far: v.far };
}
/** Whether the place is what was read in the side panel, not `a`, which has the focus. */
function reading(a) {
  const v = sideView();
  return handInSide && v.far > 0 && !stepped(v) && !document.querySelector(".side").contains(a) && !document.querySelector("dialog[open]");
}
/** Whether it is `a`: of the items one under Needs you, not yet read past its first line. */
const holds = (a) => !!a && a !== document.body && !a.matches(".msg, #log, #log .item, [role=tabpanel], dialog, dialog .item") && midSeen(a) && !reading(a) && !(a.matches(".item") && topOf(a) < sideView().top);
function spotNow() {
  const side = document.querySelector(".side");
  const a = document.activeElement;
  const v = sideView();
  if (holds(a)) {
    // (what is held at the top of its item stands for the item)
    const e = side.contains(a) && a.closest(".title-foot") ? a.closest(".item") : a;
    return { a, e, at: side.contains(a) && v.far > 0 && !stepped(v) ? topOf(e) - v.top : null, gone: 0, top: topOf(e), size: windowSize() };
  }
  if (v.far <= 0 || document.querySelector("dialog[open]")) return null;
  const parts = [...(v.by ? [] : document.querySelectorAll(".stage, .chat")), ...side.querySelectorAll(".item, h2, .fold li")];
  const e = parts.find((x) => x.getBoundingClientRect().bottom > v.top + 24);
  if (!e) return null;
  const r = e.getBoundingClientRect();
  return { a: null, e, at: r.top - v.top, gone: r.top < v.top ? (v.top - r.top) / r.height : 0, top: r.top, two: !!v.by };
}
/** Finds it, unless a change of the window's size is under way, or it stands where it was left. */
function noteSpot() {
  if (performance.now() < spotEnd || (spotSize && spotSize !== windowSize())) return;
  spotSize = windowSize();
  if (!oneColumn.matches) sideAt = document.querySelector(".side").scrollTop;
  noteRest();
  const a = document.activeElement;
  if (spot && spot.e.isConnected && Math.abs(topOf(spot.e) - spot.top) < 2 && (spot.a ? spot.a === a && !reading(a) : !holds(a))) return;
  spot = spotNow();
}
function toSpot() {
  if (globalThis.visualViewport && visualViewport.scale > 1.01) return;
  // (beside the chat the side panel was scrolled by itself: in one column it is what is read only if it was the last that was touched)
  const s = spot && spot.e.isConnected && spot.e.getClientRects().length && !(!spot.a && spot.two && oneColumn.matches && !handInSide) ? spot : null;
  const { by: box, far } = sideView();
  const free = !s || s.at === null;
  if (rest && (rest.by !== box || far > rest.far + 2)) rest = null;
  if (!rest && free) rest = { by: box, home: far, wide: 0, high: 0, far };
  const up = free && rest.far > rest.home;
  if (!s && !up) return;
  heldRows(() => {
    if (up) box ? (box.scrollTop = rest.home) : window.scrollTo(0, rest.home);
    // (as wide and as high as it was left, it shows what it did, to the edge)
    if (s && !explained(s.a) && !(free && innerWidth === rest.wide && innerHeight >= rest.high && midSeen(s.a))) spotBack(s);
    if (free) rest.far = sideView().far;
  }, S.drawn);
  if (s) s.top = topOf(s.e);
}
/** Whether `e` is the "i" of Settings' open explanation, or in that: placeBubble has put both where there is room for them. */
const explained = (e) => !!bubbleOf && $("settings").contains(bubbleOf) && (bubbleOf === e || $(bubbleOf.getAttribute("aria-controls")).contains(e));
function spotBack(s) {
  const v = sideView();
  // (the window as it was: to where it stood, to the edge)
  const was = s.at !== null && s.size === windowSize();
  const by = (d) => { if (Math.abs(d) >= 1) v.by ? (v.by.scrollTop += d) : window.scrollBy(0, d); };
  if (s.at !== null && document.querySelector(".side").contains(s.e)) {
    const r = s.e.getBoundingClientRect();
    const to = s.gone ? v.top - s.gone * r.height : v.top + s.at;
    by(r.top - (s.a && !was ? Math.max(v.from, Math.min(to, v.to - r.height)) : to));
  } else if (s.at !== null && !v.by) by(topOf(s.e) + s.gone * s.e.offsetHeight - (s.gone ? 0 : s.at));
  if (s.a && document.activeElement === s.a && !was) {
    const f = frameOf(s.a);
    if (f.offsetHeight + 16 <= innerHeight) {
      roomUnder(f);
      f.scrollIntoView({ block: "nearest" });
      const r = f.getBoundingClientRect();
      // (its ring too)
      if (!f.closest("dialog")) window.scrollBy(0, r.top < 8 ? r.top - 8 : Math.max(0, r.bottom + 8 - innerHeight));
    } else if (f.matches(".item") && s.at === null) f.scrollIntoView({ block: "start" });
  }
}
{
  let runs = false;
  const next = () => {
    toSpot();
    runs = performance.now() < spotEnd;
    if (runs) requestAnimationFrame(next);
    else {
      spotSize = windowSize();
      lookOver();
    }
  };
  addEventListener("resize", () => {
    if (spotSize === windowSize() && !runs) return;
    // (its lines wrap, the stage and the chat share the window, over the next few frames)
    spotEnd = performance.now() + 300;
    toSpot();
    if (!runs) requestAnimationFrame(next);
    runs = true;
  });
  // whether the focus was in the side panel last (null: a Tab is about to move it)
  let focusInSide = false;
  // the owner's own hand on it, meanwhile: theirs holds
  for (const on of ["wheel", "touchmove", "pointerdown", "keydown"]) addEventListener(on, (e) => {
    if (e.target !== document.body && e.target.closest) handInSide = !!e.target.closest(".side");
    if (e.key === "Tab") {
      stepAt = performance.now();
      focusInSide = null;
    }
    if (performance.now() >= spotEnd) return;
    spotEnd = 0;
    spotSize = windowSize();
    spot = null;
  }, { capture: true, passive: true });
  // (words can come without a key: a phone's, dictated, pasted)
  addEventListener("input", (e) => {
    handInSide = !!e.target.closest(".side");
    stepAt = performance.now();
  }, true);
  // (not where the key was pressed counts, but where the focus went. The one
  // the window has back as it is shown again has gone nowhere.)
  addEventListener("focusin", (e) => {
    const now = !!e.target.closest?.(".side");
    if (now !== focusInSide) handInSide = now;
    focusInSide = now;
  }, true);
  for (const on of ["focusin", "input", "scroll"]) addEventListener(on, noteSpot, true);
}

// ---- start ----

(async () => {
  // a hash that doesn't decode opens main
  let want = "";
  try {
    want = decodeURIComponent((location.hash || "").slice(1));
  } catch (_) {}
  if (want) S.conv = want;
  takeBack();
  // harness's facts, then the conversation's messages. When harness isn't
  // there the page says so, and poll() asks again until it is.
  if (await loadState()) {
    await loadHistory(true);
    markSeen();
  }
  poll();
  setInterval(renderCard, 30000);
  // the day turned, by harness's zone: the chat's times get their date ("21 Dec 23:58")
  let day = dayOf(Date.now() / 1000);
  setInterval(() => {
    if (day === dayOf(Date.now() / 1000)) return;
    day = dayOf(Date.now() / 1000);
    renderChat();
  }, 5000);
  // a narrower window wraps an item's text into more lines
  addEventListener("resize", () => { for (const d of document.querySelectorAll(".body.folds")) fade(d); });
})();
