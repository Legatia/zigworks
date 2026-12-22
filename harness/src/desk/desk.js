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
  // the owner's messages on their way to harness: { n, conv, text, sent }
  pending: [],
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
/** No answer came at all (harness isn't running, the computer slept): what was sent may not have got there. */
class NoAnswer extends Error {}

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
  const h = Math.floor(m / 60);
  if (h > 0) return h + " h" + (m % 60 ? " " + (m % 60) + " min" : "");
  return m < 1 ? "under a minute" : m + " min";
}

/** `s` as a sentence: with a full stop unless it ends one already. */
const ended = (s) => (/[.!?…]$/.test(s) ? s : s + ".");

/** What is said under the chat of a change that wasn't made (harness's own sentence may start so already). */
const notChanged = (e) => (/^Not changed\b/.test(e.message) ? e.message : "Not changed: " + ended(e.message));

/** `s` with a capital first letter. */
const capital = (s) => s.charAt(0).toUpperCase() + s.slice(1);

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
      [...made.querySelectorAll("input")].forEach((x, i) => {
        if (!from[i] || !from[i].value) return;
        x.value = from[i].value;
        x.dispatchEvent(new Event("input"));
      });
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

/** Whether the row of answers (or of the card's buttons) the button `b` is in was made, moved or changed less than half a second ago. */
function unsettled(b) {
  const r = b && b.closest(".choices, .actions");
  return !!r && Date.now() - (r.settledAt || 0) < 500;
}

// ---- nothing the page does by itself moves what the owner is on ----

// where the mouse is (a finger leaves no pointer behind)
let pointerAt = null;
addEventListener("pointermove", (e) => { pointerAt = e.pointerType === "mouse" ? [e.clientX, e.clientY] : null; }, true);
document.documentElement.addEventListener("pointerleave", () => { pointerAt = null; });

/** What keeps its place through a change the page makes by itself: the control the focus is on, and the one under the pointer. */
function anchors() {
  const out = [];
  const a = document.activeElement;
  if (a && a !== document.body) out.push(a);
  const hit = pointerAt && document.elementFromPoint(pointerAt[0], pointerAt[1]);
  const on = hit && hit.closest("button, a, input, textarea, select, summary, label, [tabindex]");
  if (on && on !== a) out.push(on);
  return out;
}

// The page gliding to a place the owner asked for (a conversation pressed in
// one column, "Answer under Needs you"): until it is there nothing is held
// in place against it (a scroll made meanwhile would stop the glide short).
let glideUntil = 0;
function glide(to) {
  glideUntil = performance.now() + 900;
  to();
}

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
 * Returns how far the first of them is still off its place (0: nothing
 * moved under the owner).
 */
