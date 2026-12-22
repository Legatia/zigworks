// What waits for the owner, oldest first, and what is closed, by how it
// ended. Answers go through harness's page above the app (Needs you), never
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
  // harness's answer as drawn: drawn again only when it differs
  var shown = null;
  var misses = 0;
  // harness's zone, in minutes east of UTC (null: not said, so this computer's)
  var offset = null;
  // the conversations' titles, by name
  var titles = {};
  // the texts shown whole ("11 body", "11 draft"): they stay so when the list is drawn again
  var whole = {};
  // the texts as drawn now, each with its "Show all"
  var folds = [];
  var links = {};
  // the row the pointer is over
  var over = null;
  // the first 300 ms are over: a first answer still out is "Loading…"
  var waited = false;

  // between the facts of a line: the dot stays with what follows it when the line wraps
  var SEP = " ·\u00a0";
  var months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
  var ends = { answered: "Answered", done: "Done", expired: "Expired", void: "Cancelled", withdrawn: "Withdrawn" };
  // the closed ones' groups, in this order whatever closed last
  var order = ["answered", "done", "expired", "void", "withdrawn"];
  var places = { telegram: "in Telegram", terminal: "in the terminal", bar: "under Needs you", harness: "by harness", fallback: "by harness, as nobody answered", acp: "in a client", whatsapp: "in WhatsApp", imessage: "in iMessage", phone: "on a call" };

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }

  function two(n) {
    return n < 10 ? "0" + n : String(n);
  }

  // a moment as harness's own clock has it: a Date whose UTC fields are harness's day and time
  function local(ms) {
    return new Date(ms + (offset == null ? -new Date(ms).getTimezoneOffset() : offset) * 60000);
  }

  function dayOf(ms) {
    return Math.floor(local(ms).getTime() / 86400000);
  }

  // harness's time (2026-12-20T19:34:28Z) as the desk writes it: "20:34" today, "20 Dec 20:34" on any other day
  function when(iso) {
    var ms = Date.parse(iso);
    if (!iso || isNaN(ms)) return iso || "";
    var d = local(ms);
    var clock = two(d.getUTCHours()) + ":" + two(d.getUTCMinutes());
    return dayOf(ms) === dayOf(Date.now()) ? clock : d.getUTCDate() + " " + months[d.getUTCMonth()] + " " + clock;
  }

  function cap(s) {
    s = String(s || "");
    return s.charAt(0).toUpperCase() + s.slice(1);
  }

  // what started its run, in words: "you", "the schedule “morning”"
  function starter(by) {
    by = String(by || "owner");
    var colon = by.indexOf(":");
    if (by === "owner") return "you";
    return colon < 0 ? by : "the " + by.slice(0, colon) + " “" + by.slice(colon + 1) + "”";
  }

  // a private item's text comes as its size alone
  function words(v) {
    if (typeof v === "string") return v;
    return v && v.bytes != null ? "Private, " + v.bytes + " bytes" : "";
  }

  // an item's text without a first line that only says its title again
  function rest(body, title) {
    if (typeof title !== "string" || !title) return body;
    if (body === title) return "";
    return body.indexOf(title + "\n") === 0 ? body.slice(title.length + 1).replace(/^\n+/, "") : body;
  }

  // what failed and why, as one sentence with its stop; a reason that has a
  // colon of its own is a sentence after it ("harness" keeps its small h)
  function because(what, why) {
    why = String(why || "").trim();
    if (!why) return what + ".";
    var stop = /[.!?…]$/.test(why) ? "" : ".";
    if (why.indexOf(": ") < 0) return what + ": " + why + stop;
    return what + ". " + (why.indexOf("harness") === 0 ? why : cap(why)) + stop;
  }

  // One of an item's texts: at most 8 rows of it, the rest one press away
  // ("Show all", as on the desk). `first`: shown whole until the reader folds it.
  function text(li, key, cls, value, first) {
    var pre = el("pre", cls, value);
    var more = el("button", "link more");
    more.type = "button";
    more.setAttribute("data-more", key);
    if (whole[key] == null && first) whole[key] = true;
    function show(all) {
      pre.classList.toggle("clamp", !all);
      more.textContent = all ? "Show less" : "Show all";
      more.setAttribute("aria-expanded", String(all));
    }
    show(!!whole[key]);
    more.addEventListener("click", function () {
      whole[key] = !whole[key];
      show(whole[key]);
      // (folded again in a window now wide enough for all of it: no link is left that does nothing)
      if (!whole[key]) fit();
    });
    li.append(pre, more);
    folds.push({ key: key, pre: pre, more: more });
    links[key] = more;
  }

  // A text that fits in its 8 rows has no "Show all". (Measured, so it holds
  // at any width; where nothing can be measured the button stays.)
  function fit() {
    var cut = [];
    folds.forEach(function (f) {
      if (whole[f.key]) return;
      f.pre.classList.add("clamp");
      cut.push(f);
    });
    cut.forEach(function (f) {
      f.fits = typeof f.pre.scrollHeight === "number" && f.pre.scrollHeight <= f.pre.clientHeight + 1;
    });
    cut.forEach(function (f) {
      // (a link that has the focus stays: the focus is never dropped)
      if (f.fits && document.activeElement === f.more) return;
      f.more.hidden = f.fits;
      if (f.fits) f.pre.classList.remove("clamp");
    });
  }

  function row(it) {
    var waiting = it.status === "open";
    var urgent = waiting && !!it.urgent;
    var li = el("li", [it.id === wanted ? "wanted" : "", urgent ? "urgent" : ""].filter(Boolean).join(" ") || null);
    li.setAttribute("data-item", String(it.id));
    li.append(el("div", "title", words(it.title) || cap(it.kind)));
    // urgent is said in words; the conversation by its title (main's is not said), as on the desk
    var facts = [cap(it.kind), "started by " + starter(it.by), it.conversation && it.conversation !== "main" ? "in " + (titles[it.conversation] || it.conversation) : "", when(it.created)];
    if (it.count > 1) facts.push("asked " + it.count + " times");
    var m = el("div", "meta");
    if (urgent) m.append(el("span", "urgent", "Urgent"), document.createTextNode(SEP));
    m.append(document.createTextNode(facts.filter(Boolean).join(SEP)));
    m.title = "Item " + it.id;
    li.append(m);
    var body = typeof it.body === "string" ? rest(it.body, it.title) : "";
    if (body) text(li, it.id + " body", "body", body, it.id === wanted);
    if (typeof it.draft === "string" && it.draft) text(li, it.id + " draft", "draft", it.draft, it.id === wanted);
    if (waiting) {
      li.append(el("div", "meta end", "Answer it under Needs you, above."));
      return li;
    }
    // how it ended: the choice by its label, the words given, when and where
    var a = it.answer || {};
    var how = ends[it.status] || cap(it.status);
    var choice = (it.choices || []).filter(function (c) {
      return c.key === a.key;
    })[0];
    var own = it.status === "answered" || it.status === "done";
    // (a key that is no choice of the item's is harness's own: only an answer's is said)
    if (choice) how += ": " + choice.label;
    else if (a.key && it.status === "answered") how += ": " + a.key;
    var end = [how];
    if (typeof a.text === "string" && a.text) {
      // the owner's words in quotation marks (after the choice, when there is one); harness's reason for closing it after a colon
      if (!own) end[0] += ": " + a.text;
      else end[0] += how.indexOf(": ") < 0 ? ": “" + a.text + "”" : " (“" + a.text + "”)";
    } else if (words(a.text)) end.push(words(a.text));
    end.push(when(a.at || (it.status === "expired" ? it.expires : "")));
    if (own) end.push(places[a.via] || (a.via ? "via " + a.via : ""));
    li.append(el("div", "meta end", end.filter(Boolean).join(SEP)));
    return li;
  }

  function list(items) {
    var ul = el("ul", "list");
    items.forEach(function (it) {
      ul.append(row(it));
    });
    return ul;
  }

  // The row the reader is at (under the pointer, else the first in view) and
  // where it is in the window, so a list drawn again leaves it there.
  function place() {
    if (typeof window === "undefined") return null;
    var li = over && over.isConnected ? over : null;
    if (!li && window.scrollY > 0) {
      var rows = document.querySelectorAll("li[data-item]");
      for (var i = 0; i < rows.length && !li; i++) if (rows[i].getBoundingClientRect().bottom > 0) li = rows[i];
    }
    return li ? { id: li.getAttribute("data-item"), top: li.getBoundingClientRect().top, pointer: li === over } : null;
  }

  function draw(items, first) {
    var at = place();
    // the focus on a "Show all" stays on it
    var had = document.activeElement && document.activeElement.getAttribute ? document.activeElement.getAttribute("data-more") : null;
    folds = [];
    links = {};
    // what waits: the urgent ones first, then the oldest, as under Needs you
    var waiting = items.filter(function (it) {
      return it.status === "open" && it.urgent;
    });
    waiting = waiting.concat(
      items.filter(function (it) {
        return it.status === "open" && !it.urgent;
      }),
    );
    var done = items
      .filter(function (it) {
        return it.status !== "open";
      })
      .reverse();
    state.textContent = waiting.length === 0 ? "No open items." : waiting.length + (waiting.length === 1 ? " open item" : " open items");
    open.textContent = "";
    if (waiting.length) open.append(list(waiting));
    // the closed ones under how they ended, each group newest first
    closed.textContent = "";
    closedTitle.hidden = done.length === 0;
    var groups = {};
    done.forEach(function (it) {
      (groups[it.status] = groups[it.status] || []).push(it);
    });
    order
      .concat(
        Object.keys(groups).filter(function (k) {
          return order.indexOf(k) < 0;
        }),
      )
      .forEach(function (k) {
        if (groups[k]) closed.append(el("h3", null, (ends[k] || cap(k)) + " (" + groups[k].length + ")"), list(groups[k]));
      });
    fit();
    if (had && links[had] && !links[had].hidden) links[had].focus();
    if (at) {
      var li = document.querySelector('li[data-item="' + at.id + '"]');
      if (li) window.scrollBy(0, li.getBoundingClientRect().top - at.top);
      over = at.pointer ? li : null;
    } else if (first && wanted && typeof window !== "undefined") {
      // the item the link asked for, in view
      var asked = document.querySelector("li.wanted");
      if (asked) asked.scrollIntoView({ block: "center" });
    }
  }

  // What could not be read ("" takes it away). Nothing read yet: in the
  // count's own line, whose room is always there. Later: over the page's
  // foot, so the list stays where it is.
  function say(line) {
    if (shown === null) {
      if (line) {
        state.textContent = line;
        state.className = "state bad";
      } else if (state.className === "state bad") {
        // (it is still being asked for)
        state.textContent = waited ? "Loading…" : "";
        state.className = "state";
      }
      return;
    }
    lost.textContent = line;
    lost.hidden = !line;
    document.body.classList.toggle("lost", !!line);
  }

  function load() {
    fetch("api/inbox?state=all")
      .then(
        function (r) {
          return r
            .json()
            .catch(function () {
              return {};
            })
            .then(function (d) {
              if (r.ok) return d;
              var e = new Error(d.error || String(r.status));
              // harness could not answer (a 5xx): its page's header reads the
              // same list and says so; only a refusal (4xx) is this page's own
              e.gone = r.status >= 500;
              throw e;
            });
        },
        function () {
          var e = new Error("");
          e.gone = true;
          throw e;
        },
      )
      .then(function (data) {
        var items = Array.isArray(data.items) ? data.items : [];
        misses = 0;
        say("");
        // (the day is part of it: at midnight "20:34" becomes "20 Dec 20:34")
        var now = JSON.stringify([items, data.utc_offset, data.conversations, dayOf(Date.now())]);
        if (now === shown) return;
        var first = shown === null;
        shown = now;
        offset = typeof data.utc_offset === "number" ? data.utc_offset : null;
        titles = {};
        (data.conversations || []).forEach(function (c) {
          titles[c.name] = c.title;
        });
        draw(items, first);
      })
      .catch(function (e) {
        // harness is gone, or could not answer: the header of harness's page,
        // above, says so and tries again; what was read stays, and this page
        // says nothing twice
        if (e.gone) {
          misses = 0;
          say("");
          return;
        }
        // harness answered that this app may not read it: said from the
        // second time in a row, at once when nothing has been read yet
        misses += 1;
        if (shown !== null && misses < 2) return;
        say(because("The Inbox couldn't be read", e.message) + " Trying again…");
      });
  }

  // a page out of view asks for nothing; back in view it asks at once
  function poll() {
    if (!document.hidden) load();
  }

  // a slow first answer is said, after the desk's 300 ms
  setTimeout(function () {
    waited = true;
    if (shown === null && !state.textContent) state.textContent = "Loading…";
  }, 300);
  document.addEventListener("pointerover", function (e) {
    over = e.target && e.target.closest ? e.target.closest("li[data-item]") : null;
  });
  document.addEventListener("pointerout", function (e) {
    if (!e.relatedTarget) over = null;
  });
  if (typeof window !== "undefined") window.addEventListener("resize", fit);
  poll();
  setInterval(poll, 3000);
  document.addEventListener("visibilitychange", poll);
})();
