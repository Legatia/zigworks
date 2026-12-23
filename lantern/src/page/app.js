"use strict";
// The page a phone opens. It asks the node for news with one long question
// after another, keeps what it couldn't send, and sets up calls straight
// between the two phones: the node only carries the first steps.

const $ = (id) => document.getElementById(id);
// (what the browser doesn't keep is known as long as the page is open)
const unkept = new Map();
const keep = {
  get(k) { if (unkept.has(k)) return unkept.get(k); try { return localStorage.getItem("lantern." + k); } catch (_) { return null; } },
  set(k, v) {
    unkept.delete(k);
    try { if (v == null) localStorage.removeItem("lantern." + k); else localStorage.setItem("lantern." + k, v); } catch (_) { unkept.set(k, v); }
  },
  names(from) { try { return Object.keys(localStorage).filter((k) => k.startsWith("lantern." + from)).map((k) => k.slice(8)); } catch (_) { return []; } },
};
const json = (k) => { try { return JSON.parse(keep.get(k)); } catch (_) { return null; } };
let lang = keep.get("lang") || ((navigator.language || "").toLowerCase().startsWith("pl") ? "pl" : "en");
const W = (k, ...a) => { const w = WORDS[lang][k]; return typeof w === "function" ? w(...a) : w; };

const S = {
  token: keep.get("token") || "", node: "", me: 0, epoch: 0, seq: 0,
  people: new Map(), texts: new Map(), asked: { at: 0, by: 0 }, skew: 0,
  with: null, // the open talk: 0 everyone, else a person; null: the list
  read: JSON.parse(keep.get("read") || "{}"), out: [],
  lost: false, heard: false, about: { title: "Lantern", https: "", http: "", secure: false, wifi: "", password: "" }, running: false,
};
// who this phone is, as the node last said, and by which secret: known before
// the first news, and while the node is away (not once another tab has made it
// somebody else). `given`: they gave the name at the form here; it isn't that
// of a link.
const mine = () => json("mine") || {};
const know = (p, given) => keep.set("mine", JSON.stringify({ id: p.id, name: p.name, token: S.token, given }));
const known = () => (S.token && mine().token === S.token ? mine() : {});
// Whether a name is the one from before: "ann" is, and "Ann 2" for "Ann",
// which the node makes of it. "Flat 3" isn't "Flat 4".
function fits(a, b) {
  const [short, long] = [a, b].map((s) => s.trim().replace(/\s+/g, " ").toLowerCase()).sort((x, y) => x.length - y.length);
  return !!short && long.startsWith(short) && /^( \d+)?$/.test(long.slice(short.length));
}
const canCall = () => window.isSecureContext && !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia && window.RTCPeerConnection);

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text != null) e.textContent = text;
  return e;
}

const pause = (ms) => new Promise((ok) => setTimeout(ok, ms));

class Refused extends Error { constructor(status, why) { super(why); this.status = status; this.why = why; } }

async function call(path, body, ms = 10000, token = S.token) {
  const stop = new AbortController();
  const timer = setTimeout(() => stop.abort(), ms);
  try {
    const r = await fetch("/api/" + path, {
      method: body ? "POST" : "GET", signal: stop.signal, cache: "no-store",
      headers: Object.assign({ "X-Lantern": token }, body ? { "Content-Type": "application/json" } : {}),
      body: body ? JSON.stringify(body) : undefined,
    });
    if (r.status === 204) return null;
    const j = await r.json();
    if (!r.ok) throw new Refused(r.status, j.error || "");
    return j;
  } finally { clearTimeout(timer); }
}

// ---- joining ----

function show(which) {
  for (const id of ["join", "only", "brought", "here", "talk", "sign"]) $(id).hidden = id !== which;
}

$("joinForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  $("joinError").textContent = "";
  $("joinButton").disabled = true;
  $("joinButton").textContent = W("joining");
  const name = $("name").value;
  try {
    await alone(async () => {
      // (another tab gave this name already: one phone is one person)
      const there = keep.get("token"), m = mine();
      const j = there && there !== S.token && m.token === there && fits(m.name || "", name) ? { ...m, node: keep.get("node") } : await call("join", { name });
      S.token = j.token;
      keep.set("token", j.token);
      know(j, true);
      // (and a yes to being somebody else is over)
      forget(changing());
      for (const k of ["moved", "changing", "was"]) keep.set(k, null);
      atNode(j.node);
      adopt(name);
      keep.set("name", name);
    });
    begin();
  } catch (err) {
    $("joinError").textContent = err instanceof Refused ? (err.why === "full" ? W("full") : W("bad_name")) : W("lost");
  }
  $("joinButton").disabled = false;
  $("joinButton").textContent = W("join");
});

// Each node counts its people from 1: what this phone has read and what it
// has still to send are about the people of one node.
function atNode(node) {
  S.node = node;
  if (keep.get("node") === node) { S.read = json("read") || {}; return; }
  keep.set("node", node);
  keep.set("moved", null);
  S.read = {}; keep.set("read", null);
  // (its people have other numbers)
  keep.set("mine", JSON.stringify({ ...mine(), id: 0 }));
  for (const m of S.out) delete m.pick;
  drawnUnsent = "";
}

// Whether the node is there. Asked without the secret: it may have been started
// again for the secure page alone, and then nothing is said on this one.
async function there() {
  S.about = await call("about", null, 10000, "");
  if (S.about.only_https && location.protocol !== "https:") { leadOn(); return false; }
  setLost(false);
  return true;
}

function leadOn() {
  S.running = false;
  S.lost = false;
  drawLine();
  show("only");
  if (tapped()) tell("tap_moves");
  words();
}

