// The floating window: harness's state in a small window on top of the
// others. It reads the desk's own API (state, the events' long-poll) and
// answers items through it; it draws a photo and text, never the 3D head.
// The app is told: {open: true} (bring the desk window up), {float: false}
// (close this window), {height: N} (the page's height in CSS pixels).

const $ = (id) => document.getElementById(id);
const API = "/desk/api/";
// out: the session is gone (401); lost: harness doesn't answer, or answers
// with an error (the sentence that says which); loaded: its state was read
const S = { seq: 0, items: [], runs: [], live: null, offset: 0, alerts: 0, quiet: { now: false }, convs: [], name: "", avatar: null, saidTimer: 0, lastHeight: 0, out: false, lost: "", loaded: false };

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

async function api(path, opts = {}) {
  let r;
  try {
    r = await fetch(API + path, { credentials: "same-origin", ...opts });
  } catch (_) {
    throw new NoAnswer("harness isn't answering.");
  }
  if (r.status === 401) throw new SignedOut("signed out");
  const body = (r.headers.get("content-type") || "").startsWith("application/json") ? await r.json() : await r.text();
  if (!r.ok) throw new Error(body && body.error ? body.error : "It didn't work (" + r.status + ").");
  return body;
}

const post = (path, data) => api(path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(data) });

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text != null) e.textContent = text;
  return e;
}

/** `s` written into `e`: a code harness writes for a character that hides or reorders text (`\u{202E}`, `\x{FF}`) stands in a box of its own, as in Files. Text and spans only, never HTML; read as a whole, the same letters. */
function put(e, s) {
  // (split by a group: every second part is a code)
  String(s).split(/(\\[ux]\{[0-9A-Fa-f]+\})/).forEach((t, i) => { if (t) e.append(i % 2 ? el("span", "spelled", t) : t); });
  return e;
}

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

/** A time of harness's clock, as the desk writes it. */
function clock(at) {
  const d = new Date((at + S.offset * 60) * 1000);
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
    const label = r.by === "owner" ? "“" + r.label + "”" : r.label;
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
  // (the box first: the line says what waits behind it)
  renderNeed();
  const st = stateNow();
  document.body.dataset.state = st;
  const name = $("name");
  name.textContent = who();
  // a long name is cut short: whole on hover (and only then: no tooltip repeats what is on screen)
  name.title = name.scrollWidth > name.clientWidth ? who() : "";
  $("state").textContent = S.out ? "Signed out" : S.lost ? "Not connected" : labels[st];
  const text = lineNow(st);
  const line = $("line");
  sayLine(line, text, st === "live");
  line.hidden = !text;
  line.classList.toggle("urg", st === "urgent" && behind());
  // (harness isn't answering: in the error's colour, and whole)
  line.classList.toggle("bad", !S.out && !!S.lost);
  // (a run's label is cut after two rows: whole on hover then)
  line.title = text && line.scrollHeight > line.clientHeight + 1 ? text : "";
  // (the session's end: the line goes by itself)
  clearTimeout(liveTimer);
  if (st === "live") liveTimer = setTimeout(render, liveLeft() + 50);
  // harness isn't answering: a press could only fail, so the choices are off
  if (!answering && !hold) for (const b of $("need").querySelectorAll(".choices button")) down(b, S.out || !!S.lost);
  // (on again, they are as good as new)
  const off = S.out || !!S.lost;
  if (offBefore && !off) settle();
  offBefore = off;
  fitHeight();
}

/** The line's words. A live session's are pressed to open the desk, where it is stopped. */
function sayLine(line, text, live) {
  const b = line.querySelector("button");
  if (live && b) {
    if (b.textContent !== text) b.firstChild.textContent = text;
    return;
  }
  const had = !!b && b === document.activeElement;
  line.textContent = live ? "" : text;
  line.classList.toggle("live", live);
  if (live) line.append(link("live", "", text, () => bridge({ open: true })));
  if (had) $("face").focus();
}

