// "Needs you" on harness's own pages: a control at the end of the header
// that says how many items are open, and the list it opens, laid over the
// page: every open inbox item, urgent ones first, then oldest first, each
// whole in a box of its own with its choices (and a text box where the
// item takes text). The list never opens by itself and pushes nothing, so
// the app in its frame keeps its place whatever comes and goes. An answer
// goes through the same call as Telegram's buttons and the terminal's
// keys; the first answer wins. Apps are in a frame below and cannot reach
// this.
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

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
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

  // How many are open, on the control: the count, and "Urgent" in words
  // while an urgent one is.
  function tally(items) {
    var n = items.length;
    var urgent = items.filter(function (it) {
      return it.urgent;
    }).length;
    var cls = "needs" + (urgent ? " some urgent" : n ? " some" : "");
    if (toggle.className !== cls) toggle.className = cls;
    setHidden(urgentWord, !urgent);
    setText(count, n ? String(n) : "");
    setAttr(toggle, "aria-label", "Needs you: " + (n ? (n === 1 ? "1 open item" : n + " open items") + (urgent ? ", " + urgent + " urgent" : "") : "no open items"));
  }

  // The list scrolls in itself when it is taller than the page: it fades
  // at its foot while there is more below.
  function fade() {
    bar.classList.toggle("more", bar.scrollTop + bar.clientHeight < bar.scrollHeight - 2);
  }

  // An item's text past eight lines is folded, its foot faded: "Show all"
  // opens it in place and "Show less" folds it again. (Measured where it
  // is drawn: a list that is closed measures nothing.)
  function fold(b) {
    if (!b.text) return;
    b.text.classList.toggle("all", b.all);
    var over = b.all || b.text.scrollHeight - b.text.clientHeight > 1;
    setHidden(b.more, !over);
    setText(b.moreWords, b.all ? "Show less" : "Show all");
    setAttr(b.more, "aria-expanded", b.all ? "true" : "false");
    b.text.classList.toggle("more", over && !b.all);
  }

  function refit() {
    if (bar.hidden) return;
    Object.keys(boxes).forEach(function (key) {
      fold(boxes[key]);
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

  // The list opened or closed. It opens only from its control: never by
  // itself, so nothing appears under a press aimed at the app.
  function show(yes, pointer) {
    bar.hidden = !yes;
    toggle.setAttribute("aria-expanded", yes ? "true" : "false");
    // (the line that says harness isn't answering keeps clear of the open list)
    if (bar.parentNode && bar.parentNode.classList) bar.parentNode.classList.toggle("open", yes);
    bar.classList.toggle("pop", yes && !!pointer);
    if (!yes) return;
    settle();
    refit();
  }

  toggle.addEventListener("click", function (e) {
    // (a click from the keyboard carries no count of presses: no motion then)
    show(bar.hidden, e && e.detail > 0);
  });
  document.addEventListener("keydown", function (e) {
    if (e.key !== "Escape" || bar.hidden) return;
    var inside = bar.contains(document.activeElement);
    show(false);
    if (inside) toggle.focus();
  });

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
      var said = json ? d.error : typeof d === "string" ? d : t && t.length < 200 ? t : "";
      var e = new Error(said || "harness isn't answering.");
      e.said = said;
      e.final = !json && r.status === 404;
      throw e;
    });
  }

  // What an answer came to, in its item's box: the line is always there,
  // so its words move nothing.
  function say(b, text, bad) {
    b.note.textContent = text;
    b.note.className = bad ? "note bad" : "note";
  }

  // An item's answers off while one is on its way, `pressed` staying lit,
  // or on again. Off by aria-disabled (and a field by read-only), not by
  // the attribute: the focus stays where it is.
  function off(b, yes, pressed) {
    b.controls.forEach(function (c) {
      if (c.tagName === "INPUT") c.readOnly = yes;
      else if (yes) c.setAttribute("aria-disabled", "true");
      else c.removeAttribute("aria-disabled");
      c.classList.toggle("pressed", yes && c === pressed);
    });
  }

  function drop(b) {
    // the focus was in it: to the box that takes its place, never to a
    // button; to the list itself when none is left
    var next = b.focus ? b.box.nextElementSibling || b.box.previousElementSibling || bar : null;
    delete boxes[b.key];
    b.box.remove();
    setHidden(empty, list.children.length > 0);
    if (next) {
      next.tabIndex = -1;
      next.focus();
    }
    settle();
    fade();
  }

  // The item is closed (answered elsewhere, or no longer there): its box
  // stays until it is put away. Where its answers were, and as tall as
  // they were, what harness said; where the line under them was, Dismiss:
  // nothing under it moves. Dismiss takes no press in its first half
  // second either: a key held down on the answer must not put the line
  // away unread.
  function gone(b, text) {
    b.gone = true;
    b.goneAt = Date.now();
    b.box.classList.add("gone");
    var closed = el("div", "ended");
    var h = b.row.offsetHeight;
    if (h && closed.style) closed.style.minHeight = h + "px";
    var line = el("p", "note bad", text);
    line.setAttribute("role", "status");
    var away = el("button", "link away");
    away.type = "button";
    away.append(el("span", null, "Dismiss"));
    away.addEventListener("click", function () {
      if (Date.now() - b.goneAt < 500) return;
      b.focus = b.box.contains(document.activeElement);
      drop(b);
    });
    closed.append(line);
    var had = b.box.contains(document.activeElement);
    b.row.replaceWith(closed);
    b.note.replaceWith(away);
    if (had) away.focus();
    fade();
  }

  // An answer: the pressed button stays lit and the item's other answers
  // go off while it is on its way. Taken, its box says so for a moment and
  // goes; a refusal's sentence (harness's own) stays in the box: while the
  // item is open, until it is answered again; when the item is closed,
  // until it is dismissed.
  function answer(b, key, text, done, pressed) {
    if (lost && !lost.hidden) return;
    if (b.gone) return;
    if (b.busy || b.hold || Date.now() - moved < 500) return;
    b.busy = true;
    say(b, "", false);
    off(b, true, pressed);
    // a slow answer says it is on its way
    var slow = setTimeout(function () {
      if (b.busy) say(b, "Sending…", false);
    }, 300);
    fetch(api + "answer", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ id: b.id, key: key, text: text }),
    })
      .then(read)
      .then(function (d) {
        var taken = d.took ? d.took === "taken" : !d.said;
        clearTimeout(slow);
        b.busy = false;
        if (!taken && (d.took === "closed" || d.took === "unknown")) return gone(b, d.said || "It is closed.");
        say(b, taken ? done : d.said || "It is still open.", !taken);
        if (taken) {
          // its box stays, its answers off, while the line is read
          b.hold = setTimeout(function () {
            b.hold = 0;
            b.focus = b.box.contains(document.activeElement);
            drop(b);
          }, 1600);
          return;
        }
        off(b, false);
      })
      .catch(function (e) {
        clearTimeout(slow);
        b.busy = false;
        // harness answered, with an error: its own sentence, as the desk says it
        say(b, e && e.said ? "Not answered: " + e.said + (/[.!?…]$/.test(e.said) ? "" : ".") : "The answer didn't reach harness.", true);
        off(b, false);
      });
  }

  function make(it) {
    var b = { id: it.id, key: "i" + it.id, busy: false, hold: 0, gone: false, goneAt: 0, focus: false, all: false, controls: [], input: null, text: null, more: null, moreWords: null, row: null };
    var box = el("div", it.urgent ? "item urgent" : "item");
    var kind = cap(it.kind || "item");
    // a private item is titled as the Inbox titles it; one with no title, by its kind
    box.append(el("div", "title", words(it.title) || kind));
    // (a body that starts with the title's own line says it once)
    var body = typeof it.body === "string" ? it.body : "";
    if (typeof it.title === "string" && it.title && body.indexOf(it.title + "\n") === 0) body = body.slice(it.title.length + 1);
    if (body === it.title) body = "";
    // (a private text that is not the title's own is said by its size too)
    if (it.body && typeof it.body !== "string" && !(it.title && it.title.hmac && it.title.hmac === it.body.hmac)) body = words(it.body);
    var draft = words(it.draft);
    if (body || draft) {
      b.text = el("div", "text");
      if (body) b.text.append(el("div", "body", body));
      if (draft) b.text.append(el("div", "draft", draft));
      b.more = el("button", "link");
      b.more.type = "button";
      b.more.hidden = true;
      b.moreWords = el("span", null, "Show all");
      b.more.append(b.moreWords);
      b.more.addEventListener("click", function () {
        b.all = !b.all;
        fold(b);
        fade();
      });
      box.append(b.text, b.more);
    }
    // what it is, in one line: "Urgent · Approval · started by you · in Work"
    // (each dot stays with what follows it when the line wraps)
    var meta = el("div", "meta");
    if (it.urgent) meta.append(el("span", "urg", "Urgent"), document.createTextNode(" · "));
    meta.append(document.createTextNode([kind, "started by " + starter(it.by), where(it)].filter(Boolean).join(" · ")));
    meta.title = "Item " + it.id;
    var row = el("div", "choices");
    (it.choices || []).forEach(function (c, i) {
      var btn = el("button", i === 0 ? "first" : null, c.label);
      btn.type = "button";
      btn.addEventListener("click", function () {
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
      var sendText = function () {
        // nothing typed: the field takes the focus, so it shows where to type
        if (!input.value.trim()) return input.focus();
        answer(b, "", input.value, "Answered.", send);
      };
      send.addEventListener("click", sendText);
      input.addEventListener("keydown", function (e) {
        if (e.key === "Enter" && !e.isComposing) sendText();
      });
      var field = el("div", "answer");
      field.append(input, send);
      row.append(field);
      b.controls.push(input, send);
      b.input = input;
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

  // The list brought in line with harness's: an item that is as it was
  // keeps its box untouched, a new one gets a box at its place, one that
  // is gone loses its box. An item that changed gets a new box in the same
  // place, with what was typed, opened and focused in the old one.
  function sync(items) {
    var seen = {};
    var made = false;
    var order = [];
    items = items.slice().sort(function (x, y) {
      return (y.urgent ? 1 : 0) - (x.urgent ? 1 : 0) || x.id - y.id;
    });
    items.forEach(function (it) {
      var key = "i" + it.id;
      var sig = JSON.stringify([it, where(it)]);
      var old = boxes[key];
      seen[key] = true;
      if (old && (old.sig === sig || old.busy || old.hold || old.gone)) return order.push(old);
      var b = make(it);
      made = true;
      b.sig = sig;
      boxes[key] = b;
      order.push(b);
      if (!old) return;
      var at = old.controls.indexOf(document.activeElement);
      var inBox = old.box.contains(document.activeElement);
      if (old.input && b.input) b.input.value = old.input.value;
      b.all = old.all && !!b.text;
      if (old.note.textContent) say(b, old.note.textContent, old.note.className !== "note");
      old.box.replaceWith(b.box);
      if (at >= 0 && b.controls[at]) {
        b.controls[at].focus();
        // the caret where it was, not at the end
        if (b.controls[at] === b.input && old.input && typeof b.input.setSelectionRange === "function") {
          try {
            b.input.setSelectionRange(old.input.selectionStart, old.input.selectionEnd);
          } catch (_) {}
        }
      } else if (inBox) {
        b.box.tabIndex = -1;
        b.box.focus();
      }
    });
    Object.keys(boxes).forEach(function (key) {
      var b = boxes[key];
      if (seen[key] || b.busy || b.hold || b.gone) return;
      b.focus = b.box.contains(document.activeElement);
      drop(b);
    });
    place(order);
    if (made) settle(!drawn);
    drawn = true;
    tally(items);
    setHidden(empty, list.children.length > 0);
    refit();
  }

  // harness isn't answering: said in a line under the header, laid over
  // the page so it moves nothing, from the second miss in a row (one may
  // be the computer waking), in harness's own words where it answered with
  // an error; gone when it answers again. The items stay, their answers
  // off meanwhile.
  function link(why, final) {
    if (!lost) {
      if (!why) return;
      lost = el("p", "lost");
      lost.setAttribute("role", "status");
      if (bar.parentNode) bar.parentNode.insertBefore(lost, bar);
      else if (header) header.append(lost);
    }
    if (why && !/[.!?…]$/.test(why)) why += ".";
    setText(lost, why ? (final ? why : why + " Trying again…") : "");
    setHidden(lost, !why);
    bar.classList.toggle("off", !!why);
  }

  function load() {
    fetch(api + "inbox")
      .then(read, function () {
        throw new Error("harness isn't answering.");
      })
      .then(function (d) {
        misses = 0;
        link("");
        titles = {};
        (Array.isArray(d.conversations) ? d.conversations : []).forEach(function (c) {
          if (c && c.name) titles[c.name] = c.title || c.name;
        });
        sync(Array.isArray(d.items) ? d.items : []);
      })
      .catch(function (e) {
        misses += 1;
        if (misses > 1 || e.final) link(e.message || "harness isn't answering.", e.final);
      });
  }

  // a page out of view asks for nothing; back in view it asks at once
  function poll() {
    if (!document.hidden) load();
  }

  bar.addEventListener("scroll", fade);
  if (typeof window !== "undefined" && window.addEventListener) window.addEventListener("resize", refit);
  poll();
  setInterval(poll, 2000);
  document.addEventListener("visibilitychange", poll);
})();