function begin() {
  S.people.clear(); S.texts.clear(); S.seq = 0; S.epoch = 0;
  S.with = null;
  S.me = 0;
  words();
  show("here");
  draw();
  if (!S.running) { S.running = true; news(); }
  sendWaiting();
  sendState();
}

// The node doesn't know `token`: whether there is another secret to go on
// with, for another tab may have changed it.
function another(token) {
  if (S.token === token) S.token = keep.get("token") || token;
  if (!S.token || S.token === token) return false;
  // (its secret alone was changed)
  if (keep.get("was") === token) { carry(token, S.token); return true; }
  // this phone is somebody else now: all of it again. Or it is the same person
  // at a node set up anew, whose call for help still waits: they gave the name
  // again there (the person of a link may only be called the same).
  const anew = S.node !== keep.get("node"), t = waiting();
  S.me = 0; S.seq = 0; S.epoch = 0;
  atNode(keep.get("node") || S.node);
  if (anew && t && t.by === token && t.what === "help" && !isStale(t) && known().given && fits(t.name || "", known().name || "")) carry(token, S.token);
  return true;
}

function leave() {
  S.running = false;
  // the node doesn't know this phone (it was set up anew): the name again
  carry(S.token, "");
  S.token = ""; keep.set("token", null);
  S.heard = false;
  // (an answer was for the node before)
  if (tapped() === "ok") { keep.set("tap", null); onWay = null; tell(""); }
  form();
}

// Asks for the name. A call for help that waits still goes out if it is the
// same one: the form offers that, and says until when.
function form() {
  const t = tapped() && waiting(), last = keep.get("name") || "";
  $("name").value = t && t.name && !fits(t.name, last) ? t.name : last;
  words();
  show("join");
  if (t && t.name) tell("tap_name", t.what, clock(t.tried + stale_ms)); else if (t) drop();
}

// Asks until there is an answer: at the start, when nothing goes on without.
async function answer(path, body, token, still = () => true) {
  while (still()) {
    try { const got = await call(path, body, 10000, token); S.lost = false; return { got, no: "" }; }
    catch (err) {
      if (!(err instanceof Refused)) setLost(true);
      else if (err.status !== 429) { S.lost = false; return { got: null, no: err.why || "no" }; }
      await pause(1500);
    }
  }
  return { got: null, no: "over" };
}

// The secret that came along went over the plain page, where it can be
// overheard: one that never does takes its place. Both are kept until that is
// done: closed before the answer, the page finishes it at its next start, or
// another tab does. What was tapped waits under the old one meanwhile.
const changing = () => json("changing");
const drawSecret = () => [...crypto.getRandomValues(new Uint8Array(16))].map((b) => b.toString(16).padStart(2, "0")).join("");
// one tab after the other: at the same time, each would draw a secret of its
// own, or join by itself (a browser that blocks a site's data refuses the lock
// as well, and none is waited for longer than the node is). What the tab before
// wrote may take a moment to be seen in this one
async function alone(f) {
  let begun = false;
  const stop = new AbortController(), timer = setTimeout(() => stop.abort(), 12000);
  try { return await navigator.locks.request("lantern.changing", { signal: stop.signal }, async () => { begun = true; await pause(100); return f(); }); } catch (err) {
    if (begun) throw err;
    return f();
  } finally { clearTimeout(timer); }
}
// Nobody becomes that person now: what was tapped as them needs a new tap.
function forget(c) {
  const t = waiting();
  if (c && t && t.by === c.old) drop();
}
async function change(old) {
  const t = waiting();
  if (t && t.by === old) tell("tap_waits", t.what);
  const c = await alone(() => {
    // (another tab did it while this one asked who one is)
    if (keep.get("was") === old) return null;
    const begun = changing();
    if (begun && begun.old === old) return begun;
    forget(begun);
    const next = { old, token: drawSecret() };
    keep.set("changing", JSON.stringify(next));
    return next;
  });
  if (!c) return carry(old, keep.get("token"));
  const stands = () => { carry(old); return (changing() || {}).token === c.token; };
  const { got, no } = await answer("renew", { token: c.token }, old, stands);
  if (!stands()) return;
  // "kept": the node couldn't write it down, so the old one is still good;
  // "plain": this isn't the secure page
  S.heard = no === "kept";
  if (!no || S.heard || no === "plain") {
    S.token = no ? old : c.token;
    keep.set("token", S.token);
    if (got) know(got);
    if (!no) { keep.set("was", old); carry(old, c.token); }
  } else forget(c);
  if (!S.heard) keep.set("changing", null);
}

// ---- news ----

async function news() {
  while (S.running) {
    const token = S.token;
    try {
      // (something quick first: a question for news may be out for 25 s)
      if (S.lost && !(await there())) return;
      const d = await call(`news?after=${S.seq}&epoch=${S.epoch}&calls=${canCall() ? 1 : 0}`, null, 40000, token);
      setLost(false);
      // (not what was meant for whom this phone was when it asked)
      if (d && token === S.token) take(d);
    } catch (err) {
      if (err instanceof Refused && err.status === 401) {
        if (!another(token)) return leave();
        continue;
      }
      if (!S.running) return;
      setLost(true);
      await new Promise((ok) => setTimeout(ok, 1500));
    }
  }
}

function setLost(lost) {
  if (S.lost === lost) return;
  S.lost = lost;
  if (!lost) { sendWaiting(); sendState(); }
  drawLine();
}

