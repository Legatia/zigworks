// The bar of harness's own page: every open inbox item, oldest first, each
// with its choices (and a text box where the item takes text). An answer
// goes through the same call as Telegram's buttons and the terminal's keys;
// the first answer wins. Apps are in a frame below and cannot reach this.
(function () {
  "use strict";
  var bar = document.getElementById("bar");
  var api = document.body.getAttribute("data-api");
  if (!bar || !api) return;
  // Each open item's box, by id. A box stays as it is while its item does:
  // what is typed in it, the focus and an opened "All of it" stay with it.
  var boxes = {};
  // reads of the inbox that failed in a row, and the line that says so
  var misses = 0;
  var lost = null;
  // when a box last went and those under it moved up
  var moved = 0;
  var movedTimer = 0;
  // the bar has been drawn once
  var drawn = false;

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }

  // An item's kind and what started its run, in words: "Approval · started
  // by you", "Draft · started by trigger mail".
  function head(it) {
    var kind = String(it.kind || "item");
    var by = String(it.by || "owner");
    var colon = by.indexOf(":");
    var who = by === "owner" ? "you" : colon < 0 ? by : by.slice(0, colon) + " " + by.slice(colon + 1);
    return kind.charAt(0).toUpperCase() + kind.slice(1) + " · started by " + who;
  }

  // harness's answer as JSON. One that isn't (an error, or the plain line a
  // link from an earlier start gets) is thrown in harness's own words.
  function read(r) {
    return r.text().then(function (t) {
      var d = null;
      try {
        d = JSON.parse(t);
      } catch (_) {}
      if (r.ok && d) return d;
      throw new Error((d && d.error) || (t && t.length < 200 ? t : "") || "harness isn't answering.");
    });
  }

  // What an answer came to, in its item's row.
  function say(b, text, bad) {
    b.note.textContent = text;
    b.note.className = bad ? "note bad" : "note";
    b.note.hidden = !text;
  }

  function off(b, yes) {
    b.controls.forEach(function (c) {
      c.disabled = yes;
    });
  }

  // The bar scrolls when its items take more than a third of the window: it
  // fades at its foot while there is more below.
  function fade() {
    bar.classList.toggle("more", bar.scrollTop + bar.clientHeight < bar.scrollHeight - 2);
  }

  // A box is new, was made again, or went and those under it moved up: for
  // half a second no press is taken, from the mouse, a finger or the
  // keyboard alike (nothing can put a button under a press already on its
  // way), and the bar shows it. `quiet`: the same hold, not shown (the
  // page's first drawing, when nothing was there to aim at).
  function settle(quiet) {
    moved = Date.now();
    if (quiet) return;
    bar.classList.add("settling");
    clearTimeout(movedTimer);
    movedTimer = setTimeout(function () {
      bar.classList.remove("settling");
    }, 500);
  }

  function drop(b) {
    // the focus was in it: to the row that takes its place, never to a button
    var next = b.focus ? b.box.nextElementSibling || b.box.previousElementSibling : null;
    delete boxes[b.key];
    b.box.remove();
    if (next) {
      next.tabIndex = -1;
      next.focus();
    }
    settle();
  }

  // An answer: the item's buttons and field are off while it is on its way.
  // Taken, its row says so for a moment and goes; a refusal's sentence
  // (harness's own) stays in the row: while the item is open, until it is
  // answered again; for six seconds when the item is closed.
  function answer(b, key, text, done) {
    if (b.busy || b.hold || Date.now() - moved < 500) return;
    b.busy = true;
    b.focus = b.box.contains(document.activeElement);
    say(b, "", false);
    off(b, true);
    fetch(api + "answer", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ id: b.id, key: key, text: text }),
    })
      .then(read)
      .then(function (d) {
        var taken = d.took ? d.took === "taken" : !d.said;
        b.busy = false;
        say(b, taken ? done : d.said || "It is still open.", !taken);
        if (taken || d.took === "closed" || d.took === "unknown") {
          // closed: the row stays, its buttons off, while the line is read
          b.hold = setTimeout(
            function () {
              b.hold = 0;
              drop(b);
            },
            taken ? 1600 : 6000,
          );
          return;
        }
        off(b, false);
      })
      .catch(function () {
        b.busy = false;
        say(b, "The answer didn't reach harness.", true);
        off(b, false);
      });
  }

  function make(it) {
    var b = { id: it.id, key: "i" + it.id, busy: false, hold: 0, focus: false, controls: [], input: null, more: null };
    var box = el("div", it.urgent ? "item urgent" : "item");
    var what = el("div", "what");
    var top = el("div", "head", head(it));
    top.title = "Item " + it.id;
    what.append(top, el("div", "title", typeof it.title === "string" ? it.title : ""));
    // (a private item's texts come as their sizes: nothing to show)
    var body = typeof it.body === "string" && it.body !== it.title ? it.body : "";
    var draft = typeof it.draft === "string" ? it.draft : "";
    if (body || draft) {
      b.more = el("details");
      b.more.append(el("summary", null, "All of it"));
      if (body) b.more.append(el("pre", null, body));
      if (draft) b.more.append(el("pre", "draft", draft));
      b.more.addEventListener("toggle", fade);
      what.append(b.more);
    }
    var row = el("div", "choices");
    (it.choices || []).forEach(function (c, i) {
      var btn = el("button", i === 0 ? "first" : null, c.label);
      btn.type = "button";
      btn.addEventListener("click", function () {
        answer(b, c.key, null, "Answered: " + c.label + (/[.!?…]$/.test(c.label) ? "" : "."));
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
      var sendText = function () {
        // nothing typed: the field takes the focus, so it shows where to type
        if (!input.value.trim()) return input.focus();
        answer(b, "", input.value, "Answered.");
      };
      send.addEventListener("click", sendText);
      input.addEventListener("keydown", function (e) {
        if (e.key === "Enter" && !e.isComposing) sendText();
      });
      var field = el("div", "answer");
      field.append(input, send);
      row.className = "choices wide";
      row.append(field);
      b.controls.push(input, send);
      b.input = input;
    }
    b.note = el("p", "note");
    b.note.setAttribute("role", "status");
    b.note.hidden = true;
    box.append(what, row, b.note);
    b.box = box;
    return b;
  }

  // The bar brought in line with harness's list: an item that is as it was
  // keeps its box untouched, a new one gets a box at the end, one that is
  // gone loses its box. An item that changed gets a new box in the same
  // place, with what was typed, opened and focused in the old one.
  function sync(items) {
    var seen = {};
    var made = false;
    items.forEach(function (it) {
      var key = "i" + it.id;
      var sig = JSON.stringify(it);
      var old = boxes[key];
      seen[key] = true;
      if (old && (old.sig === sig || old.busy || old.hold)) return;
      var b = make(it);
      made = true;
      b.sig = sig;
      boxes[key] = b;
      if (!old) return bar.append(b.box);
      var at = old.controls.indexOf(document.activeElement);
      if (old.input && b.input) b.input.value = old.input.value;
      if (old.more && b.more) b.more.open = old.more.open;
      if (old.note.textContent) say(b, old.note.textContent, old.note.className !== "note");
      old.box.replaceWith(b.box);
      if (at >= 0 && b.controls[at]) b.controls[at].focus();
    });
    Object.keys(boxes).forEach(function (key) {
      var b = boxes[key];
      if (seen[key] || b.busy || b.hold) return;
      b.focus = b.box.contains(document.activeElement);
      drop(b);
    });
    if (made) settle(!drawn);
    drawn = true;
    fade();
  }

  // harness isn't answering: said in the header from the second miss in a
  // row (one may be the computer waking), in harness's own words where it
  // answered with an error; gone when it answers again. The items stay.
  function link(why) {
    if (!lost) {
      var header = document.querySelector("header");
      if (!why || !header) return;
      lost = el("p", "lost");
      lost.setAttribute("role", "status");
      header.append(lost);
    }
    lost.textContent = why;
    lost.hidden = !why;
  }

  function load() {
    fetch(api + "inbox")
      .then(read, function () {
        throw new Error("harness isn't answering.");
      })
      .then(function (d) {
        misses = 0;
        link("");
        sync(Array.isArray(d.items) ? d.items : []);
      })
      .catch(function (e) {
        misses += 1;
        if (misses > 1) link(e.message || "harness isn't answering.");
      });
  }

  // a page out of view asks for nothing; back in view it asks at once
  function poll() {
    if (!document.hidden) load();
  }

  bar.addEventListener("scroll", fade);
  poll();
  setInterval(poll, 2000);
  document.addEventListener("visibilitychange", poll);
})();