function steady(change, otherwise, first) {
  const held = performance.now() < glideUntil ? [] : anchors().map((e) => [e, e.getBoundingClientRect().top]);
  const back = (page) => {
    let off = 0;
    for (const [e, was] of held) {
      if (!e.isConnected) continue;
      for (let box = e.parentElement; box; box = box.parentElement) {
        const d = e.getBoundingClientRect().top - was;
        if (Math.abs(d) < 0.5) break;
        if (box === document.documentElement) {
          if (page) window.scrollBy(0, d);
        } else if (box.scrollHeight > box.clientHeight + 1 && /auto|scroll/.test(getComputedStyle(box).overflowY)) box.scrollTop += d;
      }
      const left = e.getBoundingClientRect().top - was;
      if (!off && Math.abs(left) >= 0.5) off = left;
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
  const lost = off ? held.find(([e, was]) => e.isConnected && side.contains(e) && Math.abs(e.getBoundingClientRect().top - was) >= 0.5) : null;
  if (lost && window.matchMedia("(min-width: 901px)").matches) {
    sideSet(sideOff - (lost[0].getBoundingClientRect().top - lost[1]));
    off = back(true);
  }
  // put back once that moves nothing the owner is on (tried again shortly)
  clearTimeout(sideTimer);
  if (sideOff) sideTimer = setTimeout(() => steady(() => sideSet(0)), 400);
  return off;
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
  heldRows(() => steady(change, otherwise, true), S.drawn);
}

/** `change`, and every row of answers it made or moved takes no press for half a second. */
function heldRows(change, shown) {
  const rows = () => document.querySelectorAll("#needs .choices, #log .choices");
  const was = new Map();
  for (const r of rows()) was.set(r, r.getBoundingClientRect().top);
  change();
  for (const r of rows()) {
    if (was.has(r) && Math.abs(was.get(r) - r.getBoundingClientRect().top) < 2) continue;
    hold(r, shown);
  }
}

function note(id, text, bad) {
  // (the sentence about the message field lies over the log's foot: see logDrawn)
  if (id === "composeNote") {
    const end = logAtEnd;
    steady(...logDrawn(() => noteNow(id, text, bad), () => end), true);
    if (bad && text.endsWith(AWAY) && !text.startsWith("Not sent")) awayNote(() => { if ($(id).textContent === text) note(id, ""); });
    return logFoot();
  }
  noteNow(id, text, bad);
}

// What a press came to when harness wasn't there to take it, wherever it is
// said: true only until harness is back. Each goes with the first read of
// its facts that started after it, once there was time to read it. ("Not
// sent" stays, as the words it is about do.)
const AWAY = "harness isn't answering.";
let awaySaid = [];
/** `clear` takes the sentence off, if it is still the one that is there. */
function awayNote(clear) {
  awaySaid.push({ at: performance.now(), clear });
}
function awayOver(asked) {
  const over = awaySaid.filter((x) => x.at < asked);
  awaySaid = awaySaid.filter((x) => x.at >= asked);
  for (const x of over) setTimeout(x.clear, Math.max(0, x.at + 4000 - performance.now()));
}

function noteNow(id, text, bad) {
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
// in the top bar says so and the card says "Not connected" in place of
// facts that may no longer hold; both go when harness answers again.
let link = "ok";
let misses = 0;

function setLink(to, why) {
  const was = link;
  link = to;
  const text = to === "ok" ? "" : to === "out" ? "Signed out. Open the desk from the Gweyn Harness app." : ended(why || "harness isn't answering") + " Trying again…";
  note("linkNote", text);
  // (two lines at most in the bar: the whole of a longer one is in its tip)
  $("linkNote").title = text;
  document.querySelector(".top").classList.toggle("lost", to !== "ok");
  document.body.dataset.link = to;
  // No answer can be given while harness isn't there. On again, a row is as
  // a new one: a press meant for something else must not land on it.
  if ((was === "ok") !== (to === "ok")) {
    for (const r of document.querySelectorAll("#needs .choices, #log .choices")) {
      offs(r.parentNode);
      if (to === "ok") hold(r, true);
    }
  }
  renderOff();
  renderCard();
}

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
  } else if (st === "needs") {
    one = S.items.length === 1 ? "1 open item" : S.items.length + " open items";
  } else if (st === "working") {
    const r = S.runs[0];
    const label = r.by === "owner" ? "“" + r.label + "”" : r.label;
    // (the state above it says "Working"): how long this one has run, how many more there are, and the helpers of them all
    one = label;
    two = [minutes(r.started), S.runs.length > 1 ? S.runs.length - 1 + " more running" : "", helpersNow()].filter(Boolean).join(" · ");
  } else if (st === "quiet") {
    // (the state above it says "Quiet hours")
    one = quietEnd() ? "Until " + quietEnd() : "";
  } else {
    one = "Nothing needs you.";
    two = S.data && S.data.next ? "Next: " + S.data.next : "";
  }
  put($("line1"), one);
  $("line1").title = one;
  $("line1").hidden = !one;
  put($("line2"), two);
  // Read out when the state or this line changes; not the minutes under it, nor the words of the buttons.
  put($("cardSaid"), [$("stateLabel").textContent, one].filter(Boolean).join(". "));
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
  hide($("workBtn"), !(st === "working" && work));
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
  const card = $("card").hidden ? null : $("card").getBoundingClientRect();
  const near = (a, b, by) => a.left < b.right + by && a.right > b.left - by && a.top < b.bottom + by && a.bottom > b.top - by;
  const add = $("addPortraitBtn");
  const tight = large && !!card && !add.hidden && near(add.getBoundingClientRect(), card, 8);
  if (tight && document.activeElement === add) $("msg").focus();
  $("emptyStage").classList.toggle("tight", tight);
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
// the talk key: asked of the app, and held down now (see deskTalk)
let talkAsked = "";
let talkHeld = false;
const inMacApp = () => !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness);
function renderLive() {
  const l = S.live;
  clearTimeout(liveTimer);
  const left = l ? l.until * 1000 - Date.now() : 0;
  const on = !!l && left > 0;
  talkKey();
  if (!on) liveSaid = "";
  else {
    // harness's clock, as the messages' times are; the keys by their names
    const app = l.app + " on " + l.desk;
    const until = ["until " + clock(l.until), l.dry ? "dry run" : "", l.paused ? "paused" : ""].filter(Boolean).join(" · ");
    put($("liveApp"), app);
    put($("liveUntil"), until);
    const keys = (S.settings.hold_to_talk || "control+option+space").split("+").map(capital).join("+");
    const talk = inMacApp() && S.settings.voice ? "Hold " + keys + " to talk." : "";
    put($("liveLast"), liveSaid || (l.paused ? "Typing and clicks wait while you use the keyboard or mouse. Your next message lets them go on." : l.last ? "Last: " + l.last : talk));
    // (a line each, cut short when long: whole in the tip)
    $("liveWords").title = "Live session: " + app + " · " + until + "\n" + $("liveLast").textContent;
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
  if (on) liveTimer = setTimeout(renderLive, Math.min(left + 500, 60000));
}

// a press on the Deep research switch, its answer not back yet
let deepPending = false;

function renderHeader() {
  renderLive();
  const c = S.convs.find((x) => x.name === S.conv);
  const title = c ? c.title : S.conv;
  // the conversation by its title, in the chat's heading as in Conversations (a long one is cut short: whole in its tip)
  put($("chatTitle"), title);
  $("chatTitle").title = title;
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
  const p = [...box.children].find((x) => x.classList.contains("said"));
  if (!p) return;
  settled(() => put(p, text || ""));
  p.classList.toggle("bad", !!text && !!bad);
  if (text === UNREACHED || text === UNPRESSED) awayNote(() => { if (p.textContent === text) say(box, ""); });
}
const UNREACHED = "The answer didn't reach harness.";
const UNPRESSED = "The press didn't reach harness.";

/** The line of a box that has answers (see say): there from the start, empty. */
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
 * but "Send", while the field holds text.
 */
function offs(box) {
  const all = link !== "ok" || box.classList.contains("sent");
  const words = box.classList.contains("worded");
  for (const b of box.querySelectorAll(".choices > button, .choices > .answer > button")) {
    if (all || (words && !b.closest(".answer"))) b.setAttribute("aria-disabled", "true");
    else b.removeAttribute("aria-disabled");
  }
}

const WORDED = "Send your words, or clear the field to use the other answers.";
/**
 * While the field of a box holds text, "Send" is its lit answer and the
 * others are off (aria-disabled): a press on one says why, in the box's
 * line, and answers nothing (see answer). An empty field: all as before.
 */
function worded(box) {
  if (!box.querySelector(".answer input") || box.classList.contains("sent")) return;
  const on = typed(box);
  box.classList.toggle("worded", on);
  offs(box);
  // (the sentence goes with what it was said of)
  const line = [...box.children].find((x) => x.classList.contains("said"));
  if (!on && line && line.textContent === WORDED) say(box, "");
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
  // An item harness still has is drawn anew, here and in the other list: its
  // answers are a new row, held as every new row is (settled).
  for (const r of [row, ...twins(box).map(rowOf).filter((x) => !x.dataset.hold)]) r.dataset.sig = "";
  delete row.dataset.hold;
  // (the focus is on what was pressed: it must not be carried over to an answer of the box made anew)
  if (had) document.activeElement.blur();
  renderNeeds();
  renderChat();
  if (!had) return;
  let next = null;
  if (list === $("needs")) next = row.isConnected ? row : [...list.children].find((x) => x.dataset.key === row.dataset.key) || list.children[at] || list.children[at - 1];
  if (next) next.tabIndex = -1;
  (next || (list === $("needs") ? $("needsH") : $("msg"))).focus();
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
  const line = [...box.children].find((x) => x.classList.contains("said"));
  if (!row || !line) return;
  const had = box.contains(document.activeElement);
  box.classList.add("gone");
  const away = dismissBtn(box);
  if (typed(box)) {
    say(box, text, true);
    line.append(away);
    if (had) away.focus({ preventScroll: true });
    return;
  }
  const closed = el("div", "ended");
  closed.style.minHeight = row.offsetHeight + "px";
  const words = el("p", "said bad", text);
  words.setAttribute("role", "status");
  closed.append(words);
  row.replaceWith(closed);
  line.replaceWith(away);
  if (had) away.focus({ preventScroll: true });
}

/** Whether there are words in the field of `box`. */
function typed(box) {
  const input = box.querySelector(".answer input");
  return !!input && !!input.value.trim();
}

/** "Dismiss" of a closed box. It takes no press in its first half second: a key held down on the answer must not put the line away unread. */
function dismissBtn(box) {
  const at = Date.now();
  const away = el("button", "link away", "Dismiss");
  away.type = "button";
  away.addEventListener("click", () => {
    if (Date.now() - at < 500) return;
    letGo(box);
  });
  return away;
}

// The answers harness took, by item: when, and what the item's boxes say of
// it. Each stays so ("Answered: …", its answers off) until a read of
// harness's facts that started after the answer: by that one the item is
// gone, or it is open after all. A read that fails, or that was already on
// its way, says nothing of the answer.
const answered = new Map();

/** The box says its item was answered, with nothing in it to press. */
function tookIt(box, said) {
  still(box, true, box.querySelector(".choices button.pressed"));
  say(box, said);
}

/** harness's facts, asked for at `asked`, are in: the boxes of the answers they know of go (the line has a moment to be read first). */
function answersOver(asked) {
  for (const [id, a] of answered) {
    if (asked <= a.at || performance.now() < a.at + 1600) continue;
    answered.delete(id);
    letGo(a.box);
  }
}

/**
 * Closed, but not by a press on this box (answered in Telegram, in the
 * terminal, in the bar; or run out): a box with typed text or the focus in
 * it does not go by itself. It stays as it is, its answers off, the text
 * still there to select, and its line says so, with "Dismiss". Every other
 * one goes with its item. `stays`: whether the box is still in its list.
 */
function keepUsed(list, stays) {
  for (const box of list.querySelectorAll(".item:not(.gone):not(.sent)")) {
    if (stays(box)) continue;
    const had = box.contains(document.activeElement);
    if (!had && !typed(box)) continue;
    const line = [...box.children].find((x) => x.classList.contains("said"));
    // (the chat's copy that only points to Needs you has nothing to keep: the focus goes to the message field)
    if (!line || !line.getClientRects().length) {
      if (had) $("msg").focus();
      continue;
    }
    rowOf(box).dataset.hold = "1";
    still(box, true);
    box.classList.add("gone");
    say(box, Date.now() >= Number(box.dataset.expires || Infinity) ? "Expired." : "Answered elsewhere.");
    line.append(dismissBtn(box));
  }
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
  if (link !== "ok" || box.classList.contains("sent") || unsettled(pressed)) return;
  // the field holds text: only "Send" answers
  if (box.classList.contains("worded") && key) return say(box, WORDED);
  const row = rowOf(box);
  still(box, true, pressed);
  for (const t of twins(box)) still(t, true);
  say(box, "");
  row.dataset.hold = "1";
  // a slow answer says it is on its way
  const slow = setTimeout(() => say(box, "Sending…"), 300);
  let d = null;
  let why = UNREACHED;
  try {
    d = await post("answer", { id: it.id, key, text });
  } catch (e) {
    if (e instanceof SignedOut) setLink("out");
    // harness answered, with an error: its own sentence
    else if (!(e instanceof NoAnswer)) why = "Not answered: " + ended(e.message);
  }
  clearTimeout(slow);
  if (d && (d.took ? d.took === "taken" : !d.said)) {
    // harness's words where it has any; else which answer it was. Its box stays, its answers off, while the line is read
    const label = pressed.textContent.trim();
    const said = d.said || (key ? "Answered: " + ended(label) : "Answered.");
    answered.set(it.id, { at: performance.now(), box, said });
    say(box, said);
    for (const t of twins(box)) tookIt(t, said);
    // (while the link is lost poll asks anew by itself)
    const ask = async () => {
      if (answered.has(it.id) && (link !== "ok" || !(await loadState()))) setTimeout(ask, 2000);
    };
    setTimeout(ask, 1650);
    return;
  }
  if (d && (d.took === "closed" || d.took === "unknown")) gone(box, d.said || "It is closed.");
  else {
    // still open: the answers are on again, the focus where it was
    say(box, d ? d.said || "It is still open." : why, true);
    delete row.dataset.hold;
    still(box, false);
  }
  for (const t of twins(box)) still(t, false);
  soon();
}

/**
 * An item's text (`draft`: the words that would be sent, ruled at the left).
 * Past twelve lines it scrolls, and its foot fades while more is below
 * (fade); "Show all" shows the whole of it in its place. `key`: which text,
 * so one that is open stays open when its box is drawn again.
 */
function itemText(text, key, draft) {
  const d = el("div", draft ? "body draft" : "body", text);
  d.addEventListener("scroll", () => fade(d));
  const more = el("button", "link more");
  more.type = "button";
  d.classList.toggle("whole", shownWhole.has(key));
  more.addEventListener("click", () => {
    const whole = !shownWhole.has(key);
    if (whole) shownWhole.add(key);
    else shownWhole.delete(key);
    const change = () => {
      d.classList.toggle("whole", whole);
      fade(d);
    };
    // it opens downwards; shut, the button stays where it was pressed.
    // The answers under it moved: no press is taken on them for a moment.
    if (whole) heldRows(change, true);
    else settled(change);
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
  return colon < 0 ? by : "the " + by.slice(0, colon) + " “" + by.slice(colon + 1) + "”";
}

/** The item's box. `inChat`: the chat's copy, which points to Needs you where that is in the same column. */
function itemBox(it, inChat) {
  const box = el("div", "item " + (it.urgent ? "urgent" : "open"));
  box.dataset.item = String(it.id);
  if (it.expires) box.dataset.expires = String(Date.parse(it.expires));
  box.append(el("div", "title", it.title || ""));
  // (a body that starts with the title's own line says it once)
  const body = it.title && (it.body || "").startsWith(it.title + "\n") ? it.body.slice(it.title.length + 1) : it.body;
  const at = (inChat ? "chat " : "needs ") + it.id;
  if (body && body !== it.title) box.append(...itemText(body, at));
  if (it.draft) box.append(...itemText(it.draft, at + " draft", true));
  // the conversation by its title, as everywhere
  const conv = S.convs.find((c) => c.name === it.conversation);
  const where = it.conversation && it.conversation !== "main" ? "in " + (conv ? conv.title : it.conversation) : "";
  // what it is, in one line, as the apps' list and the Inbox say it: "Urgent · Approval · started by you · in Work"
  const kind = String(it.kind || "");
  const facts = [kind.charAt(0).toUpperCase() + kind.slice(1), it.by ? "started by " + starter(it.by) : "", where].filter(Boolean).join(" · ");
  const meta = el("div", "meta");
  if (it.urgent) meta.append(el("span", "urg", "Urgent"), facts ? " · " : "");
  meta.append(facts);
  if (meta.textContent) box.append(meta);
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
      if (keyed || reducedMotion) at.scrollIntoView({ block: "center" });
      else glide(() => at.scrollIntoView({ block: "center", behavior: "smooth" }));
      at.tabIndex = -1;
      // (which box was meant shows while the focus is on it, from the mouse too)
      at.classList.add("aimed");
      at.addEventListener("blur", () => at.classList.remove("aimed"), { once: true });
      at.focus({ preventScroll: true });
    });
    box.append(to);
  }
  // answered already, as far as this page knows
  const a = answered.get(it.id);
  if (a) tookIt(box, a.said);
  else offs(box);
  return box;
}

/** What an item's box is drawn from: the item, and its conversation's title. */
function itemSig(it) {
  const conv = S.convs.find((c) => c.name === it.conversation);
  return JSON.stringify([it, conv ? conv.title : ""]);
}

function renderNeeds() {
  const list = $("needs");
  settled(() => {
    keepUsed(list, (box) => S.items.some((it) => String(it.id) === box.dataset.item));
    sync(list, S.items.map((it) => ({ key: String(it.id), sig: itemSig(it), make: () => itemBox(it, false) })));
    // The line under the list comes and goes with its last box, in the same
    // change: what is under the pointer or has the focus is put right for both.
    // (With alerts open and no item yet, it says what the card says.)
    put($("needsEmpty"), S.alerts > 0 ? alertsOpen(S.alerts) + ". " + alertsHow(S.alerts) : "Nothing needs you.");
    // (a box may still be there, saying what came of its answer)
    $("needsEmpty").hidden = list.childElementCount > 0;
    for (const d of list.querySelectorAll(".body")) fade(d);
  });
  const n = S.items.length;
  // the count is of the boxes in the list: one just answered is counted until it goes; one that is gone is not
  const boxes = [...list.children].filter((b) => !b.classList.contains("gone")).length;
  $("needsCount").textContent = boxes > 0 ? String(boxes) : "";
  $("needsCount").classList.toggle("urgent", S.items.some((it) => it.urgent));
  // the colour of what waits, only while something does
  $("needsH").classList.toggle("on", boxes > 0 || S.alerts > 0);
  $("skipNeeds").hidden = n === 0;
  if (n !== S.lastBadge) {
    S.lastBadge = n;
    bridge({ badge: n });
  }
}

// ---- conversations, apps and Lately ----

function renderTopics() {
  // folded away, news still shows on the heading
  $("topicsH").classList.toggle("news", S.convs.some((c) => c.news && c.name !== S.conv));
  steady(() => sync($("topics"), S.convs.map((c) => {
    const on = c.name === S.conv;
    const news = !!c.news && !on;
    // (harness writes its line to follow a title: here it stands alone, with a capital)
    const line = on ? "Open now" : news ? "New since you looked" + (c.line ? " · " + c.line : "") : capital(c.line || "");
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
      b.addEventListener("click", () => openConv(c.name, true));
      li.append(b);
      fill(li);
      return li;
    };
    return { key: c.name, sig: JSON.stringify([c.title, on, news, line]), make, fill };
  })));
}