function take(d) {
  if (d.epoch !== S.epoch) { S.people.clear(); S.texts.clear(); }
  const same = S.me === d.me;
  S.epoch = d.epoch; S.seq = d.seq; S.me = d.me; S.skew = d.now - Date.now(); S.asked = d.asked;
  for (const p of d.people) S.people.set(p.id, p);
  let fresh = false;
  for (const m of d.messages) {
    if (!S.texts.has(m.seq) && m.from !== S.me) fresh = true;
    S.texts.set(m.seq, m);
  }
  if (fresh && document.hidden) beep(1);
  const me = S.people.get(S.me);
  if (me && S.token === keep.get("token") && (known().id !== me.id || known().name !== me.name)) know(me, known().given);
  // (written before it was known who one is)
  for (const m of S.out) if (!m.by) { m.by = S.me; again(m); }
  draw();
  if (!same) sendWaiting();
  for (const s of d.signals) { try { onSignal(s.from, JSON.parse(s.data)); } catch (_) {} }
}

// ---- texts ----

const talkOf = (m) => (m.to === 0 ? 0 : m.from === S.me ? m.to : m.from);
const textsOf = (id) => [...S.texts.values()].filter((m) => talkOf(m) === id);
const unread = (id) => textsOf(id).filter((m) => m.from !== S.me && m.at > (S.read[id] || 0)).length;
const nameOf = (id) => (S.people.get(id) || { name: "?" }).name;
const clock = (ms) => new Date(ms).toLocaleTimeString(lang, { hour: "2-digit", minute: "2-digit" });
const time = (at) => clock(at - S.skew);

// What is still to be sent is kept for all tabs, each text in a place of its
// own: in one list, two tabs that write at once would lose each other's.
const isThere = (m) => keep.get("out." + m.n) != null;
const keepText = ({ pick, ...m }) => keep.set("out." + m.n, JSON.stringify(m));
const again = (m) => { if (isThere(m)) keepText(m); };
const letGo = (m) => { S.out = S.out.filter((x) => x.n !== m.n); keep.set("out." + m.n, null); };
// (a page from before this one kept them in one list)
(json("out") || []).forEach((m, i) => { if (!isThere(m)) keepText({ at: i + 1, ...m }); });
keep.set("out", null);
S.out = keep.names("out.").map(json).filter(Boolean).sort((a, b) => a.at - b.at);
// (another tab has sent or deleted some of it)
window.addEventListener("storage", () => {
  if (S.out.every(isThere)) return;
  S.out = S.out.filter(isThere);
  if (S.running) draw();
});

const max_text = 1000; // bytes, as in node.zig
$("say").addEventListener("input", () => { $("sayError").textContent = ""; });
$("sayForm").addEventListener("submit", (e) => {
  e.preventDefault();
  // (what is pasted may have control characters, which the node refuses)
  const text = $("say").value.replace(/[\0-\x08\x0b-\x1f\x7f-\x9f]/g, "").trim();
  if (!text || S.with == null) return;
  if (new TextEncoder().encode(text).length > max_text) return void ($("sayError").textContent = W("too_long"));
  $("sayError").textContent = "";
  $("say").value = "";
  const m = addressed({ text }, S.with);
  S.out.push(m);
  keepText(m);
  draw();
  sendWaiting();
});
// a number of its own, so that a text sent again is not there twice
// (a text goes out as who wrote it, and to the people of its node)
let written = 0;
const isMine = (m) => m.node === S.node && (!m.by || !S.me || m.by === S.me);
const addressed = (m, to) => ({ text: m.text, to, name: to ? nameOf(to) : "", node: S.node, by: S.me || known().id || 0, n: Math.floor(Math.random() * 2 ** 50) + 1, at: (written = Math.max(Date.now(), written + 1)) });
$("say").addEventListener("keydown", (e) => {
  if (e.key !== "Enter" || e.shiftKey) return;
  e.preventDefault();
  if (e.isComposing || e.keyCode === 229) return;
  $("sayForm").requestSubmit();
});

let sending = false;
async function sendWaiting() {
  if (sending || !S.token) return;
  sending = true;
  try {
    for (;;) {
      const m = S.me && S.out.find((x) => !x.bad && isMine(x));
      if (!m || !S.running) break;
      if (S.lost && !(await there().catch(() => false))) break;
      // (meanwhile this phone may have become somebody else, and another tab
      // may have sent or deleted it)
      if (!S.me || !isMine(m)) continue;
      if (!isThere(m)) { letGo(m); draw(); continue; }
      const token = S.token;
      try {
        await call("say", { to: m.to, text: m.text, n: m.n }, 10000, token);
        letGo(m);
      } catch (err) {
        if (!(err instanceof Refused) || err.why === "plain") { setLost(true); break; }
        if (err.status === 429) { await new Promise((ok) => setTimeout(ok, 3000)); continue; }
        if (err.status === 401) { if (another(token)) continue; break; }
        m.bad = true;
        again(m);
      }
      draw();
    }
  } finally { sending = false; }
}

// ---- are you OK ----

