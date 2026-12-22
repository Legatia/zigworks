// The desk: harness's own window. It draws harness's facts (GET state),
// a conversation's messages (GET history), and long-polls the events
// (GET events); it answers items, sends the owner's turns and settings
// through the desk API. The avatar's state comes from harness's facts
// (never from model text); the page adds `speaking` while its voice plays.
// The bridge tells the desk app the count of items, an urgent arrival and
// a lost session.

import { createAvatar, createVoice } from "/desk/static/avatar.js";

const $ = (id) => document.getElementById(id);
const API = "/desk/api/";
const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
// the Windows desk app (its web view is WebView2) has the floating window
const canFloat = !!(window.chrome && window.chrome.webview);

const S = {
  seq: 0,
  data: null,
  live: null,
  conv: "main",
  convs: [],
  msgs: [],
  // the open conversation's messages: "loading" (none shown yet), "ok", or "failed"
  hist: "loading",
  histSlow: false,
  // drawn once: from then on a row of answers that appears or moves is held still for a moment
  drawn: false,
  items: [],
  alerts: 0,
  runs: [],
  quiet: { now: false, hours: "" },
  settings: { avatar: "", avatars: [], speak: "off", speak_choices: ["off"], voice: false },
  // who answers: the personality harness runs with, and the ones there are
  who: { id: "", name: "", own_name: "", address: "", language: "", words: "", note: "", choices: [] },
  version: "",
  offset: 0,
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
// once, with no cross-fade and no gliding scroll.
let keyed = false;
addEventListener("keydown", () => { keyed = true; }, true);
addEventListener("pointerdown", () => { keyed = false; }, true);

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

async function api(path, opts = {}) {
  let r;
  try {
    r = await fetch(API + path, { credentials: "same-origin", ...opts });
  } catch (_) {
    // the browser's own words for this ("Load failed") say nothing
    throw new Error("harness isn't answering.");
  }
  if (r.status === 401) {
    reenter();
    throw new SignedOut("signed out");
  }
  const type = r.headers.get("content-type") || "";
  const body = type.startsWith("application/json") ? await r.json() : await r.text();
  if (!r.ok) {
    const why = body && body.error ? body.error : typeof body === "string" ? body : "It didn't work (" + r.status + ").";
    throw new Error(why);
  }
  return body;
}

function post(path, data) {
  return api(path, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(data) });
}

// ---- small helpers ----

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text != null) e.textContent = text;
  return e;
}

function clock(at) {
  const d = new Date((at + S.offset * 60) * 1000);
  return String(d.getUTCHours()).padStart(2, "0") + ":" + String(d.getUTCMinutes()).padStart(2, "0");
}

/** The day of `at` in harness's time, as a number that grows by one a day. */
const dayOf = (at) => Math.floor((at + S.offset * 60) / 86400);

/** A time for a list: "14:02" today, "8 Dec 14:02" on any other day, in harness's time. */
function when(at) {
  return dayOf(at) === dayOf(Date.now() / 1000) ? clock(at) : dayClock(at);
}

function minutes(started) {
  const m = Math.floor((Date.now() / 1000 - started) / 60);
  return m < 1 ? "under a minute" : m + " min";
}

/** `e`'s text, written only when it differs (a live region isn't said again for the same words). */
function put(e, text) {
  if (e.textContent !== text) e.textContent = text;
}

