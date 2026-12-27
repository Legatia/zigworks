// The floating window: harness's state in a small window on top of the
// others. It reads the desk's own API (state, the events' long-poll) and
// answers items through it; it draws a photo and text, never the 3D head.
// The app is told: {open: true} (bring the desk window up), {float: false}
// (close this window), {height: N} (the page's height in CSS pixels).

import "/desk/static/bidi.js";

const $ = (id) => document.getElementById(id);
const API = "/desk/api/";
// out: the session is gone (401); lost: harness doesn't answer, or answers
// with an error (the sentence that says which); loaded: its state was read
const S = { seq: 0, items: [], closed: [], runs: [], live: null, offset: 0, clocks: [], alerts: 0, quiet: { now: false }, convs: [], name: "", avatar: null, saidTimer: 0, lastHeight: 0, out: false, lost: "", loaded: false };

function bridge(msg) {
  try {
    if (window.chrome && window.chrome.webview) return window.chrome.webview.postMessage(msg);
    const wk = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness;
    if (wk) return wk.postMessage(msg);
  } catch (_) {}
}

class SignedOut extends Error {}
/** No answer came at all: what was sent may not have got there. */
class NoAnswer extends Error {}
/** An answer that broke off on its way: what was sent did get there, what came of it isn't known. */
class BrokeOff extends NoAnswer {}
// (the browser's own words, "Failed to fetch" and the like, say nothing)
const AWAY = "harness isn't answering.";

// What the window can't do without in an answer, by the path it asks, as
// the desk has it (desk.js, ANSWERS): a list says it for each of its own.
const ANSWERS = {
  state: { seq: 0, items: [{}], conversations: [{ name: "", title: "" }], settings: {}, personality: {} },
  events: { seq: 0, events: [{}] },
  answer: { took: "", said: "" },
};
const plainObject = (v) => !!v && typeof v === "object" && !Array.isArray(v);
const fits = (v, like) => {
  if (Array.isArray(like)) return Array.isArray(v) && v.every((x) => fits(x, like[0]));
  if (plainObject(like)) return plainObject(v) && Object.keys(like).every((k) => fits(v[k], like[k]));
  return typeof v === typeof like;
};

/**
 * What harness answers to `path`, whole and as ANSWERS says. A refusal is
 * thrown in harness's own words: an {"error": …}, or one plain sentence.
 * Whatever else comes (a page of something between, another shape) is said
 * in the desk's words, and nothing of it is shown.
 */
async function api(path, opts = {}) {
  let r, text;
  try {
    r = await fetch(API + path, { credentials: "same-origin", ...opts });
  } catch (_) {
    throw new NoAnswer(AWAY);
  }
  if (r.status === 401) throw new SignedOut("signed out");
  learn(r);
  try {
    text = await r.text();
  } catch (_) {
    throw new BrokeOff(AWAY);
  }
  let body = null;
  try {
    body = JSON.parse(text);
  } catch (_) {}
  if (r.ok && fits(body, ANSWERS[path.split("?")[0]])) return body;
  const plain = (r.headers.get("content-type") || "").startsWith("text/plain") && /^[^<\n]{1,300}\.$/.test(text);
  const own = body && typeof body.error === "string" ? body.error : plain ? text : "";
  throw Object.assign(new Error((!r.ok && own) || "It didn't work" + (r.ok ? "." : " (" + r.status + ").")), { own: !r.ok && !!own });
}

// The version of harness's own files: what this page is from, and what
// harness serves now, as its last answer named it (desk.js has the same).
const BUILT = document.querySelector('meta[name="built"]').content;
let serves = BUILT;
const updated = () => !!BUILT && !!serves && serves !== BUILT;
function learn(r) {
  const now = r.headers.get("x-harness-built");
  if (!now || now === serves) return;
  serves = now;
  // (an answer that brings no news draws nothing by itself)
  setTimeout(render);
}

const post = (path, data) => api(path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(data) });

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text != null) e.textContent = text;
  // (what another direction's letters do to a line: bidi.js)
  return bidi.text(e, "label");
}

/** `s` written into `e`: a code harness writes for a character that hides or reorders text (`\u{202E}`, `\x{FF}`) stands in a box of its own, as in Files. Text and spans only, never HTML; read as a whole, the same letters. */
function put(e, s) {
  // (split by a group: every second part is a code)
  String(s).split(/(\\[ux]\{[0-9A-Fa-f]+\})/).forEach((t, i) => { if (t) e.append(i % 2 ? el("span", "spelled", t) : t); });
  return e;
}

// (an option is never parted at its dashes, and where a path may break: bidi.js)
const paths = bidi.paths;

// the speaker when no personality has a name: the product's
const who = () => S.name || "Gweyn Harness";

// ---- the state, from harness's facts (as the desk's card says it) ----

const urgents = () => S.items.filter((it) => it.urgent).length;
// how long the live session (harness clicks and types in an app) still goes on
const liveLeft = () => (S.live ? S.live.until * 1000 - Date.now() : 0);

function stateNow() {
  if (S.out || S.lost) return "lost";
  if (urgents() > 0 || S.alerts > 0) return "urgent";
  if (S.items.length > 0) return "needs";
  if (liveLeft() > 0) return "live";
  if (S.runs.length > 0) return "working";
  if (S.quiet.now) return "quiet";
  return "resting";
}

// (the desk's own words for each)
const labels = { urgent: "Urgent", needs: "Needs you", live: "Live session", working: "Working", quiet: "Quiet hours", resting: "Resting" };

/** Harness's offset from UTC at `at`, in minutes: what its clocks had, or will have, then (a clock that changes says when: `S.clocks`), else today's. */
function offsetAt(at) {
  let min = S.offset;
  for (const c of S.clocks) if (Array.isArray(c) && typeof c[0] === "number" && typeof c[1] === "number" && c[0] <= at) min = c[1];
  return min;
}

/** A time of harness's clock, as the desk writes it. */
function clock(at) {
  const d = new Date((at + offsetAt(at) * 60) * 1000);
  return String(d.getUTCHours()).padStart(2, "0") + ":" + String(d.getUTCMinutes()).padStart(2, "0");
}

// A sentence ends with a full stop; a count or a label does not.
function lineNow(st) {
  if (S.out) return "Open the desk.";
  if (S.lost) return S.lost + " Trying again…";
  if (st === "urgent") {
    const n = urgents();
    if (behind()) return "Urgent: " + n + " more";
    if (n > 0) return n === 1 ? "1 urgent item" : n + " urgent items";
    return S.alerts === 1 ? "1 urgent alert open" : S.alerts + " urgent alerts open";
  }
  if (st === "needs") return S.items.length === 1 ? "1 open item" : S.items.length + " open items";
  if (st === "live") return S.live.app + " until " + clock(S.live.until) + (S.live.paused ? ", paused" : "") + (S.live.dry ? ", dry run" : "");
  if (st === "working") {
    // how many first: the line is cut after two rows, and the count must not be what goes
    const r = S.runs[0];
    // (`said`: the title is the owner's own words; "Private message" and harness's own titles stand bare)
    const label = r.said ? "“" + r.label + "”" : r.label;
    // (the dot stays with what follows it when the line wraps)
    return S.runs.length > 1 ? S.runs.length + " running ·\u00a0" + label : label;
  }
  if (st === "quiet") {
    // the state says "Quiet hours": the line, until when
    const end = (S.quiet.hours || "").split("-")[1];
    return end ? "Until " + end : "";
  }
  return "Nothing needs you.";
}

