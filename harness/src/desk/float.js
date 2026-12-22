// The floating window: harness's state in a small window on top of the
// others. It reads the desk's own API (state, the events' long-poll) and
// answers items through it; it draws a photo and text, never the 3D head.
// The app is told: {open: true} (bring the desk window up), {float: false}
// (close this window), {height: N} (the page's height in CSS pixels).

const $ = (id) => document.getElementById(id);
const API = "/desk/api/";
// out: the session is gone (401); lost: harness doesn't answer, or answers
// with an error (the sentence that says which); loaded: its state was read
const S = { seq: 0, items: [], runs: [], alerts: 0, quiet: { now: false }, convs: [], name: "", avatar: null, saidTimer: 0, lastHeight: 0, out: false, lost: "", loaded: false };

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

// the speaker when no personality has a name: the product's
const who = () => S.name || "Gweyn Harness";

// ---- the state, from harness's facts (as the desk's card says it) ----

function stateNow() {
  if (S.out || S.lost) return "lost";
  if (S.items.some((it) => it.urgent) || S.alerts > 0) return "urgent";
  if (S.items.length > 0) return "needs";
  if (S.runs.length > 0) return "working";
  if (S.quiet.now) return "quiet";
  return "resting";
}

// (the desk's own words for each)
const labels = { urgent: "Urgent", needs: "Needs you", working: "Working", quiet: "Quiet hours", resting: "Resting" };