/** Hides or shows a control. Hidden with the focus on it, the focus goes to the message field, not to nowhere. */
function hide(e, off) {
  if (off && !e.hidden && e.contains(document.activeElement)) $("msg").focus();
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
    if (old) {
      const from = [...old.querySelectorAll("input")];
      [...made.querySelectorAll("input")].forEach((x, i) => { if (from[i]) x.value = from[i].value; });
      const at = old.contains(active) ? marks(old).indexOf(active) : -1;
      if (at >= 0) refocus = { made, at, range: active.selectionStart != null ? [active.selectionStart, active.selectionEnd] : null };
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
    const to = marks(refocus.made)[refocus.at];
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
 */
function hold(r, shown) {
  r.settledAt = Date.now();
  if (!shown) return;
  r.classList.add("settling");
  clearTimeout(r.settleTimer);
  r.settleTimer = setTimeout(() => r.classList.remove("settling"), 500);
}

/** Whether the row of answers the button `b` is in was made or moved less than half a second ago. */
function unsettled(b) {
  const r = b && b.closest(".choices");
  return !!r && Date.now() - (r.settledAt || 0) < 500;
}

/**
 * Runs `change` (a drawing of the items or the chat). Every row of answers
 * that is new after it, or at another place, is held for half a second: a
 * press already on its way can't land on another answer than the one it was
 * meant for. At the page's first drawing the hold is the same but is not
 * shown: nothing was there to aim at.
 */
function settled(change) {
  const first = !S.drawn;
  const rows = () => document.querySelectorAll("#needs .choices, #log .choices");
  const was = new Map();
  for (const r of rows()) was.set(r, r.getBoundingClientRect().top);
  change();
  for (const r of rows()) {
    if (was.has(r) && Math.abs(was.get(r) - r.getBoundingClientRect().top) < 2) continue;
    hold(r, !first);
  }
}

function note(id, text, bad) {
  const p = $(id);
  if (!text) {
    p.hidden = true;
    p.textContent = "";
    return;
  }
  p.hidden = false;
  p.textContent = text;
  p.classList.toggle("bad", !!bad);
}

// ---- the state, from harness's facts ----

/** The spec's table: urgent, speaking (the page's), needs you, working, quiet, resting. */
function stateNow() {
  if (S.items.some((it) => it.urgent) || S.alerts > 0) return "urgent";
  if (S.speaking) return "speaking";
  if (S.items.length > 0) return "needs";
  if (S.runs.length > 0) return "working";
  if (S.quiet.now) return "quiet";
  return "resting";
}

const labels = { urgent: "Urgent", speaking: "Speaking", needs: "Needs you", working: "Working", quiet: "Quiet hours", resting: "Resting" };

// ---- the link to harness: "ok", "lost" (it isn't answering, or answers
// with an error) or "out" (the session is gone). While it isn't ok, one line
// under the top bar says so and the card says "Not connected" in place of
// facts that may no longer hold; both go when harness answers again.
let link = "ok";
let misses = 0;

function setLink(to, why) {
  link = to;
  const said = why && /[.!?…]$/.test(why) ? why : (why || "harness isn't answering") + ".";
  note("linkNote", to === "ok" ? "" : to === "out" ? "Signed out. Open the desk from the Gweyn Harness app." : said + " Trying again…");
  renderCard();
}

/** A read of harness's facts or its feed failed. */
function linkFailed(e) {
  if (e instanceof SignedOut) return setLink("out");
  misses++;
  // one miss may be the computer waking or harness starting again: said
  // from the second in a row, and at once when nothing has loaded yet
  if (misses > 1 || !S.data) setLink("lost", e && e.message);
}

function linkOk() {
  misses = 0;
  if (link !== "ok") setLink("ok");
}

function quietEnd() {
  const h = S.quiet.hours || "";
  return h.includes("-") ? h.split("-")[1] : "";
}

const alertsOpen = (n) => (n === 1 ? "Urgent alert open" : n + " urgent alerts open");

function renderCard() {
  const st = link === "ok" ? stateNow() : "resting";
  document.body.dataset.state = st;
  if (S.avatar) S.avatar.setState(st);
  put($("stateLabel"), link === "ok" ? labels[st] : link === "out" ? "Signed out" : "Not connected");
  put($("whoShown"), S.who.name || "");
  // (a long name is cut short in the card: whole in its tip)
  $("whoShown").title = S.who.name || "";
  $("whoShown").hidden = !S.who.name;
  let one = "";
  let two = "";
  if (link !== "ok") {
    // the line under the top bar says what is wrong
  } else if (st === "urgent") {
    const n = S.items.filter((it) => it.urgent).length;
    one = n > 0 ? (n === 1 ? "1 urgent item" : n + " urgent items") : alertsOpen(S.alerts);
    two = n === 0 ? "Answer it in Telegram, or under Needs you when it asks." : S.alerts > 0 ? alertsOpen(S.alerts) : "";
  } else if (st === "speaking") {
    // the card says harness's facts only; the words are in the caption
    one = "Reading a reply aloud";
    const c = S.convs.find((x) => x.name === (S.speakingConv || S.conv));
    two = c ? "In " + c.title : "";
  } else if (st === "needs") {
    one = S.items.length === 1 ? "1 open item" : S.items.length + " open items";
  } else if (st === "working") {
    const r = S.runs[0];
    const label = r.by === "owner" ? "“" + r.label + "”" : r.label;
    // (the state above it says "Working")
    one = label;
    const helpers = r.helpers === 1 ? "1 helper" : r.helpers > 1 ? r.helpers + " helpers" : "";
    two = [helpers, minutes(r.started), S.runs.length > 1 ? S.runs.length - 1 + " more running" : ""].filter(Boolean).join(" · ");
  } else if (st === "quiet") {
    // (the state above it says "Quiet hours")
    one = quietEnd() ? "Until " + quietEnd() : "";
  } else {
    one = "Nothing needs you";
    two = S.data && S.data.next ? "Next: " + S.data.next : "";
  }
  put($("line1"), one);
  $("line1").title = one;
  $("line1").hidden = !one;
  put($("line2"), two);
  $("line2").hidden = !two;
  // off in the page as served: shown once there is something to say
  $("card").hidden = false;
  // the graphics may stop or come back while the desk is open
  avatarNote();
  hide($("replayBtn"), !(S.lastSpoken && S.settings.speak !== "off"));
  hide($("stopBtn"), S.runs.length === 0);
  const work = S.convs.find((c) => c.subject === "work");
  hide($("workBtn"), !(st === "working" && work));
  $("replayBtn").parentNode.hidden = $("replayBtn").hidden && $("workBtn").hidden;
  const ro = $("readouts");
  ro.textContent = "";
  const helpers = S.runs.reduce((n, r) => n + (r.helpers || 0), 0);
  if (S.runs.length > 0) ro.append(el("span", null, S.runs.length + " running" + (helpers ? ", " + helpers + (helpers === 1 ? " helper" : " helpers") : "")));
  if (S.data) ro.append(el("span", null, "Gweyn Harness " + S.data.version));
}

// A live session on a desktop (/live): the app, until when, paused or not,
// the last action in the server's words, and Stop. It goes when its time
// is over here too, whatever the server last said.
let liveTimer = 0;
// what came of a press on its Stop that didn't reach harness
let liveSaid = "";
// the talk key: asked of the app, and held down now (see deskTalk)
let talkAsked = "";
let talkHeld = false;
const inMacApp = () => !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness);
function renderLive() {
  const l = S.live;
  const strip = $("liveStrip");
  clearTimeout(liveTimer);
  const left = l ? l.until * 1000 - Date.now() : 0;
  talkKey();
  if (!l || left <= 0) {
    hide(strip, true);
    liveSaid = "";
    return;
  }
  // harness's clock, as the messages' times are
  $("liveWhat").textContent = "Live session: " + l.app + " on " + l.desk + ", until " + clock(l.until) + (l.dry ? ", dry run" : "") + (l.paused ? ", paused" : "");
  const talk = inMacApp() && S.settings.voice ? "Hold " + (S.settings.hold_to_talk || "control+option+space") + " to talk." : "";
  put($("liveLast"), liveSaid || (l.paused ? "Typing and clicks wait while you use the keyboard or mouse. Your next message lets them go on." : l.last ? "Last: " + l.last : talk));
  // (one line, cut short when long: whole in its tip)
  $("liveLast").title = $("liveLast").textContent;
  $("liveLast").classList.toggle("bad", !!liveSaid);
  strip.hidden = false;
  liveTimer = setTimeout(renderLive, Math.min(left + 500, 60000));
}

// a press on the Deep research switch, its answer not back yet
let deepPending = false;

function renderHeader() {
  renderLive();
  const c = S.convs.find((x) => x.name === S.conv);
  const title = c ? c.title : S.conv;
  // the conversation by its title, here as in the chat's heading and Topics
  $("where").textContent = title;
  $("chatTitle").textContent = title;
  // deep research here: harness's own setting for this conversation
  if (!deepPending) $("deepBtn").setAttribute("aria-checked", String(!!(c && c.deep)));
  // when quiet hours start; while they run the card says when they end
  const q = $("quietFact");
  q.textContent = S.quiet.hours ? "Quiet from " + S.quiet.hours.split("-")[0] : "";
  q.hidden = !S.quiet.hours || S.quiet.now;
  const sp = $("speakFact");
  sp.hidden = S.settings.speak === "off";
  sp.textContent = S.muted ? "Voice muted" : "Voice on";
  sp.classList.toggle("fact-on", !S.muted);
  $("muteBtn").setAttribute("aria-pressed", String(S.muted));
  $("muteBtn").setAttribute("aria-label", S.muted ? "Unmute" : "Mute");
  $("muteBtn").title = S.muted ? "Unmute" : "Mute";
  $("micBtn").hidden = !S.settings.voice;
  // the floating window: the Windows desk app's (its web view is WebView2)
  $("floatBtn").hidden = !canFloat;
  $("floatBtn").setAttribute("aria-pressed", String(!!S.settings.float));
  $("msg").placeholder = S.who.name ? "Message " + S.who.name : "Message";
  // where a recording goes, in sight while the microphone is offered
  const vp = S.settings.voice_provider || "";
  const vh = S.settings.voice_host || "";
  $("micWhere").textContent = S.settings.voice ? "Recordings are sent to " + (vp || "the voice provider") + (vh ? " (" + vh + ")" : "") + " to be transcribed." : "";
  $("micWhere").hidden = !S.settings.voice;
}

// ---- items: Needs you and the chat's buttons ----

// The lists are changed in place (sync): an item's box stays the same node
// while the item does, so what is typed in it and the focus stay. A row of
// answers that appears or moves is held still for a moment (settled).

/** The row of its list (an item's box under Needs you, a message in the chat) that `box` is, or is in. */
const rowOf = (box) => box.closest("[data-key]") || box;

/** What came of an answer, as a line of the box; a refusal in the error colour. No text takes the line away. */
function say(box, text, bad) {
  let p = [...box.children].find((x) => x.classList.contains("said"));
  if (!text) {
    if (p) p.remove();
    return;
  }
  if (!p) {
    p = box.appendChild(el("p", "said"));
    p.setAttribute("role", "status");
  }
  p.textContent = text;
  p.classList.toggle("bad", !!bad);
}

/**
 * A box's answers off while one is on its way, `pressed` staying lit, or on
 * again. Off by aria-disabled, not the attribute: the focus stays on the
 * button that was pressed.
 */
function still(box, off, pressed) {
  box.classList.toggle("sent", off);
  for (const b of box.querySelectorAll(".choices button")) {
    if (off) b.setAttribute("aria-disabled", "true");
    else b.removeAttribute("aria-disabled");
    b.classList.toggle("pressed", off && b === pressed);
  }
  for (const i of box.querySelectorAll(".choices input")) i.readOnly = off;
}

/** The other drawings of the item `box` shows (Needs you and the chat each have one). */
const twins = (box) => [...document.querySelectorAll('.item[data-item="' + box.dataset.item + '"]')].filter((x) => x !== box);

/**
 * The box's row let go and the lists drawn again: an answered item's box
 * goes. Had it the focus, the focus goes to the box of the item that took
 * its place (never to one of its answers: a key already on its way presses
 * nothing), to the "Needs you" heading when none is left, or, from the
 * chat, to the message field.
 */
function letGo(box) {
  const row = rowOf(box);
  const list = row.parentNode;
  const had = row.contains(document.activeElement);
  const at = list ? [...list.children].indexOf(row) : -1;
  delete row.dataset.hold;
  // an item harness still has is as it was before the answer
  still(box, false);
  say(box, "");
  box.classList.remove("gone");
  for (const b of box.querySelectorAll(".away")) b.remove();
  renderNeeds();
  renderChat();
  if (!had || row.isConnected) return;
  const next = list === $("needs") ? list.children[at] || list.children[at - 1] : null;
  if (next) next.tabIndex = -1;
  (next || (list === $("needs") ? $("needsH") : $("msg"))).focus();
}

/**
 * Sends an answer to the item `it`. The pressed button stays lit and the
 * rest of the row goes off at once. The box then stays until what came of
 * it has been read: "Answered: LABEL." for a moment when harness took it;
 * harness's own sentence when it didn't, until it is put away or the item
 * is answered again.
 */
async function answer(box, it, key, text, pressed) {
  if (box.classList.contains("sent") || unsettled(pressed)) return;
  const row = rowOf(box);
  still(box, true, pressed);
  for (const t of twins(box)) still(t, true);
  say(box, "");
  row.dataset.hold = "1";
  let d = null;
  try {
    d = await post("answer", { id: it.id, key, text });
  } catch (_) {}
  if (d && (d.took ? d.took === "taken" : !d.said)) {
    // harness's words where it has any; else which answer it was
    const label = pressed.textContent.trim();
    say(box, d.said || (key ? "Answered: " + label + (/[.!?…]$/.test(label) ? "" : ".") : "Answered."));
    setTimeout(async () => {
      await loadState();
      letGo(box);
    }, 1600);
    return;
  }
  const had = box.contains(document.activeElement);
  say(box, d ? d.said : "The answer didn't reach harness.", true);
  if (d && (d.took === "closed" || d.took === "unknown")) {
    // the item is gone: its box stays, without its answers, until it is put away
    box.classList.add("gone");
    const away = el("button", "link away", "Dismiss");
    away.type = "button";
    away.addEventListener("click", () => letGo(box));
    box.append(away);
    if (had) away.focus();
  } else {
    delete row.dataset.hold;
    still(box, false);
    for (const t of twins(box)) still(t, false);
  }
  soon();
}

/** An item's text. Past twelve lines it scrolls, and its foot fades while more is below (fade). */
function itemText(text) {
  const d = el("div", "body", text);
  d.addEventListener("scroll", () => fade(d));
  return d;
}

function fade(d) {
  const over = d.scrollHeight - d.clientHeight > 1;
  d.classList.toggle("more", over && d.scrollHeight - d.scrollTop - d.clientHeight > 1);
  // the keyboard can scroll it, where it scrolls
  if (over) d.tabIndex = 0;
  else d.removeAttribute("tabindex");
}

/** The item's box. `inChat`: the chat's copy, which points to Needs you where that is in the same column. */
function itemBox(it, inChat) {
  const box = el("div", "item " + (it.urgent ? "urgent" : "open"));
  box.dataset.item = String(it.id);
  box.append(el("div", "title", it.title || ""));
  // (a body that starts with the title's own line says it once)
  const body = it.title && (it.body || "").startsWith(it.title + "\n") ? it.body.slice(it.title.length + 1) : it.body;
  if (body && body !== it.title) box.append(itemText(body));
  if (it.draft) box.append(itemText(it.draft));
  // the conversation by its title, as everywhere
  const conv = S.convs.find((c) => c.name === it.conversation);
  const where = it.conversation && it.conversation !== "main" ? "in " + (conv ? conv.title : it.conversation) : "";
  const meta = [it.urgent ? "Urgent" : "", where].filter(Boolean).join(" · ");
  if (meta) box.append(el("div", "meta" + (it.urgent ? " urgent" : ""), meta));
  const row = el("div", "choices");
  (it.choices || []).forEach((c, i) => {
    const b = el("button", "cut-s" + (i === 0 ? " first" : ""), c.label);
    b.type = "button";
    b.addEventListener("click", () => answer(box, it, c.key, null, b));
    row.append(b);
  });
  if (it.text && it.text !== "none") {
    const wrap = el("div", "answer");
    const input = el("input");
    input.type = "text";
    input.placeholder = it.text === "reason" ? "Deny, and say why" : it.text === "draft" ? "Your own version" : "Your answer";
    input.setAttribute("aria-label", input.placeholder);
    const send = el("button", "cut-s", "Send");
    send.type = "button";
    send.addEventListener("click", () => {
      if (input.value.trim()) answer(box, it, "", input.value, send);
      else input.focus();
    });
    // Enter sends, as in the message field
    input.addEventListener("keydown", (e) => {
      if (e.key === "Enter" && !e.isComposing) send.click();
    });
    wrap.append(input, send);
    row.append(wrap);
  }
  if (row.childNodes.length) box.append(row);
  if (inChat && row.childNodes.length) {
    const to = el("button", "link to-needs", "Answer under Needs you");
    to.type = "button";
    to.addEventListener("click", () => {
      const at = $("needs").querySelector('[data-item="' + it.id + '"]');
      if (!at) return;
      // the list moves under the pointer, and the focus goes to the item's box,
      // never to one of its answers: a second press on its way answers nothing
      for (const r of $("needs").querySelectorAll(".choices")) hold(r, true);
      at.scrollIntoView({ block: "center", behavior: keyed || reducedMotion ? "auto" : "smooth" });
      at.tabIndex = -1;
      at.focus({ preventScroll: true });
    });
    box.append(to);
  }
  return box;
}

/** What an item's box is drawn from: the item, and its conversation's title. */
function itemSig(it) {
  const conv = S.convs.find((c) => c.name === it.conversation);
  return JSON.stringify([it, conv ? conv.title : ""]);
}

function renderNeeds() {
  const list = $("needs");
  settled(() => sync(list, S.items.map((it) => ({ key: String(it.id), sig: itemSig(it), make: () => itemBox(it, false) }))));
  for (const d of list.querySelectorAll(".body")) fade(d);
  const n = S.items.length;
  $("needsCount").textContent = n > 0 ? String(n) : "";
  $("needsCount").classList.toggle("urgent", S.items.some((it) => it.urgent));
  // (a box may still be there, saying what came of its answer)
  $("needsEmpty").hidden = list.childElementCount > 0;
  if (n !== S.lastBadge) {
    S.lastBadge = n;
    bridge({ badge: n });
  }
}

// ---- topics and Lately ----

function renderTopics() {
  // folded away, news still shows on the heading
  $("topicsH").classList.toggle("news", S.convs.some((c) => c.news && c.name !== S.conv));
  sync($("topics"), S.convs.map((c) => {
    const on = c.name === S.conv;
    const news = !!c.news && !on;
    const line = on ? "Open now" : news ? "New since you looked" + (c.line ? ": " + c.line : "") : c.line || "";
    // a topic's button is changed in place: the focus and the pointer stay on it
    const fill = (li) => {
      const b = li.firstChild;
      if (on) b.setAttribute("aria-current", "true");
      else b.removeAttribute("aria-current");
      b.querySelector(".news-dot").classList.toggle("on", news);
      b.querySelector(".name").textContent = c.title;
      b.querySelector(".line").textContent = line;
      b.querySelector(".line").hidden = !line;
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
      b.addEventListener("click", () => openConv(c.name));
      li.append(b);
      fill(li);
      return li;
    };
    return { key: c.name, sig: JSON.stringify([c.title, on, news, line]), make, fill };
  }));
}

function renderApps() {
  sync($("apps"), ((S.data && S.data.apps) || []).map((app) => ({
    key: app.name,
    sig: app.title,
    make: () => {
      const li = el("li");
      const link = el("a", null, app.title);
      link.href = "/desk/apps/" + encodeURIComponent(app.name);
      li.append(link);
      return li;
    },
  })));
}

function renderLately() {
  const list = (S.data && S.data.lately) || [];
  const seen = new Map();
  sync($("lately"), list.map((l) => {
    // two lines alike are two rows
    const same = l.at + " " + l.text;
    const nth = (seen.get(same) || 0) + 1;
    seen.set(same, nth);
    const at = when(l.at);
    return {
      key: same + " " + nth,
      sig: at,
      make: () => {
        const li = el("li");
        li.append(el("span", "at", at), document.createTextNode(l.text));
        return li;
      },
    };
  }));
  // with a day on some of the times, the times take one width, so the lines start at one place
  const today = dayOf(Date.now() / 1000);
  $("lately").classList.toggle("days", list.some((l) => dayOf(l.at) !== today));
  $("latelyEmpty").hidden = list.length > 0;
}

// ---- the chat ----

function msgItem(m) {
  if (!m.item) return null;
  return S.items.find((it) => it.id === m.item) || null;
}

// the long replies opened with "Show all": they stay open when their message is drawn again
const shownWhole = new Set();

function msgEl(m) {
  const li = el("li", "msg " + m.from + (m.urgent ? " urgent" : ""));
  const who = m.from === "you" ? "you" + (m.via === "telegram" ? " in Telegram" : m.via === "terminal" ? " in the terminal" : "") : S.who.name || "Harness";
  // the time, with its day when that isn't today
  li.append(el("span", "who", who + ", " + when(m.at)));
  const open = msgItem(m);
  if (open) li.append(itemBox(open, true));
  else {
    const text = el("div", "text", m.text);
    li.append(text);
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
      more.addEventListener("click", () => {
        const whole = !shownWhole.has(m.id);
        if (whole) shownWhole.add(m.id);
        else shownWhole.delete(m.id);
        show(whole);
      });
      li.append(more);
    }
  }
  // the desk alone: a message's own buttons (quick replies, Undo, Taken)
  if (!open && m.buttons && m.buttons.length) {
    const row = el("div", "choices");
    m.buttons.forEach((label, n) => {
      const b = el("button", "cut-s" + (n === 0 ? " first" : ""), label);
      b.type = "button";
      b.addEventListener("click", () => press(li, m.id, n, b));
      row.append(b);
    });
    li.append(row);
  }
  return li;
}