/** A choice off or on, by aria-disabled: the focus stays on it. */
function down(b, off) {
  if (off) b.setAttribute("aria-disabled", "true");
  else b.removeAttribute("aria-disabled");
}

// A press in the first half second after an item took the box, or after its
// answers moved or came on again, is ignored (nothing can put a button under
// a press already on its way), and the buttons are dimmed meanwhile, so the
// wait shows.
let drawnAt = 0;
let settleTimer = 0;
const fresh = () => Date.now() - drawnAt < 500;
function settle() {
  drawnAt = Date.now();
  $("need").classList.add("settling");
  clearTimeout(settleTimer);
  settleTimer = setTimeout(() => $("need").classList.remove("settling"), 500);
}

// What the box shows now (the item, how many more, what its last answer
// came to): drawn again only when that changes, so the focus stays ("" is
// no item, null is: draw it whatever it is).
let shown = "";
let shownId = null;
let shownItem = null;
let shownUrgent = false;
/** The same item: a number may come again after harness started again, for something else. */
const sameItem = (a, b) => !!a && !!b && a.id === b.id && a.created === b.created;
// What the last answers came to, by item, each said in its item's box until
// the next try: { text, bad, at }. `unreached`: it only says the answer
// never got to harness. `gone`: the item is closed (answered elsewhere, or
// no longer there); its box stays, with `item`'s words and without its
// answers (they were `rowH` tall), until "Dismiss", or, where only the
// pointer held it (`hover`), until that has left the box.
const outcomes = new Map();
// The item whose last answer got no reply: it may have got there all the same.
let unsure = null;
// An answer on its way; then, taken at `at`, the answered item's box stays
// to be read, and until harness's state, asked for after it, has come: is
// the item in it still, its answers are new ones. Nothing takes its place
// meanwhile.
let answering = false;
let hold = null;
let holdTimer = 0;
/** Urgent items wait behind the one the box shows. */
const behind = () => shownId !== null && !shownUrgent && urgents() > 0;
// the press came with the focus in the box: the focus stays in it
let refocus = "";