// A sentence ends with a full stop; a count or a label does not.
function lineNow(st) {
  if (S.out) return "Open the desk.";
  if (S.lost) return S.lost + " Trying again…";
  if (st === "urgent") {
    const n = S.items.filter((it) => it.urgent).length;
    if (n > 0) return n === 1 ? "1 urgent item" : n + " urgent items";
    return S.alerts === 1 ? "Urgent alert open" : S.alerts + " urgent alerts open";
  }
  if (st === "needs") return S.items.length === 1 ? "1 open item" : S.items.length + " open items";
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
function render() {
  const st = stateNow();
  document.body.dataset.state = st;
  const name = $("name");
  name.textContent = who();
  // a long name is cut short: whole on hover (and only then: no tooltip repeats what is on screen)
  name.title = name.scrollWidth > name.clientWidth ? who() : "";
  $("state").textContent = S.out ? "Signed out" : S.lost ? "Not connected" : labels[st];
  const text = lineNow(st);
  const line = $("line");
  line.textContent = text;
  line.hidden = !text;
  // (harness isn't answering: in the error's colour, and whole)
  line.classList.toggle("bad", !S.out && !!S.lost);
  // (a run's label is cut after two rows: whole on hover then)
  line.title = text && line.scrollHeight > line.clientHeight + 1 ? text : "";
  renderNeed();
  // harness isn't answering: a press could only fail, so the choices are off
  if (!answering && !hold) for (const b of $("need").querySelectorAll(".choices button")) down(b, S.out || !!S.lost);
  fitHeight();
}

/** A choice off or on, by aria-disabled: the focus stays on it. */
function down(b, off) {
  if (off) b.setAttribute("aria-disabled", "true");
  else b.removeAttribute("aria-disabled");
}

// A press in the first half second after an item took the box is ignored
// (nothing can put a button under a press already on its way), and the
// buttons are dimmed meanwhile, so the wait shows.
let drawnAt = 0;
let settleTimer = 0;
const fresh = () => Date.now() - drawnAt < 500;

// What the box shows now (the item, how many more, what its last answer
// came to): drawn again only when that changes, so the focus stays.
let shown = "";
let shownId = null;
// What the last answer came to, in its item's box: { id, text, bad }, and
// `unreached` when it only says the answer never got to harness. `gone`:
// the item is closed (answered elsewhere, or no longer there); its box
// stays, with `item`'s words and without its answers, until "Dismiss".
let outcome = null;
// an answer on its way, then a timer while the answered item's box stays
// to be read: nothing takes its place meanwhile
let answering = false;
let hold = 0;
// the press came with the focus in the box: the focus stays in it
let refocus = "";

function said(text, bad) {
  const p = el("p", "said" + (bad ? " bad" : ""), text);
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
function scroller(k, cls, text) {
  const d = el("div", cls, text);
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
// where it is drawn: after a drawing, and when the window's size changes
// (a zoom, a font). A text that scrolls gets "Show all", which opens the
// desk: there is the room for the whole of it. A box taller than the
// window can be scrolls in itself.
let texts = [];
let showAll = null;
function judge() {
  let cut = false;
  for (const d of texts) if (fade(d)) cut = true;
  if (showAll) showAll.hidden = !cut;
  if (!$("need").hidden) fade($("need"));
}

function renderNeed() {
  if (answering || hold) return;
  const box = $("need");
  const list = S.items.slice().sort((a, b) => (b.urgent ? 1 : 0) - (a.urgent ? 1 : 0));
  // a refusal on an item that is closed keeps the box until it is dismissed; the rest wait behind it
  const closed = outcome && outcome.gone;
  const it = closed ? outcome.item : list[0];
  const rest = closed ? list.filter((x) => x.id !== it.id).length : list.length - 1;
  if (outcome && (!it || it.id !== outcome.id)) outcome = null;
  const conv = it && S.convs.find((c) => c.name === it.conversation);
  const where = it && it.conversation && it.conversation !== "main" ? "in " + (conv ? conv.title : it.conversation) : "";
  const now = it ? JSON.stringify([it, rest, outcome, where]) : "";
  if (now === shown) return;
  let had = box.contains(document.activeElement) ? document.activeElement.dataset.k || "box" : refocus;
  // (the answers of an item that is closed are put away: the focus goes to its "Dismiss")
  if (closed && /^c\d/.test(had)) had = "away";
  const same = it && shownId === it.id;
  // (the same item drawn again: its texts stay scrolled where they were)
  const tops = {};
  if (same) for (const d of box.querySelectorAll(".body, .draft")) tops[d.dataset.k] = d.scrollTop;
  // (what took the choices' place keeps their height, so nothing under it moves)
  if (closed && !outcome.rowH) outcome.rowH = (box.querySelector(".choices") || {}).offsetHeight || 0;
  refocus = "";
  shown = now;
  shownId = it ? it.id : null;
  box.textContent = "";
  box.hidden = !it;
  if (!it) {
    // the last item went while the focus was on it: to the portrait, which opens the desk
    if (had) $("face").focus();
    return;
  }
  box.className = "need" + (it.urgent ? " urgent" : "") + (closed ? " gone" : "");
  // the title whole; then its text and the draft an answer would send, each whole within reach
  box.append(el("div", "title", it.title || ""));
  const body = it.title && (it.body || "").startsWith(it.title + "\n") ? it.body.slice(it.title.length + 1) : it.body;
  texts = [];
  if (body && body !== it.title) texts.push(scroller("body", "body", body));
  if (it.draft) texts.push(scroller("draft", "draft", it.draft));
  box.append(...texts);
  showAll = texts.length ? link("all", "all", "Show all", () => bridge({ open: true })) : null;
  if (showAll) box.append(showAll);
  // what the desk says of it: "Urgent" in words, and the conversation it is in
  if (it.urgent || where) {
    const meta = el("div", "meta");
    if (it.urgent) meta.append(el("span", "urg", "Urgent"));
    if (it.urgent && where) meta.append(" ·\u00a0");
    if (where) meta.append(where);
    box.append(meta);
  }
  if (closed) {
    // the item is closed: where its choices were, what harness said; on
    // the line under them, the way to put it away
    const drawn = Date.now();
    const gone = el("div", "ended");
    if (outcome.rowH) gone.style.minHeight = outcome.rowH + "px";
    gone.append(said(outcome.text, true));
    box.append(gone, link("away", "away", "Dismiss", () => {
      // (no press in its first half second: a key held down on the answer must not put the line away unread)
      if (Date.now() - drawn < 500) return;
      outcome = null;
      refocus = "box";
      renderNeed();
      fitHeight();
    }));
  } else {
    const row = el("div", "choices");
    (it.choices || []).forEach((c, i) => {
      const b = el("button", i === 0 ? "first" : "", c.label);
      b.type = "button";
      b.dataset.k = "c" + i;
      b.addEventListener("click", () => answer(box, it, c, b));
      row.append(b);
    });
    if (row.childNodes.length) box.append(row);
    // what an answer came to: the line is always there, so its words move nothing
    box.append(said(outcome ? outcome.text : "", outcome && outcome.bad));
  }
  // a written answer and the other items are the desk's
  box.append(link("desk", "", rest > 0 ? (rest === 1 ? "1 more on the desk" : rest + " more on the desk") : it.text && it.text !== "none" && !closed ? "Answer in words on the desk" : "Open the desk", () => bridge({ open: true })));
  for (const d of texts) if (tops[d.dataset.k]) d.scrollTop = tops[d.dataset.k];
  box.removeAttribute("tabindex");
  judge();
  // the same item drawn again (what its answer came to): the focus where it was, no wait
  if (same) {
    const again = had === "box" ? box : had ? box.querySelector('[data-k="' + had + '"]') : null;
    if (again && again.hidden) return focusBox(box);
    if (again) {
      if (again === box) return focusBox(box);
      again.focus();
    } else if (had) focusBox(box);
    return;
  }
  // another item: the focus on its box, never on a button a key on its way could press
  if (had) focusBox(box);
  drawnAt = Date.now();
  box.classList.add("settling");
  clearTimeout(settleTimer);
  settleTimer = setTimeout(() => box.classList.remove("settling"), 500);
}

function focusBox(box) {
  if (!box.hasAttribute("tabindex")) box.tabIndex = -1;
  box.focus();
}

// An answer: the pressed button stays lit and the others go off while it
// is on its way. Taken, the box says so for a moment before the next item
// takes its place; a refusal's sentence (harness's own) stays in the box:
// while the item is open, until it is answered again; when the item is
// closed, until it is dismissed.
async function answer(box, it, c, pressed) {
  if (fresh() || answering || hold) return;
  if (S.out || S.lost || (outcome && outcome.gone)) return;
  answering = true;
  refocus = box.contains(document.activeElement) ? document.activeElement.dataset.k || "box" : "";
  for (const b of box.querySelectorAll(".choices button")) {
    down(b, true);
    b.classList.toggle("pressed", b === pressed);
  }
  box.setAttribute("aria-busy", "true");
  const line = box.querySelector(".said");
  line.textContent = "";
  line.className = "said";
  outcome = null;
  // a slow answer says it is on its way
  const slow = setTimeout(() => { line.textContent = "Sending…"; }, 300);
  let text = "", bad = true, gone = false, taken = false, unreached = false;
  try {
    const d = await post("answer", { id: it.id, key: c.key, text: null });
    taken = d.took ? d.took === "taken" : !d.said;
    gone = d.took === "closed" || d.took === "unknown";
    text = taken ? "Answered: " + c.label + (/[.!?…]$/.test(c.label) ? "" : ".") : d.said || "It is still open.";
    bad = !taken;
  } catch (e) {
    // harness answered, with an error: its own sentence, as the desk says it
    text = e instanceof SignedOut ? "Signed out. Open the desk." : e instanceof NoAnswer ? "The answer didn't reach harness." : "Not answered: " + e.message + (/[.!?…]$/.test(e.message) ? "" : ".");
    if (e instanceof SignedOut) S.out = true;
    unreached = true;
  }
  clearTimeout(slow);
  answering = false;
  box.removeAttribute("aria-busy");
  if (taken) {
    // the item is answered: its box stays, its buttons off, while the line is read
    line.textContent = text;
    // (then drawn again whatever the state says: an item harness still has gets its buttons back)
    hold = setTimeout(() => { hold = 0; shown = ""; loadState(); }, 1600);
    return;
  }
  // still open: the line stays in its box and the buttons work again;
  // closed: the box stays without them until it is dismissed
  outcome = { id: it.id, text, bad, unreached, gone, item: gone ? it : null };
  renderNeed();
  fitHeight();
  // (harness's list is read again: the item that is closed leaves it)
  if (gone) soon();
}

// ---- a new reply, for a while ----

function showSaid(m) {
  const text = m.text.length > 400 ? m.text.slice(0, 400) + "…" : m.text;
  $("saidWho").textContent = who();
  $("saidText").textContent = text;
  // (its name says what a press does)
  $("saidBtn").setAttribute("aria-label", "Open the desk: " + who() + " said: " + text);
  $("said").hidden = false;
  $("sr").textContent = "";
  setTimeout(() => { $("sr").textContent = who() + " said: " + text; }, 60);
  clearTimeout(S.saidTimer);
  S.saidTimer = setTimeout(() => { $("said").hidden = true; fitHeight(); }, 20000);
  fitHeight();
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

function fitHeight() {
  const h = Math.ceil(document.body.getBoundingClientRect().height);
  if (h === S.lastHeight) return;
  S.lastHeight = h;
  bridge({ height: h });
}

// ---- loading and the long-poll ----

function take(d) {
  S.items = d.items || [];
  S.runs = d.runs || [];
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
  // harness answers again: a line that only said an answer never reached it has nothing left to say
  if (outcome && outcome.unreached) outcome = null;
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

async function loadState() {
  try {
    const d = await api("state");
    take(d);
    if (!S.seq) S.seq = d.seq;
  } catch (e) {
    miss(e);
  }
  render();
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
  judge();
  const name = $("name"), line = $("line");
  name.title = name.scrollWidth > name.clientWidth ? name.textContent : "";
  line.title = !line.hidden && line.scrollHeight > line.clientHeight + 1 ? line.textContent : "";
  fitHeight();
});

loadState().then(poll);