// Nothing is said before the first facts: the page comes with its name,
// state and line empty, and this fills them once harness has answered (or
// has failed to).
let offBefore = false;
let liveTimer = 0;
function render() {
  if (going) return;
  // (the box first: the line says what waits behind it)
  renderNeed();
  if (renew()) return;
  const st = stateNow();
  document.body.dataset.state = st;
  const name = $("name");
  name.textContent = who();
  bidi.name(name);
  // a long name is cut short: whole on hover (and only then: no tooltip repeats what is on screen)
  name.title = name.scrollWidth > name.clientWidth ? bidi.line(who(), "name") : "";
  $("state").textContent = S.out ? "Signed out" : S.lost ? "Not connected" : labels[st];
  // (what can't wait goes first: no connection, urgent items behind the one in the box, the way to a live session)
  const news = updated() && S.loaded && st !== "lost" && st !== "live" && !(st === "urgent" && behind());
  const text = news ? UPDATED + " Reload" : lineNow(st);
  const line = $("line");
  if (news) sayUpdated(line);
  else sayLine(line, text, st === "live" || S.out);
  line.hidden = !text;
  line.classList.toggle("urg", st === "urgent" && behind());
  // (harness isn't answering: in the error's colour, and whole)
  line.classList.toggle("bad", !S.out && !!S.lost);
  // (a run's label is cut after two rows: whole on hover then)
  line.title = text && line.scrollHeight > line.clientHeight + 1 ? bidi.line(text, "label", named()) : "";
  // (the session's end: the line goes by itself)
  clearTimeout(liveTimer);
  if (st === "live") liveTimer = setTimeout(render, liveLeft() + 50);
  if (!answering && !hold) offs();
  // (on again, they are as good as new)
  const off = S.out || !!S.lost;
  if (offBefore && !off) settle();
  offBefore = off;
  fitHeight();
}

/** The names in the line that someone gave (the live session's app, the run's label): each runs its own way. */
const named = () => [S.live && S.live.app, S.runs && S.runs[0] && S.runs[0].label];

// Harness was replaced while the window was open. With nothing to lose the
// window takes the new page itself: nothing is typed in it, so nothing in the
// box, no answer on its way, nothing to read and no press under way. Else the
// line says it, with "Reload" beside it.
const UPDATED = "harness was updated.";
let going = false;
let updatedAt = 0;
function renew() {
  if (!updated() || !S.loaded || S.out || S.lost) return false;
  if (!$("need").hidden || !$("said").hidden || answering || hold || outcomes.size) return false;
  if (pressing.size) {
    setTimeout(render, 700);
    return false;
  }
  // (once for a version: a page that comes back as it was says it instead)
  try {
    if (sessionStorage.getItem("float.renewed") === serves) return false;
    sessionStorage.setItem("float.renewed", serves);
  } catch (_) {
    return false;
  }
  going = true;
  location.reload();
  return true;
}

/** What "Reload" does: an answer that is on its way is waited for, until `until`. */
function loadAnew(until) {
  if (answering && Date.now() < until) setTimeout(() => loadAnew(until), 50);
  else location.reload();
}

function sayUpdated(line) {
  if (line.classList.contains("upd")) return;
  const had = line.contains(document.activeElement);
  line.classList.remove("live");
  line.classList.add("upd");
  line.textContent = UPDATED + " ";
  // (a press that was meant for what stood there does nothing)
  updatedAt = Infinity;
  whenShown();
  line.append(link("reload", "", "Reload", (e) => { if (!early(e, updatedAt)) loadAnew(Date.now() + 3000); }));
  if (had) focusOn($("face"));
}

/** The line's words. A live session's are pressed to open the desk, where it is stopped. */
function sayLine(line, text, live) {
  const was = line.classList.contains("upd");
  line.classList.remove("upd");
  const b = line.querySelector("button");
  if (live && b && !was) {
    if (b.textContent === text) return;
    b.firstChild.textContent = text;
    bidi.text(b.firstChild, "label", named());
    return;
  }
  const had = !!b && b === document.activeElement;
  line.textContent = live ? "" : text;
  bidi.text(line, "label", named());
  line.classList.toggle("live", live);
  if (live) {
    line.append(link("live", "", text, () => bridge({ open: true })));
    bidi.text(line.querySelector("button").firstChild, "label", named());
  }
  if (had) focusOn($("face"));
}

/** A choice off or on, by aria-disabled: the focus stays on it. */
function down(b, off) {
  if (off) b.setAttribute("aria-disabled", "true");
  else b.removeAttribute("aria-disabled");
}

/** The choices that are off: every one while harness isn't answering (a press could only fail); those that allow something while a line of what they allow wasn't in view yet (look), which they say. */
function offs() {
  const all = S.out || !!S.lost;
  for (const b of $("need").querySelectorAll(".choices button")) {
    const hid = unseen && b.classList.contains("allows");
    down(b, all || hid);
    if (hid) b.title = "Its text isn't in view";
    else b.removeAttribute("title");
  }
}

// A press in the first half second after an item took the box, or after its
// answers moved or came on again, is ignored (nothing can put a button under
// a press already on its way), and the buttons are dimmed meanwhile, so the
// wait shows. The half second counts from the first frame that shows it, and
// has no end until then (Infinity): in a hidden window, or before a frame that
// comes late, it would run out with nothing of it seen.
let drawnAt = 0;
// (the same for a closed item's "Dismiss")
let endedAt = 0;
let settleTimer = 0;
let toShow = false;
const fresh = () => Date.now() - drawnAt < 500;
function settle() {
  drawnAt = Infinity;
  $("need").classList.add("settling");
  clearTimeout(settleTimer);
  whenShown();
}
function whenShown() {
  if (toShow) return;
  toShow = true;
  requestAnimationFrame(nowShown);
}
function nowShown() {
  toShow = false;
  const now = Date.now();
  if (endedAt === Infinity) endedAt = now;
  if (updatedAt === Infinity) updatedAt = now;
  if (movedAt === Infinity) movedAt = now;
  if (drawnAt !== Infinity) return;
  drawnAt = now;
  const over = () => $("need").classList.remove("settling");
  settleTimer = setTimeout(over, 500);
  // (a busy browser's timers come late: the first frame after it will do)
  const look = () => {
    if (drawnAt !== now) return;
    if (fresh()) requestAnimationFrame(look);
    else over();
  };
  requestAnimationFrame(look);
}
// (a window hidden before the half second is over: it counts anew when the
// window is seen again)
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) return;
  if (Date.now() - endedAt < 500) {
    endedAt = Infinity;
    whenShown();
  }
  if (Date.now() - updatedAt < 500) {
    updatedAt = Infinity;
    whenShown();
  }
  if (fresh()) settle();
});