// What was tapped last, in whichever tab: what, by whom (their secret, name and
// node), when, when a page last tried, and whether the node has it. It outlives
// the page. It goes out again and again, and as long as it hasn't, the page
// says so. It never goes out as somebody else: that needs a new tap.
function carry(from, to = from) {
  const t = json("tap");
  if (t && t.by === from) keep.set("tap", JSON.stringify({ ...t, by: to, node: to && to !== from ? S.node : t.node, tried: Date.now() }));
}
function setTap(what, by, name) { keep.set("tap", JSON.stringify({ what, by, name, node: S.node, at: Date.now(), tried: Date.now() })); }
// Whether a tap is of whom this phone is now: by their secret, the one before
// it, or the name they gave again at a node set up anew.
const ours = (t) => t.by === S.token || (!!t.by && t.by === keep.get("was")) || (!!known().given && fits(t.name || "", known().name || ""));
const same = (t, last) => last.by === t.by || (last.by === S.token && ours(t));
const waiting = () => { const t = json("tap"); return t && !t.done ? t : null; };
const tapped = () => { const t = waiting(); return t && t.by === S.token ? t.what : ""; };
const stale_ms = 600000;
const isStale = (t) => Math.abs(Date.now() - t.tried) > stale_ms;
function drop(k) { const t = waiting(); keep.set("tap", null); onWay = null; if (notice.at === t.at) tell(""); lose(t, k); }
// after a node that was set up anew, or another one: who gives the name now
function adopt(name) {
  const t = waiting();
  if (!t || t.by) return;
  if (t.name && fits(t.name, name) && !isStale(t)) carry("", S.token); else drop();
}
// (`till`: the last try of the tap before this one, which may have come in
// then. The node hears of both: `ago`, from the tap itself, says whether it
// answers the last question, and `late` which of the two taps was the later)
let stating = false, tries = { at: 0, since: 0, till: 0 };
// what the page says of the tap that waits (`k`), and of which one
// (`linked`: beside it, what a link was to say that couldn't be opened)
let notice = { k: "", what: "", more: [] }, linked = "";
// the tap this page is sending, from its first request on, and the one that
// didn't go out and needs a new tap: said until then, whatever is sent since
let onWay = null, missed = [];
function lose(t, k = "tap_again") { missed = [...missed.filter((x) => x.at !== t.at), { ...t, k, said: Date.now() }]; sayNotice(); }
function sayNotice() { $("stateError").textContent = [notice.k && W(notice.k, notice.what === "help", ...notice.more), ...new Set(missed.map((t) => W(t.k))), linked && W("tap_link", linked === "help")].filter(Boolean).join("\n"); }
function tell(k, what = tapped(), ...more) {
  const { at, by, name } = waiting() || {};
  notice = { k, what, at, by, name, more };
  // (it waits after all: for a name, or for another page)
  if (k && at) missed = missed.filter((t) => t.at !== at);
  sayNotice();
}
// what is on its way, or said to wait
const pending = () => onWay || (["tap_waits", "tap_who", "tap_name"].includes(notice.k) ? notice : null);
async function sendState() {
  if (stating || !S.token) return;
  stating = true;
  while (tapped() && S.running) {
    const token = S.token, t = waiting();
    // (the clock was set back: how old it is can't be told any more)
    if (t.what === "ok" && Date.now() < t.tried) { drop(); break; }
    carry(token);
    // (another tab's, of whom this phone has become)
    const before = pending();
    if (before && before.at !== t.at && !same(before, t)) { tell(""); lose(before); }
    onWay = t;
    if (t.at !== tries.at) tries = { at: t.at, since: Math.max(t.at, tries.till), till: 0 };
    const tried = (done) => {
      tries.till = Date.now();
      if (done) { onWay = null; if (notice.at === t.at) tell(""); }
      const last = json("tap");
      if (last && last.at === t.at) {
        if (done) { keep.set("tap", JSON.stringify({ ...last, done })); tell(""); }
      // (this one was on its way for long and may have come in after a newer one)
      } else if (last && last.done && last.what !== t.what && same(t, last)) keep.set("tap", JSON.stringify({ ...last, done: false }));
    };
    try {
      if (S.lost && !(await there())) break;
      const got = await call("state", { state: t.what, ago: Date.now() - t.at, late: Date.now() - tries.since }, 10000, token);
      tried(true);
      // (it took back a call for help, but answers nothing)
      if (got.old && !tapped()) lose(t, "tap_old");
    } catch (err) {
      tried(false);
      if (!S.running) break;
      // (from before the last question to all: it answers nothing any more)
      if (err instanceof Refused && err.why === "old" && waiting() && waiting().at === t.at) { drop("tap_old"); break; }
      if (tapped()) tell("tap_waits");
      if (!(err instanceof Refused) || err.why === "plain") setLost(true);
      else if (err.status === 401) {
        if (another(token)) continue;
        break; // (it goes out once there is a name again)
      }
      await pause(1500);
    }
  }
  const one = pending();
  onWay = null;
  if (tapped()) { if (S.token && $("only").hidden) tell("tap_waits"); }
  else if (one) {
    // what was on its way, or said to wait, isn't any more: another tab sent
    // it, or a newer one of the same person; or somebody else's took its place,
    // or a name that isn't the one from before
    const last = json("tap");
    tell("");
    if (!last || !last.done || (last.at !== one.at && !same(one, last))) lose(one);
  }
  stating = false;
}
function tap(what) {
  if (!S.lost) linked = "";
  const before = waiting();
  missed = [];
  setTap(what, S.token, (S.people.get(S.me) || known()).name);
  // (a call of whom this phone was, from another tab: it won't go out now)
  if (before && before.what === "help" && !ours(before)) lose(before);
  // (what was said of the tap before holds for this one)
  if (notice.k) tell("tap_waits"); else sayNotice();
  sendState();
}
$("imOk").addEventListener("click", () => tap("ok"));
$("needHelp").addEventListener("click", () => tap("help"));
$("askAll").addEventListener("click", async () => {
  $("askError").textContent = "";
  try { await call("ask", {}); } catch (err) {
    $("askError").textContent = W(err instanceof Refused ? "slow" : "lost");
    if (!(err instanceof Refused)) setLost(true);
  }
});

// ---- drawing ----

function drawLine() {
  const here = [...S.people.values()].filter((p) => p.here).length;
  $("line").textContent = S.lost ? W("lost") : S.running && here ? W("fine", here) : "";
  $("line").classList.toggle("lost", S.lost);
}

function personRow(id, name, what, state) {
  const li = el("li");
  const b = el("button");
  b.type = "button";
  const who = el("div", "who", name);
  who.append(el("span", "", what));
  b.append(who);
  if (state === "ok" || state === "help") b.append(el("span", "state " + state, W(state)));
  const n = unread(id);
  if (n) b.append(el("span", "new", String(n)));
  if (state === "help") li.className = "needs";
  b.addEventListener("click", () => openTalk(id));
  li.append(b);
  return li;
}