/**
 * A message's own button. The pressed one stays lit and the row goes off
 * until harness changes the message (its outcome takes the buttons' place);
 * when the press didn't get there the row is on again.
 */
async function press(li, id, n, pressed) {
  if (li.classList.contains("sent") || unsettled(pressed)) return;
  still(li, true, pressed);
  say(li, "");
  try {
    const d = await post("press", { id, n });
    if (d.said) say(li, d.said);
  } catch (_) {
    say(li, "The press didn't reach harness.", true);
    still(li, false);
  }
}

// The conversation stays on its newest message when the window changes size:
// a smaller window makes the log shorter and its lines wrap, which would leave
// the newest one below the edge.
let logAtEnd = true;
{
  const log = $("log");
  const far = () => log.scrollHeight - log.scrollTop - log.clientHeight;
  log.addEventListener("scroll", () => { logAtEnd = far() < 40; });
  if (globalThis.ResizeObserver) {
    new ResizeObserver(() => { if (logAtEnd && far() > 0) log.scrollTop = log.scrollHeight; }).observe(log);
  }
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
    if (had && !again.isConnected) ($("log").querySelector(".failed button") || $("msg")).focus();
  });
  li.append(again);
  return li;
}

/**
 * The log, changed in place: a message's row stays the same node until the
 * message changes, so a reply opened with "Show all" stays open and the
 * place read at stays. While the conversation loads the log is empty (and
 * says so when it takes a while), never another conversation's messages.
 */
function renderChat() {
  const log = $("log");
  const atEnd = log.scrollHeight - log.scrollTop - log.clientHeight < 40;
  const one = (sig, make) => [{ key: "state", sig, make }];
  const today = dayOf(Date.now() / 1000);
  const rows = S.hist === "loading" ? (S.histSlow ? one("loading", () => el("li", "empty", "Loading…")) : [])
    : S.hist === "failed" ? one("failed", failedRow)
    : S.msgs.length === 0 ? one("none", () => el("li", "empty", "No messages yet. Write one below."))
    : S.msgs.map((m) => {
      const it = msgItem(m);
      return { key: "m" + m.id, sig: JSON.stringify([m, it ? itemSig(it) : "", S.who.name, today]), make: () => msgEl(m) };
    });
  settled(() => {
    sync(log, rows);
    if (atEnd || S.msgs.length < 4) log.scrollTop = log.scrollHeight;
  });
  for (const d of log.querySelectorAll(".item .body")) fade(d);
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
    S.hist = "loading";
    S.histSlow = false;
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
    S.msgs = h.messages || [];
    S.hist = "ok";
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

async function openConv(name) {
  // the one that is open, and shown: nothing to do
  if (name === S.conv && S.hist === "ok") return;
  S.conv = name;
  try {
    history.replaceState(null, "", "#" + encodeURIComponent(name));
  } catch (_) {}
  const c = S.convs.find((x) => x.name === name);
  if (c) c.news = false;
  renderHeader();
  renderTopics();
  await loadHistory(true);
  markSeen();
}

$("compose").addEventListener("submit", async (e) => {
  e.preventDefault();
  const input = $("msg");
  const text = input.value.trim();
  if (!text) return input.focus();
  input.value = "";
  note("composeNote", "");
  try {
    await post("send", { conv: S.conv, text });
  } catch (err) {
    // not sent: back in the field, before anything typed since
    input.value = input.value ? text + " " + input.value : text;
    if (err instanceof SignedOut) setLink("out");
    else note("composeNote", err.message, true);
  }
});
// The floating window ([desk] float): opened by the app when the page
// says so, at each load of the page and at each press. Closed by its own
// button or Alt+F4, the app tells this page (deskFloat), which writes it.
let floatSaid = null;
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
    await post("settings", { float: on });
  } catch (err) {
    if (!(err instanceof SignedOut)) note("composeNote", err.message, true);
  }
});
window.deskFloat = (on) => {
  S.settings.float = !!on;
  floatSaid = !!on;
  renderHeader();
  post("settings", { float: !!on }).catch(() => {});
};

// off in the page as served: before this script ran, the form would have
// gone to the server and the text been lost
$("sendBtn").disabled = false;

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
  }
}

// Stop: what /stop does, from the button beside Send while anything runs
$("stopBtn").addEventListener("click", () => once($("stopBtn"), async () => {
  note("composeNote", "");
  try {
    await post("send", { conv: S.conv, text: "/stop" });
  } catch (err) {
    if (err instanceof SignedOut) setLink("out");
    else note("composeNote", err.message, true);
  }
}));

