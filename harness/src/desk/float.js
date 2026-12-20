// The floating window: harness's state in a small window on top of the
// others. It reads the desk's own API (state, the events' long-poll) and
// answers items through it; it draws a photo and text, never the 3D head.
// The app is told: {open: true} (bring the desk window up), {float: false}
// (close this window), {height: N} (the page's height in CSS pixels).

const $ = (id) => document.getElementById(id);
const API = "/desk/api/";
const S = { seq: 0, items: [], runs: [], alerts: 0, quiet: { now: false }, name: "", avatar: null, saidTimer: 0, lastHeight: 0, out: false };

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
  if (S.items.some((it) => it.urgent) || S.alerts > 0) return "urgent";
  if (S.items.length > 0) return "needs";
  if (S.runs.length > 0) return "working";
  if (S.quiet.now) return "quiet";
  return "resting";
}

const labels = { urgent: "urgent", needs: "needs you", working: "working", quiet: "quiet hours", resting: "resting" };

function lineNow(st) {
  if (S.out) return "Signed out. Open the desk.";
  if (st === "urgent") {
    const n = S.items.filter((it) => it.urgent).length;
    return n > 0 ? (n === 1 ? "1 urgent item" : n + " urgent items") : "Urgent alert open";
  }
  if (st === "needs") return S.items.length === 1 ? "1 open item" : S.items.length + " open items";
  if (st === "working") {
    const r = S.runs[0];
    const more = S.runs.length > 1 ? " (+" + (S.runs.length - 1) + ")" : "";
    return "Working: " + (r.by === "owner" ? "“" + r.label + "”" : r.label) + more;
  }
  if (st === "quiet") return "Quiet hours";
  return "Nothing needs you";
}

function render() {
  const st = stateNow();
  document.body.dataset.state = st;
  $("name").textContent = S.name || "Harness";
  $("state").textContent = labels[st];
  $("line").textContent = lineNow(st);
  renderNeed();
  fitHeight();
}

// a click in the first half second after items were drawn is ignored:
// nothing can put a button under a click already on its way
let drawnAt = 0;
const fresh = () => Date.now() - drawnAt < 500;

function renderNeed() {
  const box = $("need");
  box.textContent = "";
  const list = S.items.slice().sort((a, b) => (b.urgent ? 1 : 0) - (a.urgent ? 1 : 0));
  const it = list[0];
  box.hidden = !it;
  if (!it) return;
  box.className = "need" + (it.urgent ? " urgent" : "");
  box.append(el("div", "title", it.title || ""));
  const body = it.title && (it.body || "").startsWith(it.title + "\n") ? it.body.slice(it.title.length + 1) : it.body;
  if (body && body !== it.title) box.append(el("div", "body", body));
  const row = el("div", "choices");
  (it.choices || []).forEach((c, i) => {
    const b = el("button", i === 0 ? "first" : "", c.label);
    b.type = "button";
    b.addEventListener("click", () => answer(box, it.id, c.key));
    row.append(b);
  });
  if (row.childNodes.length) box.append(row);
  // a written answer, the item's whole text and the others are the desk's
  const rest = list.length - 1;
  const more = el("button", "more", rest > 0 ? (rest === 1 ? "1 more on the desk" : rest + " more on the desk") : it.text && it.text !== "none" ? "Answer in words on the desk" : "Open the desk");
  more.type = "button";
  more.addEventListener("click", () => bridge({ open: true }));
  box.append(more);
  drawnAt = Date.now();
}

async function answer(box, id, key) {
  if (fresh()) return;
  for (const b of box.querySelectorAll("button")) b.disabled = true;
  try {
    const d = await post("answer", { id, key, text: null });
    if (d.said) box.append(el("p", "said", d.said));
  } catch (e) {
    box.append(el("p", "said", e instanceof SignedOut ? "Signed out. Open the desk." : "The answer didn't reach harness."));
  }
  loadState();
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
}

async function loadState() {
  try {
    const d = await api("state");
    take(d);
    if (!S.seq) S.seq = d.seq;
  } catch (e) {
    if (e instanceof SignedOut) S.out = true;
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
      if (r.reset) {
        S.seq = r.seq;
        await loadState();
        continue;
      }
      S.seq = r.seq;
      for (const ev of r.events || []) onEvent(ev);
    } catch (e) {
      if (e instanceof SignedOut) {
        S.out = true;
        render();
      }
      // harness gone or signed out: look again in a while, not at once
      await new Promise((ok) => setTimeout(ok, e instanceof SignedOut ? 15000 : 3000));
      if (S.out) await loadState();
    }
  }
}

$("face").addEventListener("click", () => bridge({ open: true }));
$("saidBtn").addEventListener("click", () => bridge({ open: true }));
$("close").addEventListener("click", async () => {
  try {
    await post("settings", { float: false });
  } catch (_) {}
  bridge({ float: false });
});
window.matchMedia("(prefers-color-scheme: light)").addEventListener("change", render);

loadState().then(poll);