// What the node refused, and what was written to the people of another node:
// it goes to nobody here until the writer says to whom.
let drawnUnsent = "";
function drawUnsent(others) {
  const left = S.out.filter((m) => m.bad || !isMine(m));
  $("unsent").hidden = !left.length;
  const now = JSON.stringify([lang, left.map((m) => [m.n, m.text]), others.map((p) => [p.id, p.name])]);
  if (now === drawnUnsent) return;
  drawnUnsent = now;
  const list = $("unsentList");
  list.textContent = "";
  for (const m of left) {
    const li = el("li");
    const why = el("p", "hint", isMine(m) ? W("not_sent") : W(m.node === S.node ? "as_other" : "elsewhere", m.to === 0 ? W("everyone") : m.name || "?"));
    const pick = el("select");
    pick.setAttribute("aria-label", W("pick"));
    const none = new Option(W("pick"), "", true, true);
    none.disabled = true;
    pick.append(none, new Option(W("everyone"), "0"), ...others.map((p) => new Option(p.name, String(p.id))));
    if ([...pick.options].some((o) => o.value === m.pick)) pick.value = m.pick;
    const go = el("button", "main", W("send")), drop = el("button", "quiet", W("remove"));
    go.type = drop.type = "button";
    go.disabled = !pick.value;
    pick.addEventListener("change", () => { m.pick = pick.value; go.disabled = false; });
    // (it may have gone out from another tab in this moment)
    const instead = (...by) => { if (isThere(m)) for (const x of by) { S.out.push(x); keepText(x); } letGo(m); draw(); sendWaiting(); };
    go.addEventListener("click", () => instead(addressed(m, Number(pick.value))));
    drop.addEventListener("click", () => instead());
    const row = el("div", "row");
    row.append(go, drop);
    li.append(el("p", "", m.text), why, pick, row);
    list.append(li);
  }
}

let drawnPeople = "";
function draw() {
  drawLine();
  const me = S.people.get(S.me);
  $("imOk").setAttribute("aria-pressed", String(!!me && me.state === "ok"));
  $("needHelp").setAttribute("aria-pressed", String(!!me && me.state === "help"));
  // (another tab may have sent what didn't go out from here, or somebody has
  // tapped it again there; the same state of another says nothing of it)
  const said = (t) => me && !tapped() && me.state === t.what && (ours(t) || (json("tap") || {}).at > t.said);
  if (notice.k && said(notice)) tell("");
  if (missed.some(said)) { missed = missed.filter((t) => !said(t)); sayNotice(); }
  const open = S.asked.at && (!me || me.state === "none");
  $("asked").textContent = S.asked.at && S.asked.by === S.me ? W("asked_mine") : open ? W("asked", nameOf(S.asked.by)) : "";

  // help first, then who is here, then by name
  const rank = (p) => (p.state === "help" ? 0 : p.here ? 1 : 2);
  const others = [...S.people.values()].filter((p) => p.id !== S.me).sort((a, b) => rank(a) - rank(b) || a.name.localeCompare(b.name, lang));
  drawUnsent(others);
  const now = JSON.stringify([lang, me && me.name, others, others.map((p) => unread(p.id)), unread(0)]);
  if (now !== drawnPeople) {
    // (only when something changed: a tap on its way finds its button)
    drawnPeople = now;
    const list = $("people");
    list.textContent = "";
    list.append(personRow(0, W("everyone"), W("everyone_what")));
    for (const p of others) list.append(personRow(p.id, p.name, p.here ? W("here") : W("gone"), p.state));
    if (!others.length) list.append(el("li", "", W("nobody")));
  }
  if (S.with != null) drawTalk();
}

function drawTalk() {
  const id = S.with, p = S.people.get(id);
  $("talkTitle").textContent = id === 0 ? W("everyone") : nameOf(id);
  $("callThem").hidden = !(p && p.here && p.calls && canCall());
  const list = $("texts");
  const atEnd = window.innerHeight + window.scrollY >= document.body.scrollHeight - 80;
  const have = new Set();
  const want = [];
  for (const m of textsOf(id)) want.push(["m" + m.seq, m.from === S.me, m.text, (id === 0 && m.from !== S.me ? nameOf(m.from) + ", " : "") + time(m.at), ""]);
  for (const m of S.out) if (m.to === id && isMine(m)) want.push(["o" + m.n, true, m.text, m.bad ? W("not_sent") : W("waiting"), "waiting"]);
  for (const [key, mine, text, small, cls] of want) {
    have.add(key);
    let li = list.querySelector(`[data-key="${key}"]`);
    if (!li) {
      li = el("li", (mine ? "mine " : "") + cls, text);
      li.dataset.key = key;
      li.append(el("small", "", small));
    } else li.lastChild.textContent = small;
    list.append(li);
  }
  for (const li of [...list.children]) if (!have.has(li.dataset.key)) li.remove();
  if (!want.length) { const li = el("li", "", W("no_texts")); li.dataset.key = "none"; list.append(li); }
  const last = textsOf(id).pop();
  if (last && !document.hidden && (S.read[id] || 0) < last.at) { S.read[id] = last.at; keep.set("read", JSON.stringify(S.read)); }
  if (atEnd) window.scrollTo(0, document.body.scrollHeight);
}

function openTalk(id) {
  S.with = id;
  $("texts").textContent = $("sayError").textContent = "";
  show("talk");
  drawTalk();
  window.scrollTo(0, document.body.scrollHeight);
  history.pushState({ talk: id }, "");
  $("talkTitle").tabIndex = -1;
  $("talkTitle").focus({ preventScroll: true });
}
$("back").addEventListener("click", () => history.back());
window.addEventListener("popstate", () => {
  if (S.with == null) return;
  S.with = null;
  show("here");
  drawnPeople = "";
  draw();
});
document.addEventListener("visibilitychange", () => { if (!document.hidden) { draw(); if ($("awake").checked) stayAwake(); } });