// Deep research: /deep on or /deep off in the open conversation, as if
// typed; harness's answer comes into the chat and the state brings the
// switch's place back from harness's own setting. One press at a time; the
// switch keeps the focus while harness answers.
$("deepBtn").addEventListener("click", async () => {
  if (deepPending) return;
  const b = $("deepBtn");
  const on = b.getAttribute("aria-checked") !== "true";
  deepPending = true;
  b.setAttribute("aria-checked", String(on));
  note("composeNote", "");
  try {
    await post("send", { conv: S.conv, text: on ? "/deep on" : "/deep off" });
  } catch (err) {
    if (err instanceof SignedOut) setLink("out");
    else note("composeNote", err.message, true);
  }
  deepPending = false;
  loadState();
});

// A screen reader hears a new reply once, whole, when it arrives; the log
// itself says nothing.
let saidTimer = 0;
function announce(m) {
  const p = $("said");
  const text = m.text.length > 600 ? m.text.slice(0, 600) + "…" : m.text;
  clearTimeout(saidTimer);
  p.textContent = "";
  saidTimer = setTimeout(() => { p.textContent = (S.who.name || "Harness") + " said: " + text; }, 60);
}

// ---- the voice: speaking replies, and the microphone ----

// spoken by the avatar, or with none chosen by a voice alone
const plainVoice = createVoice();
const voice = () => S.avatar || plainVoice;

function speakable(m, live) {
  if (!live || m.from !== "harness" || S.muted) return false;
  const mode = S.settings.speak;
  if (mode === "off") return false;
  if (m.urgent) return true;
  if (S.quiet.now) return false;
  return true;
}

async function speakNext() {
  if (S.speaking) return;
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
  $("caption").textContent = m.say || m.text;
  renderCard();
  try {
    if (S.settings.speak === "browser") {
      await voice().speak({ text: m.say || m.text, browser: true });
    } else {
      const r = await fetch(API + "speech", { method: "POST", credentials: "same-origin", headers: { "content-type": "application/json" }, body: JSON.stringify({ id: m.id }) }).catch(() => {
        // (the browser's own words for this say nothing)
        throw new Error("harness isn't answering.");
      });
      if (r.status === 401) {
        reenter();
        throw new SignedOut("signed out");
      }
      if (!r.ok) {
        let why = await r.text();
        try {
          why = JSON.parse(why).error || why;
        } catch (_) {}
        throw new Error(why);
      }
      const audio = await r.blob();
      if (turn !== S.speakTurn) return;
      // the audio itself: the page may fetch only harness, not a blob: address
      await voice().speak({ text: m.say || m.text, audio });
    }
    if ($("composeNote").textContent.startsWith("Not read aloud: ")) note("composeNote", "");
  } catch (err) {
    // said under the chat, in the provider's words as harness put them
    if (turn === S.speakTurn && !(err instanceof SignedOut)) note("composeNote", "Not read aloud: " + ((err && err.message) || "the voice didn't play."), true);
  } finally {
    if (turn === S.speakTurn) {
      S.speaking = false;
      $("caption").textContent = "";
      renderCard();
    }
  }
}

// Play the message: the last reply read aloud, from its start. Pressed
// while one is being read, that one starts again.
$("replayBtn").addEventListener("click", () => {
  if (!S.lastSpoken) return;
  voice().stop();
  speakMsg(S.lastSpoken).then(speakNext);
});

// Stop on the strip: /live stop, said in the session's conversation. When
// it didn't get there the strip says so, in place of the last action.
$("liveStop").addEventListener("click", () => once($("liveStop"), async () => {
  if (!S.live) return;
  liveSaid = "";
  try {
    await post("send", { conv: S.live.conv, text: "/live stop" });
  } catch (err) {
    if (err instanceof SignedOut) setLink("out");
    else liveSaid = "Not stopped: " + err.message;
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
    S.speakTurn++;
    plainVoice.stop();
    if (S.avatar) S.avatar.stop();
    // not left waiting on a voice that was stopped
    S.speaking = false;
    $("caption").textContent = "";
    renderCard();
  }
  renderHeader();
});

let recorder = null;
// Records a message for the conversation `conv` until stopRecording (or two
// minutes); what was recorded is sent to be transcribed. `brief`: the talk
// key's recording, where one let go at once was a slip and is not sent.
async function startRecording(conv, brief) {
  if (recorder) return;
  let stream;
  try {
    stream = await navigator.mediaDevices.getUserMedia({ audio: true });
  } catch (_) {
    note("composeNote", "The microphone isn't available.", true);
    return;
  }
  // let go, or started elsewhere, while the microphone was being opened
  if (recorder || (brief && !talkHeld)) {
    stream.getTracks().forEach((t) => t.stop());
    return;
  }
  const chunks = [];
  const started = Date.now();
  let limit = 0;
  const idle = () => {
    clearTimeout(limit);
    stream.getTracks().forEach((t) => t.stop());
    recorder = null;
    $("micBtn").setAttribute("aria-pressed", "false");
    $("micBtn").setAttribute("aria-label", "Record a message");
    $("micBtn").title = "Record a message";
  };
  let rec;
  try {
    rec = new MediaRecorder(stream);
  } catch (_) {
    // no recorder here, or none for this microphone: the microphone is let go
    idle();
    note("composeNote", "The microphone isn't available.", true);
    return;
  }
  recorder = rec;
  rec.addEventListener("dataavailable", (e) => chunks.push(e.data));
  rec.addEventListener("stop", async () => {
    const type = rec.mimeType || "audio/webm";
    idle();
    if (brief && Date.now() - started < 400) return note("composeNote", "");
    const blob = new Blob(chunks, { type });
    if (blob.size > 10 * 1024 * 1024) return note("composeNote", "That recording is over 10 MB.", true);
    note("composeNote", "Transcribing…");
    try {
      await api("voice?conv=" + encodeURIComponent(conv), { method: "POST", headers: { "content-type": type }, body: blob });
      note("composeNote", "");
    } catch (err) {
      if (!(err instanceof SignedOut)) note("composeNote", err.message, true);
    }
  });
  try {
    rec.start();
  } catch (_) {
    idle();
    note("composeNote", "The microphone isn't available.", true);
    return;
  }
  $("micBtn").setAttribute("aria-pressed", "true");
  $("micBtn").setAttribute("aria-label", "Stop recording");
  $("micBtn").title = "Stop recording";
  if (brief) note("composeNote", "Recording while the key is held.");
  // two minutes at most, as for Telegram's voice notes; dropped when the
  // recording ends sooner, so it never stops the next one
  limit = setTimeout(() => rec.state === "recording" && rec.stop(), 120000);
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
    const av = await createAvatar($("avatar"), "/desk/avatars/" + encodeURIComponent(name) + "/", { reducedMotion });
    // another load started meanwhile (another choice, or a fit's reload)
    if (gen !== S.avatarGen) {
      if (av.dispose) av.dispose();
      return;
    }
    S.avatar = av;
    S.avatar.setState(stateNow());
    $("emptyStage").hidden = true;
  } catch (e) {
    if (gen !== S.avatarGen) return;
    S.avatar = null;
    $("avatar").textContent = "";
    emptyStage(true);
    const why = String((e && e.message) || e);
    S.avatarError = /^The avatar didn't load/.test(why) ? why : "The avatar didn't load: " + why;
  }
  avatarNote();
}

/** Why the chosen avatar isn't drawn, or is drawn as its portrait only. */
function avatarNote() {
  const text = S.avatarError || (S.avatar && S.avatar.problem) || "";
  $("avatarNote").textContent = text;
  $("avatarNote").hidden = !text;
}

/** The outline shows until an avatar draws; the button once there is none. */
function emptyStage(none) {
  $("emptyStage").hidden = false;
  $("addPortraitBtn").hidden = !none;
}

// ---- loading and the long-poll ----