function renderApps() {
  steady(() => sync($("apps"), ((S.data && S.data.apps) || []).map((app) => ({
    key: app.name,
    sig: app.title,
    make: () => {
      const li = el("li");
      const link = el("a", null, app.title);
      link.href = "/desk/apps/" + encodeURIComponent(app.name);
      li.append(link);
      return li;
    },
  }))));
}

/**
 * Lately, newest first. Every row has its time of day, at one width; the day
 * is said once, on a line of its own over the first row of each day that
 * isn't today.
 */
function renderLately() {
  const list = (S.data && S.data.lately) || [];
  const seen = new Map();
  const rows = [];
  let day = dayOf(Date.now() / 1000);
  for (const l of list) {
    if (dayOf(l.at) !== day) {
      day = dayOf(l.at);
      const d = new Date((l.at + S.offset * 60) * 1000);
      const name = d.getUTCDate() + " " + monthNames[d.getUTCMonth()];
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
        li.append(el("span", "at", at), document.createTextNode(l.text));
        return li;
      },
    });
  }
  steady(() => sync($("lately"), rows));
  $("latelyEmpty").hidden = list.length > 0;
}

// ---- the chat ----

function msgItem(m) {
  if (!m.item) return null;
  return S.items.find((it) => it.id === m.item) || null;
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
    li.append(row, saidLine());
    offs(li);
  }
  return li;
}

/**
 * A message's own button. The pressed one stays lit and the row goes off
 * until harness changes the message (its outcome takes the buttons' place);
 * when the press didn't get there the row is on again.
 */
async function press(li, id, n, pressed) {
  if (link !== "ok" || li.classList.contains("sent") || unsettled(pressed)) return;
  still(li, true, pressed);
  say(li, "");
  const slow = setTimeout(() => say(li, "Sending…"), 300);
  let said = "";
  try {
    const d = await post("press", { id, n });
    said = d.said || "";
    // (taken: the row stays off until harness changes the message)
    if (!said) return;
  } catch (e) {
    if (e instanceof SignedOut) setLink("out");
    said = e instanceof NoAnswer || e instanceof SignedOut ? UNPRESSED : "Not pressed: " + ended(e.message);
  } finally {
    clearTimeout(slow);
    say(li, said, true);
  }
  // refused, or not got there: said in the message's line, its buttons on again
  still(li, false);
}

// The conversation stays on its newest message when the window changes size:
// a smaller window makes the log shorter and its lines wrap, which would leave
// the newest one below the edge.
let logAtEnd = true;
// messages that came in below while older ones were being read: a button over the log's foot says so and goes to them
let unread = 0;
// the newest message drawn (null: none yet of this conversation)
let newest = null;
const logFar = () => $("log").scrollHeight - $("log").scrollTop - $("log").clientHeight;