// ---- calls: from phone to phone ----

// `no` is this page's own number for the call that is on, 0 when none is: what
// is done here goes by it alone. `id` is what the two phones call it, and the
// other one may have chosen it: it only says which call a step belongs to.
const C = { no: 0, id: "", with: 0, pc: null, mic: null, ice: [], offer: null, ringing: false, mine: false, timer: 0, up: false };
const send = (to, m) => call("signal", { to, data: JSON.stringify(m) });
let calls = 0;

/// Ends the call that is on after `ms`, in place of the time it had.
function within(ms, why, tell) {
  const no = C.no;
  clearTimeout(C.timer);
  C.timer = setTimeout(() => { if (C.no === no) endCall(why, tell); }, ms);
}

let sound = null, ring = 0;
function beep(times) {
  try {
    sound = sound || new (window.AudioContext || window.webkitAudioContext)();
    sound.resume();
    for (let i = 0; i < times; i++) {
      const o = sound.createOscillator(), g = sound.createGain();
      o.frequency.value = i % 2 ? 660 : 880;
      g.gain.setValueAtTime(0.0001, sound.currentTime + i * 0.25);
      g.gain.exponentialRampToValueAtTime(0.3, sound.currentTime + i * 0.25 + 0.03);
      g.gain.exponentialRampToValueAtTime(0.0001, sound.currentTime + i * 0.25 + 0.22);
      o.connect(g).connect(sound.destination);
      o.start(sound.currentTime + i * 0.25);
      o.stop(sound.currentTime + i * 0.25 + 0.24);
    }
  } catch (_) {}
  if (navigator.vibrate) navigator.vibrate([300, 150, 300]);
}
// a browser lets a page sound only after it was touched once
document.addEventListener("pointerdown", () => { try { sound = sound || new (window.AudioContext || window.webkitAudioContext)(); sound.resume(); } catch (_) {} }, { once: true });

function callView(state) {
  $("callWho").textContent = nameOf(C.with) + (C.ringing ? " " + W("rings") : "");
  $("callState").textContent = state ? W(state) : "";
  $("callTake").hidden = !C.ringing;
  $("callMute").hidden = !C.up;
  $("callMute").setAttribute("aria-pressed", String(!!C.muted));
  $("callMute").textContent = W(C.muted ? "unmute" : "mute");
  $("callEnd").textContent = !C.no ? W("close") : C.ringing ? W("decline") : W("end");
  if (!$("call").open) $("call").showModal();
}

// A call that is over doesn't ring once more when the page is opened anew:
// the node still has its first step for a while. (200: more than one address
// can have waiting there, or they would push the others out.)
const isOver = (id) => JSON.parse(keep.get("over") || "[]").includes(id);
function over(id) { if (id && !isOver(id)) keep.set("over", JSON.stringify([id, ...JSON.parse(keep.get("over") || "[]")].slice(0, 200))); }

// One caller rings here five times a minute at most, and one who was declined
// not for a minute: the window of a call lies over "I need help". They hear
// that it's no use, once in 5 s, for the last time they rang: each answer
// takes from the steps this phone may send.
const max_rings = 5, rang = new Map(), told = new Map();
const ringsOf = (id) => (rang.get(id) || []).filter((at) => at > Date.now() - 60000);
function notNow(to, kind, id) {
  over(id);
  const waits = told.has(to);
  told.set(to, id);
  if (waits) return;
  send(to, { kind, call: id }).catch(() => {});
  setTimeout(() => { const last = told.get(to); told.delete(to); if (last !== id) notNow(to, kind, last); }, 5000);
}

function clearCall() {
  over(C.id);
  clearInterval(ring); clearTimeout(C.timer);
  if (C.pc) { C.pc.onicecandidate = C.pc.ontrack = C.pc.onconnectionstatechange = null; C.pc.close(); }
  if (C.mic) for (const t of C.mic.getTracks()) t.stop();
  $("callSound").srcObject = null;
  Object.assign(C, { no: 0, id: "", pc: null, mic: null, ice: [], offer: null, ringing: false, mine: false, up: false, muted: false });
}

/// The call is over; the window stays with why, until it is closed.
function endCall(why, tell) {
  if (!C.no) return;
  if (tell) send(C.with, { kind: tell, call: C.id }).catch(() => {});
  clearCall();
  callView(why);
}

/// The microphone and the connection for the call that is on; null when it
/// was ended while the browser asked for the microphone.
async function line() {
  const no = C.no, id = C.id, to = C.with;
  const mic = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true } });
  if (C.no !== no) { for (const t of mic.getTracks()) t.stop(); return null; }
  C.mic = mic;
  const pc = new RTCPeerConnection({ iceServers: [] });
  C.pc = pc;
  for (const t of C.mic.getTracks()) pc.addTrack(t, C.mic);
  pc.onicecandidate = (e) => { if (e.candidate && C.no === no) send(to, { kind: "ice", call: id, ice: e.candidate.toJSON() }).catch(() => {}); };
  pc.ontrack = (e) => { $("callSound").srcObject = e.streams[0]; $("callSound").play().catch(() => {}); };
  pc.onconnectionstatechange = () => {
    if (C.no !== no) return;
    if (pc.connectionState === "connected") { C.up = true; clearTimeout(C.timer); callView("talking"); }
    if (pc.connectionState === "failed") endCall(C.up ? "ended" : "failed", "bye");
  };
  return pc;
}

