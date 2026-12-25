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
  // the newest path asked for: an answer to an earlier press is dropped
  var asked = 0;
  // the path shown (null: none yet), and where the reader was in each one
  var here = null;
  var places = {};
  // harness gave no answer for that path: its place in the page is not the reader's
  var unread = false;
  // the picture drawn last
  var drawn = null;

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
    if (win.scrollY !== y) drawnAt = movedAt = Date.now();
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
  // Returns that last part, which takes the focus after a press.
  function trail(path, again) {
    var parts = path.split("/").filter(Boolean);
    var last = null;
    var at = "";
    drawnAt = Date.now();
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
    return last;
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

  // What harness answered for a path, drawn. Returns what takes the focus.
  function show(data) {
    var path = data.path || "";
    var mark = trail(path, false);
    clear();
    if (data.kind === "folder") {
      var list = data.entries || [];
      var folders = 0;
      list.forEach(function (e) {
        var folder = e.kind === "folder";
        if (folder) folders += 1;
        var li = el("li");
        // the whole row is the button: the name, and what it is at the right
        var b = el("button", "open");
        b.type = "button";
        b.setAttribute("data-name", e.name);
        b.append(bidi.name(put(el("span", "name"), e.name)), el("span", "meta", folder ? "Folder" : size(e.size)));
        b.addEventListener("click", function (press) {
          if (!early(press)) open((path ? path + "/" : "") + e.name, "press");
        });
        li.append(b);
        entries.append(li);
      });
      var facts = [count(folders, "folder", "folders"), count(list.length - folders, "file", "files")];
      if (data.more) facts.push("not all are listed (the folder has more than " + list.length + ")");
      if (data.links) facts.push(count(data.links, "link", "links") + ", not shown");
      say(facts.filter(Boolean).join(SEP) || "This folder is empty.", false);
    } else if (data.kind === "file") {
      var body = typeof data.text === "string" ? data.text : "";
      if (!body) {
        say("This file is empty.", false);
        return mark;
      }
      // (a line ends with "\n" or "\r\n"; the last one's own end starts no line after it)
      var lines = body.replace(/\r?\n$/, "").split(/\r?\n/);
      lines.forEach(function (line, i) {
        var row = el("div", "line");
        // (an empty one holds a line break, or a copy would leave the line out)
        var words = put(el("span"), line);
        if (!line) words.append(el("br"));
        row.append(el("span", "no", String(i + 1)), words);
        text.append(row);
      });
      text.hidden = false;
      say(size(data.size) + SEP + count(lines.length, "line", "lines"), false);
    } else if (data.kind === "image") {
      drawn = data;
      image.src = "data:" + data.mime + ";base64," + data.data;
      image.alt = plain(path);
      image.hidden = false;
      say(size(data.size), false);
    } else {
      outside("Not shown here: " + (data.kind === "big" ? "over 1 MB" : "not text"), data, false);
    }
    return mark;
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

  // After a path is drawn: the address, the place in the page, the focus.
  // `how`: "load" (the page's first), "press" (a row or the trail), "back"
  // (Back or Forward). `mark`: the trail's last part. `still`: the focus stays
  // where it is.
  function arrive(from, how, mark, still) {
    if (!win) return;
    if (how === "press" && pathOf() !== here) {
      try {
        win.history.pushState(null, "", "#" + encodeURIComponent(here));
      } catch (_) {
        // (a web view that keeps no history for a frame: the trail still leads back)
      }
    }
    // up the trail, back or come here again: where the reader was; into a folder or a file: its top
    var up = from !== null && from !== here && (here === "" || from.indexOf(here + "/") === 0);
    var known = (how !== "press" || up) && places[here] != null;
    if (known || how !== "load") win.scrollTo(0, known ? places[here] : 0);
    if (win.scrollY !== stood) movedAt = Date.now();
    if (how === "load" || still) return;
    // The focus: on the folder the reader came out of, else on where this
    // is in the trail; never left on the page's body. (With the keyboard not
    // here, the reader typing under Needs you say, it stays where it is.)
    var target = mark;
    if (up) {
      var name = from.slice(here ? here.length + 1 : 0).split("/")[0];
      Array.prototype.forEach.call(entries.querySelectorAll("button"), function (b) {
        if (b.getAttribute("data-name") === name) target = b;
      });
    }
    if (target && document.hasFocus()) go(target, known || target === mark);
  }

  function open(path, how) {
    var from = here;
    if (from !== null && win && !unread) places[from] = win.scrollY;
    ask(path, how, from, ++asked, false);
  }

  // No answer came, or it broke off on its way.
  function away() {
    // (the browser's own words differ from one web view to the next)
    var e = new Error("harness isn't answering.");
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

  // What harness answered, `t` its whole text. What is none of these (a page
  // of something between, another shape) is not a file that can't be shown: it
  // is said, in harness's own words where it has any, and nothing of it is shown.
  function answered(r, t) {
    var d = null;
    try {
      d = JSON.parse(t);
    } catch (_) {}
    if (r.ok && shows(d)) return d;
    var own = !r.ok && d && typeof d.error === "string" ? d.error : "";
    var e = new Error(own || "It didn't work" + (r.ok ? "." : " (" + r.status + ")."));
    // (harness could not answer, a 5xx, or something between answered for it:
    // the same as no answer; a refusal, a 4xx, is one)
    e.gone = r.ok || r.status >= 500;
    throw e;
  }

  // `again`: harness gave no answer, and the page asks once more by itself.
  // Until there is one the page stays as it is, but for what it says.
  function ask(path, how, from, mine, again) {
    var slow = again
      ? 0
      : setTimeout(function () {
          if (mine === asked) busy(true);
        }, 300);
    fetch("api/files?path=" + encodeURIComponent(path))
      .then(function (r) {
        return r.text().then(function (t) {
          return answered(r, t);
        }, away);
      }, away)
      .then(function (data) {
        if (mine !== asked) return;
        clearTimeout(slow);
        busy(false);
        unread = false;
        here = data.path || "";
        var still = again && !inTrail();
        arrive(from, how, show(data), still);
      })
      .catch(function (e) {
        if (mine !== asked) return;
        clearTimeout(slow);
        if (e.gone)
          setTimeout(function () {
            if (mine === asked) ask(path, how, from, mine, true);
          }, 3000);
        // (the first opening: a folder that didn't load; later, what a press asked for)
        var line = because(from === null && !path ? "The folder didn't load" : "Not shown", e.message) + (e.gone ? " Trying again…" : "");
        if (e.gone && again) {
          if (state.textContent !== plain(line)) say(line, true);
          return;
        }
        busy(false);
        // what was listed before is not this path's: gone, with the way back
        // in the trail and its last part asking once more
        here = path;
        unread = true;
        var still = again && !inTrail();
        var last = trail(path, true);
        clear();
        say(line, true);
        arrive(from, how, last, still);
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
  // puts back only what was drawn before the load was over.
  var keeping = 0;
  function left(entry) {
    var path = pathOf();
    if (places[path] == null && entry && typeof entry.y === "number") places[path] = entry.y;
  }
  if (win) {
    win.addEventListener("scroll", function () {
      clearTimeout(keeping);
      keeping = setTimeout(function () {
        if (here === null || unread || pathOf() !== here) return;
        try {
          win.history.replaceState({ y: win.scrollY }, "");
        } catch (_) {}
      }, 200);
    });
    win.addEventListener("popstate", function (e) {
      left(e.state);
      open(pathOf(), "back");
    });
    left(win.history && win.history.state);
  }
  // harness's page has the owner's theme and says when it changes: only that
  // page's word is taken (the one this frame is in), and only a theme's name.
  if (win)
    win.addEventListener("message", function (e) {
      var name = e.source === win.parent && e.data && e.data.theme;
      if (/^(system|bright|dark)$/.test(name)) document.documentElement.setAttribute("data-theme", name);
    });
  open(pathOf(), "load");
})();