/** The log's foot: it fades while more is below, and the button for new messages is there while there are any. */
function logFoot() {
  const far = logFar();
  logAtEnd = far < 40;
  if (logAtEnd) unread = 0;
  $("log").classList.toggle("below", far > 1);
  put($("newBtn"), unread === 1 ? "New message" : unread + " new messages");
  hide($("newBtn"), unread === 0);
}
{
  const log = $("log");
  log.addEventListener("scroll", logFoot);
  if (globalThis.ResizeObserver) {
    new ResizeObserver(() => {
      if (logAtEnd && logFar() > 0) log.scrollTop = log.scrollHeight;
      logFoot();
    }).observe(log);
  }
  $("newBtn").addEventListener("click", () => {
    log.scrollTo({ top: log.scrollHeight, behavior: keyed || reducedMotion ? "auto" : "smooth" });
    unread = 0;
    // (the button goes: the focus to the message field)
    hide($("newBtn"), true);
  });
}

// The log's box keeps its height while a sentence lies over its foot (the
// log is padded inside by as much, so its end stays clear of the sentence),
// and while growing would move what the owner is on (the chat's heading, a
// button on the stage): then it scrolls instead, and takes its height once
// that moves nothing. Gives the change as steady() takes it: [the change,
// the same with the box held].
let logTimer = 0;
function logDrawn(change, stick) {
  const log = $("log");
  const h = log.getBoundingClientRect().height;
  clearTimeout(logTimer);
  const draw = (held) => {
    change();
    const said = !$("composeNote").hidden;
    log.style.height = held || said ? h + "px" : "";
    log.style.paddingBottom = said ? $("composeNote").offsetHeight + 8 + "px" : "";
    if (stick()) log.scrollTop = log.scrollHeight;
    clearTimeout(logTimer);
    if (held) logTimer = setTimeout(renderChat, 400);
  };
  return [() => draw(false), () => draw(true)];
}