$("callThem").addEventListener("click", async () => {
  if (C.no || !S.with) return;
  rang.delete(S.with);
  Object.assign(C, { no: ++calls, id: Math.random().toString(36).slice(2), with: S.with, mine: true });
  const { no, id, with: to } = C;
  $("callError").textContent = "";
  callView("calling");
  try {
    const pc = await line();
    if (C.no !== no) return;
    await pc.setLocalDescription(await pc.createOffer());
    if (C.no !== no) return;
    // (before it is sent: the answer may be here sooner than "sent" is)
    within(40000, "no_answer", "bye");
    await send(to, { kind: "offer", call: id, sdp: pc.localDescription.sdp });
  } catch (err) { noCall(no, err, "bye"); }
});

$("callTake").addEventListener("click", async () => {
  if (!C.ringing) return;
  clearInterval(ring); clearTimeout(C.timer);
  C.ringing = false;
  callView("connecting");
  const { no, id, with: to } = C;
  try {
    const pc = await line();
    if (C.no !== no) return;
    await pc.setRemoteDescription({ type: "offer", sdp: C.offer });
    if (C.no !== no) return;
    for (const i of C.ice.splice(0)) await pc.addIceCandidate(i).catch(() => {});
    await pc.setLocalDescription(await pc.createAnswer());
    if (C.no !== no) return;
    within(20000, "failed", "bye");
    await send(to, { kind: "answer", call: id, sdp: pc.localDescription.sdp });
  } catch (err) { noCall(no, err, "no"); }
});

/// Call `no` couldn't be set up. Nothing when it is over already.
function noCall(no, err, tell) {
  if (C.no !== no) return;
  endCall("ended", tell);
  $("callError").textContent = err && err.name === "NotAllowedError" ? W("mic_no") : W("failed");
}

$("callEnd").addEventListener("click", () => {
  if (!C.no) return $("call").close();
  if (C.ringing) rang.set(C.with, Array(max_rings).fill(Date.now()));
  endCall("ended", C.ringing ? "no" : "bye");
  $("call").close();
});
$("callMute").addEventListener("click", () => {
  if (!C.mic) return;
  C.muted = !C.muted;
  for (const t of C.mic.getTracks()) t.enabled = !C.muted;
  callView("talking");
});
// Esc and the back gesture: hang up, as the button does
$("call").addEventListener("cancel", (e) => { e.preventDefault(); $("callEnd").click(); });

async function onSignal(from, m) {
  // (anything at all may come from another phone)
  if (!m || typeof m.call !== "string" || !m.call || m.call.length > 64) return;
  if (m.kind === "offer") {
    if (!canCall() || typeof m.sdp !== "string" || isOver(m.call)) return;
    // both called at the same moment: the call of the one who joined first stands
    if (C.no && C.mine && C.with === from && !C.up) { if (S.me < from) return; clearCall(); }
    if (C.no) return notNow(from, "busy", m.call);
    const rings = ringsOf(from);
    if (rings.length >= max_rings) return notNow(from, "no", m.call);
    rang.set(from, [...rings, Date.now()]);
    Object.assign(C, { no: ++calls, id: m.call, with: from, offer: m.sdp, ringing: true, ice: [] });
    $("callError").textContent = "";
    callView("");
    beep(2);
    ring = setInterval(() => beep(2), 2500);
    within(42000, "ended", "");
    return;
  }
  if (!C.no || m.call !== C.id || from !== C.with) return;
  const { no, pc } = C;
  if (m.kind === "ice") {
    if (pc && pc.remoteDescription) pc.addIceCandidate(m.ice).catch(() => {});
    else C.ice.push(m.ice);
  } else if (m.kind === "answer" && C.mine && pc && !pc.remoteDescription) {
    callView("connecting");
    within(20000, "failed", "bye");
    try {
      await pc.setRemoteDescription({ type: "answer", sdp: m.sdp });
      if (C.no !== no) return;
      for (const i of C.ice.splice(0)) await pc.addIceCandidate(i).catch(() => {});
    } catch (_) { if (C.no === no) endCall("failed", "bye"); }
  } else if (m.kind === "busy") endCall("busy");
  else if (m.kind === "no") endCall("declined");
  else if (m.kind === "bye") endCall("ended");
}
window.addEventListener("pagehide", () => { over(C.id); if (C.no) navigator.sendBeacon && send(C.with, { kind: "bye", call: C.id }).catch(() => {}); });

// ---- the screen kept on ----

let lock = null;
async function stayAwake() { try { lock = await navigator.wakeLock.request("screen"); } catch (_) {} }
$("awake").addEventListener("change", () => {
  if ($("awake").checked) stayAwake();
  else if (lock) { lock.release().catch(() => {}); lock = null; }
});

// ---- words and start ----