function said(text, bad) {
  const p = put(el("p", "said" + (bad ? " bad" : "")), text);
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

/** A text of the item that scrolls in itself past eight lines: its foot fades while more is below, and the keyboard can scroll it. */
function scroller(k, cls, text = "") {
  const d = put(el("div", cls), text);
  d.dataset.k = k;
  d.addEventListener("scroll", () => fade(d));
  return d;
}

function fade(d) {
  const over = d.scrollHeight - d.clientHeight > 1;
  d.classList.toggle("more", over && d.scrollHeight - d.scrollTop - d.clientHeight > 1);
  if (over) d.tabIndex = 0;
  else if (d.id !== "need") d.removeAttribute("tabindex");
  // (the box may hold the focus: it stays focusable, and leaves the Tab order)
  else if (d.tabIndex === 0) d.tabIndex = -1;
  return over;
}

// The box's texts and its "Show all", as last drawn. What scrolls is judged
// where it is drawn: after a drawing, and when a size changes (the window's,
// a zoom, a font). A text that scrolls gets "Show all", which opens the
// desk: there is the room for the whole of it. In a box taller than the
// window can be, what is over the answers scrolls (`part`), and the box
// itself where the answers alone are too tall.
let texts = [];
let part = null;
let showAll = null;
function judge() {
  let cut = false;
  for (const d of texts) if (fade(d)) cut = true;
  if (showAll) showAll.hidden = !cut;
  if ($("need").hidden) return;
  if (part) fade(part);
  if (!$("need").classList.contains("gone")) fade($("need"));
}

// Where the pointer is: from the window's left and from its foot, the edge
// the app holds still on the screen while the window grows.
let point = null;
const under = (box) => {
  const at = point && document.elementFromPoint(point.x, innerHeight - point.up);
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
  const o = shownId !== null && outcomes.get(shownId);
  if (o && o.hover && !focusIn() && !under($("need"))) putAway(shownId);
  else if (waits && !handOn()) render();
};

/** The room of the answers in `box`, and of what the line under them takes over its one row: a closed item's words stand there, and nothing moves. */
function rowRoom(box) {
  const row = box.querySelector(".choices");
  return row ? row.getBoundingClientRect().height + box.querySelector(".said").offsetHeight - 18 : 0;
}

/**
 * The item in the box is no longer in harness's list (answered elsewhere, or
 * expired) and the hand is on it, the focus in its box or the pointer on its
 * answers: the box stays without them, and says why. Else another item's
 * answers would come under the hand without a word.
 */
function keepBox() {
  if (shownId === null || S.items.some((it) => sameItem(it, shownItem))) return;
  const o = outcomes.get(shownId);
  const focus = focusIn();
  if ((o && o.gone) || (!focus && !handOn())) return;
  const text = sameItem(unsure, shownItem) ? "It is closed." : Date.now() >= Date.parse(shownItem.expires) ? "Expired." : "Answered elsewhere.";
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
  return colon < 0 ? by : "the " + by.slice(0, colon) + " “" + by.slice(colon + 1) + "”";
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
  const outcome = closed || (it && outcomes.get(it.id));
  const conv = it && S.convs.find((c) => c.name === it.conversation);
  const where = it && it.conversation && it.conversation !== "main" ? "in " + (conv ? conv.title : it.conversation) : "";
  const now = it ? JSON.stringify([it, rest, outcome && [outcome.text, outcome.bad, !!closed], where]) : "";
  if (now === shown) return;
  let had = box.contains(document.activeElement) ? document.activeElement.dataset.k || "box" : document.activeElement === document.body ? refocus : "";
  // (the answers of an item that is closed are put away: the focus goes to its "Dismiss")
  if (closed && /^c\d/.test(had)) had = "away";
  const same = it && shownId === it.id && sameItem(it, shownItem);
  // (the same item drawn again: its texts stay scrolled where they were)
  const tops = {};
  if (same) for (const d of box.querySelectorAll(".scroll, .body, .draft")) tops[d.dataset.k] = d.scrollTop;
  refocus = "";
  shown = now;
  shownId = it ? it.id : null;
  shownItem = it || null;
  shownUrgent = !!it && !!it.urgent;
  box.textContent = "";
  box.hidden = !it;
  if (!it) {
    // the last item went while the focus was on it: to the portrait, which opens the desk
    if (had) $("face").focus();
    return;
  }
  box.className = "need" + (it.urgent ? " urgent" : "") + (closed ? " gone" : "") + (fresh() ? " settling" : "");
  // the title whole; then its text and the draft an answer would send, each whole within reach
  part = scroller("scroll", "scroll");
  box.append(part);
  // (one with no title is titled by its kind, as in the bar)
  const kind = (it.kind || "item").charAt(0).toUpperCase() + (it.kind || "item").slice(1);
  part.append(put(el("div", "title"), it.title || kind));
  // (a text that begins with the title's own line says it once, and begins with its next words)
  const body = it.title && (it.body || "").startsWith(it.title + "\n") ? it.body.slice(it.title.length + 1).replace(/^\n+/, "") : it.body;
  texts = [];
  if (body && body !== it.title) texts.push(scroller("body", "body", body));
  if (it.draft) texts.push(scroller("draft", "draft", it.draft));
  part.append(...texts);
  showAll = texts.length ? link("all", "all", "Show all", () => bridge({ open: true })) : null;
  if (showAll) part.append(showAll);
  // what it is, in one line, as the desk says it: "Urgent · Approval · started by you · in Work"
  const facts = [it.urgent ? "Urgent" : "", kind, it.by ? "started by " + starter(it.by) : "", where].filter(Boolean);
  const meta = el("div", "meta");
  if (it.urgent) meta.append(el("span", "urg", facts.shift()), facts.length ? " ·\u00a0" : "");
  meta.append(facts.join(" ·\u00a0"));
  part.append(meta);
  if (closed) {
    // the item is closed: where its choices were, what harness said; on
    // the line under them, the way to put it away
    const drawn = Date.now();
    const gone = el("div", "ended");
    if (closed.rowH) gone.style.minHeight = closed.rowH + "px";
    gone.append(said(outcome.text, outcome.bad));
    box.append(gone, link("away", "away", "Dismiss", () => {
      // (no press in its first half second: a key held down on the answer must not put the line away unread)
      if (Date.now() - drawn < 500) return;
      refocus = "box";
      putAway(it.id);
    }));
  } else {
    const row = el("div", "choices");
    (it.choices || []).forEach((c, i) => {
      const b = put(el("button", i === 0 ? "first" : ""), c.label);
      b.type = "button";
      b.dataset.k = "c" + i;
      b.addEventListener("click", () => answer(box, it, c, b));
      row.append(b);
    });
    if (row.childNodes.length) box.append(row);
    // what an answer came to: the line is always there, so its words move nothing
    box.append(said(outcome ? outcome.text : "", outcome && outcome.bad));
  }
  // a written answer and the other items are the desk's (both said where words are the only answer)
  const worded = it.text && it.text !== "none" && !closed;
  box.append(link("desk", "", worded && rest > 0 && !(it.choices || []).length ? "Answer in words on the desk ·\u00a0" + rest + " more" : rest > 0 ? (rest === 1 ? "1 more on the desk" : rest + " more on the desk") : worded ? "Answer in words on the desk" : "Open the desk", () => bridge({ open: true })));
  for (const d of texts) if (tops[d.dataset.k]) d.scrollTop = tops[d.dataset.k];
  box.removeAttribute("tabindex");
  judge();
  // the same item drawn again (what its answer came to): the focus where it was, no wait
  if (same) {
    const again = had && had !== "box" ? box.querySelector('[data-k="' + had + '"]') : null;
    if (again && !again.hidden) again.focus();
    if (had && document.activeElement !== again) focusBox(box);
    return;
  }
  // another item: the focus on its box, never on a button a key on its way could press
  if (had) focusBox(box);
  settle();
}

function focusBox(box) {
  if (!box.hasAttribute("tabindex")) box.tabIndex = -1;
  box.focus();
}

// An answer: the pressed button stays lit and the others go off while it
// is on its way. Taken, the box says so until harness's state has been read
// again, a moment later; then the next item takes its place. A refusal's
// sentence (harness's own) stays in the box: while the item is open, until
// it is answered again; when the item is closed, until it is dismissed.
async function answer(box, it, c, pressed) {
  if (fresh() || answering || hold) return;
  if (S.out || S.lost) return;
  answering = true;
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
  outcomes.delete(it.id);
  unsure = null;
  // a slow answer says it is on its way
  const slow = setTimeout(() => { line.textContent = "Sending…"; }, 300);
  let text = "", bad = true, gone = false, taken = false, unreached = false;
  try {
    const d = await post("answer", { id: it.id, created: it.created, key: c.key, text: null });
    taken = d.took ? d.took === "taken" : !d.said;
    gone = d.took === "closed" || d.took === "unknown";
    text = taken ? "Answered: " + c.label + (/[.!?…]$/.test(c.label) ? "" : ".") : d.said || (gone ? "It is closed." : "It is still open.");
    bad = !taken;
  } catch (e) {
    // harness answered, with an error: its own sentence, as the desk says it
    text = e instanceof SignedOut ? "Signed out. Open the desk." : e instanceof NoAnswer ? "The answer didn't reach harness." : "Not answered: " + e.message + (/[.!?…]$/.test(e.message) ? "" : ".");
    if (e instanceof SignedOut) S.out = true;
    unreached = e instanceof SignedOut || e instanceof NoAnswer;
    if (e instanceof NoAnswer) unsure = it;
  }
  clearTimeout(slow);
  answering = false;
  box.removeAttribute("aria-busy");
  if (taken) {
    // the item is answered: its box stays, its buttons off, while the line is read
    line.textContent = "";
    put(line, text);
    hold = { at: performance.now(), over: false };
    setTimeout(() => { hold.over = true; loadState(); }, 1600);
    fitHeight();
    return;
  }
  // still open: the line stays in its box and the buttons work again;
  // closed: the box stays without them until it is dismissed
  outcomes.set(it.id, { text, bad, unreached, gone, at: performance.now(), item: it, rowH: gone ? rowRoom(box) : 0 });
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
  }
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

// So a reply, over the item, comes and goes without moving its answers on
// the screen. What does move them against that edge (a refusal of two rows
// under them) makes them new: no press for half a second.
let rowWas = { id: null, up: 0 };
function fitHeight() {
  judge();
  const c = $("need").querySelector(".choices");
  const up = c ? document.body.getBoundingClientRect().bottom - c.getBoundingClientRect().top : 0;
  if (c && rowWas.id === shownId && Math.abs(up - rowWas.up) > 1) settle();
  rowWas = { id: c ? shownId : null, up };
  // (in whole pixels, the odd part of one under the head: its top edge is
  // the window's, the answers stand on the window's foot)
  const head = document.querySelector(".head");
  head.style.marginBottom = "";
  const full = document.body.getBoundingClientRect().height;
  const h = Math.ceil(full);
  head.style.marginBottom = h - full + "px";
  if (h === S.lastHeight) return;
  S.lastHeight = h;
  bridge({ height: h });
}

// ---- loading and the long-poll ----

function take(d, asked) {
  S.items = d.items || [];
  S.runs = d.runs || [];
  S.live = d.live || null;
  S.offset = d.utc_offset || 0;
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
  for (const [id, o] of outcomes) {
    if (!o.gone && !S.items.some((it) => it.id === id)) outcomes.delete(id);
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
  const why = (e && e.message) || "harness isn't answering.";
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
  // (an answered item's box waits for a read that succeeds)
  clearTimeout(holdTimer);
  if (hold && hold.over) holdTimer = setTimeout(loadState, S.out ? 15000 : 4000);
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
      do {
        await new Promise((ok) => setTimeout(ok, S.out ? 15000 : 3000));
        await loadState();
      } while (S.out || misses > 0);
    }
  }
}

