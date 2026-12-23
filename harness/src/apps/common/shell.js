// "Needs you" on harness's own pages: a control at the end of the header
// that says how many items are open, and the list it opens, laid over the
// page: every open inbox item, urgent ones first, then oldest first, each
// whole in a box of its own with its choices (and a text box where the
// item takes text). The list never opens by itself and pushes nothing, so
// the app in its frame keeps its place whatever comes and goes. An answer
// goes through the same call as Telegram's buttons and the terminal's
// keys; the first answer wins. Apps are in a frame below and cannot reach
// this. The same answer of harness's says how many urgent alerts nobody is
// on, and the owner's theme.
(function () {
  "use strict";
  var bar = document.getElementById("bar");
  var api = document.body.getAttribute("data-api");
  if (!bar || !api) return;
  var header = document.querySelector("header");
  // Each open item's box, by id. A box stays as it is while its item does:
  // what is typed in it, the focus and a text opened with "Show all" stay.
  var boxes = {};
  // each conversation's title, by its name, as harness last gave them
  var titles = {};
  // reads of the inbox that failed in a row, and the line that says so
  var misses = 0;
  var lost = null;
  // when a box last went and those under it moved up
  var moved = 0;
  var movedTimer = 0;
  // the list has been drawn once
  var drawn = false;
  // how many of harness's urgent alerts nobody is on yet (they may have no item)
  var alerts = 0;
  // the owner's theme, once it differs from the one this page came with
  var theme = "";
  // said in an item's box: harness wasn't there to take a press, and why
  // the other answers are off while its field holds text
  var AWAY = "harness isn't answering.";
  var UNREACHED = "The answer didn't reach harness.";
  var WORDED = "Send your words, or clear the field to use the other answers.";

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }

  // The characters that hide or reorder text: the same ones as in what
  // harness asks (`hides` and `takesSelector` in askshow.zig). A line end of
  // Windows and an emoji's selector after it stay as they are.
  var HIDDEN = /\r\n|[\u00a9\u00ae\u203c\u2049\u2122\u2139\u2194-\u21aa\u231a-\u23ff\u24c2\u25aa-\u27bf\u2934\u2935\u2b05-\u2b55\u3030\u303d\u3297\u3299\u{1f000}-\u{1faff}][\ufe0e\ufe0f]|([\u0000-\u0008\u000b-\u001f\u007f-\u009f\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180f\u200b-\u200f\u2028-\u202e\u2060-\u2064\u2066-\u206f\u2800\u3164\ufe00-\ufe0f\ufeff\uffa0\ufff9-\ufffb\u{1bca0}-\u{1bca3}\u{1d173}-\u{1d17a}\u{e0000}-\u{e007f}\u{e0100}-\u{e01ef}])/gu;

  // such a character's code, as harness writes it: "\u{202E}"
  function code(c) {
    var hex = c.codePointAt(0).toString(16).toUpperCase();
    while (hex.length < 4) hex = "0" + hex;
    return "\\u{" + hex + "}";
  }

  // `s` with each such character as its code
  function plain(s) {
    return String(s).replace(HIDDEN, function (all, hidden) {
      return hidden ? code(hidden) : all;
    });
  }

  // `s` written into `e`, each code in it in an element of its own. An
  // item's words come from harness with such characters as their codes, so
  // every code in them is marked, typed or not; what comes as it was typed
  // elsewhere (a name, an answer, harness's reasons) goes through `plain`.
  function mark(e, s) {
    e.textContent = "";
    String(s)
      .split(/(\\[ux]\{[0-9A-Fa-f]+\})/)
      .forEach(function (t, i) {
        if (t) e.append(i % 2 ? el("span", "spelled", t) : document.createTextNode(t));
      });
    return e;
  }

  // An element's words, shown-or-not and attributes are set only when they
  // change: a poll that brings nothing new touches nothing on the page.
  function setText(e, text) {
    if (e.textContent !== text) e.textContent = text;
  }
  function setHidden(e, yes) {
    if (e.hidden !== yes) e.hidden = yes;
  }
  function setAttr(e, name, value) {
    if (e.getAttribute(name) !== value) e.setAttribute(name, value);
  }

  function cap(s) {
    s = String(s || "");
    return s.charAt(0).toUpperCase() + s.slice(1);
  }

  // a private item's text comes as its size alone
  function words(v) {
    if (typeof v === "string") return v;
    return v && v.bytes != null ? "Private, " + v.bytes + " bytes" : "";
  }

  // What started an item's run, in words: "you", "the schedule “month-end”".
  function starter(by) {
    by = String(by || "owner");
    var colon = by.indexOf(":");
    if (by === "owner") return "you";
    return colon < 0 ? by : "the " + by.slice(0, colon) + " “" + by.slice(colon + 1) + "”";
  }

  // the conversation an item is in, by its title; main's is not said
  function where(it) {
    var name = String(it.conversation || "");
    return name && name !== "main" ? "in " + (titles[name] || name) : "";
  }

  // ---- the control in the header, and the list it opens ----

  var toggle = el("button", "needs");
  toggle.type = "button";
  toggle.id = "needsBtn";
  toggle.setAttribute("aria-expanded", "false");
  toggle.setAttribute("aria-controls", "bar");
  var urgentWord = el("span", "urg", "Urgent");
  urgentWord.hidden = true;
  var count = el("span", "count");
  toggle.append(urgentWord, el("span", "lbl", "Needs you"), count);
  if (document.createElementNS) {
    // the desk's chevron: it turns when the list is open
    var NS = "http://www.w3.org/2000/svg";
    var chev = document.createElementNS(NS, "svg");
    chev.setAttribute("class", "chev");
    chev.setAttribute("viewBox", "0 0 12 12");
    chev.setAttribute("fill", "none");
    chev.setAttribute("stroke", "currentColor");
    chev.setAttribute("stroke-width", "1.6");
    chev.setAttribute("stroke-linecap", "square");
    chev.setAttribute("aria-hidden", "true");
    var path = document.createElementNS(NS, "path");
    path.setAttribute("d", "M3 4.5l3 3 3-3");
    chev.append(path);
    toggle.append(chev);
  }
  if (header) header.append(toggle);
  var empty = el("p", "empty", "Nothing needs you.");
  var list = el("div", "list");
  bar.append(empty, list);
  bar.hidden = true;
  // an item or an alert that comes is said to a screen reader, the list closed or open
  var heard = el("p", "sr");
  heard.setAttribute("aria-live", "polite");
  if (bar.parentNode) bar.parentNode.insertBefore(heard, bar);

  function every(fn) {
    Object.keys(boxes).forEach(function (key) {
      fn(boxes[key]);
    });
  }

  // the open alerts, and how one is answered, in the desk's own words
  function alertsOpen(n) {
    return n === 1 ? "1 urgent alert open" : n + " urgent alerts open";
  }
  function alertsHow(n) {
    return n === 1 ? "Answer it in Telegram, or under Needs you when it asks." : "Answer them in Telegram, or under Needs you when they ask.";
  }

  // How many are open, on the control: as many as have a box in the list
  // (one that is closed and waits for its Dismiss is not), and "Urgent" in
  // words while an urgent one is, or an urgent alert nobody is on (the list
  // says so when it has no item). Returns the sentence.
  function tally() {
    var n = 0;
    var urgent = 0;
    every(function (b) {
      if (b.gone) return;
      n += 1;
      if (b.urgent) urgent += 1;
    });
    var loud = urgent > 0 || alerts > 0;
    var cls = "needs" + (loud ? " some urgent" : n ? " some" : "");
    var same = toggle.className === cls && count.textContent === (n ? String(n) : "");
    if (toggle.className !== cls) toggle.className = cls;
    setHidden(urgentWord, !loud);
    setText(count, n ? String(n) : "");
    setText(empty, alerts > 0 ? alertsOpen(alerts) + ". " + alertsHow(alerts) : "Nothing needs you.");
    if (!same) clear();
    var said = "Needs you: " + (n ? (n === 1 ? "1 open item" : n + " open items") + (urgent ? ", " + urgent + " urgent" : "") : "no open items") + (alerts > 0 ? ", " + alertsOpen(alerts) : "");
    setAttr(toggle, "aria-label", (loud ? "Urgent " : "") + said);
    return said;
  }

  // The list scrolls in itself when it is taller than the page: it fades
  // at its foot while there is more below.
  function fade() {
    bar.classList.toggle("more", bar.scrollTop + bar.clientHeight < bar.scrollHeight - 2);
  }

  // An item's text, and its draft, each past eight lines is folded, its
  // foot faded: "Show all" opens it in place and "Show less" folds it
  // again. (Measured where it is drawn: a list that is closed measures
  // nothing.)
  function fold(f) {
    f.text.classList.toggle("all", f.all);
    var over = f.all || f.text.scrollHeight - f.text.clientHeight > 1;
    setHidden(f.more, !over);
    setText(f.words, f.all ? "Show less" : "Show all");
    setAttr(f.more, "aria-expanded", f.all ? "true" : "false");
    f.text.classList.toggle("more", over && !f.all);
  }

  function refit() {
    if (bar.hidden) return;
    every(function (b) {
      b.folds.forEach(fold);
    });
    fade();
  }

  // A box is new, was made again, or went and those under it moved up, or
  // the list has just opened: for half a second no press is taken, from
  // the mouse, a finger or the keyboard alike (nothing can put a button
  // under a press already on its way), and the list shows it. `quiet`: the
  // same hold, not shown (the page's first drawing, with the list closed).
  function settle(quiet) {
    moved = Date.now();
    if (quiet) return;
    bar.classList.add("settling");
    clearTimeout(movedTimer);
    movedTimer = setTimeout(function () {
      bar.classList.remove("settling");
    }, 500);
  }

  // ---- nothing the list does by itself moves what the owner is on (as on the desk) ----

  function topOf(e) {
    return e.getBoundingClientRect().top;
  }

  // where the mouse or the pen is (a finger leaves no pointer behind)
  var pointerAt = null;
  function track(e) {
    pointerAt = e.pointerType === "mouse" || e.pointerType === "pen" ? [e.clientX, e.clientY] : null;
    if (pointerAt) leave();
  }
  document.addEventListener("pointermove", track, true);
  document.addEventListener("pointerover", track, true);
  if (document.documentElement) {
    document.documentElement.addEventListener("pointerleave", function () {
      if (!pointerAt) return;
      pointerAt = null;
      leave();
    });
  }

  // what is under the pointer
  function under() {
    return pointerAt && document.elementFromPoint(pointerAt[0], pointerAt[1]);
  }

  // the controls of the list that keep their place through a change it
  // makes by itself: the one the focus is on, and the one under the pointer
  function anchors() {
    var out = [];
    var a = document.activeElement;
    // (not a box the page put the focus on after a press of the mouse: nothing shows it)
    var unseen = a && a.matches(".item") && !a.matches(":focus-visible");
    if (a && list.contains(a) && !unseen) out.push(a);
    var hit = under();
    // (a closed item has a line where its answers were: its box is what the pointer is on)
    var on = hit && (hit.closest("button, input") || hit.closest(".item.gone"));
    if (on && out.indexOf(on) < 0 && list.contains(on)) out.push(on);
    return out;
  }

  // The room the list was given to keep a control in its place: above its
  // boxes and under them, in px, and how tall it may be.
  var lead = 0;
  var tail = 0;
  var roomTimer = 0;
  function room(above, under, tall) {
    lead = above;
    tail = under;
    list.style.marginTop = above ? above + "px" : "";
    list.style.marginBottom = under ? under + "px" : "";
    bar.style.maxHeight = tall ? "min(100%, " + tall + "px)" : "";
  }

  // `e` back to where it was: the list is scrolled by as much as it was
  // moved. Where it has nothing to scroll by: moved down, the list stays
  // `tall`, so that it scrolls; moved up, its boxes are set off by it.
  function back(e, was, tall) {
    var d = topOf(e) - was;
    if (Math.abs(d) < 0.5) return;
    if (d > 0 && lead) list.style.marginTop = (lead = Math.max(0, lead - d)) + "px";
    bar.scrollTop += topOf(e) - was;
    d = topOf(e) - was;
    if (d <= -0.5) list.style.marginTop = (lead -= d) + "px";
    if (d < 0.5) return;
    bar.style.maxHeight = "min(100%, " + tall + "px)";
    bar.scrollTop += d;
    d = topOf(e) - was;
    if (d < 0.5) return;
    list.style.marginBottom = (tail += d) + "px";
    bar.scrollTop += d;
  }

  // Runs `change`: something the list does by itself (an item that comes or
  // goes, a line of two rows). What the owner is on stays where it is on
  // screen, put back before anything is drawn. The room that took goes once
  // that moves nothing the owner is on (tried again shortly).
  function steady(change) {
    var held = [];
    var on = anchors();
    every(function (b) {
      on.forEach(function (e) {
        if (b.box.contains(e)) held.push({ e: e, was: topOf(e), key: b.key, at: b.controls.indexOf(e), words: !!b.input && e === b.input, box: topOf(b.box) });
      });
    });
    var tall = bar.offsetHeight;
    change();
    held.forEach(function (h) {
      if (list.contains(h.e)) return back(h.e, h.was, tall);
      // its box was made anew: the same control in the new one
      var b = boxes[h.key];
      var same = b && (h.words ? b.input || b.kept : b.controls[h.at]);
      if (same) back(same, h.was, tall);
      else if (b) back(b.box, h.box, tall);
    });
    clearTimeout(roomTimer);
    if (lead || tail || bar.style.maxHeight) {
      roomTimer = setTimeout(function () {
        settled(function () {
          room(0, 0, 0);
        });
      }, 400);
    }
    fade();
  }

  // Runs `change`, and holds the answers when it put one of them at another place.
  function watched(change) {
    var rows = [];
    every(function (b) {
      rows.push([b.row, topOf(b.row)]);
    });
    change();
    var went = rows.some(function (x) {
      return list.contains(x[0]) && Math.abs(topOf(x[0]) - x[1]) >= 2;
    });
    if (went) settle();
  }
  function settled(change) {
    watched(function () {
      steady(change);
    });
  }

  // The page itself moves the focus. While the hand is on the pointer (the
  // focus shows no ring) nothing scrolls: what is under the hand stays. A
  // focus that shows its ring is brought into view, and that is a move like
  // any other: the answers it moved are held. `still`: it is only put back,
  // or its place was just pressed: nothing scrolls either way.
  function go(e, still) {
    e.focus({ preventScroll: true });
    if (still || !list.contains(e) || !e.matches(":focus-visible")) return;
    watched(function () {
      e.scrollIntoView({ block: "nearest" });
    });
  }

  // The item the first press of a double click was on ("": none). The
  // presses that follow it answer no other: where the list moved between
  // the two, the second is not one the owner chose. (The next first press
  // counts anew; a key carries no count.)
  var first = "";
  document.addEventListener("mousedown", function (e) {
    if (e.detail > 1) return;
    first = "";
    every(function (b) {
      if (b.box.contains(e.target)) first = b.key;
    });
  }, true);
  function stray(e, b) {
    return !!e && e.detail > 1 && first !== b.key;
  }

  // The list opened or closed. It opens only from its control: never by
  // itself, so nothing appears under a press aimed at the app.
  function show(yes, pointer) {
    bar.hidden = !yes;
    toggle.setAttribute("aria-expanded", yes ? "true" : "false");
    bar.classList.toggle("pop", yes && !!pointer);
    // (the room it was given is of the drawing that is over)
    clearTimeout(roomTimer);
    room(0, 0, 0);
    if (!yes) return;
    settle();
    refit();
  }

  toggle.addEventListener("click", function (e) {
    // (a click from the keyboard carries no count of presses: no motion then)
    show(bar.hidden, e && e.detail > 0);
    // (a web view that gives a pressed button no focus: Escape is heard here all the same)
    go(toggle);
  });
  document.addEventListener("keydown", function (e) {
    if (e.key !== "Escape" || bar.hidden) return;
    var inside = bar.contains(document.activeElement);
    show(false);
    if (inside) go(toggle);
  });
  // A press in the app closes the list: the focus is in its frame then (and
  // its Escape is the app's own). Not while a field in the list holds text.
  function pressedApp() {
    var a = document.activeElement;
    if (bar.hidden || !a || a.tagName !== "IFRAME") return;
    var words = false;
    every(function (b) {
      if (typed(b) || b.kept) words = true;
    });
    if (!words) show(false);
  }

  // harness's answer as JSON. One that isn't (an error, or the plain line a
  // link from an earlier start gets) is thrown in harness's own words;
  // `final`: asking again would get the same (the page is an old start's).
  function read(r) {
    return r.text().then(function (t) {
      var d = null;
      try {
        d = JSON.parse(t);
      } catch (_) {}
      var json = d && typeof d === "object";
      if (r.ok && json) return d;
      var said = plain((json ? d.error : typeof d === "string" ? d : t && t.length < 200 ? t : "") || "");
      var e = new Error(said || AWAY);
      e.said = said;
      e.final = !json && r.status === 404;
      throw e;
    });
  }

  function put(b, text, bad) {
    mark(b.note, text);
    b.note.className = bad ? "note bad" : "note";
  }

  // What an answer came to, in its item's box: the line is always there,
  // so its words move nothing (a sentence of two rows is a change like any
  // other).
  function say(b, text, bad) {
    settled(function () {
      put(b, text, bad);
    });
    b.awayAt = text === AWAY || text === UNREACHED ? Date.now() : 0;
  }

  // harness answered a read asked for at `asked`: what a box says of its
  // being away before that is over, once there was time to read it. (Its
  // refusals stay.)
  function awayOver(asked) {
    every(function (b) {
      if (!b.awayAt || b.awayAt > asked) return;
      var left = b.awayAt + 4000 - Date.now();
      var text = b.note.textContent;
      b.awayAt = 0;
      setTimeout(function () {
        var now = boxes[b.key];
        if (now && !now.awayAt && !now.gone && now.note.textContent === text) say(now, "", false);
      }, Math.max(0, left));
    });
  }

  // whether harness is known not to answer
  function away() {
    return !!lost && !lost.hidden;
  }

  // whether there are words in its field
  function typed(b) {
    return !!b.input && !!b.input.value.trim();
  }

  // An item's answers as they stand. Off, every one, while one is on its
  // way (the pressed one stays lit), once it is answered or closed, and
  // while harness isn't answering; while its field holds text all but
  // "Send", which is the lit one then. Off by aria-disabled (and the field
  // by read-only), not by the attribute: the focus stays where it is.
  function offs(b) {
    var sent = b.busy || !!b.hold || b.gone;
    var words = typed(b);
    b.box.classList.toggle("worded", words);
    b.controls.forEach(function (c) {
      if (c === b.input) c.readOnly = sent;
      else if (sent || away() || (words && c !== b.send)) setAttr(c, "aria-disabled", "true");
      else c.removeAttribute("aria-disabled");
      c.classList.toggle("pressed", sent && c === b.pressed);
    });
  }

  // Returns where the focus goes that was in it: to the box that takes its
  // place, never to a button; to the list itself when none is left.
  function drop(b) {
    var next = b.focus ? b.box.nextElementSibling || b.box.previousElementSibling || bar : null;
    delete boxes[b.key];
    b.box.remove();
    setHidden(empty, list.children.length > 0);
    if (next) next.tabIndex = -1;
    tally();
    settle();
    fade();
    return next;
  }

  // The box goes and the focus that was in it goes on. (After the list is
  // steady again: what a ring is scrolled by is not put back.)
  function putAway(b) {
    var next = null;
    b.focus = b.box.contains(document.activeElement);
    steady(function () {
      next = drop(b);
    });
    if (next) go(next);
  }

  // "Dismiss" of a closed item's box. It takes no press in its first half
  // second either: a key held down on the answer must not put the line
  // away unread.
  function dismiss(b) {
    var away = el("button", "link away");
    away.type = "button";
    away.append(el("span", null, "Dismiss"));
    away.addEventListener("click", function (e) {
      if (Date.now() - b.goneAt < 500) return;
      if (!stray(e, b)) putAway(b);
    });
    return away;
  }

  function close(b) {
    b.gone = true;
    b.goneAt = Date.now();
    b.awayAt = 0;
    b.pressed = null;
    b.box.classList.add("gone");
    offs(b);
    tally();
  }

  // The item is closed while its box holds typed text or the focus: the box
  // does not go by itself. It stays as it is, its answers off, the text
  // still there to select; its line says why, with Dismiss.
  function keep(b, text, bad) {
    close(b);
    put(b, "", bad);
    b.note.append(mark(el("span"), text), dismiss(b));
  }

  // The item that closed while the pointer was on its answers: its box
  // stays as in keep, so nothing else comes under the pointer, and goes
  // when the pointer has left it (the focus in it by then: on "Dismiss").
  // What takes its place is held for the full half second (drop).
  var rested = null;
  function leave() {
    var b = rested;
    if (!b || b.box.contains(under())) return;
    rested = null;
    if (boxes[b.key] !== b || b.box.contains(document.activeElement)) return;
    b.focus = false;
    steady(function () {
      drop(b);
    });
  }

  // The item turned out closed when it was answered here (answered
  // elsewhere, or no longer there): its box stays until it is put away.
  // Where its answers were, and as tall as they were, what harness said;
  // where the line under them was, Dismiss: nothing under it moves. With
  // words in its field they stay (keep).
  function gone(b, text) {
    var had = b.box.contains(document.activeElement);
    if (typed(b)) {
      settled(function () {
        keep(b, text, true);
      });
      if (had) go(b.note.querySelector(".away"));
      return;
    }
    var way = dismiss(b);
    // (a sentence taller than the answers were moves what is under it)
    settled(function () {
      close(b);
      var closed = el("div", "ended");
      var h = b.row.offsetHeight;
      if (h && closed.style) closed.style.minHeight = h + "px";
      var line = mark(el("p", "note bad"), text);
      line.setAttribute("role", "status");
      closed.append(line);
      b.row.replaceWith(closed);
      b.note.replaceWith(way);
      b.controls = [];
    });
    if (had) go(way);
  }

  // An answer: the pressed button stays lit and the item's other answers
  // go off while it is on its way. Taken, its box says so for a moment and
  // goes; a refusal's sentence (harness's own) stays in the box: while the
  // item is open, until it is answered again; when the item is closed,
  // until it is dismissed.
  function answer(b, key, text, done, pressed) {
    if (b.gone) return;
    if (b.busy || b.hold || Date.now() - moved < 500) return;
    if (away()) return say(b, AWAY, true);
    // the field holds text: only "Send" answers
    if (typed(b) && pressed !== b.send) return say(b, WORDED, false);
    b.busy = true;
    b.unsure = false;
    b.pressed = pressed;
    say(b, "", false);
    offs(b);
    // a slow answer says it is on its way
    var slow = setTimeout(function () {
      if (b.busy) say(b, "Sending…", false);
    }, 300);
    fetch(api + "answer", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ id: b.id, created: b.created, key: key, text: text }),
    })
      .then(read)
      .then(function (d) {
        var taken = d.took ? d.took === "taken" : !d.said;
        var said = plain(d.said || "");
        clearTimeout(slow);
        b.busy = false;
        if (!taken && (d.took === "closed" || d.took === "unknown")) return gone(b, said || "It is closed.");
        say(b, taken ? done : said || "It is still open.", !taken);
        if (taken) {
          // its box stays, its answers off, while the line is read
          b.hold = setTimeout(function () {
            b.hold = 0;
            putAway(b);
          }, 1600);
          return;
        }
        offs(b);
      })
      .catch(function (e) {
        clearTimeout(slow);
        b.busy = false;
        b.unsure = !(e && e.said);
        // harness answered, with an error: its own sentence, as the desk says it
        say(b, e && e.said ? "Not answered: " + e.said + (/[.!?…]$/.test(e.said) ? "" : ".") : UNREACHED, true);
        offs(b);
      });
  }

  // An item's box is found by its number and the time it was made: a number
  // may come again for something else (harness started on an empty folder),
  // and that is a new item, not the one that was here.
  function keyOf(it) {
    return "i" + it.id + (it.created ? " " + it.created : "");
  }

  function make(it) {
    var b = { it: it, id: it.id, created: it.created, key: keyOf(it), busy: false, unsure: false, sent: false, hold: 0, gone: false, goneAt: 0, focus: false, urgent: !!it.urgent, expires: it.expires ? Date.parse(it.expires) : Infinity, awayAt: 0, folds: [], controls: [], pressed: null, input: null, send: null, kept: null, row: null };
    var box = el("div", it.urgent ? "item urgent" : "item");
    var kind = cap(it.kind || "item");
    // a private item is titled as the Inbox titles it; one with no title, by its kind
    box.append(mark(el("div", "title"), words(it.title) || kind));
    // (a body that starts with the title's own line says it once, and starts
    // right under it: no blank line between)
    var body = typeof it.body === "string" ? it.body : "";
    if (typeof it.title === "string" && it.title && body.indexOf(it.title + "\n") === 0) body = body.slice(it.title.length + 1).replace(/^\n+/, "");
    if (body === it.title) body = "";
    // (a private text that is not the title's own is said by its size too)
    if (it.body && typeof it.body !== "string" && !(it.title && it.title.hmac && it.title.hmac === it.body.hmac)) body = words(it.body);
    var draft = words(it.draft);
    [["body", body], ["draft", draft]].forEach(function (x) {
      if (!x[1]) return;
      var f = { of: x[0], all: false, text: el("div", "text"), more: el("button", "link"), words: el("span", null, "Show all") };
      f.text.append(mark(el("div", x[0]), x[1]));
      f.more.type = "button";
      f.more.hidden = true;
      f.more.append(f.words);
      f.more.addEventListener("click", function () {
        f.all = !f.all;
        // (the answers under it move: no second press may land on one)
        watched(function () {
          fold(f);
        });
        fade();
      });
      box.append(f.text, f.more);
      b.folds.push(f);
    });
    // what it is, in one line: "Urgent · Approval · started by you · in Work"
    // (each dot stays with what follows it when the line wraps)
    var meta = mark(el("div", "meta"), plain([kind, "started by " + starter(it.by), where(it)].filter(Boolean).join(" · ")));
    if (it.urgent) meta.prepend(el("span", "urg", "Urgent"), document.createTextNode(" · "));
    meta.title = "Item " + it.id;
    var row = el("div", "choices");
    (it.choices || []).forEach(function (c, i) {
      var btn = mark(el("button", i === 0 ? "first" : null), c.label);
      btn.type = "button";
      btn.addEventListener("click", function (e) {
        if (stray(e, b)) return;
        answer(b, c.key, null, "Answered: " + c.label + (/[.!?…]$/.test(c.label) ? "" : "."), btn);
      });
      row.append(btn);
      b.controls.push(btn);
    });
    if (it.text && it.text !== "none") {
      var input = el("input");
      input.type = "text";
      input.placeholder = it.text === "reason" ? "Deny, and say why" : it.text === "draft" ? "Your own version" : "Your answer";
      input.setAttribute("aria-label", input.placeholder);
      var send = el("button", null, "Send");
      send.type = "button";
      var sendText = function (e) {
        if (stray(e, b)) return;
        // nothing typed: the field takes the focus, so it shows where to type
        if (!input.value.trim()) return go(input, e.detail > 0);
        answer(b, "", input.value, "Answered.", send);
      };
      send.addEventListener("click", sendText);
      input.addEventListener("keydown", function (e) {
        if (e.key === "Enter" && !e.isComposing) sendText(e);
      });
      input.addEventListener("input", function () {
        offs(b);
        // (the sentence goes with what it was said of)
        if (!typed(b) && b.note.textContent === WORDED) say(b, "", false);
      });
      var field = el("div", "answer");
      field.append(input, send);
      row.append(field);
      b.controls.push(input, send);
      b.input = input;
      b.send = send;
    }
    b.note = el("p", "note");
    b.note.setAttribute("role", "status");
    b.row = row;
    box.append(meta, row, b.note);
    b.box = box;
    return b;
  }

  // Each box at its place: urgent ones first, then oldest first. A box
  // harness's list no longer has (its answer is on its way, or what came
  // of it is being read) stays where it is.
  function place(order) {
    var wanted = order.map(function (b) {
      return b.box;
    });
    var at = 0;
    wanted.forEach(function (box) {
      while (list.children[at] && wanted.indexOf(list.children[at]) < 0) at += 1;
      if (list.children[at] !== box) list.insertBefore(box, list.children[at] || null);
      at += 1;
    });
  }

  // the words typed for an item that takes none any more: to read and copy
  function keepWords(b, from) {
    b.kept = el("input", "kept");
    b.kept.type = "text";
    b.kept.value = from.value;
    b.kept.readOnly = true;
    b.kept.setAttribute("aria-label", from.getAttribute("aria-label"));
    var field = el("div", "answer");
    field.append(b.kept);
    b.row.append(field);
  }

  // The list brought in line with harness's: an item that is as it was
  // keeps its box untouched, a new one gets a box at its place, one that
  // is gone loses its box (not one that is typed in, or has the focus or
  // the pointer: keep, leave). An item that changed gets a new box in the
  // same place, with what was typed, opened and focused in the old one.
  // `open`: harness's urgent alerts nobody is on. (Run in steady: see load.)
  function sync(items, open) {
    var seen = {};
    var made = false;
    var arrived = open > alerts;
    var order = [];
    items = items.slice().sort(function (x, y) {
      return (y.urgent ? 1 : 0) - (x.urgent ? 1 : 0) || x.id - y.id;
    });
    items.forEach(function (it) {
      var key = keyOf(it);
      var sig = JSON.stringify([it, where(it)]);
      var old = boxes[key];
      seen[key] = true;
      if (old && (old.sig === sig || old.busy || old.hold || old.gone)) return order.push(old);
      var b = make(it);
      made = true;
      b.sig = sig;
      boxes[key] = b;
      order.push(b);
      if (!old) {
        arrived = true;
        return offs(b);
      }
      var on = document.activeElement;
      var inBox = old.box.contains(on);
      var words = old.input || old.kept;
      if (words && b.input) b.input.value = words.value;
      else if (words && words.value.trim()) keepWords(b, words);
      b.folds.forEach(function (f) {
        f.all = old.folds.some(function (was) {
          return was.of === f.of && was.all;
        });
      });
      put(b, old.note.textContent, old.note.className !== "note");
      b.awayAt = old.awayAt;
      b.unsure = old.unsure;
      b.sent = old.sent;
      offs(b);
      old.box.replaceWith(b.box);
      if (!inBox) return;
      var to = on === words ? b.input || b.kept : b.controls[old.controls.indexOf(on)];
      if (!to) b.box.tabIndex = -1;
      go(to || b.box, true);
      // the caret where it was, not at the end
      if (to && on === words && typeof to.setSelectionRange === "function") {
        try {
          to.setSelectionRange(on.selectionStart, on.selectionEnd);
        } catch (_) {}
      }
    });
    every(function (b) {
      if (seen[b.key] || b.busy || b.hold || b.gone) return;
      var held = typed(b) || b.kept || b.box.contains(document.activeElement);
      if (!held && b.row.contains(under())) rested = b;
      // (no reply came to the owner's own answer: it may be the one that closed it)
      if (held || rested === b) return keep(b, b.unsure ? "It is closed." : Date.now() >= b.expires ? "Expired." : b.sent ? "Answered." : "Answered elsewhere.", false);
      b.focus = false;
      drop(b);
    });
    place(order);
    alerts = open;
    if (!taken) takeBack();
    if (made) settle(!drawn);
    var said = tally();
    // (the same words again are heard only when they differ)
    if (arrived && drawn) setText(heard, heard.textContent === said ? said + "\u00a0" : said);
    drawn = true;
    setHidden(empty, list.children.length > 0);
    refit();
  }

  // What is typed in an item's field and not sent goes with the tab, as on
  // the desk (desk.js: leaving). The page is loaded anew on the way to the
  // desk, to an app and back: as it is left it puts the words of its open
  // items in sessionStorage under the desk's own key and in its shape,
  // beside what the desk has there. The first list drawn takes those of
  // its items out again, so words typed in one place stand in the item's
  // field in the other; the rest stays there for the desk. Nothing is put
  // there while the page is open, and never in localStorage. (An app's
  // frame has no origin and can't read it.)
  var LEFT = "desk.unsent";
  var taken = false;
  // the boxes whose words were put there as the page was left last
  var stored = [];

  function unsent() {
    var k = null;
    try {
      k = JSON.parse(sessionStorage.getItem(LEFT));
    } catch (_) {}
    k = k && typeof k === "object" ? k : {};
    ["drafts", "lost", "items"].forEach(function (x) {
      if (!Array.isArray(k[x])) k[x] = [];
    });
    return { drafts: k.drafts, lost: k.lost, items: k.items, rec: k.rec };
  }

  // False: the browser's storage is full, or there is none.
  function putUnsent(k) {
    try {
      if (k.drafts.length + k.lost.length + k.items.length || k.rec) sessionStorage.setItem(LEFT, JSON.stringify(k));
      else sessionStorage.removeItem(LEFT);
      return true;
    } catch (_) {
      return false;
    }
  }

  function leaving() {
    var k = unsent();
    stored = [];
    every(function (b) {
      // (sent, answered or closed: nothing is unsent)
      if (b.gone || b.hold || !typed(b)) return;
      stored.push(b);
      k.items.push({ it: b.it, words: b.input.value, said: "", sent: b.busy || b.sent });
    });
    if (stored.length && !putUnsent(k)) stored = [];
  }

  // It sends, answers, opens and focuses nothing.
  function takeBack() {
    taken = true;
    var k = unsent();
    var n = k.items.length;
    k.items = k.items.filter(function (w) {
      // (one the desk keeps in a closed box says why: that is the desk's to show)
      var b = w && w.it && w.words && !w.said ? boxes[keyOf(w.it)] : null;
      if (!b || !b.input || b.gone || b.busy || b.hold) return true;
      b.input.value = (typed(b) ? b.input.value + " " : "") + w.words;
      // (they were on their way: the item may close by them)
      if (w.sent) b.sent = true;
      offs(b);
      return false;
    });
    if (k.items.length < n) putUnsent(k);
  }

  // The browser kept the page whole and shows it again (Back): the words
  // are the ones under the key now, not those it was left with (they may
  // have been sent from the desk meanwhile, or there are more of them).
  function shownAgain() {
    stored.forEach(function (b) {
      if (b.gone || !b.input) return;
      b.input.value = "";
      offs(b);
    });
    stored = [];
    takeBack();
    // (and those of an item that came meanwhile, with the next list)
    taken = false;
  }

  // harness isn't answering: said in the header, between the page's name
  // and "Needs you", or in a strip at the page's foot (fitLost): it moves
  // nothing. From the second miss in a row (one may be the computer
  // waking), in harness's own words where it answered with an error; gone
  // when it answers again. The items stay, their answers off meanwhile.
  function link(why, final) {
    var was = away();
    if (!lost) {
      if (!why || !header) return;
      lost = el("p", "lost");
      lost.setAttribute("role", "status");
      header.insertBefore(lost, live || toggle);
    }
    if (why && !/[.!?…]$/.test(why)) why += ".";
    var line = why ? (final ? why : why + " Trying again…") : "";
    if (lost.textContent !== line) mark(lost, line);
    setHidden(lost, !why);
    fitLost();
    if (was === away()) return;
    every(offs);
    // the answers come on again: to a press already on its way they are new
    if (was) settle();
  }

  // The line stands in the header from 700 px up, where it has the room
  // there; else it is a strip at the page's foot, clear of the header (the
  // list leaves room under its last box: "off").
  function fitLost() {
    if (!lost) return;
    var wide = away() && typeof window !== "undefined" && window.innerWidth >= 700;
    lost.classList.toggle("in", wide);
    if (wide && lost.offsetHeight > 44) lost.classList.remove("in");
    bar.classList.toggle("off", away() && !lost.classList.contains("in"));
  }

  // A live session (harness clicks and types in an app of a desktop): said
  // before "Needs you" in the small window's words, "Live session: Safari
  // until 14:02", and a way to the desk, where "Stop session" is. It goes
  // when harness says so, or when its time is over.
  var live = null;
  var liveTimer = 0;
  function session(s, offset) {
    clearTimeout(liveTimer);
    var left = s && s.until ? s.until * 1000 - Date.now() : 0;
    if (!(left > 0)) {
      if (!live) return;
      var had = document.activeElement === live;
      live.remove();
      live = null;
      if (had) go(toggle);
      return fitLive();
    }
    liveTimer = setTimeout(function () {
      session(null, 0);
    }, left + 50);
    var app = plain(s.app || "");
    var end = new Date((s.until + offset * 60) * 1000).toISOString().slice(11, 16);
    var until = " until " + end + (s.paused ? ", paused" : "") + (s.dry ? ", dry run" : "");
    var said = "Live session: " + app + until;
    if (live && live.title === said) return;
    if (!live) {
      live = el("a", "live");
      live.setAttribute("href", "/desk");
      header.insertBefore(live, toggle);
    }
    live.title = said;
    live.setAttribute("aria-label", said);
    var more = el("span", "more", ": ");
    more.append(mark(el("span", "app"), app), document.createTextNode(until));
    live.textContent = "";
    live.append(el("span", "what", "Live session"), more);
    fitLive();
  }

  // "Needs you" grows away from the link: what it lacks to its widest words
  // ("Urgent", and a count of two figures) lies free between the two from
  // the start, as the link's margin. So the link stays under the press that
  // was meant for it, whatever the control comes to say.
  function clear() {
    if (!live || typeof window === "undefined") return;
    var cls = toggle.className;
    var n = count.textContent;
    var calm = urgentWord.hidden;
    var wide = function () {
      return parseFloat(getComputedStyle(toggle).width) || 0;
    };
    var now = wide();
    var most = now;
    count.textContent = n.length > 2 ? n : "99";
    [false, true].forEach(function (loud) {
      toggle.className = loud ? "needs some urgent" : "needs some";
      urgentWord.hidden = !loud;
      most = Math.max(most, wide());
    });
    toggle.className = cls;
    count.textContent = n;
    urgentWord.hidden = calm;
    // (8: a link's box reaches that far past its word, shell.css)
    live.style.marginRight = most - now - 8 + "px";
  }

  // It takes the room the header has left and moves nothing there: all of
  // its words, or "Live session" alone, or that in two rows. Where the
  // page's name has all the room, the name gives way within its own rows.
  function fitLive() {
    var name = header.querySelector("h1");
    if (!name || typeof window === "undefined") return;
    name.classList.remove("cut");
    name.style.webkitLineClamp = "";
    name.title = "";
    if (!live) return;
    clear();
    live.className = "live out";
    var was = name.getBoundingClientRect();
    var fits = ["live", "live brief", "live brief two"].some(function (as) {
      live.className = as;
      return name.getBoundingClientRect().width > was.width - 0.5;
    });
    if (fits) return;
    name.style.webkitLineClamp = String(Math.round(was.height / parseFloat(getComputedStyle(name).lineHeight)) || 1);
    name.classList.add("cut");
    name.title = name.textContent;
  }

  // The owner's theme, as the desk has it: this page and the app in its
  // frame take a changed one as they stand. (The app has no origin to name,
  // and the word is no secret.)
  function tint() {
    if (theme && frame) frame.contentWindow.postMessage({ theme: theme }, "*");
  }
  function wear(name) {
    var root = document.documentElement;
    if (!root || !/^(system|bright|dark)$/.test(name) || root.getAttribute("data-theme") === name) return;
    root.setAttribute("data-theme", name);
    theme = name;
    tint();
  }

  function load() {
    var asked = Date.now();
    fetch(api + "inbox")
      .then(read, function () {
        throw new Error(AWAY);
      })
      .then(function (d) {
        misses = 0;
        link("");
        awayOver(asked);
        titles = {};
        (Array.isArray(d.conversations) ? d.conversations : []).forEach(function (c) {
          if (c && c.name) titles[c.name] = c.title || c.name;
        });
        wear(d.theme);
        session(d.live, typeof d.utc_offset === "number" ? d.utc_offset : 0);
        leave();
        settled(function () {
          sync(Array.isArray(d.items) ? d.items : [], typeof d.alerts === "number" ? d.alerts : 0);
        });
      })
      .catch(function (e) {
        misses += 1;
        if (misses > 1 || e.final) link(e.message || AWAY, e.final);
      });
  }

  // a page out of view asks for nothing; back in view it asks at once
  function poll() {
    if (!document.hidden) load();
  }

  bar.addEventListener("scroll", function () {
    fade();
    leave();
  });
  // (the header's words are as wide as their font)
  if (document.fonts && document.fonts.ready) document.fonts.ready.then(fitLive);
  if (typeof window !== "undefined" && window.addEventListener) {
    window.addEventListener("resize", function () {
      fitLive();
      fitLost();
      refit();
    });
    window.addEventListener("blur", function () {
      setTimeout(pressedApp, 0);
    });
    window.addEventListener("pagehide", leaving);
    window.addEventListener("pageshow", function (e) {
      if (e.persisted) shownAgain();
    });
  }
  // The keys go to the app from the start (Page Down, the arrows), when
  // nothing else has the focus.
  var frame = document.querySelector("body > .under > iframe");
  if (frame) {
    var enter = function () {
      if (bar.hidden && (!document.activeElement || document.activeElement === document.body)) go(frame);
    };
    frame.addEventListener("load", enter);
    // (a theme that changed while the app was loading)
    frame.addEventListener("load", tint);
    enter();
  }
  // the review of a save scrolls in itself: the keyboard can reach it
  var review = document.querySelector("main.review");
  if (review) {
    review.tabIndex = 0;
    review.setAttribute("aria-label", header.querySelector("h1").textContent);
  }
  poll();
  setInterval(poll, 2000);
  document.addEventListener("visibilitychange", poll);
})();