function take(d) {
  S.data = d;
  S.items = d.items || [];
  S.alerts = d.alerts || 0;
  S.runs = d.runs || [];
  S.quiet = d.quiet || { now: false, hours: "" };
  S.live = d.live || null;
  S.convs = d.conversations || [];
  S.settings = d.settings || S.settings;
  S.who = d.personality || S.who;
  S.version = d.version || "";
  S.offset = d.utc_offset || 0;
  if (!S.convs.some((c) => c.name === S.conv)) S.conv = "main";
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
    return false;
  }
  // asked for before harness had this window's last change of the look: the look stays as set here
  if (d.settings && (lookBusy > 0 || asked < lookSettled)) {
    d.settings.theme = themeChoice();
    d.settings.avatar_size = avatarSize();
  }
  const was = S.conv;
  take(d);
  // the open conversation is gone (archived elsewhere): main's messages,
  // not the gone one's under main's name
  const moved = S.conv !== was && S.hist !== "loading";
  if (S.conv !== was) {
    try {
      history.replaceState(null, "", "#" + encodeURIComponent(S.conv));
    } catch (_) {}
  }
  if (!S.seq) S.seq = d.seq;
  linkOk();
  renderHeader();
  renderNeeds();
  renderTopics();
  renderLately();
  renderApps();
  renderChat();
  renderCard();
  renderSettings();
  ensureAvatar();
  sayFloat();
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
        if (S.msgs.length > 50) S.msgs.shift();
        renderChat();
        if (m.from === "harness") announce(m);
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
      if (!document.hidden) markSeen();
    }
    try {
      const r = await api("events?after=" + S.seq + "&wait=25");
      linkOk();
      if (r.reset) {
        S.seq = r.seq;
        await loadState();
        await loadHistory(S.hist !== "ok");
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

// ---- what came of a change is said beside its setting, inside the dialog:
// a refusal stays until the next attempt there; "Saved." goes after a while
const saidTimers = new Map();
function tell(id, text, bad) {
  clearTimeout(saidTimers.get(id));
  note(id, text, bad);
  $(id).classList.toggle("ok", !!text && !bad);
  if (text && !bad) saidTimers.set(id, setTimeout(() => tell(id, ""), 4000));
}

/** `p`'s words, the commands among them set as commands: every second part is one. */
function withCommands(p, parts) {
  p.textContent = "";
  parts.forEach((part, i) => p.append(i % 2 ? el("span", "mono", part) : part));
}

// the choices being saved now: the page leaves them as the owner set them meanwhile
const saving = new Map();
const busy = (at) => (saving.get(at) || 0) > 0;

/**
 * A choice (radios, a list) saved as it is made; what came of it goes in the
 * line `at`. `send` posts it and notes it in S; refused, `back` shows what
 * harness has again.
 */
async function saveChoice(at, send, back) {
  tell(at, "");
  saving.set(at, (saving.get(at) || 0) + 1);
  let refused = false;
  try {
    await send();
    tell(at, "Saved.");
  } catch (e) {
    refused = true;
    if (!(e instanceof SignedOut)) tell(at, e.message, true);
  }
  saving.set(at, saving.get(at) - 1);
  if (refused) back();
  await loadState();
}

/** A field the page leaves as it is: the owner is in it, or it holds a refused value still to be corrected. */
const leftAlone = (input) => document.activeElement === input || input.getAttribute("aria-invalid") === "true";

/**
 * A text field saved when it is left, or on Enter: `now` is what harness has,
 * `send` posts the new value. Refused, what was typed stays in the field,
 * marked, with harness's sentence under it, until the next attempt.
 */
function savedOnChange(id, at, now, send) {
  const input = $(id);
  input.addEventListener("change", async () => {
    const v = input.value.trim();
    tell(at, "");
    input.removeAttribute("aria-invalid");
    if (v === now()) return;
    try {
      await send(v);
      tell(at, "Saved.");
    } catch (e) {
      if (e instanceof SignedOut) return;
      input.setAttribute("aria-invalid", "true");
      return tell(at, e.message, true);
    }
    await loadState();
  });
  // typing again takes "Saved." away; a refusal stays to be read
  input.addEventListener("input", () => { if ($(at).classList.contains("ok")) tell(at, ""); });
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
// (a cross-fade puts the choice on the page a frame later: until then it is the one on its way)
let themeGoing = "";
const themeChoice = () => { const v = themeGoing || document.documentElement.dataset.theme; return v === "bright" || v === "dark" ? v : "system"; };
const themeShown = () => { const c = themeChoice(); return c === "system" ? (lightScheme.matches ? "bright" : "dark") : c; };

function renderTheme() {
  const to = themeShown() === "bright" ? "Dark theme" : "Bright theme";
  $("themeBtn").setAttribute("aria-label", to);
  $("themeBtn").title = to;
  for (const r of document.querySelectorAll('input[name="theme"]')) r.checked = r.value === themeChoice();
}

// The whole page cross-fades where the web view can; else its colours ease.
// At once when the change came from the keyboard, or with reduced motion.
function showTheme(choice) {
  const root = document.documentElement;
  if ((themeGoing || root.dataset.theme) === choice) return renderTheme();
  const before = themeShown();
  const apply = () => {
    if (themeGoing === choice) themeGoing = "";
    root.dataset.theme = choice;
    renderTheme();
  };
  const still = keyed || window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  const after = choice === "system" ? (lightScheme.matches ? "bright" : "dark") : choice;
  if (still || before === after) apply();
  else if (document.startViewTransition) {
    themeGoing = choice;
    crossFade(apply);
  } else {
    root.classList.add("theme-shift");
    apply();
    setTimeout(() => root.classList.remove("theme-shift"), 320);
  }
  bridge({ theme: choice });
}

/** `apply` inside a view transition, the page's cross-fade. One cut short by the next is no error. */
function crossFade(apply) {
  const t = document.startViewTransition(apply);
  if (t && t.ready) t.ready.catch(() => {});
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

async function setTheme(choice) {
  const was = themeChoice();
  showTheme(choice);
  try {
    await look(() => post("settings", { theme: choice }));
    if (S.settings) S.settings.theme = choice;
    tell("themeOutcome", $("settings").open ? "Saved." : "");
    if (themeSaid && $("composeNote").textContent === themeSaid) note("composeNote", "");
    themeSaid = "";
  } catch (e) {
    if (e instanceof SignedOut) return;
    showTheme(was);
    // said where the press was: in Settings while it is open, else under the chat
    themeSaid = $("settings").open ? "" : e.message;
    if ($("settings").open) tell("themeOutcome", e.message, true);
    else note("composeNote", e.message, true);
  }
}
// a refused change from the top bar's button, as said under the chat
let themeSaid = "";

$("themeBtn").addEventListener("click", () => setTheme(themeShown() === "bright" ? "dark" : "bright"));
for (const r of document.querySelectorAll('input[name="theme"]')) r.addEventListener("change", () => { if (r.checked) setTheme(r.value); });
lightScheme.addEventListener("change", renderTheme);
renderTheme();
bridge({ theme: themeChoice() });

// ---- the avatar's size: large above the chat, or small in the lower
// right corner with the chat taking the room. Kept by harness like the theme.
// (as with the theme: while a cross-fade is on its way, the size it goes to)
let sizeGoing = "";
const avatarSize = () => ((sizeGoing || document.documentElement.dataset.avatar) === "small" ? "small" : "large");

function renderStageBtn() {
  // the size it changes to, in Settings' words
  const to = avatarSize() === "small" ? "Large avatar" : "Small avatar";
  $("stageBtn").setAttribute("aria-label", to);
  $("stageBtn").title = to;
}

function showAvatarSize(size) {
  const root = document.documentElement;
  if (avatarSize() === size) return renderStageBtn();
  const apply = () => {
    if (sizeGoing === size) sizeGoing = "";
    root.dataset.avatar = size;
    renderStageBtn();
    const log = $("log");
    log.scrollTop = log.scrollHeight;
  };
  // at once when the change came from the keyboard, or with reduced motion
  if (keyed || window.matchMedia("(prefers-reduced-motion: reduce)").matches || !document.startViewTransition) apply();
  else {
    sizeGoing = size;
    crossFade(apply);
  }
}

async function setAvatarSize(size) {
  const was = avatarSize();
  showAvatarSize(size);
  try {
    await look(() => post("settings", { avatar_size: size }));
    if (S.settings) S.settings.avatar_size = size;
    renderSizeChoice();
    tell("sizeOutcome", $("settings").open ? "Saved." : "");
  } catch (e) {
    if (e instanceof SignedOut) return;
    showAvatarSize(was);
    renderSizeChoice();
    // said where the press was: in Settings while it is open, else under the chat
    if ($("settings").open) tell("sizeOutcome", e.message, true);
    else note("composeNote", e.message, true);
  }
}

$("stageBtn").addEventListener("click", () => setAvatarSize(avatarSize() === "small" ? "large" : "small"));
renderStageBtn();
const renderSizeChoice = () => { for (const r of document.querySelectorAll('input[name="avatarSize"]')) r.checked = r.value === avatarSize(); };
for (const r of document.querySelectorAll('input[name="avatarSize"]')) r.addEventListener("change", () => { if (r.checked) setAvatarSize(r.value); });

// ---- Settings' tabs: one pane shown; arrows move between tabs
const tabs = [...document.querySelectorAll('.tabs [role="tab"]')];
function showTab(tab, focus) {
  closeBubble();
  for (const x of tabs) {
    const on = x === tab;
    x.setAttribute("aria-selected", String(on));
    x.tabIndex = on ? 0 : -1;
    $(x.getAttribute("aria-controls")).hidden = !on;
  }
  // a pane opens at its top
  $("settings").scrollTop = 0;
  if (focus) tab.focus();
  if (tab.id === "tabConn") loadConnectors();
  if (tab.id === "tabChanges") loadChanges();
}
for (const [i, x] of tabs.entries()) {
  x.addEventListener("click", () => showTab(x));
  x.addEventListener("keydown", (e) => {
    const to = e.key === "ArrowRight" ? i + 1 : e.key === "ArrowLeft" ? i - 1 : e.key === "Home" ? 0 : e.key === "End" ? tabs.length - 1 : -1;
    if (to < 0 || e.key.length === 1) return;
    e.preventDefault();
    showTab(tabs[(to + tabs.length) % tabs.length], true);
  });
}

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
      r.addEventListener("change", () => { if (r.checked) pickWho(c); });
      const words = el("span");
      const kind = [c.name && c.title ? c.title : "", c.own ? "yours" : "", c.id === w.default ? "default" : ""].filter(Boolean).join(", ");
      words.append(el("span", "name", whoLabel(c)), el("span", "kind", kind.charAt(0).toUpperCase() + kind.slice(1)));
      lab.append(r, words);
      box.append(lab);
    }
  }
  if (!busy("whoPickOutcome")) for (const r of box.querySelectorAll("input")) r.checked = r.value === w.id;
  const now = (w.choices || []).find((c) => c.id === w.id);
  $("whoText").hidden = !(now && now.text);
  $("whoTextBody").textContent = now ? now.text : "";
  note("whoNote", w.note || "", true);
  $("whoNote").hidden = !w.note;
  // never under the owner's typing, nor over a refused value still to be corrected
  for (const [id, , , has] of whoFields) {
    if (!leftAlone($(id))) $(id).value = w[has] || "";
  }
  $("whoName").placeholder = now && now.name ? now.name : "No name";
  // the owner's words: harness's, until the owner changes what is in the field
  const field = $("whoWords");
  if (document.activeElement !== field && (wordsPut === null || field.value === wordsPut)) {
    field.value = w.words || "";
    wordsPut = field.value;
  }
  wordsBtn();
}

// each field of Details: its line, the POST's name for it, the state's
const whoFields = [["whoName", "whoOutcome", "name", "own_name"], ["whoAddress", "whoAddressOutcome", "address", "address"], ["whoLanguage", "whoLanguageOutcome", "language", "language"]];
for (const [id, at, key, has] of whoFields) {
  savedOnChange(id, at, () => S.who[has] || "", (v) => post("personality", { [key]: v }));
}

/** Another personality answers; its portrait comes with it, where that portrait is installed. */
function pickWho(c) {
  saveChoice("whoPickOutcome", async () => {
    await post("personality", { personality: c.id });
    S.who.id = c.id;
    if (c.avatar && c.avatar !== S.settings.avatar && (S.settings.avatars || []).includes(c.avatar)) await post("settings", { avatar: c.avatar });
  }, renderWho);
}

// What the page last put in "Your own words". The field is filled from
// harness only while it still holds that, so the saved words show and what
// the owner types is never written over.
let wordsPut = null;
const wordsChanged = () => $("whoWords").value.trim() !== (S.who.words || "").trim();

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
  else b.removeAttribute("aria-disabled");
}