function words() {
  document.documentElement.lang = lang;
  document.title = S.about.title;
  $("title").textContent = S.about.title;
  $("lang").textContent = W("other");
  $("lang").lang = lang === "pl" ? "en" : "pl";
  for (const [id, k] of [["joinWhat", "join_what"], ["nameLabel", "name"], ["joinButton", "join"], ["imOk", "im_ok"], ["needHelp", "need_help"], ["peopleTitle", "people"], ["askAll", "ask_all"], ["back", "back"], ["callThem", "call"], ["sayLabel", "say"], ["sayButton", "send"], ["callTake", "take"], ["awakeLabel", "awake"], ["unsentTitle", "unsent"], ["secureLink", "secure_link"], ["joinMovedWhat", "moved"], ["joinMovedLink", "moved_link"], ["signWhat", "sign_what"], ["onlyWhat", "only"], ["onlyLink", "moved_link"]]) $(id).textContent = W(k);
  $("say").placeholder = W("say");
  const secure = window.isSecureContext;
  $("joinHint").textContent = secure || !S.about.http ? "" : W("join_hint", S.about.http);
  $("secureHint").textContent = canCall() ? "" : secure ? W("no_mic") : W("secure_hint");
  $("secureLink").hidden = secure || !S.about.https;
  $("heard").textContent = S.heard ? W("heard") : "";
  sayNotice();
  $("askError").textContent = "";
  // (this page's secret is no good any more once the other one is in use)
  $("joinMoved").hidden = location.protocol === "https:" || !S.about.https || !keep.get("moved");
  $("joinMovedLink").href = S.about.https;
  $("secureLink").href = $("onlyLink").href = S.about.https;
  $("awakeRow").hidden = !("wakeLock" in navigator);
  const steps = $("signSteps");
  steps.textContent = "";
  for (const s of W("sign", S.about.wifi, S.about.password, S.about.http)) if (s) steps.append(el("li", "", s));
  drawnPeople = "";
}
$("lang").addEventListener("click", () => { lang = lang === "pl" ? "en" : "pl"; keep.set("lang", lang); words(); draw(); });
// the secure page is another place to a browser: who one is goes along, and what
// was tapped and hasn't gone out. Only with the tap: a link that is copied has
// none of it.
for (const id of ["secureLink", "onlyLink"]) $(id).addEventListener("click", () => {
  if (!S.token) return;
  keep.set("moved", "1");
  $(id).href = S.about.https + "#t=" + S.token + (tapped() ? "&" + tapped() : "");
  setTimeout(() => { $(id).href = S.about.https; });
});

// (and a link may be opened in a tab that shows this page already)
window.addEventListener("hashchange", () => {
  if (!location.hash.startsWith("#t=")) return;
  if (!C.id && !S.lost) {
    keep.set("draft", $("say").value || null);
    return location.reload();
  }
  // (a call would be lost, or the page)
  const [, whose, what] = /^#t=([0-9a-f]{32})&(help|ok)$/.exec(location.hash) || [];
  history.replaceState(null, "", location.pathname);
  if (!what) return;
  if (whose === S.token) return tap(what);
  if (what === "help" && tapped() === "ok") drop();
  if (!tapped()) return lose({ what });
  // (this page's own goes on: the two are not to be taken for one)
  linked = what;
  sayNotice();
});

function isMe(name) {
  $("broughtWhat").textContent = W("brought", name);
  $("broughtYes").textContent = W("brought_yes");
  $("broughtNo").textContent = W("brought_no");
  show("brought");
  return new Promise((ok) => {
    $("broughtYes").onclick = () => ok(true);
    $("broughtNo").onclick = () => ok(false);
  });
}

(async () => {
  const brought = /^#t=([0-9a-f]{32})(?:&(help|ok))?$/.exec(location.hash);
  if (brought) history.replaceState(null, "", location.pathname);
  $("say").value = keep.get("draft") || "";
  keep.set("draft", null);
  words();
  if (!brought && !changing()) { $("name").value = keep.get("name") || ""; show(S.token ? "here" : "join"); }
  for (;;) {
    try { S.about = await call("about", null, 10000, ""); break; } catch (_) { setLost(true); await new Promise((ok) => setTimeout(ok, 1500)); }
  }
  S.lost = false;
  atNode(S.about.node);
  words();
  if (location.pathname === "/sign") return show("sign");
  if (S.about.only_https && location.protocol !== "https:") return leadOn();
  let name = "", ended = false, what = (brought && brought[2]) || "", who = brought && brought[1] !== S.token ? brought[1] : "";
  // Whether a call for help waits here as somebody else: a yes ends it. The
  // same name is the same person on one node alone, which makes "Ann 2" of a
  // second Ann; at another, it may be another Ann.
  const theirsWaits = () => {
    const t = waiting();
    return !!t && t.what === "help" && t.by !== who && !(what === "help" && t.node === S.node && t.name === name);
  };
  if (who && who !== (changing() || {}).old) {
    // whoever made the link knows its secret: nobody becomes that person unasked,
    // and nobody calls for help unasked: only who the link made one does
    const { got } = await answer("me", null, who);
    if (got) {
      name = got.name;
      const t = waiting();
      if (!theirsWaits()) { if (what) tell("tap_who", what); }
      else if (what === "help" && t.node !== S.node && fits(t.name || "", name)) tell("tap_same", what, t.name, clock(t.at));
      else tell("tap_other", what, t.name, name);
    }
    if (!got || !(await isMe(name))) { tell(""); who = what = ""; }
    // (in every tab: one that is still open would send it after all)
    // (with a call of its own the question has said it all)
    else if (theirsWaits()) { if (what === "help") keep.set("tap", null); else drop(); ended = true; }
    else if (["tap_other", "tap_same"].includes(notice.k)) tell("");
  }
  // (a yes from before stands, until a yes to another or a new name)
  if (!who && changing()) who = changing().old;
  // what waits from before: not for ever, no "I'm OK" after a newer tap, and no
  // call for help over an "I'm OK" as another (which says nothing of that call)
  const newer = brought && brought[2], kept = waiting();
  const theirs = what === "ok" && (ended || (kept && kept.what === "help" && kept.by !== (who || S.token)));
  if (kept && (theirs || isStale(kept) || (newer && kept.what === "ok"))) drop();
  if (theirs) what = ""; else if (newer && !what && !waiting()) lose({ what: newer });
  if (what) setTap(what, who || S.token, name);
  if (who) await change(who);
  // (another tab may have changed it meanwhile)
  S.token = keep.get("token") || S.token;
  const left = json("tap");
  if (left && left.by && left.by !== S.token) {
    // somebody else's: their secret isn't kept for nothing, and their call may
    // wait for a page of theirs that is still open
    if (left.done) keep.set("tap", null); else if (left.what === "help") lose(left);
  }
  if (S.token) { adopt(""); return begin(); }
  form();
  drawLine();
})();