/** A message on its way to harness: the owner's row, marked, at the log's end. */
function pendingEl(p) {
  const li = el("li", "msg you pending");
  li.append(el("span", "who", "You, sending…"), el("div", "text", p.text));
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
 * The owner's messages still on their way are its last rows. `mine`: the
 * owner has just sent one, so the log goes to its end; else it stays at its
 * end when it was there, and says so over its foot when a message came in
 * below what is being read.
 */
function renderChat(mine) {
  const log = $("log");
  const atEnd = logFar() < 40;
  const one = (sig, make) => [{ key: "state", sig, make }];
  const today = dayOf(Date.now() / 1000);
  const waiting = S.hist === "ok" ? S.pending.filter((x) => x.conv === S.conv).map((x) => ({ key: "p" + x.n, sig: x.text, make: () => pendingEl(x) })) : [];
  const rows = S.hist === "loading" ? (S.histSlow ? one("loading", () => el("li", "empty", "Loading…")) : [])
    : S.hist === "failed" ? one("failed", failedRow)
    : S.msgs.length + waiting.length === 0 ? one("none", () => el("li", "empty", "No messages yet."))
    : S.msgs.map((m) => {
      const it = msgItem(m);
      return { key: "m" + m.id, sig: JSON.stringify([m, it ? itemSig(it) : "", S.who.name, today]), make: () => msgEl(m) };
    }).concat(waiting);
  settled(...logDrawn(() => {
    // (only a message that is here still and has its outcome now: not one that scrolled out of the last fifty, nor another conversation's)
    if (S.hist === "ok") keepUsed(log, (box) => !S.msgs.some((m) => "m" + m.id === rowOf(box).dataset.key && !msgItem(m)));
    sync(log, rows);
    for (const d of log.querySelectorAll(".item .body")) fade(d);
  }, () => atEnd || mine === true));
  // what came in below the place being read
  const last = S.hist === "ok" && S.msgs.length ? S.msgs[S.msgs.length - 1].id : null;
  if (newest !== null && last !== null && logFar() >= 40) unread += S.msgs.filter((m) => m.id > newest).length;
  if (S.hist === "ok") newest = last === null ? 0 : Math.max(last, newest || 0);
  logFoot();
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
    S.msgs = h.messages || [];
    S.hist = "ok";
    // a message harness has by now is its own row, not one still on its way
    S.pending = S.pending.filter((x) => !(x.sent && x.conv === conv && S.msgs.slice(-8).some((m) => m.from === "you" && m.text === x.text)));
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

/** Opens the conversation `name`. `fromList`: pressed under Conversations. */
async function openConv(name, fromList) {
  // In one column the chat is above the lists, out of sight from them: the
  // page goes back to its first screen (the avatar, the chat, the message
  // field) and the focus to the chat's heading.
  if (fromList && window.matchMedia("(max-width: 900px)").matches) {
    if (keyed || reducedMotion) window.scrollTo(0, 0);
    else glide(() => window.scrollTo({ top: 0, behavior: "smooth" }));
    $("chatTitle").focus({ preventScroll: true });
  }
  // the one that is open, and shown: nothing more to do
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

// The message field: one line, growing with its lines to five. Enter sends,
// Shift+Enter starts a new line; the line breaks of what is typed or pasted
// are sent as they are.
function fieldHeight() {
  const f = $("msg");
  f.style.height = "";
  if (f.scrollHeight > f.clientHeight + 1) f.style.height = Math.min(f.scrollHeight, 140) + "px";
}
$("msg").addEventListener("input", () => {
  fieldHeight();
  sendOff();
});
$("msg").addEventListener("keydown", (e) => {
  if (e.key !== "Enter" || e.shiftKey || e.isComposing) return;
  e.preventDefault();
  sendMessage();
});
addEventListener("resize", fieldHeight);

$("compose").addEventListener("submit", (e) => {
  e.preventDefault();
  sendMessage();
  // (a press on Send leaves the focus on it: back to the field, for the next message)
  $("msg").focus();
});

let pendingN = 0;
/**
 * Sends what is in the message field. It is in the chat at once, marked as
 * on its way, until harness has it (its own row then takes the marked one's
 * place). Not sent, it is back in the field, before anything typed since,
 * and the reason is said.
 */
async function sendMessage() {
  const input = $("msg");
  const text = input.value.trim();
  if (!text || noSend()) return;
  input.value = "";
  fieldHeight();
  sendOff();
  note("composeNote", "");
  const mine = { n: ++pendingN, conv: S.conv, text, sent: false };
  S.pending.push(mine);
  renderChat(true);
  const drop = () => {
    const i = S.pending.indexOf(mine);
    if (i >= 0) S.pending.splice(i, 1);
    return i >= 0;
  };
  try {
    await post("send", { conv: mine.conv, text });
    mine.sent = true;
    // harness's own row comes with the feed; should the feed be slow, the history has it
    setTimeout(() => {
      if (S.pending.includes(mine)) loadHistory(false).then(() => drop() && renderChat());
    }, 3000);
  } catch (err) {
    drop();
    renderChat();
    input.value = input.value ? text + " " + input.value : text;
    fieldHeight();
    sendOff();
    if (err instanceof SignedOut) setLink("out");
    else note("composeNote", "Not sent: " + ended(err.message), true);
  }
}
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
    // (not kept: the button and the window are as they were)
    S.settings.float = !on;
    renderHeader();
    sayFloat();
    if (!(err instanceof SignedOut)) note("composeNote", notChanged(err), true);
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
    if (err instanceof SignedOut) setLink("out");
    else note("composeNote", "Not changed: " + ended(err.message), true);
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
  bubble.classList.toggle("pop", e.detail > 0);
});

// past the top bar and the chat, to what waits: the heading, never an answer
$("skipNeeds").addEventListener("click", (e) => {
  e.preventDefault();
  $("needsH").scrollIntoView({ block: "start" });
  $("needsH").focus({ preventScroll: true });
});

// A screen reader hears a new reply once, whole, when it arrives; the log
// itself says nothing.
let saidTimer = 0;
function announce(m) {
  const p = $("said");
  const text = m.text.length > 600 ? m.text.slice(0, 600) + "…" : m.text;
  clearTimeout(saidTimer);
  p.textContent = "";
  saidTimer = setTimeout(() => { p.textContent = (S.who.name || "Gweyn Harness") + " said: " + text; }, 60);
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
  $("captionText").textContent = m.say || m.text;
  renderCard();
  try {
    if (S.settings.speak === "browser") {
      await voice().speak({ text: m.say || m.text, browser: true });
    } else {
      const r = await fetch(API + "speech", { method: "POST", credentials: "same-origin", headers: { "content-type": "application/json" }, body: JSON.stringify({ id: m.id }) }).catch(() => {
        // (the browser's own words for this say nothing)
        throw new NoAnswer(AWAY);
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
  liveSaid = "";
  try {
    await post("send", { conv: S.live.conv, text: "/live stop", control: true });
  } catch (err) {
    if (err instanceof SignedOut) setLink("out");
    else {
      const said = liveSaid = "Not stopped: " + ended(err.message);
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
  let ticking = 0;
  // ended by the two-minute limit, not by the owner
  let full = false;
  const idle = () => {
    clearTimeout(limit);
    clearInterval(ticking);
    stream.getTracks().forEach((t) => t.stop());
    recorder = null;
    $("micBtn").setAttribute("aria-pressed", "false");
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
    note("composeNote", full ? "Stopped at 2 minutes. Transcribing…" : "Transcribing…");
    try {
      await api("voice?conv=" + encodeURIComponent(conv), { method: "POST", headers: { "content-type": type }, body: blob });
      note("composeNote", full ? "Sent after 2 minutes." : "");
    } catch (err) {
      if (!(err instanceof SignedOut)) note("composeNote", "Not sent: " + ended(err.message), true);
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
  // Said in words, not by the button's colour alone, with the time it has
  // run (the time is not read out second by second: it is beside the words).
  note("composeNote", brief ? "Recording while the key is held…" : "Recording…");
  const time = el("span", null, " 0:00");
  time.setAttribute("aria-hidden", "true");
  $("composeNote").append(time);
  ticking = setInterval(() => {
    const sec = Math.floor((Date.now() - started) / 1000);
    time.textContent = " " + Math.floor(sec / 60) + ":" + String(sec % 60).padStart(2, "0");
  }, 1000);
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
    S.avatarError = /^The portrait didn't load/.test(why) ? why : "The portrait didn't load: " + why;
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
  answersOver(asked);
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
        if (S.msgs.length > 50) S.msgs.shift();
        // the owner's own message, sent from here: harness's row takes the place of the one marked as on its way
        const mine = m.from === "you" ? S.pending.findIndex((x) => x.conv === ev.conv && x.text === m.text) : -1;
        if (mine >= 0) S.pending.splice(mine, 1);
        renderChat(mine >= 0);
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

// ---- what came of a change is said at its setting, inside the dialog. A
// refusal stays until the next attempt there, in the room kept under the
// setting, so its coming moves nothing. "Saving…" (a save that takes over
// 300 ms) and "Saved." (gone after a while) are a tag on the thing itself.
const SAVING = "Saving…";
const saidTimers = new Map();
function tell(id, text, bad) {
  clearTimeout(saidTimers.get(id));
  const p = $(id);
  p.classList.remove("whole", "todo", "cut");
  note(id, text, bad);
  p.classList.toggle("ok", !!text && !bad);
  place(p);
  if (text && bad) cut(p);
  if (text && !bad && text !== SAVING) saidTimers.set(id, setTimeout(() => tell(id, ""), 4000));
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
 * line's coming never does.
 */
function cut(p) {
  if (!p.parentElement.classList.contains("setting") || p.scrollHeight <= p.clientHeight + 1) return;
  const more = el("button", "link more", "Show all");
  more.type = "button";
  more.addEventListener("click", () => { more.textContent = p.classList.toggle("whole") ? "Show less" : "Show all"; });
  p.classList.add("cut");
  p.append(more);
}

/** A save that takes more than 300 ms says so where "Saved." will be. The call it returns ends that. */
function slow(at) {
  const t = setTimeout(() => tell(at, SAVING), 300);
  return () => {
    clearTimeout(t);
    if ($(at).textContent === SAVING) tell(at, "");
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

/**
 * A choice (radios, a list) saved as it is made; what came of it goes in the
 * line `at`. `send` posts it and notes it in S; refused, `back` shows what
 * harness has again.
 */
async function saveChoice(at, send, back) {
  tell(at, "");
  saving.set(at, (saving.get(at) || 0) + 1);
  const done = slow(at);
  let refused = false;
  try {
    await send();
    done();
    tell(at, "Saved.");
  } catch (e) {
    done();
    refused = true;
    if (!(e instanceof SignedOut)) tell(at, e.message, true);
  }
  saving.set(at, saving.get(at) - 1);
  if (refused) back();
  await loadState();
}

/** A field the page leaves as it is: the owner is in it, or it holds a refused value still to be corrected. */
const leftAlone = (input) => document.activeElement === input || input.getAttribute("aria-invalid") === "true";

/** A value longer than its field is cut with an ellipsis; its tooltip then holds it whole. */
const cutTitle = (input) => { input.title = document.activeElement !== input && input.scrollWidth > input.clientWidth + 1 ? input.value : ""; };

// Each single-line field of Settings: how to give up the edit in it (Escape)
const dropOf = new Map();

/**
 * A single-line field. It is saved when it is left by Tab or the pointer,
 * or on Enter: `now` is what harness has, `send` posts the new value.
 * Refused, what was typed stays in the field, marked, with harness's
 * sentence under it, until the next attempt. Escape is no way of saving:
 * it drops the edit (dropEdit), and from then until the field has the
 * focus again nothing it fires posts anything, in whatever order a web
 * view sends blur, change and the dialog's cancel.
 */
function savedOnChange(id, at, now, send) {
  const input = $(id);
  let dropped = false;
  let going = null; // the value on its way to harness, or taken and not yet in the state
  const commit = async () => {
    const v = input.value.trim();
    if (dropped || v === going) return;
    tell(at, "");
    input.removeAttribute("aria-invalid");
    if (v === now()) return;
    going = v;
    const done = slow(at);
    try {
      await send(v);
      done();
      tell(at, "Saved.");
    } catch (e) {
      done();
      going = null;
      if (e instanceof SignedOut) return;
      input.setAttribute("aria-invalid", "true");
      return tell(at, e.message, true);
    }
    await loadState();
    going = null;
  };
  input.addEventListener("change", commit);
  input.addEventListener("keydown", (e) => { if (e.key === "Enter" && !e.isComposing) commit(); });
  input.addEventListener("focus", () => { dropped = false; input.title = ""; });
  input.addEventListener("blur", () => cutTitle(input));
  // typing again takes "Saved." away; a refusal stays to be read
  input.addEventListener("input", () => {
    dropped = false;
    if ($(at).classList.contains("ok")) tell(at, "");
  });
  dropOf.set(input, () => {
    dropped = true;
    input.value = now();
    input.removeAttribute("aria-invalid");
    tell(at, "");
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

// A list changed with the keyboard and not saved yet: its timer, and how to save or drop the change
const waiting = new Map();

/**
 * A list (a select) saved as it is chosen from: `go` saves, `drop` shows
 * what harness has again. Changed with the keyboard it is saved 600 ms
 * after the last change, on Enter, or when it is left: where an arrow key
 * on a closed list changes its value (Windows, Linux), walking down the
 * list must not switch to every option on the way.
 */
function listChanged(sel, go, drop) {
  const had = waiting.get(sel);
  if (had) clearTimeout(had.timer);
  waiting.delete(sel);
  if (!keyed) return go();
  const w = { drop: () => { clearTimeout(w.timer); waiting.delete(sel); drop(); } };
  w.fire = () => {
    clearTimeout(w.timer);
    if (waiting.get(sel) !== w) return;
    waiting.delete(sel);
    go();
  };
  w.timer = setTimeout(w.fire, 600);
  waiting.set(sel, w);
}
for (const id of ["sysProvider", "speakSel"]) {
  const fire = () => { const w = waiting.get($(id)); if (w) w.fire(); };
  $(id).addEventListener("blur", fire);
  $(id).addEventListener("keydown", (e) => { if (e.key === "Enter") fire(); });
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
  // sent before the page starts to change: a cross-fade of the whole page must not hold the save back
  const sent = look(() => post("settings", { theme: choice }));
  showTheme(choice);
  const done = $("settings").open ? slow("themeOutcome") : () => {};
  try {
    await sent;
    done();
    if (S.settings) S.settings.theme = choice;
    tell("themeOutcome", $("settings").open ? "Saved." : "");
    if (themeSaid && $("composeNote").textContent === themeSaid) note("composeNote", "");
    themeSaid = "";
  } catch (e) {
    done();
    if (e instanceof SignedOut) return;
    showTheme(was);
    // said where the press was: in Settings while it is open, else under the chat
    themeSaid = $("settings").open ? "" : notChanged(e);
    if ($("settings").open) tell("themeOutcome", e.message, true);
    else note("composeNote", themeSaid, true);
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
  const to = avatarSize() === "small" ? "Large portrait" : "Small portrait";
  $("stageBtn").setAttribute("aria-label", to);
  $("stageBtn").title = to;
}

function showAvatarSize(size) {
  const root = document.documentElement;
  if (avatarSize() === size) return renderStageBtn();
  const apply = () => {
    if (sizeGoing === size) sizeGoing = "";
    // the log stays at its end if it was there; a place being read further up stays
    const atEnd = logAtEnd;
    root.dataset.avatar = size;
    renderStageBtn();
    if (atEnd) $("log").scrollTop = $("log").scrollHeight;
    fitStage();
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
  const sent = look(() => post("settings", { avatar_size: size }));
  showAvatarSize(size);
  const done = $("settings").open ? slow("sizeOutcome") : () => {};
  try {
    await sent;
    done();
    if (S.settings) S.settings.avatar_size = size;
    renderSizeChoice();
    tell("sizeOutcome", $("settings").open ? "Saved." : "");
  } catch (e) {
    done();
    if (e instanceof SignedOut) return;
    showAvatarSize(was);
    renderSizeChoice();
    // said where the press was: in Settings while it is open, else under the chat
    if ($("settings").open) tell("sizeOutcome", e.message, true);
    else note("composeNote", notChanged(e), true);
  }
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
  for (const x of tabs) {
    const on = x === tab;
    x.setAttribute("aria-selected", String(on));
    x.tabIndex = on ? 0 : -1;
    $(x.getAttribute("aria-controls")).hidden = !on;
  }
  // (a field's width is known only once its pane shows: a value cut there gets its tooltip now, a line cut there its "Show all")
  for (const f of $(tab.getAttribute("aria-controls")).querySelectorAll('input[type="text"]')) cutTitle(f);
  for (const line of $(tab.getAttribute("aria-controls")).querySelectorAll(".setting > .bad:not([hidden]):not(.cut)")) cut(line);
  // a pane opens at its top
  $("settingsBody").scrollTop = 0;
  if (scroller() === $("settings")) $("settings").scrollTop = Math.min($("settings").scrollTop, $("settings").querySelector(".dlg-head").offsetHeight + 24);
  if (focus) tab.focus();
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
  wordsSaid();
}

// each field of Details: its line, the POST's name for it, the state's
const whoFields = [["whoName", "whoOutcome", "name", "own_name"], ["whoAddress", "whoAddressOutcome", "address", "address"], ["whoLanguage", "whoLanguageOutcome", "language", "language"]];
for (const [id, at, key, has] of whoFields) {
  savedOnChange(id, at, () => S.who[has] || "", (v) => post("personality", { [key]: v }));
}
// a name as long as it may be: the limit is said under it, where the next letter did not go
for (const id of ["whoName", "whoAddress"]) {
  $(id).addEventListener("input", () => { $(id + "Hint").hidden = $(id).value.length < $(id).maxLength; });
  $(id).addEventListener("blur", () => { $(id + "Hint").hidden = true; });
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
// "Save words" pressed and harness not answered yet; harness's refusal of the
// words in the field; Settings asked to close with words not saved
let wordsGoing = false;
let wordsRefused = "";
let wordsAsked = false;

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
 * was asked with words not saved. "Saving…" and "Saved." are tell()'s.
 */
function wordsSaid() {
  const p = $("whoWordsOutcome");
  const changed = wordsChanged();
  const drop = $("whoWordsDrop");
  // gone with the focus on it, the focus goes to the words
  if (!changed && document.activeElement === drop) $("whoWords").focus();
  drop.hidden = !changed;
  if (wordsGoing) return;
  if (!changed) {
    wordsRefused = "";
    wordsAsked = false;
    if (!p.classList.contains("ok")) tell("whoWordsOutcome", "");
    return;
  }
  // (asked to close, that is answered first; harness's refusal is there again at the next keystroke)
  const text = wordsAsked ? "Not saved. Save or discard first." : wordsRefused || "Not saved";
  if (p.textContent === text) return;
  tell("whoWordsOutcome", wordsRefused || wordsAsked ? text : "", true);
  if (wordsRefused || wordsAsked) return;
  note("whoWordsOutcome", text);
  p.classList.add("todo");
}

$("whoWords").addEventListener("input", () => {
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
  wordsAsked = false;
  // a press on a button is answered at once
  tell("whoWordsOutcome", SAVING);
  try {
    await post("personality", { words });
  } catch (e) {
    wordsGoing = false;
    tell("whoWordsOutcome", "");
    // refused: what was typed stays, with harness's sentence beside the button
    if (!(e instanceof SignedOut)) wordsRefused = e.message;
    return wordsSaid();
  }
  wordsGoing = false;
  S.who.words = words;
  // what the field holds is what harness has now
  if (field.value.trim() === words) wordsPut = field.value;
  tell("whoWordsOutcome", "Saved.");
  wordsSaid();
  await loadState();
}).then(wordsBtn));
// Discard: the field holds what harness has again
$("whoWordsDrop").addEventListener("click", () => {
  const field = $("whoWords");
  field.value = S.who.words || "";
  wordsPut = field.value;
  wordsRefused = "";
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

function renderSystem() {
  const sys = S.settings.system || {};
  $("sysVersion").textContent = S.version || "";
  $("sysHome").textContent = sys.home || "";
  const sel = $("sysProvider");
  // the list is the elements it is until the providers change; never built under the focus
  if (rebuilt(sel, sys.providers || [])) {
    for (const p of sys.providers || []) {
      const o = el("option", null, providerName(p.name) + (p.key ? "" : " (no key)"));
      o.value = p.name;
      sel.append(o);
    }
    sel.value = sys.provider || "";
  }
  if (document.activeElement !== sel && !busy("sysProviderOutcome") && !waiting.has(sel)) sel.value = sys.provider || "";
  // never under the owner's typing, nor over a refused value still to be corrected
  for (const [id, , key] of sysFields) {
    if (!leftAlone($(id))) {
      $(id).value = sys[key] || "";
      cutTitle($(id));
    }
  }
  // the provider harness runs with has no key: said in the room under the list (how keys are stored is behind the "i")
  const now = (sys.providers || []).find((p) => p.name === sys.provider);
  const noKey = !!now && !now.key;
  const lacks = noKey ? "No " + providerName(now.name) + " key is stored: model calls are refused." : "";
  if ($("sysNoKey").dataset.said !== lacks) {
    $("sysNoKey").dataset.said = lacks;
    $("sysNoKey").classList.remove("whole", "cut");
    $("sysNoKey").textContent = lacks;
    $("sysNoKey").hidden = !noKey;
    cut($("sysNoKey"));
  }
  const hours = S.quiet && S.quiet.hours ? S.quiet.hours : "";
  if (!leftAlone($("sysQuietIn"))) $("sysQuietIn").value = hours;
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

async function loadConnectors() {
  // until the first answer; a later load keeps the list that is there
  if (!connectors) note("connCount", "Loading…");
  let failed = "";
  try {
    connectors = await api("connectors");
    note("connNote", connectors.note || "", true);
  } catch (e) {
    if (!(e instanceof SignedOut)) failed = e.message;
  }
  loadFailed($("connFailed"), failed && "The connectors didn't load: " + ended(failed));
  renderConnectors();
}
retry("connAgain", loadConnectors, "tabConn");

// each state: what it is called, and how to change it, as a sentence with
// its command (every second part is a command)
const connStates = {
  off: ["Not connected", (c) => ["", "harness connect " + c.name, " turns it on."]],
  on: ["Connected", (c) => ["", "harness disconnect " + c.name, " turns it off."]],
  signed_in: ["Connected, signed in", (c) => ["", "harness disconnect " + c.name, " turns it off."]],
  not_signed_in: ["In mcp.ini, not signed in", (c) => ["", "/connect " + c.name, " in the chat, or ", "harness mcp login " + c.name, ", signs it in."]],
  token_stored: ["Connected, token stored", (c) => ["", "harness disconnect " + c.name, " turns it off."]],
  no_token: ["In mcp.ini, token not stored", (c) => ["", "harness secret add " + (c.token || c.name), " stores the token."]],
};
// in mcp.ini but not finished: a sign-in or a token is still to come
const connTodo = ["not_signed_in", "no_token"];

function renderConnectors() {
  const list = $("connList");
  list.textContent = "";
  const all = connectors ? connectors.entries || [] : [];
  // the filter is there when there is a list to filter
  $("connFind").hidden = all.length === 0;
  $("connEmpty").hidden = true;
  if (!connectors) return note("connCount", "");
  const on = all.filter((c) => c.state !== "off").length;
  put($("connCount"), all.length === 0 ? "" : all.length + (all.length === 1 ? " connector" : " connectors") + " · " + on + " connected");
  $("connCount").hidden = all.length === 0;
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
    withCommands(line, how(c));
    li.append(head, el("p", "fine", c.about + (c.local ? " Runs on this computer." : "")), line);
    list.append(li);
  }
  const none = all.length === 0 ? "No connectors yet." : shown.length === 0 ? "No connector matches." : "";
  put($("connEmpty"), none);
  $("connEmpty").hidden = !none;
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
  let failed = "";
  try {
    changes = await api("changes");
    note("chgFail", changes.note || "", true);
  } catch (e) {
    if (!(e instanceof SignedOut)) failed = e.message;
  }
  loadFailed($("chgFailed"), failed && "The changes didn't load: " + ended(failed));
  renderChanges(outcome);
}
retry("chgAgain", loadChanges, "tabChanges");

/**
 * What came of an Undo goes in its change's own row, under the change; one
 * row speaks at a time (the line is #chgNote while it does). No row or no
 * text takes it away. A row's Undo is described by its change, and by this
 * line while it is there.
 */
function rowSays(li, text, bad) {
  const was = $("chgNote");
  if (was) {
    was.hidden = true;
    was.textContent = "";
    was.removeAttribute("id");
    const b = was.parentElement.querySelector("button");
    if (b) b.setAttribute("aria-describedby", "chgWhat" + was.parentElement.dataset.n);
  }
  if (!li || !text) return;
  li.querySelector(".outcome").id = "chgNote";
  note("chgNote", text, bad);
  const b = li.querySelector("button");
  if (b) b.setAttribute("aria-describedby", "chgWhat" + li.dataset.n + " chgNote");
}

// the Undo that asked and waits for its second press: how to let it go (Escape, or leaving it)
let armedUndo = null;

const monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

/** "8 Dec 14:02", in harness's time. */
function dayClock(at) {
  const d = new Date((at + S.offset * 60) * 1000);
  return d.getUTCDate() + " " + monthNames[d.getUTCMonth()] + " " + clock(at);
}

/**
 * Undo for change `c` (`what` is the change's sentence in its row). The
 * first press asks: the button is marked and a tag on the row's corner,
 * over it, says "Press again to undo."; nothing in the list moves or
 * changes its size. The second press undoes. Leaving the button, or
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
  const off = () => ask(false);
  const ask = (on, going) => {
    armed = on;
    b.classList.toggle("armed", on);
    const tag = b.closest("li") && b.closest("li").querySelector(".ask");
    if (tag) {
      put(tag, on ? "Press again to undo." : going ? "Undoing…" : "");
      tag.hidden = !on && !going;
    }
    if (on) armedUndo = off;
    else if (armedUndo === off) armedUndo = null;
  };
  b.addEventListener("click", () => once(b, async () => {
    if (!armed) {
      rowSays(null);
      return ask(true);
    }
    // a press on a button is answered at once
    ask(false, true);
    let outcome = null;
    try {
      const d = await post("change-undo", { n: c.n });
      outcome = { said: d.said, ok: d.ok };
    } catch (e) {
      ask(false);
      if (e instanceof SignedOut) return;
      outcome = { said: e.message, ok: false };
    }
    // said in this change's row; the focus stays with the row when it was here
    outcome.n = c.n;
    outcome.focus = document.activeElement === b;
    loadChanges(outcome);
  }));
  // leaving it takes the question back
  b.addEventListener("blur", () => { if (armed) ask(false); });
  return b;
}

function renderChanges(outcome) {
  const list = $("chgList");
  const rowOf = (n) => list.querySelector('li[data-n="' + n + '"]');
  // the row an Undo was pressed in stays where it is, whatever comes in above it
  const was = outcome && rowOf(outcome.n) ? rowOf(outcome.n).getBoundingClientRect().top : null;
  list.textContent = "";
  armedUndo = null;
  $("chgEmpty").hidden = true;
  if (!changes) return note("chgCount", "");
  const all = changes.changes || [];
  // a count, and the order
  put($("chgCount"), all.length === 0 ? "" : (all.length >= 100 ? "The newest 100 changes" : all.length + (all.length === 1 ? " change" : " changes")) + " · newest first");
  $("chgCount").hidden = all.length === 0;
  $("chgEmpty").hidden = all.length > 0;
  for (const c of all) {
    const li = el("li");
    li.dataset.n = c.n;
    const head = el("div", "conn-head");
    // its number, as harness's sentences name it, its time, and when it was undone: facts in a row over the sentence
    const facts = el("span", "chg-meta", "Change " + c.n + " · ");
    facts.append(el("span", "at", when(c.at)));
    if (c.undone_at) facts.append(" · Undone ", el("span", "at", when(c.undone_at)));
    const what = el("span", "chg-what", /[.!?]$/.test(c.said) ? c.said : c.said + ".");
    what.id = "chgWhat" + c.n;
    const words = el("div", "chg-text");
    words.append(facts, what);
    head.append(words);
    if (!c.undone_at && c.undo) head.append(undoButton(c, what));
    // what came of its Undo (a line under the change), and what its Undo asks (a tag on the row's corner)
    const said = el("p", "outcome");
    const tag = el("p", "ask");
    for (const p of [said, tag]) {
      p.setAttribute("role", "status");
      p.hidden = true;
    }
    li.append(head, said, tag);
    list.append(li);
  }
  if (!outcome) return;
  const row = rowOf(outcome.n);
  // its change is not among the newest 100 any more: said above the list
  if (!row) return note("chgFail", outcome.said, !outcome.ok);
  rowSays(row, outcome.said, !outcome.ok);
  if (was !== null) scroller().scrollTop += row.getBoundingClientRect().top - was;
  if (!outcome.focus) return;
  // the pressed button went with the old list: the focus goes to this row's Undo, or to what it said
  const to = row.querySelector("button") || $("chgNote");
  if (to.tagName !== "BUTTON") to.tabIndex = -1;
  to.focus();
}

// ---- System: each change is posted by itself; what came of it goes beside its field
$("sysProvider").addEventListener("change", () => {
  const sel = $("sysProvider");
  const has = () => (S.settings.system || {}).provider || "";
  const back = () => { sel.value = has(); };
  listChanged(sel, () => {
    const to = sel.value;
    // walked through the list and back to where it was: nothing to save
    if (to === has()) return;
    saveChoice("sysProviderOutcome", async () => {
      await post("system", { provider: to });
      if (S.settings.system) S.settings.system.provider = to;
    }, back);
  }, back);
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
      r.addEventListener("change", () => { if (r.checked) pickAvatar(name); });
      const words = el("span");
      words.append(el("span", "name", name === "none" ? "None" : name));
      if (shown[i - 1]) words.append(el("span", "kind", shown[i - 1]));
      lab.append(r, words);
      box.append(lab);
    }
  }
  // one that isn't there is drawn as no portrait
  const chosen = names.includes(S.settings.avatar) ? S.settings.avatar : "none";
  if (!busy("avatarOutcome")) for (const r of box.querySelectorAll("input")) r.checked = r.value === chosen;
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
  if (document.activeElement !== sel && !busy("speakOutcome") && !waiting.has(sel)) sel.value = S.settings.speak;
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
  const at = (x) => providerName(x.name) + (x.host ? " (" + x.host + ")" : "");
  const before = all.length === 0 ? "" : "Choosing " + (all.length === 1 ? at(all[0]) : "a provider (" + all.map(at).join(", ") + ")") + " sends replies to it to be read aloud.";
  const noKey = !!sp && !sp.key;
  if (noKey) withCommands(p, ["No " + providerName(v) + " key is stored (", "harness secret add " + sp.secret, ")."]);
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
  // seen before choosing, not only once chosen; it names the choice it is about
  put($("speakFreeWho"), all.filter((x) => x.api === "gemini").map((x) => providerName(x.name)).join(", "));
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
  const sel = $("speakSel");
  const back = () => {
    sel.value = S.settings.speak;
    speakWhere();
  };
  // where replies go is said at once: the choice applies at once
  speakWhere();
  listChanged(sel, () => {
    const to = sel.value;
    // walked through the list and back to where it was: nothing to save
    if (to === S.settings.speak) return;
    saveChoice("speakOutcome", async () => {
      await post("settings", { speak: to });
      S.settings.speak = to;
    }, back);
  }, back);
});

for (const [id, at, key] of [["speakModel", "speakModelOutcome", "speak_model"], ["speakVoice", "speakVoiceOutcome", "speak_voice"]]) {
  savedOnChange(id, at, () => S.settings[key] || "", (v) => post("settings", { [key]: v }));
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
 * marked, with the reason under it.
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
  put($("upNameHint"), typed === "butler" ? "“butler” is the built-in portrait's name." : typed === "none" ? "“none” means no portrait." : "a-z, 0-9 and -." + (typed.length >= $("upName").maxLength ? " Up to 32 characters." : ""));
  $("upNameHint").classList.toggle("bad", refused);
  const photo = (id) => ($(id).files.length === 1 ? "" : "a photo");
  const upNeeds = fit ? [typed && name ? "" : "a name", photo("upFile"), ticked ? "" : "the tick"].filter(Boolean) : ["the fit files"];
  const closedNeeds = fit ? [name ? "" : "a portrait of your own", photo("closedFile"), ticked ? "" : "the tick above"].filter(Boolean) : ["the fit files"];
  for (const [b, why, list] of [["upBtn", "upWhy", upNeeds], ["closedBtn", "closedWhy", closedNeeds]]) {
    $(b).disabled = list.length > 0;
    $(b).setAttribute("aria-describedby", why);
    put($(why), needs(list));
  }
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

// Upload and "Add the photo" are never disabled while they work (a disabled
// button loses the focus): presses meanwhile are let go. Without a name, a
// photo or the tick they are off, and the line beside them says what they
// wait for (gateUploads); a photo of another kind or size is refused here.
$("upBtn").addEventListener("click", () => once($("upBtn"), async () => {
  const name = targetName();
  const file = $("upFile").files[0];
  const why = checkPhoto(file);
  if (why || !name || !$("upConsent").checked) return note("upOutcome", why, true);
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
  const why = checkPhoto(file);
  if (why || !name || !$("upConsent").checked) return note("fitOutcome", why, true);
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
  bubble.style.minHeight = "";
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
 * keyboard can reach it. Its edge never runs through a line of words or a
 * control (snapBubble). Opened with the pointer it grows from its "i"
 * (`grow`); from the keyboard it is there at once.
 */
function openBubble(b, grow) {
  closeBubble();
  const dlg = scroller();
  // (its "i" is in view: a press or the focus has brought it there; anything else that opens it does so first)
  b.scrollIntoView({ block: "nearest" });
  const bubble = $(b.getAttribute("aria-controls"));
  const view = dlg.getBoundingClientRect();
  // where the pane's own content ends and how much further it scrolls, before the bubble is in it
  let end = view.top + dlg.clientTop + dlg.scrollHeight - dlg.scrollTop;
  const further = dlg.scrollHeight - dlg.clientHeight - dlg.scrollTop;
  bubble.hidden = false;
  b.setAttribute("aria-expanded", "true");
  bubbleOf = b;
  // the room there is: from under the tabs to the dialog's foot
  const top = Math.max(view.top, $("settings").querySelector(".tabs").getBoundingClientRect().bottom) + 8;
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
    scrollsInItself(bubble, b, Math.max(96, Math.min(low, end - 8) - box.top));
  }
  if (above) {
    const at = bubble.previousElementSibling.getBoundingClientRect();
    box = bubble.getBoundingClientRect();
    bubble.style.marginTop = parseFloat(getComputedStyle(bubble).marginTop) + (at.top - 6 - box.height - box.top) + "px";
  }
  if (!bubble.style.maxHeight) snapBubble(bubble, b, above, top, Math.min(low, end - 8));
  box = bubble.getBoundingClientRect();
  const from = b.getBoundingClientRect();
  bubble.style.transformOrigin = Math.round(from.left + from.width / 2 - box.left) + "px " + (above ? "100%" : "0");
  bubble.classList.toggle("pop", grow);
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
 * A bubble's free edge never runs through a line of words, a control or a
 * row: it lies in the air between two of them. Above its "i" the bubble's
 * top goes up to just over what it would cut; under it its foot goes down
 * to just under what it would cut (the bubble is then a little taller than
 * its words). Where `top` or `low` leave no room for that within a row or
 * two, the edge goes the other way instead and the bubble scrolls in
 * itself.
 */
function snapBubble(bubble, b, above, top, low) {
  const pane = bubble.closest(".pane");
  if (!pane) return;
  const first = bubble.getBoundingClientRect();
  // what the edge at `y` would run through: [the highest top, the lowest foot] of them, or null
  const cutAt = (y, box) => {
    let hit = null;
    for (const e of pane.querySelectorAll("legend, h3, summary, label, p, li, dt, dd, textarea, button, .lab, .setting")) {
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
  const move = (to) => {
    const box = bubble.getBoundingClientRect();
    if (above) bubble.style.marginTop = parseFloat(getComputedStyle(bubble).marginTop) - (box.top - to) + "px";
    return above ? box.bottom - to : to - box.top;
  };
  let to = above ? first.top : first.bottom;
  for (let pass = 0; pass < 4; pass++) {
    const hit = cutAt(to, first);
    if (!hit) break;
    to = above ? hit[0] - 1 : hit[1] + 1;
  }
  if (to === (above ? first.top : first.bottom)) return;
  if (!cutAt(to, first) && (above ? to >= top : to <= low) && Math.abs(to - (above ? first.top : first.bottom)) <= 72) {
    bubble.style.minHeight = move(to) + "px";
    return;
  }
  // the other way: shorter, to the near side of what it would cut, and scrolling in itself
  const hit = cutAt(above ? first.top : first.bottom, first);
  to = above ? hit[1] + 1 : hit[0] - 1;
  if (cutAt(to, first) || (above ? first.bottom - to : to - first.top) < 96) return;
  scrollsInItself(bubble, b, move(to));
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
// What the keyboard comes to in the pane shows whole, with the room kept
// under it (a text field alone would show only as far as its caret). A
// press with the pointer scrolls nothing: nothing shifts under it.
$("settingsBody").addEventListener("focusin", (e) => {
  if (keyed && e.target.matches("input, select, textarea, button, summary")) e.target.scrollIntoView({ block: "nearest" });
});
// a bubble whose "i" has been scrolled out of the pane's view is shut: Escape then has nothing unseen to shut first
for (const s of [$("settings"), $("settingsBody")]) {
  s.addEventListener("scroll", () => {
    if (!bubbleOf || !$("settings").contains(bubbleOf)) return;
    const view = scroller().getBoundingClientRect();
    const at = bubbleOf.getBoundingClientRect();
    const top = Math.max(view.top, $("settings").querySelector(".tabs").getBoundingClientRect().bottom);
    if (at.bottom - 9 < top || at.top + 9 > view.bottom) closeBubble();
  }, { passive: true });
}

/**
 * Close, Escape, or a press beside the dialog: Settings closes. Not while
 * words typed in "Your own words" are not saved: then it stays, shows them,
 * and the line by "Save words" says why, with "Discard" beside it. True
 * when it closed.
 */
function closeSettings() {
  if (!wordsChanged() && !wordsGoing) {
    $("settings").close();
    return true;
  }
  wordsAsked = !wordsGoing;
  if ($("tabWho").getAttribute("aria-selected") !== "true") showTab($("tabWho"));
  wordsBtn();
  wordsSaid();
  $("whoWordsBtn").scrollIntoView({ block: "center" });
  $("whoWordsBtn").focus({ preventScroll: true });
  return false;
}

/**
 * Escape lets go of one thing at a time: an open bubble (the focus back on
 * its "i"), a filter's words, an Undo that asked. Then it means cancel: the
 * edit in progress in the field the focus is in is dropped (the field
 * shows what harness has again, and nothing is posted), and Settings closes.
 */
function escapeSettings() {
  if (bubbleOf) return closeBubble(true);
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
  if (e.key !== "Escape" || e.isComposing || !(bubbleOf || $("settings").open)) return;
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
  closeBubble();
  document.documentElement.classList.remove("modal", "gutter");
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
  if (!document.hidden) markSeen();
});

// What is over the two columns (the top bar) is as tall as its words make
// it, and so is what the chat holds besides its log (its heading, the
// message field, the line under it). The narrow layout needs
// both heights (--above and --chat-least in desk.css): there the avatar and
// the chat share what is left of the first screen.
{
  const cols = document.querySelector(".cols");
  const chat = document.querySelector(".chat");
  const above = () => {
    document.documentElement.style.setProperty("--above", cols.offsetTop + "px");
    document.documentElement.style.setProperty("--chat-least", chat.scrollHeight - document.querySelector(".log-box").offsetHeight + 72 + "px");
  };
  above();
  if (globalThis.ResizeObserver) {
    const seen = new ResizeObserver(above);
    for (const e of [document.querySelector(".top"), $("compose"), $("micWhere"), document.querySelector(".chat-head")]) seen.observe(e);
    // the stage's frame or its card changed size: the caption's place is found again
    const stage = new ResizeObserver(fitStage);
    for (const e of [$("card").parentNode, $("card")]) stage.observe(e);
  } else addEventListener("resize", () => { above(); fitStage(); });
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