$("whoWords").addEventListener("input", () => {
  wordsBtn();
  if ($("whoWordsOutcome").classList.contains("ok")) tell("whoWordsOutcome", "");
});
$("whoWordsBtn").addEventListener("blur", wordsBtn);
$("whoWordsBtn").addEventListener("click", () => once($("whoWordsBtn"), async () => {
  const field = $("whoWords");
  const words = field.value.trim();
  tell("whoWordsOutcome", "");
  try {
    await post("personality", { words });
    tell("whoWordsOutcome", "Saved.");
  } catch (e) {
    // refused: what was typed stays, with harness's sentence beside the button
    if (!(e instanceof SignedOut)) tell("whoWordsOutcome", e.message, true);
    return;
  }
  S.who.words = words;
  // what the field holds is what harness has now
  if (field.value.trim() === words) wordsPut = field.value;
  await loadState();
}).then(wordsBtn));

function renderSystem() {
  const sys = S.settings.system || {};
  $("sysVersion").textContent = S.version || "";
  $("sysHome").textContent = sys.home || "";
  const sel = $("sysProvider");
  // the list is the elements it is until the providers change; never built under the focus
  if (rebuilt(sel, sys.providers || [])) {
    for (const p of sys.providers || []) {
      const o = el("option", null, p.name + (p.key ? "" : " (no key)"));
      o.value = p.name;
      sel.append(o);
    }
    sel.value = sys.provider || "";
  }
  if (document.activeElement !== sel && !busy("sysProviderOutcome")) sel.value = sys.provider || "";
  // never under the owner's typing, nor over a refused value still to be corrected
  for (const [id, , key] of sysFields) {
    if (!leftAlone($(id))) $(id).value = sys[key] || "";
  }
  const now = (sys.providers || []).find((p) => p.name === sys.provider);
  const noKey = !!now && !now.key;
  if (noKey) withCommands($("sysNoKey"), ["No " + now.name + " key is stored (", "harness secret add " + now.name, "): model calls are refused."]);
  $("sysNoKey").hidden = !noKey;
  const hours = S.quiet && S.quiet.hours ? S.quiet.hours : "";
  if (!leftAlone($("sysQuietIn"))) $("sysQuietIn").value = hours;
  $("sysQuiet").textContent = hours ? (S.quiet.now ? "Quiet now." : "Not quiet now.") : "Off.";
  const vp = S.settings.voice_provider || "";
  const vh = S.settings.voice_host || "";
  if (S.settings.voice) $("micFact").textContent = "On. Recordings are sent to " + (vp || "the voice provider") + (vh ? " (" + vh + ")" : "") + " to be transcribed.";
  else withCommands($("micFact"), ["Off. A ", "[voice]", " provider in ", "config.ini", " turns it on (README: Voice)."]);
}

// each field of System: its line, and its name in the POST and in the state
const sysFields = [["sysModelIn", "sysOutcome", "model"], ["sysWorker", "sysWorkerOutcome", "worker_model"], ["sysMemory", "sysMemoryOutcome", "memory_model"]];

// ---- Connectors: harness's directory, what is connected here, and how
// to change it (each is the owner's to turn on, on the computer harness runs on)
let connectors = null;

async function loadConnectors() {
  // until the first answer; a later load keeps the list that is there
  if (!connectors) note("connCount", "Loading…");
  try {
    connectors = await api("connectors");
    note("connNote", connectors.note || "", true);
  } catch (e) {
    if (!(e instanceof SignedOut)) note("connNote", e.message, true);
  }
  renderConnectors();
}

// each state: what it is called, and how to change it: one command, or a
// command among words (every second part is a command)
const connStates = {
  off: ["Not connected", (c) => "harness connect " + c.name],
  on: ["Connected", (c) => ["", "harness disconnect " + c.name, " turns it off."]],
  signed_in: ["Connected, signed in", (c) => ["", "harness disconnect " + c.name, " turns it off."]],
  not_signed_in: ["In mcp.ini, not signed in", (c) => ["", "/connect " + c.name, " in the chat, or ", "harness mcp login " + c.name, "."]],
  token_stored: ["Connected, token stored", (c) => ["", "harness disconnect " + c.name, " turns it off."]],
  no_token: ["In mcp.ini, token not stored", (c) => "harness secret add " + (c.token || c.name)],
};
// in mcp.ini but not finished: a sign-in or a token is still to come
const connTodo = ["not_signed_in", "no_token"];

function renderConnectors() {
  const list = $("connList");
  list.textContent = "";
  if (!connectors) return note("connCount", "");
  const all = connectors.entries || [];
  const on = all.filter((c) => c.state !== "off").length;
  note("connCount", all.length + " in the directory, " + (on === 0 ? "none" : on) + " set up here.");
  const q = $("connFind").value.trim().toLowerCase();
  // the connected first, then the directory's order
  const shown = all.filter((c) => !q || (c.name + " " + c.title + " " + c.about).toLowerCase().includes(q));
  shown.sort((x, y) => (x.state === "off") - (y.state === "off"));
  for (const c of shown) {
    const [said, how] = connStates[c.state] || connStates.off;
    const li = el("li", c.state === "off" ? null : connTodo.includes(c.state) ? "todo" : "on");
    const head = el("div", "conn-head");
    head.append(el("span", "name", c.title), el("span", "conn-state", said));
    const line = el("p", "conn-how");
    const steps = how(c);
    withCommands(line, typeof steps === "string" ? ["", steps] : steps);
    li.append(head, el("p", "fine", c.about + (c.local ? " Runs on this computer." : "")), line);
    list.append(li);
  }
  if (shown.length === 0) list.append(el("li", "empty", q ? "No connector matches." : "The directory is empty."));
}

$("connFind").addEventListener("input", renderConnectors);

// ---- Changes: what the agent changed about its own setup, and Undo where
// harness can put it back exactly (what was written stays in the chat's
// /change N)
let changes = null;

/** The list again; `outcome` is what the Undo just pressed said, with its change's number. */
async function loadChanges(outcome) {
  // until the first answer; a later load keeps the list that is there
  if (!changes) note("chgCount", "Loading…");
  try {
    changes = await api("changes");
    note("chgFail", changes.note || "", true);
  } catch (e) {
    if (!(e instanceof SignedOut)) note("chgFail", e.message, true);
  }
  renderChanges(outcome);
}

// whether a pointer is down: what would move the rows waits until it is up
let pointerHeld = false;
addEventListener("pointerdown", () => { pointerHeld = true; }, true);
for (const up of ["pointerup", "pointercancel"]) addEventListener(up, () => { pointerHeld = false; }, true);

/**
 * What an Undo asks or says goes in its change's own row, under the change;
 * one row speaks at a time (the line is #chgNote while it does). No row or
 * no text takes it away.
 */
function rowSays(li, text, bad) {
  const was = $("chgNote");
  if (was) {
    was.hidden = true;
    was.textContent = "";
    was.removeAttribute("id");
    const b = was.parentElement.querySelector("button");
    if (b) b.removeAttribute("aria-describedby");
  }
  if (!li || !text) return;
  li.querySelector(".outcome").id = "chgNote";
  note("chgNote", text, bad);
  const b = li.querySelector("button");
  if (b) b.setAttribute("aria-describedby", "chgNote");
}

const monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

/** "8 Dec 14:02", in harness's time. */
function dayClock(at) {
  const d = new Date((at + S.offset * 60) * 1000);
  return d.getUTCDate() + " " + monthNames[d.getUTCMonth()] + " " + clock(at);
}

/**
 * Undo for change `c`: the first click asks, in the change's row; the second
 * takes it back. The button is never disabled (it would lose the focus):
 * presses while the answer is on its way are let go.
 */
function undoButton(c) {
  const b = el("button", "btn cut-s", "Undo");
  b.type = "button";
  let armed = false;
  b.addEventListener("click", () => once(b, async () => {
    if (!armed) {
      armed = true;
      b.textContent = "Confirm undo";
      rowSays(b.closest("li"), "Press it again to take this back: " + c.said + ".", false);
      return;
    }
    armed = false;
    let outcome = null;
    try {
      const d = await post("change-undo", { n: c.n });
      outcome = { said: d.said, ok: d.ok };
    } catch (e) {
      if (e instanceof SignedOut) return;
      outcome = { said: e.message, ok: false };
    }
    // said in this change's row; the focus stays with the row when it was here
    outcome.n = c.n;
    outcome.focus = document.activeElement === b;
    loadChanges(outcome);
  }));
  // leaving it takes the question back
  b.addEventListener("blur", () => {
    if (!armed) return;
    armed = false;
    b.textContent = "Undo";
    const li = b.closest("li");
    const shut = () => { if (li && li.contains($("chgNote"))) rowSays(null); };
    // a press elsewhere is on its way: the rows close up once it has landed, not under it
    if (pointerHeld) addEventListener("pointerup", () => setTimeout(shut, 0), { once: true });
    else shut();
  });
  return b;
}

