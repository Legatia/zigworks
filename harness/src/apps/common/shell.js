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
  // which version of harness's files this page was served, and which one
  // harness has now, as every answer of its tells (see updated)
  var built = (document.currentScript && document.currentScript.getAttribute("data-built")) || "";
  var serves = built;
  var header = document.querySelector("header");
  // The addresses of the fonts end with this start of harness: all are loaded
  // now, not when the first letter in one comes.
  if (document.fonts)
    document.fonts.forEach(function (face) {
      face.load().catch(function () {});
    });
  // Each open item's box, by id. A box stays as it is while its item does:
  // what is typed in it, the focus and that its text was read stay.
  var boxes = {};
  // each conversation's title, by its name, as harness last gave them
  var titles = {};
  // reads of the inbox that failed in a row, and the line that says so
  var misses = 0;
  var lost = null;
  // when a box last went and those under it moved up
  var moved = 0;
  // when the browser last scrolled the list by itself, and what had the focus then (see shown)
  var rolled = { at: 0, to: null };
  var movedTimer = null;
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
  // the desk's own sentence for a session that is over
  var SIGNED_OUT = "Signed out. Open the desk from the Gweyn Harness app.";
  var WORDED = "Send your words, or clear the field to use the other answers.";
  // said to a press on an answer that allows something, and why it isn't taken
  var UNSEEN = "Its text isn't in view.";
  var OUT = "The answer wasn't in view.";
  // said to a press that had begun when the answers moved
  var MOVED = "The answers moved. Press again.";
  // The answers that allow nothing, by the key harness gives them (desk.js has
  // the same list). Any other one, also one this page doesn't know, allows
  // something.
  var REFUSING = ["deny", "drop", "later", "no", "never", "dismiss", "skip", "cancel", "stop"];

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    // (what another direction's letters do to a line: bidi.js)
    return bidi.text(e, "label");
  }

  // The characters that hide or reorder text: the same ones as in what
  // harness asks (`hides` and `takesSelector` in askshow.zig). A line end of
  // Windows and an emoji's selector after it stay as they are.
  var HIDDEN = /\r\n|[\u00a9\u00ae\u203c\u2049\u2122\u2139\u2194-\u21aa\u231a-\u23ff\u24c2\u25aa-\u27bf\u2934\u2935\u2b05-\u2b55\u3030\u303d\u3297\u3299\u{1f000}-\u{1faff}][\ufe0e\ufe0f]|([\u0000-\u0008\u000b-\u001f\u007f-\u009f\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180f\u200b-\u200f\u2028-\u202e\u2060-\u2064\u2066-\u206f\u2800\u3164\ufe00-\ufe0f\ufeff\uffa0\ufff9-\ufffb\u{1bca0}-\u{1bca3}\u{1d173}-\u{1d17a}\u{e0000}-\u{e007f}\u{e0100}-\u{e01ef}])/gu;

  // What is no word in a text: white space, and the characters that show
  // nothing (one that is shown as its code is a word). The first and the last
  // letter of a text by it.
  var BLANK =
    "\\s\\u00ad\\u034f\\u061c\\u115f\\u1160\\u17b4\\u17b5\\u180b-\\u180f\\u200b-\\u200f\\u2028-\\u202e\\u2060-\\u206f" +
    "\\u2800\\u3164\\ufe00-\\ufe0f\\ufeff\\uffa0\\u{e0000}-\\u{e007f}\\u{e0100}-\\u{e01ef}";
  var FIRST = new RegExp("[^" + BLANK + "]", "u");
  var LAST = new RegExp("[^" + BLANK + "](?=[" + BLANK + "]*$)", "u");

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

  // (an option is never parted at its dashes, and where a path may break: bidi.js)
  var paths = bidi.paths;

  // An element's words, shown-or-not and attributes are set only when they
  // change: a poll that brings nothing new touches nothing on the page.
  function setText(e, text) {
    if (e.textContent === text) return;
    e.textContent = text;
    bidi.text(e, "label");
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
    return colon < 0 ? by : "the " + by.slice(0, colon) + " “" + by.slice(colon + 1).split("/")[0] + "”";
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
  // at its foot while there is more below. (Not a very low list: the fade
  // would take much of the little that is in view.)
  function fade() {
    bar.classList.toggle("more", bar.clientHeight >= 160 && bar.scrollTop + bar.clientHeight < bar.scrollHeight - 2);
    every(nears);
  }

  // A box is new, was made again, or went and those under it moved up, or
  // the list has just opened: no press that begins in the next half second
  // is taken, from the mouse, a finger or the keyboard alike (nothing can
  // put a button under a press already on its way), and the list shows it.
  // `quiet`: the same hold, not shown (the page's first drawing, with the
  // list closed).
  function settle(quiet) {
    fromShown(function (at) {
      moved = at;
    });
    if (!quiet) dim();
  }
  function dim() {
    bar.classList.add("settling");
    fromShown(function (at) {
      if (movedTimer) movedTimer();
      movedTimer = at === Infinity ? null : halfSecond(function () {
        bar.classList.remove("settling");
      });
    });
  }
  // `done` half a second from now: by a timer, or by the first frame after it
  // where that comes sooner (a busy browser's timers come late, and answers
  // that can be pressed again would still look held). Returns what calls it
  // off.
  function halfSecond(done) {
    var from = Date.now();
    var frame = 0;
    var timer = setTimeout(end, 500);
    function off() {
      clearTimeout(timer);
      cancelAnimationFrame(frame);
    }
    function end() {
      off();
      done();
    }
    frame = requestAnimationFrame(function look() {
      if (Date.now() - from >= 500) end();
      else frame = requestAnimationFrame(look);
    });
    return off;
  }
  // The half second of every hold counts from the first frame that shows what
  // it is for, and has no end until then (Infinity): in a hidden window, or
  // before a frame that comes late, it would run out with nothing of it seen,
  // and the next press would go to an answer the reader hasn't seen move.
  // `set` is given when it began: now Infinity, the time in that frame.
  var unshown = [];
  function fromShown(set) {
    set(Infinity);
    unshown.push(set);
    if (unshown.length === 1) requestAnimationFrame(function () {
      var all = unshown;
      var now = Date.now();
      unshown = [];
      all.forEach(function (s) {
        s(now);
      });
    });
  }
  function young(at) {
    return Date.now() - at < 500;
  }
  // (a window hidden before the half second is over: it counts anew when the
  // window is seen again)
  document.addEventListener("visibilitychange", function () {
    if (!document.hidden) return;
    if (young(moved)) settle(bar.hidden);
    if (young(rolled.at)) rolls(rolled.to);
    if (young(newerAt)) newerNow();
    if (young(rowsAt)) rowsNow();
    every(function (b) {
      if (young(b.since)) pause(b);
      if (young(b.goneAt)) goes(b);
    });
  });

  // ---- nobody allows what wasn't in view (as on the desk and in its floating window) ----

  // An answer that allows something is taken once each of the item's texts
  // (its title, its body, the draft an answer sends) has been in view from its
  // first line to its last since the item was drawn here with these texts,
  // and while at least half of the answer itself is. What the reader scrolls
  // over counts, however fast; what the page or the browser scrolls over (the
  // Tab key, a script) doesn't. Once read it stays read, whatever is scrolled
  // or drawn again. What allows nothing is on from the start.

  // What is in view of the list, from its head to its foot: not what lies
  // outside the window, under the line at the page's foot or under the
  // list's fade (shell.css: 40 px, above the strip where there is one). For
  // an `answer` the upper half of the fade, which covers less than half of
  // what lies under it, is in view; letters there aren't read.
  function view(answer) {
    var r = bar.getBoundingClientRect();
    // (a page zoomed with two fingers shows a part of its window, sideways too)
    var v = window.visualViewport || { offsetTop: 0, offsetLeft: 0, height: window.innerHeight, width: window.innerWidth };
    var foot = Math.min(r.bottom, v.offsetTop + v.height);
    var off = bar.classList.contains("off");
    var line = strip();
    if (line) foot = Math.min(foot, topOf(line));
    if (bar.classList.contains("more")) foot = Math.min(foot, r.bottom - (off ? 72 : 40) + (answer ? 20 : 0));
    return { head: Math.max(r.top, v.offsetTop), foot: foot, left: Math.max(r.left, v.offsetLeft), right: Math.min(r.right, v.offsetLeft + v.width) };
  }
  // Whether `part` of what has the place `r` is in view: of what is taller or
  // wider than the room there is, that much of the room. (A letter may have
  // no width of its own: an accent.)
  function inView(r, part, answer) {
    var v = view(answer);
    var high = upright(r, v);
    var broad = Math.min(r.right - r.left, v.right - v.left);
    var wide = Math.min(r.right, v.right) - Math.max(r.left, v.left);
    if (!high || wide < 0) return false;
    return high * (broad > 0 ? wide / broad : 1) >= part;
  }
  // (up and down alone)
  function upright(r, v) {
    var tall = Math.min(r.bottom - r.top, v.foot - v.head);
    var high = Math.min(r.bottom, v.foot) - Math.max(r.top, v.head);
    return tall <= 0 || high < 1 ? 0 : high / tall;
  }

  // Whether an answer that allows something is itself in sight, at least half
  // of it: only then is a press on it taken, and only then does it look so.
  function near(x) {
    return inView(x.getBoundingClientRect(), 0.5, true);
  }
  function nears(b) {
    b.allows.forEach(function (x) {
      x.classList.toggle("far", !sent(b) && !bar.hidden && !near(x));
    });
  }

  // One of the item's texts: its `words` as they stand in the page's `nodes`
  // (each from which letter on), and the `first` and the `last` letter that
  // shows something (blank lines before and after the words are none of
  // them; -1: there is no letter at all, and its box is its line). `seen`:
  // the stretches of letters that were in view, in letters, not in pixels:
  // another width breaks the lines elsewhere. `was`: the one in view when it
  // was last looked at. `head`, `foot`: whether its first and its last letter
  // were, sideways too.
  function textOf(e) {
    var walk = document.createTreeWalker(e, 4);
    var x = { e: e, words: "", nodes: [], seen: [], was: null, head: false, foot: false, read: false, to: -1 };
    while (walk.nextNode()) {
      x.nodes.push({ t: walk.currentNode, from: x.words.length });
      x.words += walk.currentNode.data;
    }
    x.first = x.words.search(FIRST);
    x.last = x.words.search(LAST);
    return x;
  }
  // Where the letter `i` of the text stands on screen; one that takes no room (a line's end): the next that does.
  var letter = document.createRange();
  function placeOf(x, i) {
    for (;; i += 1) {
      // (a letter written as a pair is taken whole)
      if (/[\udc00-\udfff]/.test(x.words[i]) && i > x.first) i -= 1;
      var two = /[\ud800-\udbff]/.test(x.words[i]) && i < x.words.length - 1;
      var n = x.nodes.length - 1;
      for (var lo = 0; lo < n; ) {
        var half = (lo + n + 1) >> 1;
        if (x.nodes[half].from <= i) lo = half;
        else n = half - 1;
      }
      letter.setStart(x.nodes[n].t, i - x.nodes[n].from);
      letter.setEnd(x.nodes[n].t, i - x.nodes[n].from + (two ? 2 : 1));
      var r = letter.getBoundingClientRect();
      if (r.bottom > r.top || i >= x.last) return r;
      if (two) i += 1;
    }
  }
  // from which letter of the text to which is in view now, or nothing
  function sight(x) {
    var v = view();
    // the first letter that isn't over what is in view (0), or is under it (1)
    function from(side) {
      var lo = x.first;
      for (var hi = x.last + 1; lo < hi; ) {
        var i = (lo + hi) >> 1;
        var r = placeOf(x, i);
        var at = upright(r, v) >= 0.9 ? 0 : r.top + r.bottom < v.head + v.foot ? -1 : 1;
        if (at < side) lo = i + 1;
        else hi = i;
      }
      return lo;
    }
    var a = from(0);
    var z = from(1) - 1;
    return a <= z ? [a, z] : null;
  }
  // How often the page or the browser has moved the list, rather than the
  // reader: what lies between two looks was scrolled over by the reader only
  // where this is the same in both.
  var jumps = 0;
  function readText(x) {
    if (x.read) return;
    // (a box that takes no room shows nothing)
    if (x.first < 0) return (x.read = !x.e.offsetHeight || inView(x.e.getBoundingClientRect(), 0.9));
    x.head = x.head || inView(placeOf(x, x.first), 0.9);
    x.foot = x.foot || inView(placeOf(x, x.last), 0.9);
    var was = x.was;
    var now = sight(x);
    x.was = now && { from: now[0], to: now[1], jumps: jumps };
    if (!now) return;
    if (was && was.jumps === jumps) now = [Math.min(was.from, now[0]), Math.max(was.to, now[1])];
    x.seen = x.seen.filter(function (s) {
      // (with nothing to read between them two stretches are one)
      var apart = s[0] > now[0] ? x.words.slice(now[1] + 1, s[0]) : x.words.slice(s[1] + 1, now[0]);
      if (FIRST.test(apart)) return true;
      now = [Math.min(s[0], now[0]), Math.max(s[1], now[1])];
      return false;
    });
    x.seen.push(now);
    x.read = x.head && x.foot && next(x) > x.last;
  }
  // the letter up to which the text was read from its first one on
  function next(x) {
    var s = x.seen.filter(function (s) {
      return s[0] <= x.first;
    })[0];
    return s && x.head ? s[1] + 1 : x.first;
  }
  function unsaid(x) {
    return !x.read;
  }

  // What is in view as the page is drawn is read (not what stood there for
  // a moment while the list was brought in line: nobody saw it; a page out of
  // view is not drawn). With the last of an item's lines its answers come on,
  // held as a new row is. Where answers are in view before that (the list was
  // not scrolled to them line by line), "Show all" stands in the line above
  // them until it is all read, or, that line being out of view, in the one
  // under them: beside the answers, never on one.
  var looking = false;
  function look() {
    stands();
    if (looking) return;
    looking = true;
    requestAnimationFrame(function () {
      looking = false;
      // (what the browser has just scrolled isn't the reader's)
      shown();
      if (!bar.hidden && !document.hidden) every(reads);
      every(nears);
    });
  }
  function reads(b) {
    if (b.gone || b.read) return;
    b.texts.forEach(readText);
    if (b.texts.some(unsaid)) {
      var r = b.row.getBoundingClientRect();
      if (!inView(r, 0)) return;
      b.all.classList.toggle("under", r.top - 44 < view().head && r.bottom + 34 <= view().foot);
      if (!b.all.hidden) return;
      // (its line may take two rows for it, and keeps that room)
      return watched(function () {
        b.all.hidden = false;
        b.box.classList.add("part");
      });
    }
    b.read = true;
    pause(b);
    offs(b);
    whole(b);
    // (the sentence goes with what it was said of; the line keeps its room)
    if (b.note.textContent === UNSEEN || b.note.textContent === MOVED) put(b, "", false);
  }

  // one item's answers held for the half second, and shown so
  function pause(b) {
    b.row.classList.add("held");
    fromShown(function (at) {
      b.since = at;
      if (b.timer) b.timer();
      b.timer = at === Infinity ? null : halfSecond(function () {
        b.row.classList.remove("held");
      });
    });
  }

  // "Show all" goes. Had it the focus, that goes to the item's box, never to
  // an answer.
  function whole(b) {
    var had = document.activeElement === b.all;
    setHidden(b.all, true);
    if (!had) return;
    b.box.tabIndex = -1;
    go(b.box, true);
  }

  // "Show all": the first line not yet read to the head of the list. Pressed
  // again, once that was in view, on to the last one, with the answers under
  // it and as much of the text above it as there is room for: that is the
  // reader's own way over the lines between, as the End key is. From the
  // keyboard the focus goes along, to the text.
  function showAll(b) {
    shown();
    var x = b.texts.filter(unsaid)[0];
    if (!x) return;
    var ring = b.all.matches(":focus-visible");
    var to = next(x);
    var end = x.to >= 0 && to > x.to;
    if (end) x.was = { from: x.first, to: to - 1, jumps: jumps };
    else x.to = to;
    watched(function () {
      var by = (x.first < 0 ? x.e.getBoundingClientRect() : placeOf(x, end ? x.last : Math.min(to, x.last))).top - topOf(bar) - 12;
      if (end) by = Math.min(by, b.row.getBoundingClientRect().bottom - view().foot + 12);
      bar.scrollTop += by;
    }, end);
    fade();
    if (!ring) return;
    x.e.tabIndex = -1;
    go(x.e, true);
  }

  // A key held down presses once: what its repeats would press may have come
  // on, or under it, meanwhile. (In a field Space goes on typing.) One pressed
  // with the Command or Windows key, or held since before the window had the
  // keyboard, presses no button at all: its beginning, or its end, isn't told.
  [bar, toggle].forEach(function (x) {
    x.addEventListener("keydown", function (e) {
      var on = e.target.closest("button");
      if (on ? !pressOf(e) || !(e.repeat || e.metaKey) : !e.repeat || e.key !== "Enter") return;
      e.preventDefault();
      e.stopPropagation();
    }, true);
    x.addEventListener("keyup", function (e) {
      if (e.key === " " && !pressing[" "] && e.target.closest("button")) e.preventDefault();
    }, true);
  });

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

  // the item `e` is in, while its text isn't read
  function waiting(e) {
    var of = null;
    every(function (b) {
      if (!b.read && !b.gone && b.box.contains(e)) of = b.box;
    });
    return of;
  }

  // what keeps its place in the list through a change it makes by itself: the
  // control the focus is on, and the one under the pointer, or the item there
  // whose text is being read (as on the desk: ".item.waits")
  function anchors() {
    var out = [];
    var a = document.activeElement;
    // (not a box the page put the focus on after a press of the mouse: nothing shows it)
    var unseen = a && a.matches(".item") && !a.matches(":focus-visible");
    if (a && list.contains(a) && !unseen) out.push(a);
    var hit = under();
    // (a closed item has a line where its answers were: its box is what the pointer is on)
    var on = hit && (hit.closest("button, input") || hit.closest(".item.gone") || waiting(hit));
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
      if (list.contains(h.e) && !h.e.hidden) return back(h.e, h.was, tall);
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
    look();
  }

  // Where a row of answers is for the eye and the hand, in pixels on screen:
  // zoomed into the page with two fingers, the part of it that is seen can
  // go to another place, and every row in the page stays where it was.
  function seenAt(r) {
    var q = r.getBoundingClientRect();
    var v = window.visualViewport || { offsetLeft: 0, offsetTop: 0, scale: 1 };
    return { x: (q.left - v.offsetLeft) * v.scale, y: (q.top - v.offsetTop) * v.scale };
  }
  function shifted(a, b) {
    return Math.max(Math.abs(a.x - b.x), Math.abs(a.y - b.y)) >= 2;
  }
  // where each item's answers stand now, and whether any of them left such a place
  function places() {
    var rows = [];
    every(function (b) {
      rows.push([b.row, seenAt(b.row)]);
    });
    return rows;
  }
  function went(rows) {
    return rows.some(function (x) {
      return list.contains(x[0]) && shifted(seenAt(x[0]), x[1]);
    });
  }
  // Runs `change`, and holds the answers when it put one of them at another
  // place (`own`: the reader's own way through a text, which reads it).
  function watched(change, own) {
    shown();
    var rows = places();
    change();
    if (went(rows)) {
      settle();
      if (!own) jumps += 1;
    }
    if (stood) stood = places();
  }

  // The browser scrolls the list by itself too, and pans in a page that is
  // zoomed into: to the caret when something is typed, pasted or the caret is
  // moved in a field that stands partly out of view, and to what the Tab key
  // or a script gives the focus. The reader has scrolled nothing, so the
  // answers it moved are held as after any other move, but for the Enter of
  // the field it scrolled to: that goes where the letters went. Each such
  // step has two frames (`frames`: those left). The rows' places before it
  // (`stood`) are looked at again in each and at every press; with no step
  // on its way they follow whatever else moves the rows, the reader's own
  // scroll, pan and pinch too (stands, from look). (A key that scrolls is
  // the reader's own, in a field as well.)
  var stood = null;
  var frames = 0;
  function stands() {
    resized();
    if (!frames) stood = bar.hidden ? null : places();
  }
  // The page may be told of a key, a letter, a new list or a press after the
  // window took its new size and before "resize": the places kept then would
  // be those at the new size, and nothing would tell that the answers moved.
  // So the size is looked at before the places are, each time.
  var size = "";
  function resized() {
    var now = window.innerWidth + " " + window.innerHeight;
    if (now === size) return;
    size = now;
    if (!stood || !went(stood)) return;
    settle();
    jumps += 1;
  }
  function shown() {
    resized();
    if (!frames || !stood || !went(stood)) return;
    rolls(document.activeElement);
    jumps += 1;
    stood = places();
  }
  // the list was scrolled by the browser itself, to `to`: held, and shown so
  function rolls(to) {
    var it = rolled = { at: 0, to: to };
    fromShown(function (at) {
      it.at = at;
    });
    dim();
  }
  function shows() {
    shown();
    stood = places();
    twoFrames();
  }
  function twoFrames() {
    if (!frames) requestAnimationFrame(eachFrame);
    frames = 2;
  }
  function eachFrame() {
    shown();
    frames -= 1;
    if (frames) requestAnimationFrame(eachFrame);
    else stands();
  }
  document.addEventListener("keydown", function (e) {
    var types = e.target.tagName === "INPUT" && !/^(Page|Arrow[UD]|Home|End)/.test(e.key);
    if (!bar.hidden && (e.key === "Tab" || types)) shows();
  }, true);
  document.addEventListener("beforeinput", function () {
    if (!bar.hidden) shows();
  }, true);
  // (told once the browser has gone there: the places kept are those from
  // before. A press of the pointer gives the focus too, and scrolls nothing.)
  document.addEventListener("focusin", function () {
    if (!bar.hidden && (!pressing.pointer || pressing.pointer.over)) twoFrames();
  }, true);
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
    bring(e);
  }
  function bring(e) {
    watched(function () {
      e.scrollIntoView({ block: "nearest" });
    });
  }

  // When each press still held began: Enter, Space, the pointer, each on its
  // own, as on the desk (desk.js: pressing). One that began before what it
  // ends on took a press isn't for it, however long it was held; a click no
  // press came before (a screen reader's) counts as it comes. (Not of a key
  // with Command, nor of another button: their end isn't told.) And the item
  // it began on, what of it, whether that was an answer out of view, and the
  // item once more when it began on an answer that would have taken it.
  var pressing = {};
  function pressOf(e) {
    return /^pointer/.test(e.type) ? "pointer" : e.key === "Enter" || e.key === " " ? e.key : "";
  }
  function begin(e) {
    shown();
    var p = { at: Date.now(), on: "", from: e.target, hid: false, item: null };
    every(function (b) {
      if (b.box.contains(e.target)) p.on = b.key;
      var hit = b.controls.some(function (c) {
        return c !== b.input && c.contains(e.target);
      });
      if (hit && !sent(b) && !away() && p.at - Math.max(moved, rolled.at, b.since) >= 500) p.item = b;
      b.allows.forEach(function (x) {
        if (x.contains(e.target)) p.hid = !near(x);
      });
    });
    return p;
  }
  function pressBegan(e) {
    if (!pressOf(e) || e.repeat || e.button || e.metaKey) return;
    pressing[pressOf(e)] = begin(e);
  }
  // An answer's press ends, wherever it does: the answers moved since it
  // began, so it gives nothing, and the item's line says so. (Enter's is over
  // where it begins. An item that asks something else now says nothing: there
  // is no press to give again.)
  function ended(p) {
    var was = p && p.item;
    var b = was && boxes[was.key];
    if (!b) return;
    p.item = null;
    shown();
    if (p.at < Math.max(moved, rolled.at) && b.said === was.said && !sent(b) && !away() && !bar.hidden) say(b, MOVED, false);
  }
  // (a tap's click can come a moment after its end)
  function pressOver(e) {
    var k = pressOf(e);
    var p = pressing[k];
    if (k === " ") ended(p);
    setTimeout(function () {
      if (pressing[k] === p) delete pressing[k];
    }, 100);
  }
  ["pointerdown", "keydown"].forEach(function (on) {
    document.addEventListener(on, pressBegan, true);
  });
  ["pointerup", "pointercancel", "keyup"].forEach(function (on) {
    document.addEventListener(on, pressOver, true);
  });
  document.addEventListener("contextmenu", function () {
    delete pressing.pointer;
  }, true);
  // Let go over the app, the pointer's end is told to its frame alone: back
  // here without a button, its press holds up no key's any more.
  document.addEventListener("pointermove", function (e) {
    if (!e.buttons && pressing.pointer) pressing.pointer.over = true;
  }, true);
  // Beside it, for the click it ends in, the left button's own beginning: it
  // may go down while another one is held (no new press of the pointer, only
  // a mousedown) or with Command, and the menu key forgets the pointer while
  // it is down. (A finger's mousedown comes at the end of its tap.)
  var left = null;
  ["pointerdown", "mousedown"].forEach(function (on) {
    document.addEventListener(on, function (e) {
      if (e.button) return;
      var mouse = on === "mousedown";
      if (!mouse || !left || left.mouse) left = begin(e);
      left.mouse = mouse;
    }, true);
  });
  ["pointerup", "mouseup"].forEach(function (on) {
    document.addEventListener(on, function (e) {
      var p = left;
      if (e.button) return;
      ended(p);
      setTimeout(function () {
        if (left === p) left = null;
      }, 100);
    }, true);
  });
  document.addEventListener("pointercancel", function () {
    left = null;
  }, true);
  // The presses click `e` may be the end of (a key's, a script's or a screen
  // reader's click carries no count: none of the button's).
  function atWork(e) {
    var all = Object.keys(pressing).map(function (k) {
      return pressing[k];
    }).filter(function (p) {
      return e.detail > 0 || !p.over;
    });
    return e.detail > 0 && left ? all.concat(left) : all;
  }
  // whether the press now at work began less than half a second after `at`
  function tooSoon(at, e) {
    return atWork(e).reduce(function (t, p) {
      return Math.min(t, p.at);
    }, Date.now()) - at < 500;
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
  // Nor does a press that began on another item, on none, on something else
  // of this one, or before its answers came on.
  function stray(e, b) {
    if (e.detail > 1 && first !== b.key) return true;
    return atWork(e).some(function (p) {
      return p.on !== b.key || p.at <= b.on || !e.currentTarget.contains(p.from);
    });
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
    guard();
    if (!yes) return;
    settle();
    jumps += 1;
    fade();
    look();
  }
  // (its answers stand once the motion it opens with is over)
  bar.addEventListener("animationend", look);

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
  // The app under the list, in its frame (on the review of a save, the draft).
  // With the list open the keyboard is the list's until the owner gives it to
  // the app, by a press on it or by Tab: what is typed for harness never
  // reaches the app. An app can take the focus by itself, and the page only
  // learns that it is in the frame. So a clear layer lies over the frame: a
  // press on that is the owner's for certain. It opens for the mouse while no
  // field of the list has the focus (the press goes to the app then), and
  // while the wheel turns, which it can't pass on.
  var app = document.querySelector(".under iframe");
  var layer = null;
  // what of this page had the focus last; whether the app was given the
  // keyboard; whether the mouse is over it with the layer open; when Tab was
  // pressed, until the focus is somewhere in this page; the wheel's time
  var last = null;
  var given = false;
  var over = false;
  var tabbed = 0;
  var wheeling = 0;
  // the line that says why the app is hidden, and the look at the focus of
  // an engine that doesn't tell (or tells it to no window in the background)
  var took = null;
  var watch = 0;

  function inField() {
    return !!last && last.tagName === "INPUT" && bar.contains(last);
  }
  function anyWords() {
    var some = false;
    every(function (b) {
      if (typed(b) || b.kept) some = true;
    });
    return some;
  }
  // The layer as it should be: over the frame, open or not. It ends where the
  // app does to the fraction of a pixel, which a browser's zoom leaves: rounded
  // up it would be wider than the page, and the page would scroll.
  function cover() {
    if (!layer) return;
    setHidden(layer, bar.hidden);
    layer.classList.toggle("open", given || over || !!wheeling);
    if (bar.hidden || app.hidden) return;
    layer.style.top = app.offsetTop + "px";
    layer.style.left = app.offsetLeft + "px";
    var end = app.getBoundingClientRect();
    var from = layer.getBoundingClientRect();
    layer.style.width = end.right - from.left + "px";
    layer.style.height = end.bottom - from.top + "px";
  }
  // The list opened or closed: closed, the app is there again as it was.
  function guard() {
    if (!app) return;
    clearInterval(watch);
    clearTimeout(wheeling);
    given = over = false;
    tabbed = wheeling = 0;
    if (bar.hidden && took) {
      took.remove();
      took = null;
      app.hidden = false;
    }
    if (!bar.hidden) watch = setInterval(entered, 250);
    cover();
  }

  // The focus is in the app's frame. The owner's doing: the list closes (the
  // app's Escape is its own then), unless a field in it holds text. The app's:
  // the focus goes back, and the app is hidden until the list closes, the
  // one thing that keeps it from taking the focus again. (While the wheel
  // turns it may have been a press: the focus goes back, no more.)
  function entered() {
    if (bar.hidden || given || !app || document.activeElement !== app) return;
    if (over || Date.now() - tabbed < 500) return give();
    if (!wheeling) hide();
    var to = last && document.contains(last) && !last.disabled ? last : toggle;
    var from = to.selectionStart;
    var end = to.selectionEnd;
    var back = function () {
      var now = document.activeElement;
      if (bar.hidden || given || (now && now !== document.body && now !== app && now !== to)) return;
      to.blur();
      to.focus({ preventScroll: true });
      if (typeof from === "number") to.setSelectionRange(from, end);
    };
    // (while the focus still moves, Chromium only seems to take it back: once more when it has)
    back();
    setTimeout(back, 0);
  }
  function give() {
    given = true;
    if (anyWords()) cover();
    else show(false);
  }
  function hide() {
    if (took) return;
    took = el("p", "took");
    took.setAttribute("role", "status");
    // in its place, or over the list where that takes the whole window's width
    var beside = window.innerWidth >= 700;
    if (beside) took.style.minHeight = app.offsetHeight + "px";
    settled(function () {
      app.hidden = true;
      if (beside) app.after(took);
      else bar.before(took);
      mark(took, plain(app.title) + " took the keyboard. It's hidden while this list is open.");
    });
  }

  if (app) {
    layer = el("div", "layer");
    layer.hidden = true;
    app.after(layer);
    // (the focus stays where it is until the press is over)
    layer.addEventListener("mousedown", function (e) {
      e.preventDefault();
    });
    layer.addEventListener("click", function () {
      if (app.hidden && anyWords()) return;
      give();
      go(app);
    });
    ["pointerover", "pointermove"].forEach(function (kind) {
      layer.addEventListener(kind, function (e) {
        if (over || inField() || e.pointerType === "touch") return;
        over = true;
        cover();
      });
    });
    // (an app in a process of its own doesn't hear a wheel that began on the
    // layer: the page does, as the frame's, until it rests)
    document.addEventListener(
      "wheel",
      function (e) {
        if (e.target !== layer && !(e.target === app && wheeling)) return;
        clearTimeout(wheeling);
        wheeling = setTimeout(function () {
          wheeling = 0;
          cover();
        }, 1000);
        cover();
      },
      { capture: true, passive: true }
    );
    document.addEventListener("pointerover", function (e) {
      if (!over || e.target === app || e.target === layer) return;
      over = false;
      cover();
    });
    document.addEventListener("focusin", function (e) {
      if (e.target === app) return;
      last = e.target;
      given = false;
      tabbed = 0;
      if (inField()) over = false;
      cover();
    });
    document.addEventListener("focusout", function () {
      setTimeout(function () {
        if (!document.activeElement || document.activeElement === document.body) last = null;
      }, 0);
    });
    document.addEventListener(
      "keydown",
      function (e) {
        tabbed = e.key === "Tab" ? Date.now() : 0;
        if (!wheeling) return;
        clearTimeout(wheeling);
        wheeling = 0;
        cover();
      },
      true
    );
  }

  // The Inbox asks for the review page of a save, which its frame can't open
  // itself. Only harness's own Inbox is heard: no other app opens under that name.
  if (app && /\/inbox$/.test(location.pathname))
    window.addEventListener("message", function (e) {
      var page = e.source === app.contentWindow && e.data ? reviewPage(e.data.review) : "";
      if (page) location.assign(page);
    });

  // No answer came, or it broke off on its way. (The browser's own words for
  // it differ from one web view to the next.)
  function unanswered() {
    throw new Error(AWAY);
  }

  // harness's answer, whole and as `fits` needs it. A refusal is thrown in
  // harness's own words (`said`): an {"error": …}, or one plain sentence, as
  // a link from an earlier start gets; then `final`: asking again would get
  // the same. (An app of the desk was opened by no link: there the session is
  // over.) Whatever else comes (a page of something between, another shape)
  // is said in the desk's words, and nothing of it is shown.
  function read(r, fits) {
    return r.text().then(function (t) {
      var d = null;
      try {
        d = JSON.parse(t);
      } catch (_) {}
      if (r.ok && d && fits(d)) return d;
      var line = d === null && /^[^<\n]{1,300}\.$/.test(t);
      var final = line && r.status === 404;
      var own = r.ok ? "" : d && typeof d.error === "string" ? d.error : final && /^\/desk\//.test(location.pathname) ? SIGNED_OUT : line ? t : "";
      var e = new Error(plain(own) || "It didn't work" + (r.ok ? "." : " (" + r.status + ")."));
      e.said = e.message;
      e.own = !!own;
      e.final = final;
      throw e;
    }, unanswered);
  }

  function withItems(d) {
    return (
      Array.isArray(d.items) &&
      d.items.every(function (it) {
        return !!it && typeof it === "object";
      })
    );
  }
  function result(d) {
    return typeof d.took === "string" && typeof d.said === "string";
  }

  function put(b, text, bad) {
    bidi.text(mark(b.note, text), "label");
    b.note.className = bad ? "note bad" : "note";
  }

  // What an answer came to, in its item's box: the line is always there,
  // so its words move nothing (a sentence of two rows is a change like any
  // other).
  function say(b, text, bad) {
    settled(function () {
      put(b, text, bad);
    });
    b.awayAt = text === absent() || text === AWAY || text === UNREACHED ? Date.now() : 0;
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

  // whether it was answered here (on its way, or taken), or is closed
  function sent(b) {
    return b.busy || !!b.hold || b.gone;
  }

  // whether there are words in its field
  function typed(b) {
    return !!b.input && !!b.input.value.trim();
  }

  // An item's answers as they stand. Off, every one, while one is on its
  // way (the pressed one stays lit), once it is answered or closed, and
  // while harness isn't answering; while its field holds text all but
  // "Send", which is the lit one then; until its text was read those that
  // allow something, which say why. Off by aria-disabled (and the field by
  // read-only), not by the attribute: the focus stays where it is.
  function offs(b) {
    var over = sent(b);
    var words = typed(b);
    b.box.classList.toggle("worded", words);
    b.controls.forEach(function (c) {
      var unread = !b.gone && !b.read && b.allows.indexOf(c) >= 0;
      if (c === b.input) c.readOnly = over;
      else if (over || unread || away() || (words && c !== b.send)) setAttr(c, "aria-disabled", "true");
      else if (c.getAttribute("aria-disabled")) {
        c.removeAttribute("aria-disabled");
        // (it comes on for the presses that begin from now on)
        b.on = Date.now();
      }
      if (unread) setAttr(c, "title", "Its text isn't in view");
      else c.removeAttribute("title");
      c.classList.toggle("pressed", over && c === b.pressed);
    });
    nears(b);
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

  // "Dismiss" of a closed item's box. It takes no press that began before
  // its first half second was over either: a key held down on the answer
  // must not put the line away unread.
  function dismiss(b) {
    var away = el("button", "link away");
    away.type = "button";
    away.append(el("span", null, "Dismiss"));
    away.addEventListener("click", function (e) {
      if (tooSoon(b.goneAt, e)) return;
      if (!stray(e, b)) putAway(b);
    });
    return away;
  }

  function goes(b) {
    fromShown(function (at) {
      b.goneAt = at;
    });
  }

  function close(b) {
    b.gone = true;
    goes(b);
    b.awayAt = 0;
    b.pressed = null;
    b.box.classList.add("gone");
    offs(b);
    whole(b);
    tally();
  }

  // How the item of `b` closed, as harness says it in `list`; of one it
  // doesn't name, only that it is closed. An answer from here that had no
  // reply may be the one that closed it, one on its way as the page was left
  // is the owner's own.
  function closedSaid(b, list) {
    var c = list.filter(function (x) {
      return x.id === b.id && x.created === b.created;
    })[0];
    if (!c) return "It is closed.";
    return c.said !== "Answered elsewhere." ? c.said : b.unsure ? "It is closed." : b.sent ? "Answered." : c.said;
  }

  // The item is closed while its box holds typed text or the focus: the box
  // does not go by itself. It stays as it is, its answers off, the text
  // still there to select; its line says why, with Dismiss.
  function keep(b, text, bad) {
    var way = dismiss(b);
    var had = b.review && document.activeElement === b.review;
    close(b);
    put(b, "", bad);
    b.note.append(mark(el("span"), text), way);
    // (a closed item has no review: its link goes, and leaves its room)
    if (had) go(way);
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
  function answer(b, key, text, done, pressed, e) {
    if (b.gone) return;
    shown();
    var own = e.currentTarget === b.input && rolled.to === b.input;
    if (b.busy || b.hold || tooSoon(Math.max(moved, own ? 0 : rolled.at, b.since), e)) return;
    if (away()) return say(b, absent(), true);
    // the field holds text: only "Send" answers
    if (typed(b) && pressed !== b.send) return say(b, WORDED, false);
    // what allows something: its text read, and the answer itself in sight, as
    // the press began too (a key or a screen reader presses it where it isn't:
    // it is brought there)
    if (b.allows.indexOf(pressed) >= 0) {
      var seen = near(pressed) && !atWork(e).some(function (p) {
        return p.hid;
      });
      if (!seen || !b.read) say(b, b.read ? OUT : UNSEEN, false);
      if (!seen) {
        bring(pressed);
        pause(b);
      }
      if (!seen || !b.read) return;
    }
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
      .then(function (r) {
        return read(r, result);
      })
      .then(function (d) {
        var taken = d.took === "taken";
        var said = plain(d.said);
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
        // (only harness's own words say that nothing came of it)
        b.unsure = !(e && e.own);
        // harness answered, with an error: its own sentence, as the desk says it;
        // or its answer broke off (AWAY): what was sent did get there
        var said = e && e.said ? "Not answered: " + e.said + (/[.!?…]$/.test(e.said) ? "" : ".") : "";
        say(b, said || (e && e.message === AWAY ? AWAY : UNREACHED), true);
        offs(b);
      });
  }

  // An item's box is found by its number and the time it was made: a number
  // may come again for something else (harness started on an empty folder),
  // and that is a new item, not the one that was here.
  function keyOf(it) {
    return "i" + it.id + (it.created ? " " + it.created : "");
  }

  // an item's title and the text under it, no word twice, as on the desk: a
  // body starts with its title's own line. Harness cuts a title at 200 bytes:
  // where the line goes on, the title ends at its last whole word (at
  // harness's cut when there is no blank in its last 60 letters) with "…",
  // and the text goes on from there
  function titled(title, body) {
    if (typeof title !== "string" || !title || body.indexOf(title) !== 0) return [title, body];
    var on = body.slice(title.length);
    if (!on || on[0] === "\n") return [title, on.replace(/^\n+/, "")];
    // (a shorter title is whole: the body only begins with the same words)
    if (new TextEncoder().encode(title).length < 197) return [title, body];
    var word = (title + on[0]).search(/\s+\S*$/);
    var at = word < title.length - 60 ? title.length : word;
    return [title.slice(0, at) + "…", "…" + body.slice(at)];
  }

  // The review page of an app's save, where this page may look at it: on the
  // desk's pages by the desk's own address, which has the way back there.
  // None on that very page.
  function reviewPage(id) {
    if (!/^[0-9a-f]{16}$/.test(id)) return "";
    var page = (/^\/desk\//.test(location.pathname) ? "/desk/apps/" : api.replace(/api\/$/, "")) + "review/" + id;
    return page === location.pathname ? "" : page;
  }

  function make(it) {
    var b = { it: it, id: it.id, created: it.created, key: keyOf(it), busy: false, unsure: false, sent: false, hold: 0, gone: false, goneAt: 0, focus: false, urgent: !!it.urgent, awayAt: 0, texts: [], said: JSON.stringify([it.title, it.body, it.draft]), read: false, since: 0, on: 0, timer: 0, controls: [], allows: [], pressed: null, input: null, send: null, kept: null, row: null };
    var box = el("div", it.urgent ? "item urgent" : "item");
    var kind = cap(it.kind || "item");
    // a private item is titled as the Inbox titles it; one with no title, by its kind
    var both = titled(it.title, typeof it.body === "string" ? it.body : "");
    var body = both[1];
    box.append(bidi.text(paths(mark(el("div", "title"), words(both[0]) || kind)), bidi.call(both[0])));
    // (a private text that is not the title's own is said by its size too)
    if (it.body && typeof it.body !== "string" && !(it.title && it.title.hmac && it.title.hmac === it.body.hmac)) body = words(it.body);
    var draft = words(it.draft);
    [["body", body, bidi.call(both[0], body)], ["draft", draft]].forEach(function (x) {
      if (!x[1]) return;
      var text = el("div", "text");
      text.append(bidi.text(paths(mark(el("div", x[0]), x[1]), true), x[2]));
      box.append(text);
    });
    Array.prototype.forEach.call(box.children, function (e) {
      if (e.textContent) b.texts.push(textOf(e));
    });
    // (a link beside the texts: it answers nothing, and is none of what is read)
    if (reviewPage(it.review)) {
      b.review = el("a", "link review");
      b.review.href = reviewPage(it.review);
      b.review.append(el("span", null, "Review every file"));
      box.append(b.review);
    }
    // what it is, in one line: "Urgent · Approval · started by you · in Work"
    // (each dot stays with what follows it when the line wraps)
    var meta = mark(el("div", "meta"), plain([kind, "started by " + starter(it.by), where(it)].filter(Boolean).join(" · ")));
    bidi.text(meta, "label", [plain(titles[it.conversation] || it.conversation || "")]);
    if (it.urgent) meta.prepend(el("span", "urg", "Urgent"), document.createTextNode(" · "));
    meta.title = "Item " + it.id;
    b.all = el("button", "link all");
    b.all.type = "button";
    b.all.hidden = true;
    b.all.append(el("span", null, "Show all"));
    b.all.addEventListener("click", function (e) {
      if (!stray(e, b)) showAll(b);
    });
    var row = el("div", "choices");
    (it.choices || []).forEach(function (c) {
      var btn = bidi.apart(mark(el("button"), c.label));
      btn.type = "button";
      btn.addEventListener("click", function (e) {
        if (stray(e, b)) return;
        answer(b, c.key, null, "Answered: " + c.label + (/[.!?…]$/.test(c.label) ? "" : "."), btn, e);
      });
      row.append(btn);
      b.controls.push(btn);
      if (REFUSING.indexOf(c.key) < 0) b.allows.push(btn);
    });
    if (it.text && it.text !== "none") {
      var input = el("input");
      input.type = "text";
      input.dir = "auto";
      input.placeholder = it.text === "reason" ? "Deny, and say why" : it.text === "draft" ? "Your own version" : "Your answer";
      input.setAttribute("aria-label", input.placeholder);
      var send = el("button", null, "Send");
      send.type = "button";
      var sendText = function (e) {
        if (stray(e, b)) return;
        // nothing typed: the field takes the focus, so it shows where to type
        if (!input.value.trim()) return go(input, e.detail > 0);
        answer(b, "", input.value, "Answered.", send, e);
      };
      send.addEventListener("click", sendText);
      input.addEventListener("keydown", function (e) {
        // (the Enter that takes an input method's word; an older WebKit tells it by keyCode 229 alone)
        if (e.key === "Enter" && !e.isComposing && e.keyCode !== 229) sendText(e);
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
      // (a reason goes with "Deny")
      if (it.text !== "reason") b.allows.push(send);
      b.input = input;
      b.send = send;
    }
    b.note = el("p", "note");
    b.note.setAttribute("role", "status");
    b.row = row;
    box.append(meta, b.all, row, b.note);
    b.box = box;
    // (nothing to allow: nothing waits for its text)
    if (!b.allows.length) b.read = true;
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
    b.kept.dir = "auto";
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
  // same place, with what was typed, read and focused in the old one.
  // `open`: harness's urgent alerts nobody is on; `closed`: how the items
  // closed last did, in its words. (Run in steady: see load.)
  function sync(items, open, closed) {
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
      // (another text or another draft: to be read anew)
      if (old.said === b.said) {
        b.texts.forEach(function (x, i) {
          ["seen", "was", "head", "foot", "read", "to"].forEach(function (k) {
            x[k] = old.texts[i][k];
          });
        });
        b.read = b.read || old.read;
        b.all.hidden = b.read || old.all.hidden;
        if (old.box.classList.contains("part")) b.box.classList.add("part");
        // (one still held is held anew, with its new row)
        if (young(old.since)) pause(b);
        else b.since = old.since;
      }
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
      if (held || rested === b) return keep(b, closedSaid(b, closed), false);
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
    fade();
  }

  // What is typed in an item's field and not sent goes with the tab, as on
  // the desk (desk.js: leaving). The page is loaded anew on the way to the
  // desk, to an app and back: as it is left it puts the words of its open
  // items in sessionStorage under the desk's own key and in its shape,
  // beside what the desk has there. The first list drawn takes those of
  // its items out again, so words typed in one place stand in the item's
  // field in the other; the rest stays there for the desk, also what this
  // page knows nothing of (the desk's `own`, or one added later): it is
  // handed on as it stands. Nothing is put
  // there while the page is open, and never in localStorage. (An app's
  // frame has no origin and can't read it.)
  var LEFT = "desk.unsent";
  // The way back to the desk leads to the conversation this tab came from:
  // the desk puts its name there as it is left (desk.js: leaving), and opens
  // Main by itself when that one is gone. In a tab that had no desk, or
  // without the browser's storage, it is the desk as it opens. (Behind the
  // "#" and escaped, whatever stands there names a conversation, no page.)
  var CAME = "desk.conv";
  function deskLink() {
    try {
      var conv = sessionStorage.getItem(CAME);
      if (conv && conv !== "main") return "/desk#" + encodeURIComponent(conv);
    } catch (_) {}
    return "/desk";
  }
  function wayBack() {
    [].slice.call(header.querySelectorAll("a")).forEach(function (a) {
      if (/^\/desk(#|$)/.test(a.getAttribute("href") || "")) a.setAttribute("href", deskLink());
    });
  }
  var taken = false;
  // the boxes whose words were put there as the page was left last
  var stored = [];

  function unsent() {
    var k = null;
    try {
      k = JSON.parse(sessionStorage.getItem(LEFT));
    } catch (_) {}
    k = k && typeof k === "object" && !Array.isArray(k) ? k : {};
    ["drafts", "lost", "items"].forEach(function (x) {
      if (!Array.isArray(k[x])) k[x] = [];
    });
    return k;
  }

  // False: the browser's storage is full, or there is none.
  function putUnsent(k) {
    try {
      // (null and an empty list are nothing)
      var some = Object.keys(k).some(function (x) {
        return Array.isArray(k[x]) ? k[x].length : k[x] != null;
      });
      if (some) sessionStorage.setItem(LEFT, JSON.stringify(k));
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
    end(final ? why : "");
    var was = away();
    if (!lost) {
      if (!why || !header) return;
      lost = el("div", "lost");
      lost.setAttribute("role", "status");
      header.insertBefore(lost, live || toggle);
    }
    if (why && !/[.!?…]$/.test(why)) why += ".";
    var line = why ? (final ? why : why + " Trying again…") : "";
    if (lost.textContent !== line) bidi.text(mark(lost, line), "label");
    // (its strip takes room at the foot of the list)
    settled(function () {
      setHidden(lost, !why);
      fitLost();
    });
    if (was === away()) return;
    every(offs);
    // the answers come on again: to a press already on its way they are new
    if (was) settle();
  }

  // The strip at the page's foot: the line of the two that is shown, where it
  // has no place in the header; null while neither stands there.
  function strip() {
    var line = away() ? lost : newer;
    return line && !line.hidden && !line.classList.contains("in") ? line : null;
  }

  // The line stands in the header from 700 px up, where it has the room
  // there; else it is a strip at the page's foot, clear of the header (the
  // list leaves room under its last box: "off"). One line at a time: while
  // harness isn't answering, "Reload" would load nothing (newVersion).
  // "Reload" that came, or now stands elsewhere, takes no press that began
  // before: it was for what lay there (newerAt).
  // The app (or the page's own part: `ground`) ends where the strip of a new
  // version begins, for that one stays: its own last row is never under it.
  // While harness isn't answering it keeps the height it had.
  function fitLost() {
    if (newer && newer.hidden !== away()) {
      if (away() && newer.contains(document.activeElement)) go(toggle);
      setHidden(newer, away());
    }
    var line = away() ? lost : newer;
    if (lost) lost.style.minHeight = "";
    var wide = !!line && typeof window !== "undefined" && window.innerWidth >= 700;
    if (line) line.classList.toggle("in", wide);
    if (wide && line.offsetHeight > 44) line.classList.remove("in");
    bar.classList.toggle("off", !!strip());
    // (the strip takes from what is in sight of the list)
    requestAnimationFrame(function () {
      every(nears);
    });
    lies();
    if (!newer) return;
    var room = "";
    if (away()) {
      newerWas = null;
      // (it stays as high as it was beside the other strip: this one, a
      // line lower, takes the whole of that room)
      if (strip()) room = lost.style.minHeight = ground.style.marginBottom;
    } else {
      var at = newer.lastChild.getBoundingClientRect();
      if (!newerWas || shifted(at, newerWas)) newerNow();
      newerWas = at;
      if (strip()) room = newer.getBoundingClientRect().height + "px";
    }
    if (ground.style.marginBottom === room) return;
    ground.style.marginBottom = room;
    cover();
  }

  // The app in the frame is the version it was opened as. harness serves no
  // file of an older one and answers none of its calls, so where another is
  // approved meanwhile, that is said, with a way to it, where the line above
  // stands. The page never goes there by itself: something may be typed in
  // the app. (An app taken away has no new version: nothing is said.)
  var newer = null;
  var newerAt = 0;
  function newerNow() {
    fromShown(function (at) {
      newerAt = at;
    });
  }
  var newerWas = null;
  function newVersion() {
    var name = !newer && frame && frame.getAttribute("data-app");
    if (!name) return;
    fetch(api + "app/" + name)
      .then(function (r) {
        return r.ok ? r.json() : null;
      })
      .then(function (d) {
        if (d && d.version && String(d.version) !== frame.getAttribute("data-version")) offerReload("This app has a new version.");
      })
      // (no answer: load says so)
      .catch(function () {});
  }
  // Harness itself was replaced while the page was open (an update, another
  // build): the page's own scripts are of other files than harness's. The
  // same line says it, and in place of an app's new version, which its
  // "Reload" brings along. (A page that knows no version says nothing.)
  var UPDATED = "harness was updated.";
  function learn(r) {
    serves = (r.headers && r.headers.get("x-harness-built")) || serves;
  }
  function updated() {
    return !!built && serves !== built;
  }
  // (an answer that is on its way is waited for, until `until`: the page
  // loaded anew couldn't tell that it was this one's)
  function loadAnew(until) {
    var sent = false;
    every(function (b) {
      if (b.busy) sent = true;
    });
    if (!sent || Date.now() >= until) return location.reload();
    setTimeout(function () {
      loadAnew(until);
    }, 50);
  }
  function offerReload(why) {
    if (newer) {
      if (why !== UPDATED || newer.firstChild.textContent === why) return;
      newer.firstChild.textContent = why;
      settled(fitLost);
      return;
    }
    newer = el("div", "newer");
    var said = el("div", "said");
    said.setAttribute("role", "status");
    var again = el("button", null, "Reload");
    again.type = "button";
    // (a press that began before it was there was for what lay under it)
    again.addEventListener("click", function (e) {
      if (!tooSoon(newerAt, e)) loadAnew(Date.now() + 3000);
    });
    newer.append(said, again);
    header.insertBefore(newer, live || toggle);
    said.textContent = why;
    settled(fitLost);
  }

  // harness's own app in the frame (Inbox, Log, Files; an owner's app has its
  // name on it, and is neither told nor heard) says where it stands: its
  // address and what it keeps with that. It is kept with this page's address:
  // a load of this page gives the frame its first address again, and the app
  // is told where it was. A word without a place asks for that.
  // `shut`: why no answer can come any more, as the app says it after what it
  // couldn't do ("signed out."), so that it agrees with the header.
  var appAt = null;
  var shut = "";
  // the app in the frame has said a word; the frame was sent to `src` for want
  // of one, and that wasn't answered yet; `by`: the link its page came by
  var spoke = false;
  var tried = false;
  var unheard = 0;
  var by = "";
  // An app says its first word before its page's load is told (`ahead`): a load
  // without one (`silent`) is of a page that is none of harness's. `first`: the
  // frame's first page, whose load may have been over before this script was
  // there; the window's own load comes after it for certain.
  var first = true;
  var ahead = false;
  var silent = false;
  // the frame's first address is known to be of an earlier start of harness
  var past = false;
  // how much of its foot the line above lies over (fitLost): what the app
  // says there stands clear of it, in whole px, with no slit between the two
  var covered = 0;
  var src = "";
  // the frame's new address, once this page took a new link
  var from = "";
  function ours() {
    return !!frame && !frame.getAttribute("data-app");
  }
  function tellApp(word) {
    if (ours()) frame.contentWindow.postMessage(word, "*");
  }
  function end(why) {
    var now = why ? why.charAt(0).toLowerCase() + why.slice(1).replace(/\. .*$/, ".") : "";
    if (now === shut) return;
    shut = now;
    tellApp({ ended: shut });
    if (shut)
      every(function (b) {
        if (b.note.textContent === AWAY) say(b, absent(), true);
      });
  }
  // why a press comes to nothing while no answer comes, as the header has it
  function absent() {
    return shut ? shut.charAt(0).toUpperCase() + shut.slice(1) : AWAY;
  }
  function lies() {
    var now = strip() === lost && lost && ours() ? Math.max(0, Math.floor(frame.getBoundingClientRect().bottom - lost.getBoundingClientRect().top)) : 0;
    if (now === covered) return;
    covered = now;
    tellApp({ under: covered });
  }
  function stoodAt() {
    var word = { ended: shut, place: appAt };
    if (covered) word.under = covered;
    if (from) word.from = from;
    tellApp(word);
  }
  function hear(e) {
    if (!ours() || e.source !== frame.contentWindow || !e.data || !("place" in Object(e.data))) return;
    var p = e.data.place;
    if (p === null || first) ahead = !silent;
    silent = tried = past = false;
    spoke = true;
    clearTimeout(unheard);
    clearTimeout(slow);
    slow = 0;
    frame.classList.add("spoke");
    instead("");
    if (p === null) return stoodAt();
    if (typeof p !== "object" || !/^(#[^\s<>"]*)?$/.test(p.at) || typeof p.state !== "object") return;
    var now = { at: p.at, state: p.state };
    var said = JSON.stringify(now);
    if (said.length > 20000 || said === JSON.stringify(appAt)) return;
    appAt = now;
    keepAt();
  }
  function keepAt() {
    try {
      history.replaceState({ app: appAt, by: by }, "");
    } catch (_) {
      // (a web view that keeps nothing with an address)
    }
  }
  // Back may lead the frame to an address of an earlier start of harness,
  // where nothing is any more: an app that says no word gets today's address,
  // once. (The long wait is for one whose load isn't told.)
  function reload() {
    tried = true;
    first = ahead = silent = past = false;
    by = src;
    unseen();
    if (notice && !notice.hidden) instead("Loading…");
    frame.contentWindow.location.replace(src);
    keepAt();
    listen(8000);
  }
  function loaded() {
    first = false;
    if (ahead) {
      ahead = false;
      return;
    }
    if (past) return reload();
    silent = true;
    unseen();
    stoodAt();
    // (sent on just now, it may be the load of the page before)
    listen(tried ? 1000 : 500);
  }
  function listen(ms) {
    clearTimeout(unheard);
    unheard = setTimeout(function () {
      // (while harness isn't answering there is no page to go on to either)
      if (away()) {
        tried = false;
        listen(1000);
      } else if (!tried) return reload();
      instead((frame.title === "Files" ? "" : "The ") + frame.title + " didn't load.", true);
    }, ms);
  }
  // The app is in view from its first word on (shell.css: .spoke): until then
  // the browser's page about an address that is no more may stand in the frame,
  // or a white one. In its place this page says that it is loading, where that
  // takes a second, and that it didn't, with a way to try again.
  var notice = null;
  var slow = 0;
  function unseen() {
    spoke = false;
    frame.classList.remove("spoke");
    if (!slow)
      slow = setTimeout(function () {
        if (!notice || notice.hidden) instead("Loading…");
      }, 1000);
  }
  function instead(text, over) {
    if (!notice) {
      if (!text) return;
      notice = el("div", "unloaded");
      notice.hidden = true;
      var said = el("p");
      said.setAttribute("role", "status");
      var again = el("button", null, "Try again");
      again.type = "button";
      again.addEventListener("click", reload);
      notice.append(said, again);
      frame.after(notice);
    }
    if (!text && notice.hidden) return;
    var held = document.activeElement === frame || notice.contains(document.activeElement);
    notice.hidden = !text;
    notice.lastChild.hidden = !over;
    if (notice.firstChild.textContent !== text) notice.firstChild.textContent = text;
    // (the keys have nothing to go to in the frame then)
    frame.classList.toggle("off", !!over);
    if (held) go(over ? notice.lastChild : frame);
  }

  // A page of the desk is opened by its session, not by a link. The link in it
  // ends with harness, so where harness answers that it is an old one, it
  // isn't asked any more; whether there is a session (again) is, and then the
  // page takes its new link from its own address, as it stands. So does the
  // app in its frame; an owner's app can't, and something may be typed in it.
  var old = false;
  function seek() {
    fetch("/desk/api/events?after=0&wait=0")
      .then(function (r) {
        // (only a 401 says that there is no session; harness may fail at this too)
        if (r.status === 401) {
          misses = 0;
          if (old) link(SIGNED_OUT, true);
          return;
        }
        if (!r.ok) unanswered();
        learn(r);
        if (!old) return;
        return fetch(ours() ? location.pathname + location.search : "/desk/apps/inbox")
          .then(function (r) {
            return r.ok ? r.text() : "";
          })
          .then(function (html) {
            var page = new DOMParser().parseFromString(html, "text/html");
            var now = page.body && page.body.getAttribute("data-api");
            if (!old) return;
            if (!now || now === api) unanswered();
            misses = 0;
            api = now;
            old = false;
            if (ours()) {
              src = page.querySelector("body > .under > iframe").getAttribute("src");
              from = src.replace(/\?.*$/, "");
              shut = "";
              if (spoke) tellApp({ ended: "", from: from });
              else reload();
            } else if (frame) offerReload(updated() ? UPDATED : "This app is from an earlier start of harness.");
            load();
          });
      })
      .catch(function () {
        misses += 1;
        if (misses > 1) link(AWAY);
      });
  }

  // A live session (harness clicks and types in an app of a desktop): said
  // before "Needs you" in the small window's words, "Live session: Safari
  // until 14:02", and a way to the desk, where "Stop session" is. It goes
  // when harness says so, or when its time is over.
  var live = null;
  var liveTimer = 0;
  // harness's offset from UTC at a moment, in minutes: what its clocks had, or
  // will have, then (a clock that changes says when: utc_changes), else today's
  function offsetAt(d, at) {
    return (Array.isArray(d.utc_changes) ? d.utc_changes : []).reduce(function (min, c) {
      return Array.isArray(c) && typeof c[0] === "number" && typeof c[1] === "number" && c[0] <= at ? c[1] : min;
    }, typeof d.utc_offset === "number" ? d.utc_offset : 0);
  }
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
      settled(function () {
        session(null, 0);
        fitLost();
      });
    }, left + 50);
    var app = plain(s.app || "");
    var end = new Date((s.until + offset * 60) * 1000).toISOString().slice(11, 16);
    var until = " until " + end + (s.paused ? ", paused" : "") + (s.dry ? ", dry run" : "");
    var said = "Live session: " + app + until;
    if (live && live.getAttribute("aria-label") === said) return;
    if (!live) {
      live = el("a", "live");
      live.setAttribute("href", deskLink());
      header.insertBefore(live, toggle);
    }
    live.title = bidi.line(said, "label", [app]);
    live.setAttribute("aria-label", said);
    var more = el("span", "more", ": ");
    more.append(bidi.name(mark(el("span", "app"), app)), document.createTextNode(until));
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
  // (the header's height as it was fitted: when it changes by itself, the
  // reader's own spacing or a font that came late did it, and it is fitted
  // again; the way back's width tells it where the height stays as it is)
  // (the page of apps has no way back: there its name tells it)
  var way = header.querySelector("a") || header.querySelector("h1");
  var fitted = "";
  function sized() {
    return header.offsetHeight + " " + (way ? way.offsetWidth : 0);
  }
  function fitLive() {
    fitName();
    fitted = sized();
  }
  if (typeof ResizeObserver === "function") {
    var sizes = new ResizeObserver(function () {
      requestAnimationFrame(function () {
        if (sized() !== fitted) fitLive();
      });
    });
    sizes.observe(header);
    if (way) sizes.observe(way);
  }
  function fitName() {
    var name = header.querySelector("h1");
    if (!name || typeof window === "undefined") return;
    name.classList.remove("cut");
    name.style.webkitLineClamp = "";
    name.style.wordBreak = "";
    name.title = "";
    if (live) fitBeside(name);
    // "Desk" stands on the first row of a name that has several: as much room
    // is under its word as the name has under that row (shell.css: --under)
    var under = name.getBoundingClientRect().height - parseFloat(getComputedStyle(name).lineHeight);
    header.style.setProperty("--under", (under > 1 ? under : 0) + "px");
  }
  function fitBeside(name) {
    clear();
    live.className = "live out";
    var was = name.getBoundingClientRect();
    var ways = ["live", "live brief", "live brief two"];
    // (with the reader's own room between the letters, wider than ours, it
    // is "Live" alone before a short name is cut: its title says the rest)
    var set = getComputedStyle(name);
    if (parseFloat(set.letterSpacing) > 0.08 * parseFloat(set.fontSize)) ways.push("live brief short");
    var fits = ways.some(function (as) {
      live.className = as;
      setText(live.firstChild, / short$/.test(as) ? "Live" : "Live session");
      // (half a pixel less may already be a row more)
      var now = name.getBoundingClientRect();
      return now.width > was.width - 0.5 && !(now.height > was.height + 1);
    });
    if (fits) return;
    var rows = Math.round(was.height / parseFloat(getComputedStyle(name).lineHeight)) || 1;
    name.style.webkitLineClamp = String(rows);
    // (one row is filled to its end: a word that doesn't fit whole would be
    // on the next one, and "Review: notes" would say no more than "Review:…")
    if (rows === 1) name.style.wordBreak = "break-all";
    name.classList.add("cut");
    name.title = bidi.line(name.textContent);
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

  // The page of apps is as it was loaded too, and an answer to a save may
  // bring an app, or a new version of one, a moment after its question is
  // closed. So the rows are read again with the next few lists, and once as
  // the page comes back into view. A row that is as it was stays in place;
  // nothing moves under a press, and one that began before the rows moved
  // opens none.
  var saves = [];
  var readRows = 0;
  var rowsAt = 0;
  function rowsNow() {
    fromShown(function (at) {
      rowsAt = at;
    });
  }
  function rows(items) {
    if (!part || part.className === "review") return;
    var open = items.filter(function (it) {
      return it.review;
    }).map(keyOf);
    if (saves.some(function (k) {
      return open.indexOf(k) < 0;
    })) readRows = 5;
    saves = open;
    if (!readRows) return;
    readRows -= 1;
    fetch(location.pathname)
      .then(function (r) {
        return r.ok ? r.text() : "";
      })
      .then(function (html) {
        var now = new DOMParser().parseFromString(html, "text/html").querySelector("main > ul");
        var was = part.querySelector("ul");
        if (!now || !was || now.innerHTML === was.innerHTML) return;
        if (left || Object.keys(pressing).length) {
          readRows = Math.max(readRows, 1);
          return;
        }
        var on = was.contains(document.activeElement) ? document.activeElement.getAttribute("href") : "";
        var had = [].slice.call(was.children);
        var next = [].slice.call(now.children).map(function (li) {
          return had.filter(function (x) {
            return x.outerHTML === li.outerHTML;
          })[0] || document.importNode(li, true);
        });
        had.forEach(function (li) {
          if (next.indexOf(li) < 0) li.remove();
        });
        next.forEach(function (li, i) {
          if (was.children[i] !== li) was.insertBefore(li, was.children[i] || null);
        });
        rowsNow();
        // (the row that had the focus, in its new words)
        if (on && !was.contains(document.activeElement)) go(was.querySelector('a[href="' + on + '"]') || part);
      })
      .catch(function () {});
  }

  function load() {
    if (old) return seek();
    var asked = Date.now();
    fetch(api + "inbox")
      .then(function (r) {
        learn(r);
        return read(r, withItems);
      }, unanswered)
      .then(function (d) {
        misses = 0;
        link("");
        awayOver(asked);
        titles = {};
        (Array.isArray(d.conversations) ? d.conversations : []).forEach(function (c) {
          if (c && c.name) titles[c.name] = c.title || c.name;
        });
        wear(d.theme);
        leave();
        // (the live session's words and "Needs you" take of the line's room, and
        // give it back; its strip takes room at the foot of the list: one step)
        settled(function () {
          session(d.live, d.live ? offsetAt(d, d.live.until) : 0);
          sync(d.items, typeof d.alerts === "number" ? d.alerts : 0, Array.isArray(d.closed) ? d.closed : []);
          fitLost();
        });
        if (updated()) offerReload(UPDATED);
        newVersion();
        rows(d.items);
      })
      .catch(function (e) {
        misses += 1;
        if (e.final && /^\/desk\//.test(location.pathname)) {
          old = true;
          misses = 0;
          seek();
        } else if (misses > 1 || e.final) link(e.message || AWAY, e.final);
      });
  }

  // a page out of view asks for nothing; back in view it asks at once
  function poll() {
    if (!document.hidden) load();
  }

  bar.addEventListener("scroll", function () {
    fade();
    look();
    leave();
  });
  // (the header's words are as wide as their font)
  if (document.fonts && document.fonts.ready) {
    document.fonts.ready.then(function () {
      settled(function () {
        fitLive();
        fitLost();
      });
    });
  }
  if (typeof window !== "undefined" && window.addEventListener) {
    window.addEventListener("resize", function () {
      // (its lines break elsewhere)
      jumps += 1;
      fitLive();
      fitLost();
      fade();
      // The list stands at the window's right, and zoomed into the part that
      // is seen may be another: the answers it put elsewhere on screen are
      // held. (Told before what is seen tells its own: that is a pinch.)
      if (stood && went(stood)) settle();
      look();
      cover();
    });
    if (window.visualViewport) {
      window.visualViewport.addEventListener("resize", look);
      window.visualViewport.addEventListener("scroll", look);
    }
    window.addEventListener("blur", function () {
      delete pressing.Enter;
      delete pressing[" "];
      // (some engines name the frame only after this)
      entered();
      setTimeout(entered, 0);
    });
    window.addEventListener("pagehide", leaving);
    window.addEventListener("pageshow", function (e) {
      if (!e.persisted) return;
      wayBack();
      shownAgain();
    });
  }
  // The keys go to the app from the start (Page Down, the arrows), when
  // nothing else has the focus.
  function free() {
    return bar.hidden && (!document.activeElement || document.activeElement === document.body);
  }
  var frame = document.querySelector("body > .under > iframe");
  if (frame) {
    var enter = function () {
      if (free()) go(frame);
    };
    frame.addEventListener("load", enter);
    // (a theme that changed while the app was loading)
    frame.addEventListener("load", tint);
    by = src = frame.getAttribute("src");
    // Back gives the frame the address it had. Where that is known to be of an
    // earlier start of harness, it goes on to today's without another wait, but
    // once its load is over: browsers drop what is asked of a frame before.
    try {
      // (the address opened again over itself is a new visit; browsers leave its state)
      var how = window.performance && performance.getEntriesByType && performance.getEntriesByType("navigation")[0];
      var kept = (!how || how.type !== "navigate") && history.state;
      if (kept && ours()) appAt = kept.app || null;
      past = !!kept && !!how && how.type === "back_forward" && !!kept.by && kept.by !== src;
    } catch (_) {}
    if (ours()) {
      frame.addEventListener("load", loaded);
      window.addEventListener("message", hear);
      window.addEventListener("load", function () {
        if (!first) return;
        first = ahead = false;
        if (!spoke) loaded();
      });
      unseen();
      // (it may be there already)
      tellApp({ ended: "", place: appAt });
      listen(8000);
    } else if (past) {
      var on = function () {
        if (past) frame.contentWindow.location.replace(src);
        past = false;
      };
      frame.addEventListener("load", on);
      window.addEventListener("load", on);
    }
    keepAt();
    enter();
  }

  // What harness wrote into the page of an app: its title in the header, each
  // app's on the page of apps, and a save's files.
  bidi.apart(header.querySelector("h1"));
  document.querySelectorAll("body > .under > main li span").forEach(function (e) {
    bidi.name(e);
  });
  document.querySelectorAll("main.review h2, main.review pre").forEach(function (e) {
    bidi.text(e, "code");
  });

  // The review of a save and the page of apps scroll in themselves, so there
  // the keys go to that part (the review is a stop of the Tab key too; the
  // apps' rows are). Its focus from the start is no move of the reader's: it
  // has no ring, and Tab goes on from the page's start, with the header.
  var part = document.querySelector("main.review") || document.querySelector("body > .under > main");
  var ground = frame || part;
  if (part) {
    part.tabIndex = part.className === "review" ? 0 : -1;
    part.setAttribute("aria-label", header.querySelector("h1").textContent);
    if (free()) {
      part.classList.add("arrived");
      go(part);
    }
    part.addEventListener("keydown", function (e) {
      if (e.key !== "Tab" || e.shiftKey || e.target !== part || !part.classList.contains("arrived")) return;
      header.tabIndex = -1;
      go(header);
    });
    // (a window left and come back to is no move either)
    part.addEventListener("blur", function () {
      if (document.activeElement !== part) part.classList.remove("arrived");
    });
    header.addEventListener("blur", function () {
      header.removeAttribute("tabindex");
    });
    part.addEventListener("click", function (e) {
      if (tooSoon(rowsAt, e)) e.preventDefault();
    });
    document.addEventListener("visibilitychange", function () {
      readRows = Math.max(readRows, 1);
    });
  }
  wayBack();
  fitLive();
  poll();
  setInterval(poll, 2000);
  document.addEventListener("visibilitychange", poll);
  document.addEventListener("visibilitychange", look);
})();
