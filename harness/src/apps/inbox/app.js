// What waits for the owner, oldest first, and what was answered or closed,
// by how it ended. Answers go through harness's bar above the app, never
// from here: an app that answered could approve itself.
(function () {
  "use strict";
  var state = document.getElementById("state");
  var lost = document.getElementById("lost");
  var open = document.getElementById("open");
  var closed = document.getElementById("closed");
  var closedTitle = document.getElementById("closedTitle");
  var view = new URLSearchParams(location.search).get("view") || "";
  var wanted = view.indexOf("item-") === 0 ? Number(view.slice(5)) : 0;
  // the list as drawn: drawn again only when harness's answer differs
  var shown = null;
  var misses = 0;

  var months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
  var ends = { answered: "Answered", expired: "Expired", void: "Cancelled", withdrawn: "Withdrawn", done: "Done" };
  var places = { telegram: "in Telegram", terminal: "in the terminal", bar: "in the bar", harness: "by harness", fallback: "by harness, as nobody answered", acp: "in a client", whatsapp: "in WhatsApp", imessage: "in iMessage", phone: "on a call" };

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }

  function two(n) {
    return n < 10 ? "0" + n : String(n);
  }

  // harness's time (2026-12-20T19:34:28Z) as this computer's day and clock: "20 Dec 20:34"
  function when(iso) {
    var d = new Date(iso);
    if (!iso || isNaN(d.getTime())) return iso || "";
    return d.getDate() + " " + months[d.getMonth()] + " " + two(d.getHours()) + ":" + two(d.getMinutes());
  }

  function cap(s) {
    s = String(s || "");
    return s.charAt(0).toUpperCase() + s.slice(1);
  }

  // what started its run, in words: "you", "schedule morning"
  function starter(by) {
    by = String(by || "owner");
    var colon = by.indexOf(":");
    return by === "owner" ? "you" : colon < 0 ? by : by.slice(0, colon) + " " + by.slice(colon + 1);
  }

  // a private item's text comes as its size alone
  function words(v) {
    if (typeof v === "string") return v;
    return v && v.bytes != null ? "Private, " + v.bytes + " bytes" : "";
  }

  function row(it, opened) {
    var li = el("li", it.id === wanted ? "wanted" : null);
    li.append(el("div", "title", words(it.title) || cap(it.kind)));
    var meta = [cap(it.kind), "started by " + starter(it.by), it.conversation ? "in " + it.conversation : "", when(it.created)];
    if (it.count > 1) meta.push("asked " + it.count + " times");
    var m = el("div", "meta", meta.filter(Boolean).join(" · "));
    m.title = "Item " + it.id;
    li.append(m);
    var body = typeof it.body === "string" && it.body !== it.title ? it.body : "";
    if (body) {
      var more = el("details");
      more.setAttribute("data-item", String(it.id));
      if (opened[it.id] != null ? opened[it.id] : it.id === wanted) more.open = true;
      more.append(el("summary", null, "All of it"), el("pre", null, body));
      li.append(more);
    }
    if (typeof it.draft === "string" && it.draft) li.append(el("pre", "draft", it.draft));
    if (it.status === "open") {
      var labels = (it.choices || []).map(function (c) {
        return c.label;
      });
      if (labels.length) li.append(el("div", "meta", "Answer it in the bar above: " + labels.join(", ")));
    } else if (it.answer) {
      // how it ended: the choice by its label, the words given, when and where
      var a = it.answer;
      var how = ends[it.status] || cap(it.status);
      var choice = (it.choices || []).filter(function (c) {
        return c.key === a.key;
      })[0];
      // (a key that is no choice of the item's is harness's own: only an answer's is said)
      if (choice) how += ": " + choice.label;
      else if (a.key && it.status === "answered") how += ": " + a.key;
      var said = words(a.text);
      if (said) how += typeof a.text === "string" ? ' ("' + said + '")' : " (" + said.toLowerCase() + ")";
      li.append(el("div", "meta", [how, when(a.at), places[a.via] || (a.via ? "via " + a.via : "")].filter(Boolean).join(" · ")));
    }
    return li;
  }

  function list(items, opened) {
    var ul = el("ul", "list");
    items.forEach(function (it) {
      ul.append(row(it, opened));
    });
    return ul;
  }

  function draw(items) {
    // what the reader opened stays open, by item
    var opened = {};
    var had = document.activeElement && document.activeElement.parentNode && document.activeElement.parentNode.getAttribute ? document.activeElement.parentNode.getAttribute("data-item") : null;
    [open, closed].forEach(function (part) {
      Array.prototype.forEach.call(part.querySelectorAll("details"), function (d) {
        opened[d.getAttribute("data-item")] = d.open;
      });
    });
    var waiting = items.filter(function (it) {
      return it.status === "open";
    });
    var done = items
      .filter(function (it) {
        return it.status !== "open";
      })
      .reverse();
    state.textContent = waiting.length === 0 ? "No open items" : waiting.length + (waiting.length === 1 ? " open item" : " open items");
    open.textContent = "";
    if (waiting.length) open.append(list(waiting, opened));
    // the closed ones under how they ended, in the order harness has them
    closed.textContent = "";
    closedTitle.hidden = done.length === 0;
    var keys = [];
    var groups = {};
    done.forEach(function (it) {
      if (!groups[it.status]) {
        groups[it.status] = [];
        keys.push(it.status);
      }
      groups[it.status].push(it);
    });
    keys.forEach(function (k) {
      closed.append(el("h3", null, (ends[k] || cap(k)) + " (" + groups[k].length + ")"), list(groups[k], opened));
    });
    if (had) {
      var again = document.querySelector('details[data-item="' + had + '"] > summary');
      if (again) again.focus();
    }
  }

  function load() {
    fetch("api/inbox?state=all")
      .then(
        function (r) {
          return r.json().then(function (d) {
            if (!r.ok) throw new Error("The inbox couldn't be read: " + (d.error || r.status));
            return d;
          });
        },
        function () {
          throw new Error("harness isn't answering.");
        },
      )
      .then(function (data) {
        var items = Array.isArray(data.items) ? data.items : [];
        var now = JSON.stringify(items);
        misses = 0;
        lost.hidden = true;
        if (now === shown) return;
        shown = now;
        draw(items);
      })
      .catch(function (e) {
        // what was read before stays; the line goes when harness answers again
        misses += 1;
        if (shown !== null && misses < 2) return;
        if (shown === null) state.textContent = "";
        lost.textContent = e.message;
        lost.hidden = false;
      });
  }

  // a page out of view asks for nothing; back in view it asks at once
  function poll() {
    if (!document.hidden) load();
  }

  poll();
  setInterval(poll, 3000);
  document.addEventListener("visibilitychange", poll);
})();
