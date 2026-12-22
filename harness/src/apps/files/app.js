// The workspace, where the agent's work lands: folders, text with line
// numbers, images.
(function () {
  "use strict";
  var state = document.getElementById("state");
  var crumbs = document.getElementById("crumbs");
  var entries = document.getElementById("entries");
  var text = document.getElementById("text");
  var image = document.getElementById("image");
  // the newest path asked for: an answer to an earlier press is dropped
  var asked = 0;

  function el(tag, cls, t) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (t != null) e.textContent = t;
    return e;
  }

  // opening a path is an action of this page, not an address: a button
  function link(label, path) {
    var b = el("button", "link", label);
    b.type = "button";
    b.addEventListener("click", function () {
      open(path);
    });
    return b;
  }

  function size(n) {
    if (n < 1024) return n + " B";
    if (n < 1024 * 1024) return (n / 1024).toFixed(1) + " KB";
    return (n / 1024 / 1024).toFixed(1) + " MB";
  }

  // The way to `path`: each folder above it opens; the last part is where
  // this is (when it could not be opened it is a button too: once more).
  function trail(path, again) {
    var parts = path.split("/").filter(Boolean);
    crumbs.textContent = "";
    var at = "";
    [""].concat(parts).forEach(function (part, i) {
      at = i === 0 ? "" : at ? at + "/" + part : part;
      var label = i === 0 ? "workspace" : part;
      if (i > 0) crumbs.append(el("span", "sep", "/"));
      if (i < parts.length || again) crumbs.append(link(label, at));
      else {
        var here = el("span", "here", label);
        here.setAttribute("aria-current", "page");
        crumbs.append(here);
      }
    });
  }

  function say(words, bad) {
    state.textContent = words;
    state.className = bad ? "state bad" : "state";
  }

  function open(path) {
    var mine = ++asked;
    fetch("api/files?path=" + encodeURIComponent(path))
      .then(
        function (r) {
          return r.json().then(function (d) {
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
        trail(data.path || "", false);
        entries.textContent = "";
        text.hidden = true;
        image.hidden = true;
        say("", false);
        if (data.kind === "folder") {
          (data.entries || []).forEach(function (e) {
            var folder = e.kind === "folder";
            var li = el("li");
            li.append(link(e.name + (folder ? "/" : ""), (data.path ? data.path + "/" : "") + e.name));
            li.append(el("span", "meta", folder ? "folder" : size(e.size)));
            entries.append(li);
          });
          if (!(data.entries || []).length) say("This folder is empty.", false);
        } else if (data.kind === "file") {
          text.textContent = "";
          data.text.split("\n").forEach(function (line, i) {
            var row = el("div", "line");
            row.append(el("span", "no", String(i + 1)), el("span", null, line));
            text.append(row);
          });
          text.hidden = false;
          say(size(data.size), false);
        } else if (data.kind === "image") {
          image.src = "data:" + data.mime + ";base64," + data.data;
          image.alt = data.path;
          image.hidden = false;
          say(size(data.size), false);
        } else {
          say(data.kind === "big" ? "Over 1 MB (" + size(data.size) + "): not shown." : "Not text (" + size(data.size) + "): not shown.", false);
        }
      })
      .catch(function (e) {
        if (mine !== asked) return;
        // what was listed before is not this path's: gone, with the way back in the trail
        trail(path, true);
        entries.textContent = "";
        text.hidden = true;
        image.hidden = true;
        say("Not shown: " + e.message, true);
      });
  }

  open("");
})();