$("face").addEventListener("click", () => bridge({ open: true }));
$("saidBtn").addEventListener("click", () => bridge({ open: true }));
// the app closes it and the desk page writes [desk] float = off
$("close").addEventListener("click", () => bridge({ float: false }));
// the window's size changed: what scrolls and what is cut are judged again
window.addEventListener("resize", () => {
  const name = $("name"), line = $("line");
  name.title = name.scrollWidth > name.clientWidth ? name.textContent : "";
  line.title = !line.hidden && line.scrollHeight > line.clientHeight + 1 ? line.textContent : "";
  fitHeight();
});

// the hand on an answer: what waits for it to leave is drawn when it has
for (const on of ["pointermove", "pointerdown"]) window.addEventListener(on, (e) => {
  // Over the drag area it is nowhere: Windows doesn't tell the page when the
  // pointer leaves the window from there, and no answer ever lies under it.
  const drag = e.target.closest?.(".head") && !e.target.closest("button");
  point = drag ? null : { x: e.clientX, up: innerHeight - e.clientY };
  left();
});
const away = () => { point = null; left(); };
document.documentElement.addEventListener("pointerleave", away);
// (a finger that is lifted is nowhere; a pen that is hovers on)
for (const on of ["pointerup", "pointercancel"]) window.addEventListener(on, (e) => { if (e.pointerType === "touch") setTimeout(away, 0); });
document.addEventListener("focusout", () => setTimeout(left, 0));
window.addEventListener("blur", left);

loadState().then(poll);