function renderChanges(outcome) {
  const list = $("chgList");
  const rowOf = (n) => list.querySelector('li[data-n="' + n + '"]');
  // the row an Undo was pressed in stays where it is, whatever comes in above it
  const was = outcome && rowOf(outcome.n) ? rowOf(outcome.n).getBoundingClientRect().top : null;
  list.textContent = "";
  if (!changes) return note("chgCount", "");
  const all = changes.changes || [];
  if (all.length >= 100) withCommands($("chgCount"), ["The newest 100, newest first. ", "harness changes", " lists them all."]);
  else $("chgCount").textContent = all.length === 0 ? "" : "Newest first.";
  $("chgCount").hidden = all.length === 0;
  for (const c of all) {
    const li = el("li");
    li.dataset.n = c.n;
    const head = el("div", "conn-head");
    head.append(el("span", "chg-what", dayClock(c.at) + "  " + c.said));
    if (c.undone_at) head.append(el("span", "conn-state", "Taken back " + dayClock(c.undone_at)));
    else if (c.undo) head.append(undoButton(c));
    // what its Undo asks or says
    const said = el("p", "outcome");
    said.setAttribute("role", "status");
    said.hidden = true;
    li.append(head, said);
    list.append(li);
  }
  if (all.length === 0) list.append(el("li", "empty", "Nothing yet: the agent has not changed its own setup."));
  if (!outcome) return;
  const row = rowOf(outcome.n);
  // its change is not among the newest 100 any more: said above the list
  if (!row) return note("chgFail", outcome.said, !outcome.ok);
  rowSays(row, outcome.said, !outcome.ok);
  if (was !== null) $("settings").scrollTop += row.getBoundingClientRect().top - was;
  if (!outcome.focus) return;
  // the pressed button went with the old list: the focus goes to this row's Undo, or to what it said
  const to = row.querySelector("button") || $("chgNote");
  if (to.tagName !== "BUTTON") to.tabIndex = -1;
  to.focus();
}

// ---- System: each change is posted by itself; what came of it goes beside its field
$("sysProvider").addEventListener("change", () => {
  const to = $("sysProvider").value;
  saveChoice("sysProviderOutcome", async () => {
    await post("system", { provider: to });
    if (S.settings.system) S.settings.system.provider = to;
  }, () => { $("sysProvider").value = (S.settings.system || {}).provider || ""; });
});
for (const [id, at, key] of sysFields) {
  savedOnChange(id, at, () => (S.settings.system || {})[key] || "", (v) => post("system", { [key]: v }));
}
savedOnChange("sysQuietIn", "sysQuietOutcome", () => (S.quiet && S.quiet.hours) || "", (v) => post("system", { quiet: v }));

// ---- what folds: the side's lists, as left (this window's storage)
for (const d of document.querySelectorAll(".side details.fold")) {
  try { const v = localStorage.getItem("desk." + d.id); if (v) d.open = v === "open"; } catch (_) {}
  d.addEventListener("toggle", () => { try { localStorage.setItem("desk." + d.id, d.open ? "open" : "shut"); } catch (_) {} });
}

