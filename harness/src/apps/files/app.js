// The workspace, where the agent's work lands: folders, text with line
// numbers, images. The place is kept in the frame's own address (#path), so
// Back and Forward walk the folders and a reload opens the same one.
(function () {
  "use strict";
  var state = document.getElementById("state");
  var note = document.getElementById("note");
  var crumbs = document.getElementById("crumbs");
  var entries = document.getElementById("entries");
  var text = document.getElementById("text");
  var image = document.getElementById("image");
  var win = typeof window === "undefined" ? null : window;
  // (the fonts' addresses end with this start of harness, as this page's own does)
  if (document.fonts)
    document.fonts.forEach(function (face) {
      face.load().catch(function () {});
    });
  // the newest path asked for: an answer to an earlier press is dropped
  var asked = 0;
  // the path shown (null: none yet), and where the reader was in each one
  var here = null;
  var places = Object.create(null);
  // harness gave no answer for that path: its place in the page is not the reader's
  var unread = false;
  // the picture drawn last
  var drawn = null;
  // harness's last answer for `here`, as it came and read (null: it refused),
  // its lines when it is a text, and what it says since instead ("": nothing)
  var raw = "";
  var shown = null;
  var wrote = [];
  var trouble = "";
  // what is said of a path that wasn't shown (null: it was)
  var refusal = null;
  // where harness's calls are: beside this page, until harness's page says
  // otherwise; and why none can be answered any more, in that page's words
  var base = "";
  var shut = "";
  var AWAY = "harness isn't answering.";
  // a path is being asked for; one is not in the app's reach (each such call is a line of the log)
  var waits = false;
  var barred = false;
  // the names of each folder drawn, in their order, and this one's before it was drawn last
  var orders = Object.create(null);
  var before = null;
  // the trail's last part
  var mark = null;

  // between the facts of a line: the dot stays with what follows it when the line wraps
  var SEP = " ·\u00a0";

  function el(tag, cls, t) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (t != null) e.textContent = t;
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

  // `s` written into `e`, each such character as its code. A code is in an
  // element of its own, so it can be told from the same letters typed in the
  // text; the element keeps the character it stands for.
  function put(e, s) {
    s = String(s);
    var at = 0;
    e.textContent = "";
    s.replace(HIDDEN, function (all, hidden, i) {
      if (!hidden) return all;
      if (i > at) e.append(document.createTextNode(s.slice(at, i)));
      var c = el("span", "spelled", code(hidden));
      c.setAttribute("data-is", hidden);
      e.append(c);
      at = i + all.length;
      return all;
    });
    if (at === 0) e.textContent = s;
    else if (at < s.length) e.append(document.createTextNode(s.slice(at)));
    return e;
  }

  // the same where there is only text
  function plain(s) {
    return String(s).replace(HIDDEN, function (all, hidden) {
      return hidden ? code(hidden) : all;
    });
  }

  // "0 B", "812 B", "4.7 KB", "20 KB", "3.4 MB": one decimal, never ".0"
  function size(n) {
    n = Number(n) || 0;
    if (n < 1024) return n + " B";
    var units = ["KB", "MB", "GB", "TB"];
    var v = n / 1024;
    var u = 0;
    while (Math.round(v * 10) / 10 >= 1024 && u < units.length - 1) {
      v /= 1024;
      u += 1;
    }
    return Math.round(v * 10) / 10 + " " + units[u];
  }

  function count(n, one, many) {
    return n === 0 ? "" : n + " " + (n === 1 ? one : many);
  }

  // what failed and why, as one sentence with its stop; a reason that has a
  // colon of its own is a sentence after it ("harness" keeps its small h)
  function because(what, why) {
    why = String(why || "").trim();
    if (!why) return what + ".";
    var stop = /[.!?…]$/.test(why) ? "" : ".";
    if (why.indexOf(": ") < 0) return what + ": " + why + stop;
    return what + ". " + (why.indexOf("harness") === 0 ? why : why.charAt(0).toUpperCase() + why.slice(1)) + stop;
  }

  function say(words, bad) {
    bidi.text(put(state, words), "label");
    state.className = bad ? "state bad" : "state";
  }
  // A screen reader says what the reader's own opening brings to that line, not
  // what a reading by the page itself finds (a file that grows, every 20 s).
  function aloud(on) {
    state.setAttribute("aria-live", on ? "polite" : "off");
  }

  // an answer that takes long is said (after the desk's 300 ms), and what is
  // still shown is marked as the place before
  function busy(on) {
    [entries, text, image].forEach(function (e) {
      e.classList.toggle("busy", on);
    });
    entries.setAttribute("aria-busy", on ? "true" : "false");
    if (on) say("Loading…", false);
  }

  function clear() {
    wrote = [];
    entries.textContent = "";
    text.textContent = "";
    text.hidden = true;
    image.hidden = true;
    note.hidden = true;
  }

  // A press that was on its way opens nothing: the second one of a double
  // click, and any in the first half second of a list that was just drawn or
  // moved, as with a row of answers on the desk.
  var HOLD = 500;
  var drawnAt = -HOLD;
  function early(e) {
    return e.detail > 1 || Date.now() - drawnAt < HOLD;
  }
  // The folders in the trail stand where they stood: a press on them waits only
  // where the page itself was moved.
  var stood = 0;
  var movedAt = -HOLD;
  function stray(e) {
    return e.detail > 1 || Date.now() - movedAt < HOLD;
  }
  // The half second counts from the first frame that shows the rows, and has
  // no end until then (Infinity): in a hidden window, or before a frame that
  // comes late, it would run out with nothing of them seen. `page`: the page
  // itself was moved, the trail with it.
  var toShow = false;
  function hold(page) {
    drawnAt = Infinity;
    if (page) movedAt = Infinity;
    whenShown();
  }
  function whenShown() {
    if (toShow) return;
    toShow = true;
    requestAnimationFrame(function () {
      var now = Date.now();
      toShow = false;
      if (drawnAt === Infinity) drawnAt = now;
      if (movedAt === Infinity) movedAt = now;
    });
  }
  // (a window hidden before the half second is over: it counts anew when the
  // window is seen again)
  document.addEventListener("visibilitychange", function () {
    if (!document.hidden) return;
    if (Date.now() - drawnAt < HOLD) hold(Date.now() - movedAt < HOLD);
  });
  // (nor does it take the focus from where the first one left it: a press on a
  // row, or the second one of a double click that began on one or in the trail.
  // Any other, on a file's text or a folder of the trail, is the reader's own.)
  var began = false;
  document.addEventListener("mousedown", function (e) {
    var on = entries.contains(e.target);
    if (e.detail < 2) began = !!e.target.closest("button");
    else on = on || began;
    if (on && Date.now() - drawnAt < HOLD) e.preventDefault();
  });
  // The focus, set by the page: where its ring doesn't show (after a press of
  // the mouse) nothing is scrolled under the hand for it; where it does, it is
  // brought into view, unless the page is to stay where it is (`still`).
  function go(e, still) {
    e.focus({ preventScroll: true });
    if (still || !e.matches(":focus-visible")) return;
    var y = win.scrollY;
    e.scrollIntoView({ block: "nearest" });
    if (win.scrollY !== y) hold(true);
  }
  // Enter held down is one press
  document.addEventListener("keydown", function (e) {
    if (e.key === "Enter" && e.repeat) e.preventDefault();
  });

  // opening a path is an action of this page, not an address: a button, in
  // the desk's link form
  function link(label, path) {
    var b = bidi.name(put(el("button", "link"), label));
    b.type = "button";
    b.addEventListener("click", function (e) {
      if (!stray(e)) open(path, "press");
    });
    return b;
  }

  // The way to `path`: each folder above it opens; the last part is where
  // this is (when it could not be opened it is a button too: once more).
  // That last part (`mark`) takes the focus after a press.
  function trail(path, again) {
    var parts = path.split("/").filter(Boolean);
    var last = null;
    var at = "";
    hold(false);
    if (win) stood = win.scrollY;
    crumbs.textContent = "";
    [""].concat(parts).forEach(function (part, i) {
      at = i === 0 ? "" : at ? at + "/" + part : part;
      var label = i === 0 ? "Workspace" : part;
      // a "/" and the part after it stay together when the trail wraps
      var pair = el("span", "part");
      if (i > 0) {
        var sep = el("span", "sep", "/");
        sep.setAttribute("aria-hidden", "true");
        pair.append(sep);
      }
      if (i < parts.length || again) last = link(label, at);
      else {
        last = bidi.name(put(el("span", "here"), label));
        last.setAttribute("aria-current", "page");
        last.tabIndex = -1;
      }
      pair.append(last);
      crumbs.append(pair);
    });
    mark = last;
  }

  // the rows by their names
  function named() {
    var all = Object.create(null);
    Array.prototype.forEach.call(entries.querySelectorAll("button"), function (b) {
      all[b.getAttribute("data-name")] = b;
    });
    return all;
  }

  // The row in the place of the one called `name`, in the order they had: that
  // one, else the next that is there still, else the one before it.
  function inPlace(order, name, there) {
    var at = order.indexOf(name);
    if (at < 0) return null;
    var i;
    for (i = at; i < order.length; i++) if (there[order[i]]) return there[order[i]];
    for (i = at - 1; i >= 0; i--) if (there[order[i]]) return there[order[i]];
    return null;
  }

  // the first of `all`, rows or lines one under the other, that shows in the window
  function inView(all) {
    var from = 0;
    var to = all.length;
    while (from < to) {
      var half = (from + to) >> 1;
      if (all[half].getBoundingClientRect().bottom > 0) to = half;
      else from = half + 1;
    }
    return all[from] || null;
  }

  // the row with the focus
  function focused() {
    var on = document.activeElement;
    return on && entries.contains(on) ? on : null;
  }
  // (one left behind out of view, as after Back, is not where the reader is)
  function seen(on) {
    if (!on || !win) return false;
    var box = on.getBoundingClientRect();
    return box.bottom > 0 && box.top < win.innerHeight;
  }

  // What the reader has before them: the row under the pointer, the one with
  // the focus where it is in view, else the first row or line in view (at the
  // page's top none: that top stays).
  function reading() {
    if (!win) return null;
    var first = win.scrollY > 0 ? inView(text.hidden ? entries.querySelectorAll("button") : text.children) : null;
    return entries.querySelector("button:hover") || (seen(focused()) ? focused() : null) || first;
  }

  // `change` is made, and `now` stands where `was` stood in the window. Where
  // rows moved, came or went (`change` returns whether they did), a press waits.
  function keep(was, now, change) {
    var y = win ? win.scrollY : 0;
    var top = was ? was.getBoundingClientRect().top : 0;
    var first = entries.getBoundingClientRect().top;
    var other = change();
    if (now) win.scrollBy(0, now.getBoundingClientRect().top - top);
    var page = !!win && win.scrollY !== y;
    if (page || other || entries.getBoundingClientRect().top !== first) hold(page);
  }

  // not shown here: said with where it lies, so it can be opened outside
  function outside(why, data, bad) {
    var n = size(data.size);
    // ("over 1 MB (1 MB)", where it is over by less than the size tells, says one thing twice)
    say(why + (why.slice(-n.length - 1) === " " + n ? "" : " (" + n + ")") + ".", bad);
    note.textContent = "";
    note.append(document.createTextNode("In the workspace folder: "), bidi.text(put(el("code"), data.path || ""), "code"));
    note.hidden = false;
  }

  // what is shown, in the line under the trail; the same words are left alone
  function tell(words) {
    if (state.className !== "state" || state.textContent !== plain(words)) say(words, false);
  }

  // a row of the folder at `path`: the whole of it is the button, the name and what it is at the right
  function row(path, e, what) {
    var li = el("li");
    var b = el("button", "open");
    b.type = "button";
    b.setAttribute("data-name", e.name);
    b.append(bidi.name(put(el("span", "name"), e.name)), el("span", "meta", what));
    b.addEventListener("click", function (press) {
      if (!early(press)) open((path ? path + "/" : "") + e.name, "press");
    });
    li.append(b);
    return li;
  }

  // The rows of a folder. Those that stand there already stay the same elements
  // (one may have the focus): the ones that went are taken out, the new ones
  // put in between.
  function rows(data) {
    var path = data.path || "";
    var list = data.entries || [];
    var had = named();
    var there = Object.create(null);
    list.forEach(function (e) {
      if (had[e.name]) there[e.name] = had[e.name];
    });
    before = orders[path] || null;
    orders[path] = list.map(function (e) {
      return e.name;
    });
    function instead(b) {
      return b && inPlace(before, b.getAttribute("data-name"), there);
    }
    var at = reading();
    var on = focused();
    var still = !seen(on);
    keep(at, instead(at), function () {
      var other = false;
      Object.keys(had).forEach(function (name) {
        if (there[name]) return;
        had[name].parentNode.remove();
        other = true;
      });
      var next = entries.children[0] || null;
      var folders = 0;
      list.forEach(function (e) {
        var folder = e.kind === "folder";
        if (folder) folders += 1;
        var what = folder ? "Folder" : size(e.size);
        var b = there[e.name];
        var li = b ? b.parentNode : row(path, e, what);
        if (b && b.children[1].textContent !== what) b.children[1].textContent = what;
        if (li === next) next = next.nextElementSibling;
        else {
          entries.insertBefore(li, next);
          other = true;
        }
      });
      var facts = [count(folders, "folder", "folders"), count(list.length - folders, "file", "files")];
      if (data.more) facts.push("not all are listed (the folder has more than " + list.length + ")");
      if (data.links) facts.push(count(data.links, "link", "links") + ", not shown");
      tell(facts.filter(Boolean).join(SEP) || "This folder is empty.");
      return other;
    });
    // (nothing is scrolled for a row that was out of view)
    if (on && document.activeElement !== on && document.hasFocus()) go(instead(on) || mark, still);
  }

  function numbered(line, no) {
    var e = el("div", "line");
    // (an empty one holds a line break, or a copy would leave the line out)
    var words = put(el("span"), line);
    if (!line) words.append(el("br"));
    e.append(el("span", "no", String(no)), words);
    return e;
  }

  // the lines that stand once in a text's part, with their places
  function once(part) {
    var at = Object.create(null);
    part.forEach(function (words, i) {
      at[words] = words in at ? -1 : i;
    });
    return at;
  }

  // The selected ones of the text's lines `all`, the first and the last.
  // (Not each asked whether it is: that takes a second for 20000.)
  function picked(all) {
    var sel = win && win.getSelection && win.getSelection();
    if (!sel || !sel.rangeCount || sel.isCollapsed) return null;
    var range = sel.getRangeAt(0);
    if (!range.intersectsNode(text)) return null;
    function line(node) {
      while (node && node.parentNode !== text) node = node.parentNode;
      return node ? all.indexOf(node) : -1;
    }
    var last = line(range.endContainer);
    return [Math.max(0, line(range.startContainer)), last < 0 ? all.length - 1 : last];
  }

  // The lines of a text. Those it begins and ends with as before stay the same
  // elements, and so do selected ones that are still there, with those beside
  // them (they are being copied); all others are new. The first line in view
  // that is in both stays where it is.
  function lines(data) {
    var all = Array.prototype.slice.call(text.children);
    var was = wrote;
    // (a line ends with "\n" or "\r\n"; the last one's own end starts no line after it)
    var now = data.text ? data.text.replace(/\r?\n$/, "").split(/\r?\n/) : [];
    var most = Math.min(was.length, now.length);
    var head = 0;
    var tail = 0;
    while (head < most && was[head] === now[head]) head += 1;
    while (tail < most - head && was[was.length - 1 - tail] === now[now.length - 1 - tail]) tail += 1;
    wrote = now;
    var end = was.length - tail;
    var to = now.length - tail;
    var olds = once(was.slice(head, end));
    var news = once(now.slice(head, to));
    // the selected lines: `same`, by their places now, and `stays`, by those before
    var same = {};
    var stays = {};
    var done = head;
    var next = head;
    var sel = end > head && to > head ? picked(all) : null;
    for (var s = sel ? Math.max(head, sel[0]) : end; s < end && s <= sel[1]; s = Math.max(s + 1, done)) {
      var o = s;
      var n = olds[was[s]] >= 0 && news[was[s]] >= 0 ? head + news[was[s]] : -1;
      if (n < next) continue;
      for (; o > done && n > next && was[o - 1] === now[n - 1]; o -= 1) n -= 1;
      for (; o < end && n < to && was[o] === now[n]; o += 1, n += 1) {
        same[n] = all[o];
        stays[o] = true;
      }
      done = o;
      next = n;
    }
    var fresh = now.slice(head, to).map(function (words, i) {
      return same[head + i] || numbered(words, head + i + 1);
    });
    var at = null;
    var as = null;
    var i = all.indexOf(reading());
    if (i >= 0) {
      for (; !as && i < all.length && all[i].getBoundingClientRect().top < win.innerHeight; i += 1) {
        at = all[i];
        if (i < head || i >= end) as = at;
        else if (olds[was[i]] >= 0 && news[was[i]] >= 0) as = fresh[news[was[i]]];
      }
    }
    keep(at, as, function () {
      all.slice(head, end).forEach(function (e, i) {
        if (!stays[head + i]) e.remove();
      });
      // (from the last on: one that stays is not taken out, or its selection goes)
      var before = all[end] || null;
      for (var k = fresh.length - 1; k >= 0; k--) {
        if (same[head + k]) same[head + k].children[0].textContent = String(head + k + 1);
        else text.insertBefore(fresh[k], before);
        before = fresh[k];
      }
      if (now.length !== was.length)
        all.slice(end).forEach(function (e, n) {
          e.children[0].textContent = String(to + n + 1);
        });
      text.hidden = !now.length;
      tell(now.length ? size(data.size) + SEP + count(now.length, "line", "lines") : "This file is empty.");
      return false;
    });
  }

  // what harness answered for a path, under its trail
  function body(data) {
    if (data.kind === "folder") rows(data);
    else if (data.kind === "file") lines(data);
    else if (data.kind === "image") {
      drawn = data;
      image.src = "data:" + data.mime + ";base64," + data.data;
      image.alt = plain(data.path || "");
      image.hidden = false;
      // (it may have been said that the one before could not be drawn)
      note.hidden = true;
      tell(size(data.size));
    } else outside("Not shown here: " + (data.kind === "big" ? "over 1 MB" : "not text"), data, false);
  }

  // the same, for a path that is opened
  function show(got) {
    raw = got.raw;
    shown = got.data;
    trouble = "";
    refusal = null;
    barred = unread = waits = false;
    trail(shown.path || "", false);
    clear();
    body(shown);
  }

  // The reader is still in the trail, where a press left the focus: only then
  // may a page that came by itself take it.
  function inTrail() {
    return !!win && document.hasFocus() && crumbs.contains(document.activeElement);
  }

  // the path in the frame's address
  function pathOf() {
    try {
      return decodeURIComponent(String(location.hash || "").slice(1));
    } catch (_) {
      return "";
    }
  }

  // the path of `name` in the folder `path`
  function inside(path, name) {
    return (path ? path + "/" : "") + name;
  }

  // After a path is drawn: the address, the place in the page, the focus.
  // `how`: "load" (the page's first), "press" (a row or the trail), "back"
  // (Back or Forward). `still`: the focus stays where it is.
  function arrive(from, how, still) {
    if (!win) return;
    // (loaded by Back: the row that was pressed here is kept with the address)
    var kept = from === null && how === "back" && win.history.state;
    if (kept && typeof kept.row === "string") from = inside(here, kept.row);
    if (how === "press" && pathOf() !== here) {
      try {
        // (what is left keeps its place, and the row that was pressed there;
        // where Back has left it already, before its answer came, the address
        // is another one's, which has its own)
        var row = from !== null && from !== here && here.indexOf(inside(from, "")) === 0 ? here.slice(inside(from, "").length).split("/")[0] : undefined;
        if (from === null || pathOf() === from) win.history.replaceState({ y: places[from] || 0, row: row }, "");
        win.history.pushState(null, "", "#" + encodeURIComponent(here));
      } catch (_) {
        // (a web view that keeps no history for a frame: the trail still leads back)
      }
    }
    // up the trail, back or come here again: where the reader was; into a folder or a file: its top
    var up = from !== null && from !== here && from.indexOf(inside(here, "")) === 0;
    var known = (how !== "press" || up) && places[here] != null;
    if (known || how !== "load") win.scrollTo(0, known ? places[here] : 0);
    if (win.scrollY !== stood) hold(true);
    // (every address has its state, also of a page nobody scrolls)
    if (heard || win.parent === win) stay();
    if (how === "load" || still) return;
    if (!document.hasFocus()) return;
    // The focus: on the row the reader came out of, or, where that is gone, on
    // the one in its place (after a load, which knows none: the first in view
    // when the trail isn't); else on where this is in the trail; never left on
    // the page's body. (With the keyboard not here, the reader typing under
    // Needs you say, it stays where it is.)
    var name = up ? from.slice(here ? here.length + 1 : 0).split("/")[0] : "";
    var all = named();
    var target = all[name];
    if (target) go(target, known);
    else {
      if (up && before) target = inPlace(before, name, all);
      if (up && !target && crumbs.getBoundingClientRect().bottom <= 0) target = inView(entries.querySelectorAll("button"));
      go(target || mark, !target);
    }
  }

  function open(path, how) {
    var from = here;
    if (from !== null && win && !unread) places[from] = win.scrollY;
    waits = true;
    aloud(true);
    ask(path, how, from, ++asked, false);
  }

  // No answer came, or it broke off on its way.
  function away() {
    // (the browser's own words differ from one web view to the next)
    var e = new Error(AWAY);
    e.gone = true;
    throw e;
  }

  // a list of objects, as harness's lists all are
  function objects(v) {
    return (
      Array.isArray(v) &&
      v.every(function (x) {
        return !!x && typeof x === "object";
      })
    );
  }

  // a folder with its entries, a text, an image, or what the page only names
  function shows(d) {
    if (!d || typeof d.path !== "string") return false;
    if (d.kind === "folder")
      return (
        objects(d.entries) &&
        d.entries.every(function (x) {
          return typeof x.name === "string";
        })
      );
    if (typeof d.size !== "number") return false;
    if (d.kind === "file") return typeof d.text === "string";
    if (d.kind === "image") return typeof d.data === "string" && typeof d.mime === "string";
    return d.kind === "big" || d.kind === "binary";
  }

  // What harness answers for a path: as it came, and read. One that isn't
  // there after a minute is given up, so a request that never ends holds up no
  // later one.
  function read(path) {
    var stop = new AbortController();
    var limit = setTimeout(function () {
      stop.abort();
    }, 60000);
    return fetch(base + "api/files?path=" + encodeURIComponent(path), { signal: stop.signal }).then(function (r) {
      return r.text().then(function (t) {
        clearTimeout(limit);
        return { raw: t, data: answered(r, t) };
      }, away);
    }, away);
  }

  // What harness answered, `t` its whole text. What is none of these (a page
  // of something between, another shape) is not a file that can't be shown: it
  // is said, in harness's own words where it has any, and nothing of it is shown.
  function answered(r, t) {
    var d = null;
    try {
      d = JSON.parse(t);
    } catch (_) {}
    if (r.ok && shows(d)) return d;
    // (the link this page asks by ended with an earlier start of harness: the
    // page around it says so, and from where after that)
    if (r.status === 404 && d === null) away();
    var own = !r.ok && d && typeof d.error === "string" ? d.error : "";
    var e = new Error(own || "It didn't work" + (r.ok ? "." : " (" + r.status + ")."));
    // (harness could not answer, a 5xx, or something between answered for it:
    // the same as no answer; a refusal, a 4xx, is one)
    e.gone = r.ok || r.status >= 500;
    // (that this page is signed out, its header says)
    e.own = !!own && !e.gone && r.status !== 401;
    e.barred = r.status === 403;
    throw e;
  }

  // asked again in 3 s; where no answer can come, once one can, and then at once
  var asks = [];
  function retry(f) {
    var ask = {
      go: function () {
        var i = asks.indexOf(ask);
        if (i < 0 || shut) return;
        asks.splice(i, 1);
        clearTimeout(ask.timer);
        f();
      },
    };
    ask.timer = setTimeout(ask.go, 3000);
    asks.push(ask);
  }

  function refused() {
    var line = because(refusal.what, shut && refusal.why === AWAY ? shut : refusal.why) + (refusal.gone && !shut ? " Trying again…" : "");
    if (state.textContent !== plain(line)) say(line, true);
  }

  // `again`: harness gave no answer, and the page asks once more by itself.
  // Until there is one the page stays as it is, but for what it says.
  function ask(path, how, from, mine, again) {
    var slow = again
      ? 0
      : setTimeout(function () {
          if (mine === asked) busy(true);
        }, 300);
    read(path)
      .then(function (got) {
        if (mine !== asked) return;
        clearTimeout(slow);
        busy(false);
        here = got.data.path || "";
        var still = again && !inTrail();
        show(got);
        arrive(from, how, still);
      })
      .catch(function (e) {
        if (mine !== asked) return;
        clearTimeout(slow);
        if (e.gone)
          retry(function () {
            if (mine === asked) ask(path, how, from, mine, true);
          });
        // (the first opening: a folder that didn't load; later, what a press asked for)
        refusal = { what: from === null && !path ? "The folder didn't load" : "Not shown", why: e.message, gone: !!e.gone };
        if (e.gone && again) return refused();
        busy(false);
        // what was listed before is not this path's: gone, with the way back
        // in the trail and its last part asking once more
        here = path;
        unread = true;
        // (still asked for, where no answer came)
        waits = !!e.gone;
        raw = "";
        shown = null;
        trouble = e.message;
        barred = !!e.barred;
        var still = again && !inTrail();
        trail(path, true);
        clear();
        refused();
        arrive(from, how, still);
      });
  }

  // What is open may change meanwhile, or go: it is read again when the page
  // is shown again, and every 20 s in sight. Not beside an opening, nor twice
  // at a time (`rereads`: the opening whose path is being read again).
  var rereads = 0;
  function reread() {
    if (here === null || waits || barred || shut || rereads === asked || document.hidden) return;
    var mine = (rereads = asked);
    read(here)
      .then(function (got) {
        if (mine === asked) renew(got);
      })
      .catch(function (e) {
        // (no answer changes nothing here: the page's header says it)
        if (mine === asked && e.own) lost(e);
      })
      .then(function () {
        if (rereads === mine) rereads = 0;
      });
  }

  // The same answer draws nothing. Another one is drawn into what stands there;
  // where that is of another kind, or there is nothing, as if come back to.
  function renew(got) {
    if (got.raw === raw && !trouble) return;
    aloud(false);
    if (shown && shown.kind === got.data.kind) {
      raw = got.raw;
      shown = got.data;
      trouble = "";
      body(shown);
      return;
    }
    if (win && !unread) places[here] = win.scrollY;
    var still = !inTrail() && !(focused() && document.hasFocus());
    show(got);
    arrive(null, "back", still);
  }

  // harness has it no longer: said over what was read
  function lost(e) {
    barred = e.barred;
    if (e.message === trouble) return;
    aloud(false);
    trouble = e.message;
    var at = reading();
    keep(at, at, function () {
      say(because("Not shown", trouble), true);
      return false;
    });
  }

  // a picture the web view can't draw is said, not left as a broken frame
  image.addEventListener("error", function () {
    if (image.hidden) return;
    image.hidden = true;
    outside("Not shown: the image can't be drawn", drawn, true);
  });
  // a path is copied as it is, not as it is shown
  document.addEventListener("copy", function (e) {
    var sel = win && win.getSelection();
    if (!sel || !sel.rangeCount || !e.clipboardData) return;
    var part = sel.getRangeAt(0).cloneContents();
    var codes = part.querySelectorAll(".spelled");
    // (more than a path: the page's own words, as they are shown)
    if (!codes.length || part.querySelector("li, .line, p.state")) return;
    Array.prototype.forEach.call(codes, function (c) {
      c.textContent = c.getAttribute("data-is");
    });
    e.clipboardData.setData("text/plain", part.textContent);
    e.preventDefault();
  });
  // The place in the page is kept with its address in the frame's history too:
  // a page that is come back to from another one is loaded anew, and the browser
  // puts back only what was drawn before the load was over. With it the row that
  // was pressed there, for the focus.
  var keeping = 0;
  function left(entry) {
    var path = pathOf();
    if (places[path] == null && entry && typeof entry.y === "number") places[path] = entry.y;
  }
  function stay() {
    clearTimeout(keeping);
    var was = win.history.state;
    if (here === null || (unread && was) || pathOf() !== here) return;
    try {
      win.history.replaceState({ y: win.scrollY, row: was ? was.row : undefined }, "");
    } catch (_) {}
    tellPlace();
  }
  // A load of harness's page gives this frame its first address again, so that
  // page keeps where this one stands, and tells it to each page that comes into
  // the frame. Until it has, it is told nothing. The browser's own address is
  // the better one, where it kept that (Back and Forward): the page was then
  // loaded by going to that very address, and stays there (`came`).
  var heard = false;
  var came = false;
  try {
    came = performance.getEntriesByType("navigation")[0].type === "back_forward";
  } catch (_) {}
  function tellPlace(word) {
    if (!win || win.parent === win || !(heard || word)) return;
    try {
      win.parent.postMessage(word || { place: { at: location.hash || "", state: win.history.state } }, location.origin);
    } catch (_) {}
  }
  function given(kept) {
    var first = !heard;
    heard = true;
    if (first && !came && kept && /^(#[^\s<>"]*)?$/.test(kept.at) && !win.history.state && (!location.hash || location.hash === kept.at)) {
      var same = (location.hash || "") === kept.at;
      if (!same)
        try {
          win.history.replaceState(kept.state || null, "", kept.at);
        } catch (_) {}
      left(kept.state);
      if (!same) open(pathOf(), "load");
      else if (here !== null && !unread && places[here] != null) win.scrollTo(0, places[here]);
    }
    if (first && !win.history.state) stay();
    tellPlace();
  }
  function setShut(why, from) {
    var to = /^\/a\/[\w-]+\/$/.test(from) ? from : base;
    if (why === shut && to === base) return;
    base = to;
    shut = why;
    if (shut && refusal && unread) refused();
    // (what was said stays until there is an answer)
    if (!shut)
      asks.slice().forEach(function (ask) {
        ask.go();
      });
  }
  if (win) {
    win.addEventListener("scroll", function () {
      clearTimeout(keeping);
      keeping = setTimeout(stay, 200);
    });
    // (left within those 200 ms)
    win.addEventListener("pagehide", stay);
    win.addEventListener("popstate", function (e) {
      left(e.state);
      open(pathOf(), "back");
      tellPlace();
    });
    left(win.history && win.history.state);
  }
  // harness's page has the owner's theme and says when it changes; it also says
  // that no answer can come any more, and where from after that; and where this
  // page stood. Only that page's word is taken (the one this frame is in), and
  // only a theme's name, and an address of harness's own.
  if (win)
    win.addEventListener("message", function (e) {
      var said = (e.source === win.parent && e.data) || {};
      if (/^(system|bright|dark)$/.test(said.theme)) document.documentElement.setAttribute("data-theme", said.theme);
      if (typeof said.ended === "string") setShut(said.ended, said.from);
      if (said.place !== undefined) given(said.place);
    });
  setInterval(reread, 20000);
  document.addEventListener("visibilitychange", reread);
  open(pathOf(), came ? "back" : "load");
  tellPlace({ place: null });
})();