// A press is judged by when it began, as on the desk: Space presses when it
// is let go, a click when the button is, so either may have gone down on what
// stood there before. The keys and the pointer under way, each with its
// beginning; another key let go meanwhile ends none of them.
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
/** Whether the press now at work began less than half a second after `at`. */
const tooSoon = (at) => Math.min(Date.now(), ...pressing.values()) - at < 500;
// Beside it, what a click on an answer has to know of its own press: when it
// began (the left button may go down while another one is held, which is no
// new press of the pointer, and the menu key forgets one that is down), and
// what the answer was then: off, or less than half of it in view.
const begun = new Map();
for (const on of ["pointerdown", "mousedown", "keydown"]) addEventListener(on, (e) => {
  const k = on === "mousedown" ? "pointer" : pressOf(e);
  // (a finger's mousedown comes at the end of its tap)
  if (!k || e.repeat || e.button || (on === "mousedown" && pressing.has(k))) return;
  if (showing) rolled();
  const b = e.target.closest?.(".choices button");
  begun.set(k, { at: Date.now(), on: answering || hold ? null : b, off: !!b && b.hasAttribute("aria-disabled"), hid: !!b && !inSight(b) });
}, true);
// A press the answers were moved under gives nothing, wherever it ends: the
// item's line says so (Enter's is over where it begins).
let movedAt = 0;
for (const on of ["pointerup", "keyup"]) addEventListener(on, (e) => {
  const k = pressOf(e), b = begun.get(k);
  if (!b || !b.on || e.button) return;
  if (k !== "Enter" && b.at < movedAt && b.on.isConnected && !(answering || hold || S.out || S.lost)) tell(MOVED);
  b.on = null;
}, true);
// Where the answers alone are taller than the window, the browser scrolls the
// box by itself to what the Tab key or a script gives the focus, and in a
// page that is zoomed into it pans. The owner has scrolled nothing, so what
// it moved is held as after any other move. Each such step has two frames for
// it (`showing`: those left).
let showing = 0;
/** What moves the answers on the screen and not in the page, in pixels there: the box's scroll and, zoomed into with two fingers, the part of the window that is seen (from its left and its foot). */
function seenAt() {
  const v = window.visualViewport || { offsetLeft: 0, offsetTop: 0, height: innerHeight, scale: 1 };
  return [$("need").scrollTop, v.offsetLeft, innerHeight - v.offsetTop - v.height].map((n) => n * v.scale);
}
const shifted = (a, b) => a.some((n, i) => Math.abs(n - b[i]) >= 2);
let stoodAt = seenAt();
function rolled() {
  const now = seenAt();
  if (!shifted(stoodAt, now)) return;
  stoodAt = now;
  settle();
  movedAt = drawnAt;
}
/** The owner's own scroll, pan or pinch: nothing is held for it. */
function ownRoll() {
  if (!showing) stoodAt = seenAt();
}
/** The window's size changed: zoomed into, another part of it may be seen now, and the answers stand elsewhere on the screen. (Told before the part that is seen tells its own; what moves them against the window's foot is fitHeight's.) */
function sized() {
  if (zoomedTo().by === 1 || !shifted(stoodAt.slice(1), seenAt().slice(1))) return;
  settle();
  movedAt = drawnAt;
}
function eachFrame() {
  rolled();
  showing -= 1;
  if (showing) requestAnimationFrame(eachFrame);
}
function twoFrames() {
  if (!showing) requestAnimationFrame(eachFrame);
  showing = 2;
}
addEventListener("keydown", (e) => {
  if (e.key !== "Tab") return;
  // (compared, never only taken anew: the key may come between the window's
  // new size and its `resize`)
  rolled();
  twoFrames();
}, true);
// (a script's has no key before it: where they stood is known from the last
// scroll. A press gives its own answer the focus too, and scrolls nothing.)
addEventListener("focusin", (e) => { if (!pressing.has("pointer") || begun.get("pointer")?.on !== e.target) twoFrames(); }, true);
/** The beginnings of the press or presses click `e` may be the end of; none is a script's, or a screen reader's. */
const begins = (e) => (e.detail > 0 ? ["pointer"] : ["Enter", " "].filter((k) => pressing.has(k))).map((k) => begun.get(k)).filter(Boolean);
const early = (e, at) => tooSoon(at) || begins(e).some((b) => b.at - at < 500);
// A key held down presses once, answers and links alike: what its repeats
// would press may have come on, or under the focus, meanwhile. One held since
// before the window had the keyboard, or pressed with the Windows key, is
// none of the presses above and gives nothing either.
addEventListener("keydown", (e) => {
  if (!(e.repeat || e.metaKey) || !pressOf(e) || !e.target.closest?.("button")) return;
  e.preventDefault();
  e.stopPropagation();
}, true);
// And the item whose answers the first press of a double click was on: its
// second one answers no other.
let pressedOn = null;

// What the box shows now (the item, how many more, what its last answer
// came to): written again only when that changes ("" is no item, null is:
// whatever it is).
let shown = "";
let shownId = null;
let shownItem = null;
let shownUrgent = false;
/** The same item: a number may come again after harness started again, for something else. */
const sameItem = (a, b) => !!a && !!b && a.id === b.id && a.created === b.created;
/** The same item with the same words and answers: a new draft under its number is another thing to allow. */
const wordsOf = (it) => JSON.stringify([it.title, it.body, it.draft, it.choices]);
const sameWords = (a, b) => sameItem(a, b) && wordsOf(a) === wordsOf(b);
// What the last answers came to, by item, each said in its item's box until
// the next try: { text, bad, at }. `unreached`: it only says the answer
// never got to harness. `gone`: the item is closed (answered elsewhere, or
// no longer there); its box stays, with `item`'s words and without its
// answers (they were `rowH` tall), until "Dismiss", or, where only the
// pointer held it (`hover`), until that has left the box.
const outcomes = new Map();
/** What the last answer to `it` came to. Another item under its number, or a new draft, has no answer yet. */
const outcomeOf = (it) => {
  const o = it && outcomes.get(it.id);
  return o && sameWords(o.item, it) ? o : null;
};
// The item whose last answer got no reply: it may have got there all the same.
let unsure = null;
// An answer on its way; then, taken at `at`, the answered item's box stays
// to be read, and until harness's state, asked for after it, has come: is
// the item in it still, its answers are new ones. Nothing takes its place
// meanwhile.
let answering = false;
let hold = null;
let againTimer = 0;
// the feed failed and asks for the state in its own time (see poll)
let asking = false;
/** Urgent items wait behind the one the box shows. */
const behind = () => shownId !== null && !shownUrgent && urgents() > 0;
// the press came with the focus in the box: the focus stays in it
let refocus = "";

function said(text, bad) {
  const p = bidi.text(put(el("p", "said" + (bad ? " bad" : "")), text), "label");
  p.setAttribute("role", "status");
  return p;
}

