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

  // between the facts of a line: the dot stays with what follows it when the line wraps
  var SEP = " ·\u00a0";

  function el(tag, cls, t) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (t != null) e.textContent = t;
    return e;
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
    state.textContent = words;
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

  // opening a path is an action of this page, not an address: a button, in
  // the desk's link form
  function link(label, path) {
    var b = el("button", "link", label);
    b.type = "button";
    b.addEventListener("click", function () {
      open(path, "press");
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
        last = el("span", "here", label);
        last.setAttribute("aria-current", "page");
        last.tabIndex = -1;
      }
      pair.append(last);
      crumbs.append(pair);
    });
    return last;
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
        b.append(el("span", "name", e.name), el("span", "meta", folder ? "Folder" : size(e.size)));
        b.addEventListener("click", function () {
          open((path ? path + "/" : "") + e.name, "press");
        });
        li.append(b);
        entries.append(li);
      });
      var facts = [count(folders, "folder", "folders"), count(list.length - folders, "file", "files")];
      if (data.more) facts.push("not all are listed (the folder has more than " + list.length + ")");
      say(list.length ? facts.filter(Boolean).join(SEP) : "This folder is empty.", false);
    } else if (data.kind === "file") {
      var body = typeof data.text === "string" ? data.text : "";
      if (!body) {
        say("This file is empty.", false);
        return mark;
      }
      // (a last line's own end starts no line after it)
      var lines = (body.charAt(body.length - 1) === "\n" ? body.slice(0, -1) : body).split("\n");
      lines.forEach(function (line, i) {
        var row = el("div", "line");
        row.append(el("span", "no", String(i + 1)), el("span", null, line));
        text.append(row);
      });
      text.hidden = false;
      say(size(data.size) + SEP + count(lines.length, "line", "lines"), false);
    } else if (data.kind === "image") {
      image.src = "data:" + data.mime + ";base64," + data.data;
      image.alt = path;
      image.hidden = false;
      say(size(data.size), false);
    } else {
      // not shown here: said with where it lies, so it can be opened outside
      say("Not shown here: " + (data.kind === "big" ? "over 1 MB" : "not text") + " (" + size(data.size) + ").", false);
      note.textContent = "";
      note.append(document.createTextNode("In the workspace folder: "), el("code", null, path));
      note.hidden = false;
    }
    return mark;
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
  // (Back or Forward). `mark`: the trail's last part.
  function arrive(from, how, mark) {
    if (!win) return;
    if (how === "press" && pathOf() !== here) {
      try {
        win.history.pushState(null, "", "#" + encodeURIComponent(here));
      } catch (_) {
        // (a web view that keeps no history for a frame: the trail still leads back)
      }
    }
    // up the trail or back: where the reader was; into a folder or a file: its top
    var up = from !== null && from !== here && (here === "" || from.indexOf(here + "/") === 0);
    var known = (how === "back" || up) && places[here] != null;
    win.scrollTo(0, known ? places[here] : 0);
    if (how === "load") return;
    // The focus: on the folder the reader came out of, else on where this
    // is in the trail; never left on the page's body.
    var target = mark;
    if (up) {
      var name = from.slice(here ? here.length + 1 : 0).split("/")[0];
      Array.prototype.forEach.call(entries.querySelectorAll("button"), function (b) {
        if (b.getAttribute("data-name") === name) target = b;
      });
    }
    if (target) target.focus({ preventScroll: known || target === mark });
  }

  function open(path, how) {
    var mine = ++asked;
    var from = here;
    if (from !== null && win) places[from] = win.scrollY;
    var slow = setTimeout(function () {
      if (mine === asked) busy(true);
    }, 300);
    fetch("api/files?path=" + encodeURIComponent(path))
      .then(
        function (r) {
          return r
            .json()
            .catch(function () {
              return {};
            })
            .then(function (d) {
              if (!r.ok) throw new Error(d.error || String(r.status));
              return d;
            });
        },
        function () {
          // (the browser's own words differ from one web view to the next)
          throw new Error("harness isn't answering.");
        },
      )
      .then(function (data) {
        if (mine !== asked) return;
        clearTimeout(slow);
        busy(false);
        here = data.path || "";
        arrive(from, how, show(data));
      })
      .catch(function (e) {
        if (mine !== asked) return;
        clearTimeout(slow);
        busy(false);
        // what was listed before is not this path's: gone, with the way back
        // in the trail and its last part asking once more
        here = path;
        var again = trail(path, true);
        clear();
        say(because("Not shown", e.message), true);
        arrive(from, how, again);
      });
  }

  // a picture the web view can't draw is said, not left as a broken frame
  image.addEventListener("error", function () {
    if (image.hidden) return;
    image.hidden = true;
    say("Not shown: the image can't be drawn.", true);
  });
  if (win)
    win.addEventListener("popstate", function () {
      open(pathOf(), "back");
    });
  open(pathOf(), "load");
})();
