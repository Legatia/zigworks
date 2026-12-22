// The floating window: harness's state in a small window on top of the
// others. It reads the desk's own API (state, the events' long-poll) and
// answers items through it; it draws a photo and text, never the 3D head.
// The app is told: {open: true} (bring the desk window up), {float: false}
// (close this window), {height: N} (the page's height in CSS pixels).

const $ = (id) => document.getElementById(id);
const API = "/desk/api/";
// out: the session is gone (401); lost: harness doesn't answer, or answers
// with an error (the sentence that says which); loaded: its state was read
const S = { seq: 0, items: [], runs: [], alerts: 0, quiet: { now: false }, name: "", avatar: null, saidTimer: 0, lastHeight: 0, out: false, lost: "", loaded: false };

function bridge(msg) {
  try {
    if (window.chrome && window.chrome.webview) return window.chrome.webview.postMessage(msg);
    const wk = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness;
    if (wk) return wk.postMessage(msg);
  } catch (_) {}
}

class SignedOut extends Error {}

async function api(path, opts = {}) {
  let r;
  try {
    r = await fetch(API + path, { credentials: "same-origin", ...opts });
  } catch (_) {
    throw new Error("harness isn't answering.");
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

function lineNow(st) {
  if (S.out) return "Open the desk.";
  if (S.lost) return S.lost + " Trying again…";
  if (st === "urgent") {
    const n = S.items.filter((it) => it.urgent).length;
    return n > 0 ? (n === 1 ? "1 urgent item" : n + " urgent items") : "Urgent alert open";
  }
  if (st === "needs") return S.items.length === 1 ? "1 open item" : S.items.length + " open items";
  if (st === "working") {
    // how many first: the line is cut after two rows, and the count must not be what goes
    const r = S.runs[0];
    const label = r.by === "owner" ? "“" + r.label + "”" : r.label;
    return S.runs.length > 1 ? S.runs.length + " running · " + label : label;
  }
  if (st === "quiet") {
    // the state says "Quiet hours": the line, until when
    const end = (S.quiet.hours || "").split("-")[1];
    return end ? "Until " + end : "";
  }
  return "Nothing needs you";
}

function render() {
  const st = stateNow();
  document.body.dataset.state = st;
  $("name").textContent = S.name || "Harness";
  // a long name is cut short: whole on hover
  $("name").title = S.name || "";
  $("state").textContent = S.out ? "Signed out" : S.lost ? "Not connected" : labels[st];
  // (the line is cut after two rows: whole on hover too)
  const line = lineNow(st);
  $("line").textContent = line;
  $("line").title = line;
  $("line").hidden = !line;
  renderNeed();
  fitHeight();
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
// what the last answer came to, in its item's box: { id, text, bad }
let outcome = null;
// an answer on its way, then a timer while the answered item's box stays
// to be read: nothing takes its place meanwhile
let answering = false;
let hold = 0;
// the press came with the focus in the box: the focus stays in it
let refocus = -1;

function said(text, bad) {
  const p = el("p", "said" + (bad ? " bad" : ""), text);
  p.setAttribute("role", "status");
  return p;
}

function renderNeed() {
  if (answering || hold) return;
  const box = $("need");
  const list = S.items.slice().sort((a, b) => (b.urgent ? 1 : 0) - (a.urgent ? 1 : 0));
  const it = list[0];
  const rest = list.length - 1;
  if (outcome && (!it || it.id !== outcome.id)) outcome = null;
  const now = it ? JSON.stringify([it, rest, outcome]) : "";
  if (now === shown) return;
  const buttons = [...box.querySelectorAll("button")];
  const at = buttons.includes(document.activeElement) ? buttons.indexOf(document.activeElement) : refocus;
  const same = it && shownId === it.id;
  refocus = -1;
  shown = now;
  shownId = it ? it.id : null;
  box.textContent = "";
  box.hidden = !it;
  if (!it) {
    // the last item went while the focus was on it: to the portrait, which opens the desk
    if (at >= 0) $("face").focus();
    return;
  }
  box.className = "need" + (it.urgent ? " urgent" : "");
  box.append(el("div", "title", it.title || ""));
  const body = it.title && (it.body || "").startsWith(it.title + "\n") ? it.body.slice(it.title.length + 1) : it.body;
  if (body && body !== it.title) box.append(el("div", "body", body));
  const row = el("div", "choices");
  (it.choices || []).forEach((c, i) => {
    const b = el("button", i === 0 ? "first" : "", c.label);
    b.type = "button";
    b.addEventListener("click", () => answer(box, it, c));
    row.append(b);
  });
  if (row.childNodes.length) box.append(row);
  if (outcome) box.append(said(outcome.text, outcome.bad));
  // a written answer, the item's whole text and the others are the desk's
  const more = el("button", "more", rest > 0 ? (rest === 1 ? "1 more on the desk" : rest + " more on the desk") : it.text && it.text !== "none" ? "Answer in words on the desk" : "Open the desk");
  more.type = "button";
  more.addEventListener("click", () => bridge({ open: true }));
  box.append(more);
  // the same item drawn again (what its answer came to): the focus where it was, no wait
  if (same) {
    const again = box.querySelectorAll("button")[at];
    if (again) again.focus();
    return;
  }
  // another item: the focus on its box, never on a button a key on its way could press
  if (at >= 0) {
    box.tabIndex = -1;
    box.focus();
  }
  drawnAt = Date.now();
  box.classList.add("settling");
  clearTimeout(settleTimer);
  settleTimer = setTimeout(() => box.classList.remove("settling"), 500);
}

// An answer: the buttons are off while it is on its way. Taken, the box
// says so for a moment before the next item takes its place; a refusal's
// sentence (harness's own) stays in the box: while the item is open, until
// it is answered again; for six seconds when the item is closed.
async function answer(box, it, c) {
  if (fresh() || answering || hold) return;
  answering = true;
  const buttons = [...box.querySelectorAll("button")];
  refocus = buttons.indexOf(document.activeElement);
  for (const b of box.querySelectorAll(".choices button")) b.disabled = true;
  const old = box.querySelector(".said");
  if (old) old.remove();
  outcome = null;
  let text = "", bad = true, gone = false, wait = 6000;
  try {
    const d = await post("answer", { id: it.id, key: c.key, text: null });
    const taken = d.took ? d.took === "taken" : !d.said;
    gone = taken || d.took === "closed" || d.took === "unknown";
    text = taken ? "Answered: " + c.label + (/[.!?…]$/.test(c.label) ? "" : ".") : d.said || "It is still open.";
    bad = !taken;
    if (taken) wait = 1600;
  } catch (e) {
    text = e instanceof SignedOut ? "Signed out. Open the desk." : "The answer didn't reach harness.";
    if (e instanceof SignedOut) S.out = true;
  }
  answering = false;
  if (gone) {
    // the item is closed: its box stays, its buttons off, while the line is read
    box.insertBefore(said(text, bad), box.querySelector(".more"));
    fitHeight();
    // (then drawn again whatever the state says: an item harness still has gets its buttons back)
    hold = setTimeout(() => { hold = 0; shown = ""; loadState(); }, wait);
    return;
  }
  // still open: the line stays in its box, the buttons work again
  outcome = { id: it.id, text, bad };
  renderNeed();
  fitHeight();
}

// ---- a new reply, for a while ----

function showSaid(m) {
  const text = m.text.length > 400 ? m.text.slice(0, 400) + "…" : m.text;
  $("saidWho").textContent = S.name || "Harness";
  $("saidText").textContent = text;
  $("said").hidden = false;
  $("sr").textContent = "";
  setTimeout(() => { $("sr").textContent = (S.name || "Harness") + " said: " + text; }, 60);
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
  S.name = (d.personality && d.personality.name) || "";
  const st = d.settings || {};
  if (st.theme) document.documentElement.dataset.theme = st.theme;
  showAvatar((st.avatars || []).includes(st.avatar) ? st.avatar : "");
  S.out = false;
  S.lost = "";
  S.loaded = true;
  misses = 0;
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

loadState().then(poll);