/** A link of the box: a 44 px target, its words in a span the keyboard's ring is drawn round. */
function link(k, cls, text, go) {
  const b = el("button", "link" + (cls ? " " + cls : ""));
  b.type = "button";
  b.dataset.k = k;
  b.append(el("span", null, text));
  b.addEventListener("click", go);
  return b;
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

/** A text of the item that scrolls in itself past eight lines: its foot fades while more is below, and the keyboard can scroll it. */
function scroller(k, cls, text = "", under) {
  const d = bidi.text(paths(put(el("div", cls), text), true), under);
  d.dataset.k = k;
  d.addEventListener("scroll", () => { fade(d); look(); });
  return d;
}

/** How much of what scrolls in `d` is out of its view. */
const past = (d) => d.scrollHeight - d.clientHeight;
function fade(d) {
  const over = past(d) > 1;
  d.classList.toggle("more", over && d.scrollHeight - d.scrollTop - d.clientHeight > 1);
  if (over) d.tabIndex = 0;
  else if (d.id !== "need") d.removeAttribute("tabindex");
  // (the box may hold the focus: it stays focusable, and leaves the Tab order)
  else if (d.tabIndex === 0) d.tabIndex = -1;
  return over;
}

// The box's texts and its "Show all", as last drawn. What scrolls is judged
// where it is drawn: after a drawing, and when a size changes (the window's,
// a zoom, a font). In a box taller than the window can be, what is over the
// answers scrolls (`part`), and the box itself where the answers alone are
// too tall. "Show all" stands under what scrolls, not in it, while any of it
// is out of view: it opens the desk, where there is room for the whole.
let texts = [];
let part = null;
let showAll = null;
const ended = () => $("need").classList.contains("gone");
function judge() {
  const box = $("need");
  let cut = false;
  for (const d of texts) if (fade(d)) cut = true;
  if (box.hidden) return;
  // (the 27 px it takes itself don't count: it would never go again)
  if (showAll) showAll.hidden = !cut && past(part) + (ended() ? 0 : past(box)) - (showAll.hidden ? 0 : 27) <= 1;
  fade(part);
  if (!ended()) fade(box);
}

// Nothing is allowed on a text that wasn't in view. The title, the text and
// the draft an answer sends must each have been in view from the first line
// to the last since the item, with these words, was first drawn here: those
// two at a look of their own. What the owner scrolls over between them
// counts, however fast; what the page or the browser scrolls over (the Tab
// key, another size of the window) doesn't, as on the desk. Until then
// the answers that allow something take no press, dimmed, and say why;
// "Deny" and the like are always on. The last of the lines seen, the row is
// held as a new one. And an answer that allows is itself in view when it is
// pressed (at least half of it): else it is brought there, held too.
const UNSEEN = "Its text isn't in view.";
const UNSIGHTED = "The answer wasn't in view.";
const MOVED = "The answers moved. Press again.";
// The answers that allow nothing, by the key harness gives them (the desk's
// own list, desk.js). Any other one, also one this page doesn't know,
// allows something.
const REFUSING = ["deny", "drop", "later", "no", "never", "dismiss", "skip", "cancel", "stop"];
// the texts of the item in the box (textOf); whether one of them is still to
// be read; and what a press that sent nothing was told
let readings = [];
let unseen = false;
let told = "";
// What was read of an item, and where its texts stand, is kept while harness
// lists it with these words (take): another one that has the box meanwhile
// takes none of it away. By number: { item, notes, tops }; and the entry of
// the item in the box.
const kept = new Map();
let read = null;

// A letter is what is drawn: no blank, and none of the characters that hide
// or reorder text (harness writes those as codes, and a code is letters: put).
const LETTER = /[^\s\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180f\u200b-\u200f\u2028-\u202e\u2060-\u206f\u2800\u3164\ufe00-\ufe0f\ufeff\uffa0\u{e0000}-\u{e007f}\u{e0100}-\u{e01ef}]/u;
/**
 * One of the item's texts, as in the bar over an app (shell.js): its `words`
 * as they stand in the page's `nodes` (each from which letter on), and the
 * first and the last letter that shows something (-1: there is none, and its
 * box is its line). `seen`: the stretches of letters that were in view, in
 * letters, not in pixels: another width breaks the lines elsewhere. `was`:
 * the one in view when it was last looked at. `head`, `foot`: whether its
 * first and its last letter were, sideways too. A text drawn again keeps
 * what was read of it.
 */
function textOf(d) {
  const walk = document.createTreeWalker(d, NodeFilter.SHOW_TEXT);
  const x = { d, words: "", nodes: [], was: null, seen: [], head: false, foot: false, read: false };
  while (walk.nextNode()) {
    x.nodes.push({ t: walk.currentNode, from: x.words.length });
    x.words += walk.currentNode.data;
  }
  x.first = x.words.search(LETTER);
  x.last = x.words.length - 1;
  while (x.last > x.first && !LETTER.test(x.words.slice(whole(x, x.last), x.last + 1))) x.last = whole(x, x.last) - 1;
  x.last = x.first < 0 ? -1 : whole(x, x.last);
  const { seen, head, foot, read: all } = read.notes.get(d.dataset.k) || x;
  read.notes.set(d.dataset.k, Object.assign(x, { seen, head, foot, read: all }));
  return x;
}
/** Where the letter with the half `i` begins (one written as a pair is taken whole). */
const whole = (x, i) => (i > 0 && x.words.charCodeAt(i) >> 10 === 0x37 && x.words.charCodeAt(i - 1) >> 10 === 0x36 ? i - 1 : i);
const letter = document.createRange();
/** Where the letter `i` of the text stands on screen; one that takes no room (a line's end): the next that does. */
function placeOf(x, i) {
  for (i = whole(x, i); ; i++) {
    const long = x.words.codePointAt(i) > 0xffff ? 2 : 1;
    let lo = 0;
    for (let hi = x.nodes.length - 1; lo < hi; ) {
      const half = (lo + hi + 1) >> 1;
      if (x.nodes[half].from <= i) lo = half;
      else hi = half - 1;
    }
    const { t, from } = x.nodes[lo];
    letter.setStart(t, i - from);
    letter.setEnd(t, i - from + long);
    const b = letter.getBoundingClientRect();
    if (b.height > 0 || i >= x.last) return b;
    i += long - 1;
  }
}

/** What is in view inside `boxes`: from where to where down the page (in the window, inside every one of them and not under a faded foot), and across it. Nothing is while the page isn't shown. */
function view(...boxes) {
  // (zoomed with two fingers, the window shows a part of the page)
  const v = window.visualViewport || { offsetTop: 0, offsetLeft: 0, height: innerHeight, width: innerWidth };
  let top = Math.max(0, v.offsetTop), foot = document.visibilityState === "visible" ? Math.min(innerHeight, v.offsetTop + v.height) : -9;
  for (const p of boxes) {
    const at = p.getBoundingClientRect().top + p.clientTop;
    const faded = p.classList.contains("more") && !p.matches(":focus-visible");
    top = Math.max(top, at);
    foot = Math.min(foot, at + p.clientHeight - (faded ? Math.min(p.classList.contains("one") ? 16 : 28, p.clientHeight / 3) : 0));
  }
  return [top, foot, v.offsetLeft, v.offsetLeft + v.width];
}
/** Up and down alone: a letter that stands at `b` is in view (0), over what is (-1) or under it (1). */
function sideOf(b, [top, foot]) {
  // (a letter of another font may reach out of its line: its middle counts)
  const mid = (b.top + b.bottom) / 2, half = Math.min(b.height, 18) / 2;
  if (b.height > 0 && mid - half >= top - 1 && mid + half <= foot + 1) return 0;
  return mid < (top + foot) / 2 ? -1 : 1;
}
/** Sideways alone it is in view. */
function across(b, v) {
  const x = (b.left + b.right) / 2;
  return x >= v[2] - 1 && x <= v[3] + 1;
}
const inView = (b, v) => !sideOf(b, v) && across(b, v);
/** From which letter of the text to which is in view; with none in view the second is the one before the first. */
function sight(x, v) {
  // the first letter that isn't over what is in view (0), or is under it (1)
  const from = (side) => {
    let lo = x.first;
    for (let hi = x.last + 1; lo < hi; ) {
      const i = (lo + hi) >> 1;
      if (sideOf(placeOf(x, i), v) < side) lo = i + 1;
      else hi = i;
    }
    return lo;
  };
  return [from(0), from(1) - 1];
}
// How often the page or the browser has moved the texts, rather than the
// owner: what lies between two looks was scrolled over by the owner only
// where this is the same in both.
let jumps = 0;
/** How far the box, what is over its answers and the texts in it are scrolled. */
const rolls = () => [$("need"), part, ...texts].map((d) => (d ? d.scrollTop : 0)).join();
function readText(x) {
  if (x.read) return;
  const v = view(x.d, part, $("need"));
  // (a box that takes no room shows nothing)
  if (x.first < 0) return void (x.read = !x.d.offsetHeight || inView(x.d.getBoundingClientRect(), v));
  // (nothing goes by the eye in a page that isn't shown or in less room than a line needs)
  const [top, foot] = view(part, $("need"));
  if (foot - top < 18) return void (x.was = null);
  x.head ||= inView(placeOf(x, x.first), v);
  x.foot ||= inView(placeOf(x, x.last), v);
  const was = x.was;
  let now = sight(x, v);
  // (one carried past with nothing of it in view was not read: what was in view before and after isn't joined)
  if (now[0] > now[1]) return void (x.was = null);
  x.was = { from: now[0], to: now[1], jumps };
  if (was && was.jumps === jumps) now = [Math.min(was.from, now[0]), Math.max(was.to, now[1])];
  x.seen = x.seen.filter((s) => {
    // (with nothing to read between them two stretches are one)
    if (LETTER.test(s[0] > now[0] ? x.words.slice(now[1] + 1, s[0]) : x.words.slice(s[1] + 1, now[0]))) return true;
    now = [Math.min(s[0], now[0]), Math.max(s[1], now[1])];
    return false;
  });
  x.seen.push(now);
  x.read = x.head && x.foot && now[0] <= x.first && now[1] >= x.last;
}
/** At least half of an answer is in view (where the answers alone are taller than the window, the box scrolls). */
function inSight(b) {
  const r = b.getBoundingClientRect(), [top, foot, left, right] = view($("need"));
  const high = Math.min(r.bottom, foot) - Math.max(r.top, top), wide = Math.min(r.right, right) - Math.max(r.left, left);
  return high > 0 && wide > 0 && high * wide >= r.height * r.width / 2;
}

// Which lines are in view: asked for after every drawing, size and scroll,
// and judged once per frame, where everything stands in it as it is drawn.
// What stood in view between two steps of a drawing was seen by nobody; nor
// was what is there while the window may still grow (lowTimer): where it
// doesn't, the texts are cut to the room there is, and their end goes again.
let looking = false;
function look() {
  if (looking) return;
  looking = true;
  requestAnimationFrame(() => {
    looking = false;
    reads();
  });
}
function reads() {
  const box = $("need");
  if (!unseen || box.hidden || lowTimer) return;
  // (what the browser scrolls to where a key or a script puts the focus isn't the owner's)
  if (showing) jumps++;
  readings.forEach(readText);
  if (readings.some((x) => !x.read)) return;
  unseen = false;
  settle();
  if (answering || hold) return;
  offs();
  if (told) tell("");
}

/** The line under the answers says why a press allowed nothing; and what stood there again, once it could. */
function tell(why) {
  told = why;
  const line = $("need").querySelector(".choices ~ .said"), o = outcomeOf(shownItem);
  // (its room stays: the answers over it don't move)
  line.style.minHeight = line.offsetHeight + "px";
  line.textContent = "";
  bidi.text(put(line, why || (o ? o.text : "")), "label");
  line.classList.toggle("bad", !why && !!o && o.bad);
}

/**
 * The focus moved by the page, not by the owner: every way it does goes
 * through here. Nothing scrolls under the pointer for it; only where the
 * keyboard's ring shows does its element come into view, and what that
 * scrolls is held as a new row is.
 */
function focusOn(e) {
  const v = window.visualViewport;
  const at = () => [$("need"), part].map((d) => (d ? d.scrollTop : 0)).concat(v ? [v.offsetTop, v.offsetLeft] : []).join();
  const was = at();
  e.focus({ preventScroll: true });
  if (!e.matches(":focus-visible")) return;
  e.scrollIntoView({ block: "nearest" });
  if (at() === was) return;
  jumps++;
  settle();
}

// Zoomed into with two fingers, only a part of the window is seen: where in
// the page its left and its foot are, and how large it is drawn.
function zoomedTo() {
  const v = window.visualViewport;
  return v && v.scale > 1 ? { left: v.offsetLeft, foot: v.offsetTop + v.height, by: v.scale } : { left: 0, foot: innerHeight, by: 1 };
}
// Where the pointer is on the screen: from the window's left and from its
// foot, the edge the app holds still there while the window grows. (A pan or
// a pinch puts something else under it, and tells no move of the pointer.)
let point = null;
const under = (box) => {
  const z = zoomedTo();
  const at = point && document.elementFromPoint(z.left + point.x / z.by, z.foot - point.up / z.by);
  return !!at && !!box && box.contains(at);
};
/** The pointer or the keyboard's focus is on one of the item's answers. */
function handOn() {
  const row = $("need").querySelector(".choices");
  return !!row && ((document.hasFocus() && row.contains(document.activeElement)) || under(row));
}

/** The keyboard's focus is in the item's box, of a window that is in use. */
const focusIn = () => document.hasFocus() && $("need").contains(document.activeElement);

/** The open items, urgent ones first; but the one whose answers are under the hand stays first until the hand leaves. */
let waits = false;
function inOrder() {
  const list = S.items.slice().sort((a, b) => (b.urgent ? 1 : 0) - (a.urgent ? 1 : 0));
  const at = list.findIndex((it) => it.id === shownId);
  waits = at > 0 && handOn();
  if (waits) list.unshift(...list.splice(at, 1));
  return list;
}
const left = () => {
  const o = outcomeOf(shownItem);
  if (o && o.hover && !focusIn() && !under($("need"))) putAway(shownId);
  else if (waits && !handOn()) render();
};

/** The room of the answers in `box`, and of what the line under them takes over its one row: a closed item's words stand there, and nothing moves. */
function rowRoom(box) {
  const row = box.querySelector(".choices");
  return row ? row.getBoundingClientRect().height + box.querySelector(".said").offsetHeight - 18 : 0;
}

/**
 * The item in the box is no longer in harness's list and the hand is on it, the focus in its box or the pointer on its
 * answers: the box stays without them, and says why. Else another item's
 * answers would come under the hand without a word.
 */
function keepBox() {
  if (shownId === null || S.items.some((it) => sameItem(it, shownItem))) return;
  const o = outcomeOf(shownItem);
  const focus = focusIn();
  if ((o && o.gone) || (!focus && !handOn())) return;
  // how it closed, as harness says it; an answer from here without a reply may have been the one
  const c = S.closed.find((x) => sameItem(x, shownItem));
  const text = !c || (c.said === "Answered elsewhere." && sameItem(unsure, shownItem)) ? "It is closed." : c.said;
  outcomes.set(shownId, { text, bad: false, gone: true, hover: !focus, item: shownItem, rowH: rowRoom($("need")) });
}

/** A closed item's box goes. What is drawn after it is new and held as every new row is, that item too if harness lists it still. */
function putAway(id) {
  outcomes.delete(id);
  shown = null;
  shownId = null;
  render();
}

/** What started an item's run, in words: "you", "the schedule “month-end”". */
function starter(by) {
  if (by === "owner") return "you";
  const colon = by.indexOf(":");
  return colon < 0 ? by : "the " + by.slice(0, colon) + " “" + by.slice(colon + 1).split("/")[0] + "”";
}

function renderNeed() {
  if (answering || hold) return;
  keepBox();
  const box = $("need");
  const list = inOrder();
  // an item that is closed keeps the box (a refusal on it; the hand on it: keepBox); the rest wait behind it
  const closed = [...outcomes.values()].find((o) => o.gone);
  const it = closed ? closed.item : list[0];
  const rest = closed ? list.filter((x) => !sameItem(x, it)).length : list.length - 1;
  const outcome = closed || outcomeOf(it);
  const conv = it && S.convs.find((c) => c.name === it.conversation);
  const where = it && it.conversation && it.conversation !== "main" ? "in " + (conv ? conv.title : it.conversation) : "";
  const now = it ? JSON.stringify([it, rest, outcome && [outcome.text, outcome.bad, !!closed], where]) : "";
  if (now === shown) return;
  // (gone from harness's list and in it again is another item)
  const same = it && shownId === it.id && sameWords(it, shownItem) && (!!closed || kept.get(it.id) === read);
  shown = now;
  shownItem = it || null;
  shownUrgent = !!it && !!it.urgent;
  if (same && ended() === !!closed) return around(it, rest, where, outcome);
  let had = box.contains(document.activeElement) ? document.activeElement.dataset.k || "box" : document.activeElement === document.body ? refocus : "";
  // (the answers of an item that is closed are put away: the focus goes to its "Dismiss")
  if (closed && /^c\d/.test(had)) had = "away";
  // (an item drawn again, at once or after others: it and its texts stand scrolled where they were)
  if (read) {
    read.tops = stands();
  }
  if (it && !same) {
    read = kept.get(it.id);
    if (!read || !sameWords(read.item, it)) kept.set(it.id, read = { item: it, notes: new Map(), tops: {} });
    told = "";
  }
  refocus = "";
  shownId = it ? it.id : null;
  box.textContent = "";
  box.hidden = !it;
  if (!it) {
    // the last item went while the focus was on it: to the portrait, which opens the desk
    unseen = false;
    if (had) focusOn($("face"));
    return;
  }
  box.className = "need" + (closed ? " gone" : "") + (fresh() ? " settling" : "");
  // the title whole; then its text and the draft an answer would send, each whole within reach
  part = scroller("scroll", "scroll");
  box.append(part);
  // (one with no title is titled by its kind, as in the bar)
  const [name, body] = titled(it.title, it.body || "");
  const title = bidi.text(paths(put(el("div", "title"), name || kindOf(it))), bidi.call(name));
  title.dataset.k = "title";
  part.append(title);
  texts = [];
  if (body) texts.push(scroller("body", "body", body, bidi.call(name, body)));
  if (it.draft) texts.push(scroller("draft", "draft", it.draft));
  part.append(...texts);
  // an app's save: its review page opens in the desk's window (a link, no answer)
  if (!closed && it.review) part.append(link("review", "review", "Review every file", () => bridge({ open: true, review: it.review })));
  showAll = link("all", "all", "Show all", () => bridge({ open: true }));
  part.append(el("div", "meta"));
  box.append(showAll);
  if (closed) {
    unseen = false;
    // the item is closed: where its choices were, what harness said; on
    // the line under them, the way to put it away
    endedAt = Infinity;
    whenShown();
    const gone = el("div", "ended");
    if (closed.rowH) gone.style.minHeight = closed.rowH + "px";
    gone.append(said(outcome.text, outcome.bad));
    box.append(gone, link("away", "away", "Dismiss", (e) => {
      // (no press in its first half second: a key held down on the answer must not put the line away unread)
      if (early(e, endedAt)) return;
      refocus = "box";
      putAway(it.id);
    }));
  } else {
    const row = el("div", "choices");
    (it.choices || []).forEach((c, i) => {
      const b = bidi.apart(put(el("button", REFUSING.includes(c.key) ? "" : "allows"), c.label));
      b.type = "button";
      b.dataset.k = "c" + i;
      b.addEventListener("click", (e) => answer(box, it, c, b, e));
      row.append(b);
    });
    if (row.childNodes.length) box.append(row);
    readings = [title, ...texts].map(textOf);
    unseen = !!row.querySelector(".allows") && readings.some((x) => !x.read);
    // what an answer came to: the line is always there, so its words move nothing
    box.append(said(""));
  }
  box.append(link("desk", "", "", () => bridge({ open: true })));
  around(it, rest, where, outcome);
  for (const d of texts) d.scrollTop = read.tops[d.dataset.k] || 0;
  place = read.tops;
  box.removeAttribute("tabindex");
  judge();
  box.scrollTop = read.tops.box || 0;
  // the same item, closed now: the focus where it was, no wait
  if (same) {
    const again = had && had !== "box" ? box.querySelector('[data-k="' + had + '"]') : null;
    if (again && !again.hidden) focusOn(again);
    if (had && document.activeElement !== again) focusBox(box);
    return;
  }
  // another item: the focus on its box, never on a button a key on its way could press
  if (had) focusBox(box);
  settle();
}

const kindOf = (it) => (it.kind || "item").charAt(0).toUpperCase() + (it.kind || "item").slice(1);

/**
 * What stands round the words of the item in the box: what it is, in one
 * line, how many more there are, and what its last answer came to. It is
 * written in place: the item, its answers and a press under way on them stay.
 */
function around(it, rest, where, outcome) {
  const box = $("need"), meta = box.querySelector(".meta"), line = box.querySelector(".said");
  box.classList.toggle("urgent", !!it.urgent);
  // as the desk says it: "Urgent · Approval · started by you · in Work"
  const facts = [it.urgent ? "Urgent" : "", kindOf(it), it.by ? "started by " + starter(it.by) : "", where].filter(Boolean);
  meta.textContent = "";
  if (it.urgent) meta.append(el("span", "urg", facts.shift()), facts.length ? " ·\u00a0" : "");
  meta.append(facts.join(" ·\u00a0"));
  bidi.text(meta, "label", [where.slice(3)]);
  // a written answer and the other items are the desk's (both said where words are the only answer)
  const worded = it.text && it.text !== "none" && !ended();
  box.querySelector('[data-k="desk"] span').textContent = worded && rest > 0 && !(it.choices || []).length ? "Answer in words on the desk ·\u00a0" + rest + " more" : rest > 0 ? (rest === 1 ? "1 more on the desk" : rest + " more on the desk") : worded ? "Answer in words on the desk" : "Open the desk";
  if (ended()) return;
  // (after an answer that wasn't taken: none is lit, and the focus is where it was)
  for (const b of box.querySelectorAll(".pressed")) b.classList.remove("pressed");
  refocus = "";
  const text = outcome ? outcome.text : "";
  if (told || line.textContent === text) return;
  line.style.minHeight = "";
  line.textContent = "";
  bidi.text(put(line, text), "label");
  line.classList.toggle("bad", !!text && outcome.bad);
}

function focusBox(box) {
  if (!box.hasAttribute("tabindex")) box.tabIndex = -1;
  focusOn(box);
}

// An answer: the pressed button stays lit and the others go off while it
// is on its way. Taken, the box says so until harness's state has been read
// again, a moment later; then the next item takes its place. A refusal's
// sentence (harness's own) stays in the box: while the item is open, until
// it is answered again; when the item is closed, until it is dismissed.
async function answer(box, it, c, pressed, e) {
  // (a line that came into view without a word is judged in the next frame, for the next press)
  look();
  if (early(e, drawnAt) || answering || hold) return;
  if (e.detail > 1 && !sameWords(pressedOn, it)) return;
  if (S.out || S.lost) return;
  if (unseen && pressed.classList.contains("allows")) return tell(UNSEEN);
  const from = begins(e);
  if (pressed.classList.contains("allows") && (!inSight(pressed) || from.some((b) => b.hid))) {
    pressed.scrollIntoView({ block: "center" });
    settle();
    return tell(UNSIGHTED);
  }
  // (what was off when the press began isn't given at its end)
  if (from.some((b) => b.off)) return;
  answering = true;
  for (const b of begun.values()) b.on = null;
  refocus = box.contains(document.activeElement) ? document.activeElement.dataset.k || "box" : "";
  for (const b of box.querySelectorAll(".choices button")) {
    down(b, true);
    b.classList.toggle("pressed", b === pressed);
  }
  box.setAttribute("aria-busy", "true");
  const line = box.querySelector(".said");
  // (its room stays while it is empty: the answers over it don't move)
  line.style.minHeight = line.offsetHeight + "px";
  line.textContent = "";
  line.className = "said";
  told = "";
  outcomes.delete(it.id);
  unsure = null;
  // a slow answer says it is on its way
  const slow = setTimeout(() => { line.textContent = "Sending…"; }, 300);
  let text = "", bad = true, gone = false, taken = false, unreached = false;
  try {
    const d = await post("answer", { id: it.id, created: it.created, key: c.key, text: null });
    taken = d.took === "taken";
    gone = d.took === "closed" || d.took === "unknown";
    text = taken ? "Answered: " + c.label + (/[.!?…]$/.test(c.label) ? "" : ".") : d.said || (gone ? "It is closed." : "It is still open.");
    bad = !taken;
  } catch (e) {
    // harness answered, with an error: its own sentence, as the desk says it
    text = e instanceof SignedOut ? "Signed out. Open the desk." : e instanceof BrokeOff ? AWAY : e instanceof NoAnswer ? "The answer didn't reach harness." : "Not answered: " + e.message + (/[.!?…]$/.test(e.message) ? "" : ".");
    if (e instanceof SignedOut) S.out = true;
    unreached = e instanceof SignedOut || e instanceof NoAnswer;
    // (only harness's own words say that nothing came of it)
    if (!(e instanceof SignedOut) && !e.own) unsure = it;
  }
  clearTimeout(slow);
  answering = false;
  box.removeAttribute("aria-busy");
  if (taken) {
    // the item is answered: its box stays, its buttons off, while the line is read
    line.textContent = "";
    bidi.text(put(line, text), "label");
    hold = { at: performance.now(), over: false };
    setTimeout(() => { hold.over = true; loadState(); }, 1600);
    fitHeight();
    return;
  }
  // still open: the line stays in its box and the buttons work again;
  // closed: the box stays without them until it is dismissed
  outcomes.set(it.id, { text, bad, unreached, gone, at: performance.now(), item: it, rowH: gone ? rowRoom(box) : 0 });
  // (drawn again also when it is the same sentence as last time)
  shown = null;
  render();
  // (harness's list is read again: the item that is closed leaves it)
  if (gone) soon();
}

// ---- a new reply, for a while ----

function showSaid(m) {
  // (one line of plain text: a reply with marks is shown without them)
  const words = m.words || m.text;
  const text = words.length > 400 ? words.slice(0, 400) + "…" : words;
  $("saidWho").textContent = who();
  $("saidText").textContent = text;
  bidi.name($("saidWho"));
  bidi.text($("saidText"));
  // (its name says what a press does)
  $("saidBtn").setAttribute("aria-label", "Open the desk: " + who() + " said: " + text);
  $("said").hidden = false;
  $("sr").textContent = "";
  setTimeout(() => { $("sr").textContent = who() + " said: " + text; }, 60);
  clearTimeout(S.saidTimer);
  S.saidTimer = setTimeout(endSaid, 20000);
  fitHeight();
}

function endSaid() {
  // (not from under the pointer: the window's head would come down there)
  if (under($("said"))) S.saidTimer = setTimeout(endSaid, 1000);
  else {
    $("said").hidden = true;
    fitHeight();
    // (it was all that kept the window from the new page)
    if (updated()) render();
  }
}

/** The reply gives way to an item it leaves no room for: it is on the desk. */
function dropSaid() {
  if ($("said").hidden || $("need").hidden) return false;
  const had = $("said").contains(document.activeElement);
  clearTimeout(S.saidTimer);
  $("said").hidden = true;
  if (had) focusOn($("face"));
  return true;
}

// ---- the portrait: the chosen avatar's still and eyes-closed photos ----

function iniFiles(text) {
  const out = {};
  let inAvatar = true;
  for (const raw of String(text).split("\n")) {
    const line = raw.trim();
    if (!line || line[0] === "#" || line[0] === ";") continue;
    if (line[0] === "[") { inAvatar = line === "[avatar]"; continue; }
    const eq = line.indexOf("=");
    if (!inAvatar || eq < 0) continue;
    const key = line.slice(0, eq).trim(), val = line.slice(eq + 1).trim();
    if ((key === "still" || key === "closed") && !(key in out) && /^[^./\\:][^/\\:]*$/.test(val)) out[key] = val;
  }
  return out;
}

// (an SVG element has no hidden property: the attribute itself)
const bust = (on) => (on ? $("bust").removeAttribute("hidden") : $("bust").setAttribute("hidden", ""));

async function showAvatar(name) {
  if (S.avatar === name) return;
  S.avatar = name;
  const still = $("still"), closed = $("closed");
  still.hidden = closed.hidden = true;
  bust(true);
  if (!name) return;
  const base = "/desk/avatars/" + encodeURIComponent(name) + "/";
  try {
    const r = await fetch(base + "avatar.ini", { cache: "no-cache" });
    if (!r.ok || S.avatar !== name) return;
    const f = iniFiles(await r.text());
    if (!f.still) return;
    still.src = base + encodeURIComponent(f.still);
    await still.decode();
    if (S.avatar !== name) return;
    still.hidden = false;
    bust(false);
    if (f.closed) {
      closed.src = base + encodeURIComponent(f.closed);
      closed.decode().then(() => { if (S.avatar === name) closed.hidden = false; }, () => {});
    }
  } catch (_) {}
}

// ---- the window's height: the app keeps its lower edge where it is ----

// Where its head would be over the screen's top, the app moves the window
// down instead, and up again later: it says so as it does (px: how far down),
// for the answers go with it, away from the pointer that rests on them (what
// waited for it to leave is drawn: it may send no event of its own).
window.footMoved = (px) => {
  if (point) point.up += px;
  settle();
  movedAt = drawnAt;
  left();
};

// So a reply, over the item, comes and goes without moving its answers on
// the screen. What does move them against that edge (a refusal of two rows
// under them) makes them new: no press for half a second.
let rowWas = { id: null, up: 0, top: 0 };
// The window stays lower than the page asks for (a zoomed web view, a small
// screen): then what is over the answers scrolls in the room there is. Not
// while the window is on its way to its new height.
let low = false;
let lowTimer = 0;
// (where the box, what is over its answers and the texts in it stood: put there again once they scroll)
let place = {};
/** How far down what is over the answers a text begins. */
const startOf = (d) => d.offsetTop - part.offsetTop;
/** Where they stand now. Where the texts scroll with their title (`one`, a low window), how much of each went by is how far it would be scrolled by itself. */
function stands() {
  const at = { box: $("need").scrollTop, scroll: part ? part.scrollTop : 0, one: !!part && part.classList.contains("one") };
  for (const d of part ? texts : []) at[d.dataset.k] = at.one ? Math.max(0, at.scroll - startOf(d)) : d.scrollTop;
  return at;
}
function fitHeight() {
  const box = $("need"), body = document.body;
  // (measured as in a window as high as the page asks for)
  const stood = place.box === undefined ? stands() : place;
  const from = rolls();
  const onAll = !!showAll && document.activeElement === showAll, onText = [part, ...texts].includes(document.activeElement);
  if (part) {
    part.classList.remove("one");
    part.style.minHeight = "";
  }
  body.style.minHeight = box.style.maxHeight = "";
  judge();
  if (!box.hidden && past(part) + (ended() ? 0 : past(box)) > 1 && dropSaid()) judge();
  // (in whole pixels, the odd part of one under the head: its top edge is
  // the window's, the answers stand on the window's foot)
  const head = document.querySelector(".head");
  head.style.marginBottom = "";
  const full = body.getBoundingClientRect().height;
  const h = Math.ceil(full);
  head.style.marginBottom = h - full + "px";
  if (innerHeight > h - 2) {
    clearTimeout(lowTimer);
    lowTimer = 0;
    low = false;
    place = {};
    if (stood.one) for (const d of texts) d.scrollTop = stood[d.dataset.k];
  } else if (low) {
    if (dropSaid()) {
      place = stood;
      jumps++;
      return fitHeight();
    }
    if (!box.hidden) {
      const b = box.getBoundingClientRect(), all = body.getBoundingClientRect();
      const over = b.top - all.top, foot = all.bottom - b.bottom;
      // (its texts keep 76 px, and take the room of the head for it; past that
      // the box scrolls. In less, a line could go by unseen: a turn of the
      // wheel, or an arrow key, is 40 px)
      const keep = Math.min(76, part.offsetHeight);
      const least = b.height - part.offsetHeight + keep + (showAll.hidden ? 27 : 0);
      body.style.minHeight = h + "px";
      part.style.minHeight = keep + "px";
      box.style.maxHeight = Math.max(innerHeight - over - foot, Math.min(least, innerHeight - foot)) + "px";
      judge();
      // (in the little room there is, they scroll with their title, as one: a
      // box in the box takes the wheel first, and its first line would go by
      // under the title, seen by nobody)
      const one = past(part) > 1, on = texts.filter((d) => stood[d.dataset.k] > 0).pop();
      part.classList.toggle("one", one);
      if (!one && stood.one) for (const d of texts) d.scrollTop = stood[d.dataset.k];
      part.scrollTop = one && !stood.one && on ? startOf(on) + stood[on.dataset.k] : stood.scroll;
      box.scrollTop = stood.box;
      place = {};
      judge();
    }
  } else if (!lowTimer) lowTimer = setTimeout(() => { lowTimer = 0; low = true; fitHeight(); }, 300);
  if (onAll && showAll.hidden) focusBox(box);
  // (what had the focus scrolls no more: it goes to what does)
  else if (onText && !document.activeElement.hasAttribute("tabindex")) focusOn(part.hasAttribute("tabindex") ? part : texts.find((d) => d.hasAttribute("tabindex")) || focusBox(box) || box);
  const c = box.querySelector(".choices");
  const up = c ? body.getBoundingClientRect().bottom - c.getBoundingClientRect().top : 0;
  if (c && rowWas.id === shownId && Math.abs(up - rowWas.up) > 1) {
    settle();
    movedAt = drawnAt;
  }
  rowWas = { id: c ? shownId : null, up, top: box.scrollTop };
  if (rolls() !== from) jumps++;
  look();
  if (h === S.lastHeight) return;
  S.lastHeight = h;
  bridge({ height: h });
}

// ---- loading and the long-poll ----

function take(d, asked) {
  S.items = d.items || [];
  S.closed = d.closed || [];
  S.runs = d.runs || [];
  S.live = d.live || null;
  S.offset = d.utc_offset || 0;
  S.clocks = Array.isArray(d.utc_changes) ? d.utc_changes : [];
  S.alerts = d.alerts || 0;
  S.quiet = d.quiet || { now: false };
  S.convs = d.conversations || [];
  S.name = (d.personality && d.personality.name) || "";
  const st = d.settings || {};
  if (st.theme) document.documentElement.dataset.theme = st.theme;
  showAvatar((st.avatars || []).includes(st.avatar) ? st.avatar : "");
  S.out = false;
  S.lost = "";
  S.loaded = true;
  misses = 0;
  // (what was read of an item goes with it, and with its words)
  for (const [id, k] of kept) if (!S.items.some((it) => sameWords(it, k.item))) kept.delete(id);
  for (const [id, o] of outcomes) {
    if (!o.gone && !S.items.some((it) => sameWords(it, o.item))) outcomes.delete(id);
    // harness answers again: a line that only said an answer never reached
    // it has nothing left to say, once there was time to read it
    else if (o.unreached && asked > o.at) {
      o.unreached = false;
      setTimeout(() => { if (outcomes.get(id) === o) { outcomes.delete(id); render(); } }, Math.max(0, o.at + 4000 - performance.now()));
    }
  }
  // the answered item's box has been read, and this was asked for after the
  // answer: whatever is drawn now is new, that item too if harness still has it
  if (hold && hold.over && asked > hold.at) {
    hold = null;
    shown = null;
    shownId = null;
  }
}

// A read of harness's state or its feed failed. One miss may be the
// computer waking or harness starting again: said from the second in a
// row, and at once when nothing has been read yet.
let misses = 0;
function miss(e) {
  S.out = e instanceof SignedOut;
  if (S.out) {
    S.lost = "";
    return;
  }
  misses++;
  const why = (e && e.message) || AWAY;
  if (misses > 1 || !S.loaded) S.lost = /[.!?…]$/.test(why) ? why : why + ".";
}

let readAt = 0;
async function loadState() {
  const asked = performance.now();
  try {
    const d = await api("state");
    // (overtaken by a later read: old news)
    if (asked < readAt) return;
    readAt = asked;
    take(d, asked);
    if (!S.seq) S.seq = d.seq;
  } catch (e) {
    miss(e);
  }
  render();
  // a read that failed is made again, also while the feed waits for news (its
  // answer may be 25 s away); an answered item's box waits for one that succeeds
  clearTimeout(againTimer);
  if (!asking && (misses > 0 || S.out || (hold && hold.over))) againTimer = setTimeout(loadState, S.out ? 15000 : 4000);
}

let stateTimer = 0;
function soon() {
  clearTimeout(stateTimer);
  stateTimer = setTimeout(loadState, 150);
}

function onEvent(ev) {
  if (ev.type === "message") {
    const m = ev.msg;
    // main's replies and every urgent one; an item's message is under Needs you
    if (m.from === "harness" && !m.item && (ev.conv === "main" || m.urgent)) showSaid(m);
  } else if (ev.type === "runs") {
    S.runs = ev.runs || [];
    render();
  } else if (ev.type === "items" || ev.type === "topics" || ev.type === "facts") soon();
}

async function poll() {
  for (;;) {
    try {
      const r = await api("events?after=" + S.seq + "&wait=25");
      // the feed answers: a read of the state that had failed is made again
      if (misses > 0) await loadState();
      if (r.reset) {
        S.seq = r.seq;
        await loadState();
        continue;
      }
      S.seq = r.seq;
      for (const ev of r.events || []) onEvent(ev);
    } catch (e) {
      // harness gone or signed out: the window says so, and asks for the
      // state again in a while, not at once, until it answers
      miss(e);
      render();
      asking = true;
      clearTimeout(againTimer);
      do {
        await new Promise((ok) => setTimeout(ok, S.out ? 15000 : 3000));
        await loadState();
      } while (S.out || misses > 0);
      asking = false;
    }
  }
}

$("face").addEventListener("click", () => bridge({ open: true }));
$("saidBtn").addEventListener("click", () => bridge({ open: true }));
// the app closes it and the desk page writes [desk] float = off
$("close").addEventListener("click", () => bridge({ float: false }));
// the window's size changed: what scrolls and what is cut are judged again
window.addEventListener("resize", () => {
  // (its lines break elsewhere, and the browser moves them)
  jumps++;
  const name = $("name"), line = $("line");
  name.title = name.scrollWidth > name.clientWidth ? bidi.line(name.textContent, "name") : "";
  line.title = !line.hidden && line.scrollHeight > line.clientHeight + 1 ? bidi.line(line.textContent, "label", named()) : "";
  fitHeight();
  sized();
});

// (the box itself scrolls where its answers alone are taller than the window)
$("need").addEventListener("scroll", () => {
  const top = $("need").scrollTop;
  // (the answers went with the owner's scroll: no move to be told of when something arrives later)
  rowWas.up += top - rowWas.top;
  rowWas.top = top;
  ownRoll();
  if (!ended()) fade($("need"));
  look();
});
// (under the keyboard's ring a text's foot isn't faded)
$("need").addEventListener("focusin", look);
// (zoomed or moved with two fingers)
if (window.visualViewport) for (const on of ["resize", "scroll"]) visualViewport.addEventListener(on, () => { ownRoll(); look(); });
document.addEventListener("visibilitychange", look);

// on which item's answers a press began (see answer)
window.addEventListener("click", (e) => { if (e.detail < 2) pressedOn = e.target.closest(".choices") ? shownItem : null; }, true);

// the hand on an answer: what waits for it to leave is drawn when it has
for (const on of ["pointermove", "pointerdown"]) window.addEventListener(on, (e) => {
  // Over the drag area it is nowhere: Windows doesn't tell the page when the
  // pointer leaves the window from there, and no answer ever lies under it.
  const drag = e.target.closest?.(".head") && !e.target.closest("button");
  const z = zoomedTo();
  point = drag ? null : { x: (e.clientX - z.left) * z.by, up: (z.foot - e.clientY) * z.by };
  left();
});
const away = () => { point = null; left(); };
document.documentElement.addEventListener("pointerleave", away);
// (a finger that is lifted is nowhere; a pen that is hovers on)
for (const on of ["pointerup", "pointercancel"]) window.addEventListener(on, (e) => { if (e.pointerType === "touch") setTimeout(away, 0); });
document.addEventListener("focusout", () => setTimeout(left, 0));
window.addEventListener("blur", left);

loadState().then(poll);