function renderSettings() {
  renderWho();
  renderSystem();
  if (S.settings.avatar_size && S.settings.avatar_size !== avatarSize()) showAvatarSize(S.settings.avatar_size);
  // another window changed it
  if (S.settings.theme && S.settings.theme !== themeChoice()) showTheme(S.settings.theme);
  renderSizeChoice();
  // the portraits and the list of voices stay the elements they are until
  // what they list changes: a state load takes nothing from under the focus
  const box = $("avatarChoices");
  const names = S.settings.avatars || [];
  $("avatarNone").hidden = names.length > 0;
  const whose = (name) => (S.who.choices || []).find((c) => c.avatar === name);
  const shown = names.map((name) => (whose(name) ? whoLabel(whose(name)) + "'s (" + name + ")" : name));
  if (rebuilt(box, [names, shown])) {
    for (const [i, name] of names.entries()) {
      const lab = el("label", "choice");
      const r = el("input");
      r.type = "radio";
      r.name = "avatar";
      r.value = name;
      r.addEventListener("change", () => { if (r.checked) pickAvatar(name); });
      lab.append(r, el("span", null, shown[i]));
      box.append(lab);
    }
  }
  if (!busy("avatarOutcome")) for (const r of box.querySelectorAll("input")) r.checked = r.value === S.settings.avatar;
  const sel = $("speakSel");
  const voices = S.settings.speak_choices || ["off"];
  if (rebuilt(sel, voices)) {
    // Off and Browser are the desk's own words; the rest are the owner's providers, by their own names
    let group = null;
    for (const v of voices) {
      const o = el("option", null, v === "off" ? "Off" : v === "browser" ? "Browser" : v);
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
  if (document.activeElement !== sel && !busy("speakOutcome")) sel.value = S.settings.speak;
  speakWhere();
  fitFiles();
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

/**
 * A provider reads replies aloud: where they go (or the key it lacks), its
 * model and voice with the kind's defaults greyed in, and, whenever a
 * Gemini-format voice is offered, its free tier's data use, all inline.
 */
function speakWhere() {
  const v = $("speakSel").value || S.settings.speak;
  const sp = (S.settings.speakers || []).find((x) => x.name === v);
  const p = $("speakWhere");
  const all = S.settings.speakers || [];
  // where replies would go (the provider and its host) is said before a
  // provider is chosen: choosing applies at once
  const at = (x) => x.name + (x.host ? " (" + x.host + ")" : "");
  const before = all.length === 0 ? "" : "Choosing " + (all.length === 1 ? at(all[0]) : "a provider (" + all.map(at).join(", ") + ")") + " sends replies to it to be read aloud.";
  const noKey = !!sp && !sp.key;
  if (noKey) withCommands(p, ["No " + v + " key is stored (", "harness secret add " + sp.secret, ")."]);
  else p.textContent = !sp ? before : "Replies are sent to " + at(sp) + " to be read aloud.";
  p.classList.toggle("bad", noKey);
  p.hidden = !p.textContent;
  $("speakTune").hidden = !sp;
  if (sp) {
    // what's written is the chosen provider's; another shows its defaults
    const mine = v === S.settings.speak;
    for (const [id, key, def] of [["speakModel", "speak_model", sp.model], ["speakVoice", "speak_voice", sp.voice]]) {
      const input = $(id);
      input.placeholder = def;
      // never under the owner's typing, nor over a refused value still to be corrected
      if (!leftAlone(input)) input.value = mine ? S.settings[key] || "" : "";
    }
  }
  // seen before choosing, not only once chosen
  $("speakFree").hidden = !(S.settings.speakers || []).some((x) => x.api === "gemini");
}

/** Another portrait on the stage. */
function pickAvatar(name) {
  saveChoice("avatarOutcome", async () => {
    await post("settings", { avatar: name });
    S.settings.avatar = name;
  }, renderSettings);
}

$("speakSel").addEventListener("change", () => {
  const to = $("speakSel").value;
  // where replies go is said at once: the choice applies at once
  speakWhere();
  saveChoice("speakOutcome", async () => {
    await post("settings", { speak: to });
    S.settings.speak = to;
  }, () => {
    $("speakSel").value = S.settings.speak;
    speakWhere();
  });
});

for (const [id, at, key] of [["speakModel", "speakModelOutcome", "speak_model"], ["speakVoice", "speakVoiceOutcome", "speak_voice"]]) {
  savedOnChange(id, at, () => S.settings[key] || "", (v) => post("settings", { [key]: v }));
}

function targetName() {
  const typed = $("upName").value.trim();
  if (typed) return AVATAR_NAME.test(typed) && typed !== "butler" ? typed : "";
  return S.settings.avatar !== "butler" ? S.settings.avatar : "";
}

/** Uploads need the consent line ticked, a name of the owner's own, and a photo. */
function gateUploads() {
  const name = targetName();
  const ticked = $("upConsent").checked;
  $("upDir").textContent = "avatars/" + (name || "NAME") + "/";
  $("upBtn").disabled = !(ticked && name && $("upName").value.trim() && $("upFile").files.length === 1);
  $("closedBtn").disabled = !(ticked && name && $("closedFile").files.length === 1);
  // each chosen photo, by its file's name
  for (const [file, shown] of [["upFile", "upFileName"], ["closedFile", "closedFileName"]]) {
    $(shown).textContent = $(file).files.length === 1 ? $(file).files[0].name : "No photo chosen.";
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

let lastPhoto = null;
let lastClosed = null;
let lastName = "";
// lastPhoto isn't in avatars/NAME/ yet: it goes there once the fit takes it
let unsaved = false;

function asBlob(v) {
  if (!v) return null;
  if (v instanceof Blob) return v;
  return new Blob([v]);
}

/**
 * Runs the fit (fit.js) and keeps what it made; says what it found in the
 * line `at`, the one under the button that was pressed. A new portrait is
 * fitted here first and saved only when the fit takes it, so a refused one
 * never reaches harness.
 */
async function runFit(name, at) {
  $("fitBtn").hidden = true;
  note(at, "Fitting…");
  let res;
  let uploaded = false;
  try {
    const mod = await import("/desk/static/fit.js");
    res = await mod.fit(lastPhoto, lastClosed);
  } catch (e) {
    const why = (e && e.message) || "It couldn't be fitted.";
    note(at, why + (unsaved ? (/[.!?]$/.test(why) ? "" : ".") + " Not saved." : ""), true);
    $("fitBtn").hidden = !lastPhoto;
    return;
  }
  try {
    if (unsaved) {
      await uploadPart(name, "still", lastPhoto, lastPhoto.type);
      unsaved = false;
      uploaded = true;
    }
    for (const k of ["head", "eyes", "eyemask"]) {
      const v = asBlob((res && res[k]) || (res && res.files && res.files[k]));
      if (v) await uploadPart(name, k, v, k === "head" ? "application/octet-stream" : "image/png");
    }
    // the eyes-closed photo is kept only once the fit has taken it, so a refused one never reaches the pack
    if (res && res.closed === true && lastClosed) await uploadPart(name, "closed", lastClosed, lastClosed.type);
  } catch (e) {
    note(at, e.message, true);
    return;
  }
  const lines = uploaded ? ["Uploaded."] : [];
  const width = (res && res.face && res.face.width) || (res && res.faceWidth);
  if (width) lines.push("The face is " + Math.round(width) + " px wide.");
  const warns = [].concat((res && (res.warnings || res.warning)) || []);
  for (const w of warns) lines.push(w);
  const closed = res && (res.closed === true || res.closedUsed === true || (lastClosed && res.closed !== false));
  lines.push(closed ? "An eyes-closed version is in use." : "No eyes-closed version: closed eyes are drawn.");
  note(at, lines.join(" "), warns.length > 0);
  // the fitted portrait goes on the stage; refused, harness's sentence takes the line
  try {
    await post("settings", { avatar: name });
    S.settings.avatar = name;
    await loadState();
  } catch (e) {
    if (!(e instanceof SignedOut)) note(at, e.message, true);
  }
  S.avatarName = null;
  ensureAvatar();
}

// Upload and "Add it" are never disabled while they work (a disabled button
// loses the focus): presses meanwhile are let go
$("upBtn").addEventListener("click", () => once($("upBtn"), async () => {
  const name = targetName();
  const file = $("upFile").files[0];
  const why = !$("upConsent").checked ? "Tick the line first." : checkPhoto(file);
  if (why || !name) return note("upOutcome", why || "Give it a name: a-z, 0-9 and -.", true);
  note("upOutcome", "Checking…");
  try {
    // an eyes-closed photo chosen for another avatar isn't this one's
    if (lastClosed && lastName !== name) lastClosed = null;
    lastPhoto = file;
    lastName = name;
    unsaved = true;
    await runFit(name, "upOutcome");
  } catch (e) {
    if (!(e instanceof SignedOut)) note("upOutcome", e.message, true);
  }
  gateUploads();
}));

$("closedBtn").addEventListener("click", () => once($("closedBtn"), async () => {
  const name = targetName();
  const file = $("closedFile").files[0];
  const why = !$("upConsent").checked ? "Tick the line first." : checkPhoto(file);
  if (why || !name) return note("fitOutcome", why || "Choose your own portrait first.", true);
  try {
    lastClosed = file; // saved after the fit accepts it (runFit)
    if (!lastPhoto || lastName !== name || unsaved) {
      // the portrait as harness keeps it, for the line-up check
      const ini = await fetch("/desk/avatars/" + encodeURIComponent(name) + "/avatar.ini", { credentials: "same-origin", cache: "no-cache" }).then((r) => (r.ok ? r.text() : ""));
      const still = (ini.match(/^still\s*=\s*(\S+)/m) || [])[1];
      if (still) {
        lastPhoto = await fetch("/desk/avatars/" + encodeURIComponent(name) + "/" + still, { credentials: "same-origin", cache: "no-cache" }).then((r) => r.blob());
        unsaved = false;
      }
      lastName = name;
    }
    await runFit(name, "fitOutcome");
  } catch (e) {
    if (!(e instanceof SignedOut)) note("fitOutcome", e.message, true);
  }
  gateUploads();
}));

$("fitBtn").addEventListener("click", () => {
  if (lastPhoto && lastName) runFit(lastName, "upOutcome");
});

// ---- the "i" bubbles: one open at a time, lying over its part of the
// dialog. Escape shuts it first (the dialog only then), as does a press or
// the focus anywhere else, another tab, and the dialog closing.
let bubbleOf = null; // the "i" whose bubble is open

function closeBubble(back) {
  const b = bubbleOf;
  if (!b) return;
  bubbleOf = null;
  const bubble = $(b.getAttribute("aria-controls"));
  bubble.hidden = true;
  bubble.classList.remove("pop", "more");
  bubble.style.marginTop = "";
  bubble.style.maxHeight = "";
  bubble.style.transformOrigin = "";
  bubble.removeAttribute("tabindex");
  bubble.removeAttribute("aria-label");
  bubble.onscroll = null;
  b.setAttribute("aria-expanded", "false");
  if (back) b.focus();
}

/**
 * Opens the bubble of the "i" `b` inside the dialog's box and inside what
 * the pane holds (a bubble that made the pane longer would move it when it
 * shut, under the pointer that shut it). Under the line its "i" is on;
 * above that line when there is no room under it; else the pane scrolls by
 * what is missing, the "i" staying in view. A bubble taller than any room
 * there is scrolls in itself: its foot fades while more is below, and the
 * keyboard can reach it. Opened with the pointer it grows from its "i"
 * (`grow`); from the keyboard it is there at once.
 */
function openBubble(b, grow) {
  closeBubble();
  const dlg = $("settings");
  const bubble = $(b.getAttribute("aria-controls"));
  const view = dlg.getBoundingClientRect();
  // where the pane's own content ends and how much further it scrolls, before the bubble is in it
  let end = view.top + dlg.clientTop + dlg.scrollHeight - dlg.scrollTop;
  const further = dlg.scrollHeight - dlg.clientHeight - dlg.scrollTop;
  bubble.hidden = false;
  b.setAttribute("aria-expanded", "true");
  bubbleOf = b;
  const top = dlg.querySelector(".dlg-top").getBoundingClientRect().bottom + 8;
  const low = view.bottom - 12;
  const line = bubble.previousElementSibling.getBoundingClientRect();
  let box = bubble.getBoundingClientRect();
  const need = box.bottom - low; // what is missing under the line, in the dialog's box
  const inPane = box.bottom <= end - 8; // whether the pane has that much under the line at all
  const lack = top - (line.top - 6 - box.height); // what is missing above the line
  let above = false;
  if (inPane && need <= 0) above = false;
  else if (lack <= 0) above = true;
  else if (inPane && need <= Math.min(further, line.top - top)) dlg.scrollTop += need;
  else if (lack <= Math.min(dlg.scrollTop, low - line.bottom)) {
    dlg.scrollTop -= lack;
    above = true;
  } else {
    // whole neither way: under its line with the pane as high as it goes, and scrolling in itself
    const by = Math.max(0, Math.min(need, further, line.top - top));
    dlg.scrollTop += by;
    end -= by;
    box = bubble.getBoundingClientRect();
    bubble.style.maxHeight = Math.max(96, Math.min(low, end - 8) - box.top) + "px";
    bubble.tabIndex = 0;
    bubble.setAttribute("aria-label", b.getAttribute("aria-label"));
    const more = () => bubble.classList.toggle("more", bubble.scrollTop + bubble.clientHeight < bubble.scrollHeight - 1);
    bubble.onscroll = more;
    bubble.scrollTop = 0;
    more();
  }
  if (above) {
    const at = bubble.previousElementSibling.getBoundingClientRect();
    box = bubble.getBoundingClientRect();
    bubble.style.marginTop = parseFloat(getComputedStyle(bubble).marginTop) + (at.top - 6 - box.height - box.top) + "px";
  }
  box = bubble.getBoundingClientRect();
  const from = b.getBoundingClientRect();
  bubble.style.transformOrigin = Math.round(from.left + from.width / 2 - box.left) + "px " + (above ? "100%" : "0");
  bubble.classList.toggle("pop", grow);
}

for (const b of document.querySelectorAll(".info > button")) {
  // a click from the keyboard has no count of presses
  b.addEventListener("click", (e) => (bubbleOf === b ? closeBubble() : openBubble(b, e.detail > 0)));
}
const outsideBubble = (e) => {
  if (bubbleOf && !bubbleOf.contains(e.target) && !$(bubbleOf.getAttribute("aria-controls")).contains(e.target)) closeBubble();
};
document.addEventListener("pointerdown", outsideBubble);
document.addEventListener("focusin", outsideBubble);
// Escape shuts the open bubble and stops there, the focus back on its "i".
// It is taken at the key: a dialog's cancel can be refused only a few times
// (Chromium's close watcher allows it twice), so the third bubble's Escape
// would have closed Settings with it. Where the key's own default can't be
// refused, the cancel it leads to still is.
let escapeAt = 0;
document.addEventListener("keydown", (e) => {
  if (e.key !== "Escape" || !bubbleOf) return;
  e.preventDefault();
  escapeAt = performance.now();
  closeBubble(true);
}, true);
$("settings").addEventListener("cancel", (e) => {
  if (!bubbleOf && performance.now() - escapeAt > 250) return;
  e.preventDefault();
  closeBubble(true);
});
$("settings").addEventListener("close", () => closeBubble());

function openSettings() {
  closeBubble();
  renderSettings();
  if (!$("settings").open) {
    $("settings").showModal();
    $("settings").scrollTop = 0;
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
  const at = fit ? $("ownAvatar") : $("fitMissing");
  // the dialog opens on this part: nothing glides in a dialog that has just come
  at.scrollIntoView({ block: "start" });
  (fit ? $("upName") : $("fitMissing")).focus({ preventScroll: true });
});
$("settingsClose").addEventListener("click", () => $("settings").close());

$("workBtn").addEventListener("click", () => {
  const work = S.convs.find((c) => c.subject === "work");
  if (work) openConv(work.name);
});

document.addEventListener("visibilitychange", () => {
  if (!document.hidden) markSeen();
});

// What is over the two columns (the top bar, the line about harness, the
// live strip) is as tall as its words make it. The narrow layout needs that
// height (--above in desk.css): there the avatar and the chat share what is
// left of the first screen.
{
  const cols = document.querySelector(".cols");
  const above = () => document.documentElement.style.setProperty("--above", cols.offsetTop + "px");
  above();
  if (globalThis.ResizeObserver) {
    const seen = new ResizeObserver(above);
    for (const e of [document.querySelector(".top"), $("linkNote"), $("liveStrip")]) seen.observe(e);
  } else addEventListener("resize", above);
}

// ---- start ----

(async () => {
  // a hash that doesn't decode opens main
  let want = "";
  try {
    want = decodeURIComponent((location.hash || "").slice(1));
  } catch (_) {}
  if (want) S.conv = want;
  // harness's facts, then the conversation's messages. When harness isn't
  // there the page says so, and poll() asks again until it is.
  if (await loadState()) {
    await loadHistory(true);
    markSeen();
  }
  poll();
  setInterval(renderCard, 30000);
  // a narrower window wraps an item's text into more lines
  addEventListener("resize", () => { for (const d of document.querySelectorAll(".item .body")) fade(d); });
})();
