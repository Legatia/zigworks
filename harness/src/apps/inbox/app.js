// What waits for the owner, oldest first, and what is closed, by how it
// ended. Answers go through harness's page above the app (Needs you), never
// from here: an app that answered could approve itself.
(function () {
  "use strict";
  var state = document.getElementById("state");
  var alerts = document.getElementById("alerts");
  var missing = document.getElementById("missing");
  var lost = document.getElementById("lost");
  var open = document.getElementById("open");
  var closed = document.getElementById("closed");
  var closedTitle = document.getElementById("closedTitle");
  var win = typeof window === "undefined" ? null : window;
  var view = new URLSearchParams(location.search).get("view") || "";
  var wanted = view.indexOf("item-") === 0 ? Number(view.slice(5)) : 0;
  // harness's answer as drawn: drawn again only when it differs
  var shown = null;
  var misses = 0;
  // harness's zone, in minutes east of UTC (null: not said, so this computer's)
  var offset = null;
  // the changes of its clocks, in order: [from this second on, minutes] (none: `offset` always)
  var changes = [];
  // the conversations' titles, by name
  var titles = {};
  // the texts shown whole ("11 body", "11 draft"): they stay so when the list is drawn again
  var whole = {};
  // the rows as drawn, by item: { said, li, folds }. `said` is all that is in
  // the row, `folds` its texts, each with its "Show all". A row that says the
  // same is kept as it is, so a selection in it stays.
  var made = {};
  // the lists as drawn, by status, each with its heading
  var lists = {};
  // the row the pointer is over, and where the pointer was last
  var over = null;
  var spot = "";
  // the row that has the room of one that left above it, over it
  var gap = null;
  // the room under the page that lets a short one scroll as far as a row above asks for
  var foot = null;
  // 8 rows of an item's text: .clamp in style.css
  var EIGHT = 168;
  // the first 300 ms are over: a first answer still out is "Loading…"
  var waited = false;

  // between the facts of a line: the dot stays with what follows it when the line wraps
  var SEP = " ·\u00a0";
  // inside a fact that is read as one (a date, a count and its word): it goes on to the next line whole
  var TIE = "\u00a0";
  var months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
  var ends = { answered: "Answered", done: "Done", expired: "Expired", void: "Cancelled", withdrawn: "Withdrawn" };
  // the closed ones' groups, in this order whatever closed last
  var order = ["answered", "done", "expired", "void", "withdrawn"];
  var places = { telegram: "in Telegram", terminal: "in the terminal", bar: "under Needs you", harness: "by harness", fallback: "by harness, as nobody answered", acp: "in a client", whatsapp: "in WhatsApp", imessage: "in iMessage", phone: "on a call" };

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

  // `e` with its places to break. An option in it ("--save-dev", "`-rf`") is
  // never parted at its dashes, or the command would read as another one: it
  // goes on to the next line whole, and one longer than a line keeps its
  // dashes with the letter after them ("--" alone is one too). Only the option
  // is: what stands before and after it runs on, also with no blank between
  // (Chinese, an address's "?all=--all&page=2"). In a title a path or an
  // address (a word with two slashes or more) may go on to the next line after
  // a slash; `asIs` leaves those of a text as they are. All of it is elements:
  // the letters stay, and what is copied is what was written.
  // (OPTION: what stands before it; then what opens it, its dashes and its
  // name, a short value, and what closes it, which begins no line)
  var OPTION = /(^|[^\w-])([`"'(\[{<“‘«（「『【《]{0,3}(--?)(?:[\ud800-\udbff][\udc00-\udfff]|[^\s-])(?:[\w\u00c0-\u0dff-]|\.(?=\w))*(?:[=:]["'`]?(?:[\w.:%+@*~^$#-]|,(?=\w)){1,16}["'`]?(?![\w=&/.:%+@*~^$#-]))?[`"')\]}>”’».,:;!?…=/。，、；：？！）」』】》]{0,3}|--$)/g;
  var DASHES = /(\B--?(?:[\ud800-\udbff][\udc00-\udfff]|[^\s-])|\B--$)/;
  // One dash is a word's hyphen where it follows the end of one: "Café-Bar",
  // "C++-Code", "„A“-B". Chinese and its like have no blanks: after a letter
  // of theirs it begins an option when a letter of an option follows.
  function hyphen(m) {
    if (m[3] !== "-" || !m[1]) return false;
    return /[\u2e80-\uffff]/.test(m[1]) ? !/-\w/.test(m[2]) : !/[=:,;(\[{|/<>—–…]/.test(m[1]);
  }
  function paths(e, asIs) {
    [].slice.call(e.childNodes).forEach(function (n) {
      if (n.nodeType !== 3 || !/[-/]/.test(n.data)) return;
      n.data.split(/(\s+)/).forEach(function (w) {
        // ("~/" and a slash that begins the word stay with the first name)
        var parts = !asIs && w.split("/").length > 2 && w.match(/^[~.`"'(]*\/+[^/]+\/*|[^/]+\/*/g);
        (parts || [w]).forEach(function (s, i) {
          if (i) e.insertBefore(el("wbr"), n);
          var from = 0;
          OPTION.lastIndex = 0;
          for (var m; (m = OPTION.exec(s)); ) {
            // (what closes one may stand before the next)
            var to = OPTION.lastIndex--;
            if (hyphen(m)) continue;
            e.insertBefore(document.createTextNode(s.slice(from, to - m[2].length)), n);
            var option = e.insertBefore(el("span", "opt"), n);
            m[2].split(DASHES).forEach(function (t, j) {
              if (t) option.append(j % 2 ? el("span", "dash", t) : document.createTextNode(t));
            });
            from = to;
          }
          e.insertBefore(document.createTextNode(s.slice(from)), n);
        });
      });
      e.removeChild(n);
    });
    e.normalize();
    return e;
  }

  function two(n) {
    return n < 10 ? "0" + n : String(n);
  }

  // harness's offset at a moment: what its clocks had, or will have, then, else `offset`
  function offsetAt(ms) {
    return changes.reduce(function (min, c) {
      return Array.isArray(c) && typeof c[0] === "number" && typeof c[1] === "number" && c[0] * 1000 <= ms ? c[1] : min;
    }, offset == null ? -new Date(ms).getTimezoneOffset() : offset);
  }

  // a moment as harness's own clock has it: a Date whose UTC fields are harness's day and time
  function local(ms) {
    return new Date(ms + offsetAt(ms) * 60000);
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
    var now = Date.now();
    var away = Math.abs(dayOf(now) - dayOf(ms));
    if (!away) return clock;
    var year = d.getUTCFullYear();
    return [d.getUTCDate(), months[d.getUTCMonth()]].concat(away > 180 && year !== local(now).getUTCFullYear() ? year : [], clock).join(TIE);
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
  function text(m, key, cls, value, first, under) {
    var pre = bidi.text(paths(mark(el("pre", cls), value), true), under);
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
      var at = win ? topOf(more) : 0;
      whole[key] = !whole[key];
      show(whole[key]);
      if (whole[key]) return;
      // (folded again in a window now wide enough for all of it: no link is left that does nothing)
      fit();
      if (!win) return;
      // The link stays under the pointer as far as a scroll can do it, with the
      // row's title in view, as on the desk (and in view itself, before all).
      if (!more.hidden) win.scrollBy(0, topOf(more) - at);
      m.li.firstElementChild.scrollIntoView({ block: "nearest" });
      if (!more.hidden) more.scrollIntoView({ block: "nearest" });
    });
    m.li.append(pre, more);
    m.folds.push({ key: key, pre: pre, more: more });
  }

  // A text that fits in its 8 rows has no "Show all", and no "Show less".
  // (Measured, so it holds at any width; where nothing can be measured the
  // button stays.)
  function fit() {
    var all = [];
    Object.keys(made).forEach(function (id) {
      all = all.concat(made[id].folds);
    });
    all.forEach(function (f) {
      if (!whole[f.key]) f.pre.classList.add("clamp");
    });
    all.forEach(function (f) {
      f.fits = typeof f.pre.scrollHeight === "number" && f.pre.scrollHeight <= (whole[f.key] ? EIGHT : f.pre.clientHeight) + 1;
    });
    all.forEach(function (f) {
      // (a link that has the focus stays: the focus is never dropped)
      if (f.fits && document.activeElement === f.more) return;
      f.more.hidden = f.fits;
      if (f.fits) f.pre.classList.remove("clamp");
    });
  }

  // an item's row: the one drawn before when it says the same
  function row(it) {
    var said = JSON.stringify([it, offset, changes, titles[it.conversation], dayOf(Date.now())]);
    var was = made[it.id];
    return was && was.said === said ? was : fresh(it, said);
  }

  function fresh(it, said) {
    var waiting = it.status === "open";
    var urgent = waiting && !!it.urgent;
    var li = el("li", [it.id === wanted ? "wanted" : "", urgent ? "urgent" : ""].filter(Boolean).join(" ") || null);
    var drawn = { said: said, li: li, folds: [] };
    li.setAttribute("data-item", String(it.id));
    var both = titled(it.title, typeof it.body === "string" ? it.body : "");
    li.append(bidi.text(paths(mark(el("div", "title"), words(both[0]) || cap(it.kind))), bidi.call(both[0])));
    // urgent is said in words; the conversation by its title (main's is not said), as on the desk
    var facts = [cap(it.kind), "started by " + starter(it.by), it.conversation && it.conversation !== "main" ? "in " + (titles[it.conversation] || it.conversation) : "", when(it.created)];
    if (it.count > 1) facts.push("asked " + it.count + TIE + "times");
    var m = bidi.text(mark(el("div", "meta"), plain(facts.filter(Boolean).join(SEP))), "label");
    if (urgent) m.prepend(el("span", "urgent", "Urgent"), document.createTextNode(SEP));
    m.title = "Item " + it.id;
    // (what waits says first what it asks, as everywhere: its facts are under its texts)
    if (!waiting) li.append(m);
    if (both[1]) text(drawn, it.id + " body", "body", both[1], it.id === wanted, bidi.call(both[0], both[1]));
    if (typeof it.draft === "string" && it.draft) text(drawn, it.id + " draft", "draft", it.draft, it.id === wanted);
    if (waiting) {
      // the review page of an app's save: harness's page around this one opens it
      if (it.review && win) {
        var every = el("button", "link", "Review every file");
        every.type = "button";
        every.addEventListener("click", function () {
          win.parent.postMessage({ review: it.review }, location.origin);
        });
        li.append(every);
      }
      m.className = "meta end";
      li.append(m, el("div", "meta", "Answer it under Needs you, above."));
      return drawn;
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
    else if (a.key && it.status === "answered") how += ": " + plain(a.key);
    var end = [how];
    if (typeof a.text === "string" && a.text) {
      // the owner's words in quotation marks (after the choice, when there is one); harness's reason for closing it after a colon
      var given = plain(a.text);
      // (more of the line follows: " · " ends the reason, not a full stop)
      if (!own) end[0] += ": " + given.replace(/([^.\s])\.$/, "$1");
      else end[0] += how.indexOf(": ") < 0 ? ": “" + given + "”" : " (“" + given + "”)";
    } else if (words(a.text)) end.push(words(a.text));
    end.push(when(a.at || (it.status === "expired" ? it.expires : "")));
    if (own) end.push(places[a.via] || (a.via ? "via " + plain(a.via) : ""));
    li.append(bidi.text(mark(el("div", "meta end"), end.filter(Boolean).join(SEP)), "label"));
    return drawn;
  }

  // `parent` has `nodes` in it, in this order. What stays is not taken out
  // and put back: a selection in it, and the focus, stay too.
  function fill(parent, nodes) {
    Array.prototype.slice.call(parent.children).forEach(function (c) {
      if (nodes.indexOf(c) < 0) c.remove();
    });
    nodes.forEach(function (n, i) {
      if (parent.children[i] !== n) parent.insertBefore(n, parent.children[i] || null);
    });
  }

  // the list of the items with that status, drawn: its heading (the open ones' is the count) and its rows
  function list(status, items) {
    var l = (lists[status] = lists[status] || { title: el("h3"), ul: el("ul", "list") });
    l.title.textContent = (ends[status] || cap(status)) + " (" + items.length + ")";
    fill(
      l.ul,
      items.map(function (it) {
        return made[it.id].li;
      }),
    );
    return l;
  }

  function topOf(li) {
    return li.getBoundingClientRect().top;
  }

  // The rows whose place in the window is held when the list is drawn again.
  // First the one the reader is at: it has the focus, else it is under the
  // pointer, else it is the first in view. Should it leave its list, the next
  // one after it there; then those before it. (Only rows the reader could see
  // are held for another: `seen`, a line of it at least.)
  function place() {
    if (!win) return [];
    var rows = Array.prototype.slice.call(document.querySelectorAll("li[data-item]"));
    var has = rows.filter(function (li) {
      var box = li.getBoundingClientRect();
      return li.contains(document.activeElement) && box.bottom > 0 && box.top < win.innerHeight;
    })[0];
    var first = rows.filter(function (li) {
      return win.scrollY > 0 && li.getBoundingClientRect().bottom > 0;
    })[0];
    var li = has || (over && over.isConnected ? over : first);
    if (!li) return [];
    var near = Array.prototype.slice.call(li.parentNode.children);
    var i = near.indexOf(li);
    return near
      .slice(i)
      .concat(near.slice(0, i).reverse())
      .map(function (n) {
        var box = n.getBoundingClientRect();
        var seen = Math.min(box.bottom, win.innerHeight) - Math.max(box.top, 0) >= 32;
        return { id: n.getAttribute("data-item"), ul: n.parentNode, top: box.top, seen: n === li || seen };
      });
  }

  // The first of them that is still in its list, where it was. A page at its
  // top can't go further up: then the room of what left above the row is
  // kept, until the reader moves. None of them left: nothing else was being
  // looked at, so the row the reader was at is shown where it went, from its
  // title on.
  function hold(at) {
    var was = at[0];
    at = at.filter(function (a) {
      return a.seen && made[a.id] && made[a.id].li.parentNode === a.ul;
    });
    if (!at.length) {
      if (!was || !made[was.id]) return;
      if (gap) gap.style.marginTop = "";
      gap = null;
      var to = made[was.id].li;
      to.scrollIntoView({ block: to.offsetHeight > win.innerHeight ? "start" : "nearest" });
      return;
    }
    var li = made[at[0].id].li;
    var off = topOf(li) - at[0].top;
    if (off > 0) under(win.scrollY + off);
    if (off) win.scrollBy(0, off);
    if (at[0].top - topOf(li) < 1) return;
    // over the first row that moved up, so those between stay too
    var up = at
      .filter(function (a) {
        return a.top - topOf(made[a.id].li) >= 1;
      })
      .sort(function (a, b) {
        return a.top - b.top;
      })[0];
    if (gap) gap.style.marginTop = "";
    gap = made[up.id].li;
    // (twice: a margin may have been part of the one above it)
    for (var n = 0, room = 0; n < 2; n++) {
      room += at[0].top - topOf(li);
      gap.style.marginTop = room + "px";
    }
  }

  // As much room under the page as scrolling to `y` needs, and no more.
  function under(y) {
    var root = document.documentElement;
    if (!foot) {
      if (root.scrollHeight - win.innerHeight >= y) return;
      foot = document.body.appendChild(el("div"));
    }
    // (what the page itself lacks to fill the window counts too)
    var bare = foot.getBoundingClientRect().top + win.scrollY + (parseFloat(win.getComputedStyle(document.body).paddingBottom) || 0);
    var more = y + win.innerHeight - bare;
    if (more > 0) {
      foot.style.height = more + "px";
      return;
    }
    foot.remove();
    foot = null;
  }

  // the reader moved: the kept room goes, and nothing moves where the page can make up for it
  function close() {
    var li = gap;
    if (!li) return;
    gap = null;
    var top = topOf(li);
    li.style.marginTop = "";
    win.scrollBy(0, topOf(li) - top);
  }

  // Urgent alerts no item asks about yet, and what to do about them, by their
  // number: in the desk's words and the bar's, so no page says less than another.
  function alertsOpen(n) {
    return n === 1 ? "1 urgent alert open" : n + " urgent alerts open";
  }
  function alertsHow(n) {
    return n === 1 ? "Answer it in Telegram, or under Needs you when it asks." : "Answer them in Telegram, or under Needs you when they ask.";
  }

  // `urgent`: how many of those are open
  function draw(items, first, urgent) {
    var at = place();
    // the focus on a "Show all" stays on it
    var had = document.activeElement && document.activeElement.getAttribute ? document.activeElement.getAttribute("data-more") : null;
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
    var now = {};
    items.forEach(function (it) {
      now[it.id] = row(it);
    });
    made = now;
    // the item the link asked for is not among them
    missing.hidden = !wanted || !!made[wanted];
    missing.textContent = missing.hidden ? "" : "Item " + wanted + " isn't in the Inbox.";
    state.textContent = waiting.length === 0 ? "No open items." : waiting.length + (waiting.length === 1 ? " open item" : " open items");
    // (with items open they say what is urgent, as on the desk)
    alerts.hidden = waiting.length > 0 || urgent === 0;
    alerts.textContent = alerts.hidden ? "" : alertsOpen(urgent) + ". " + alertsHow(urgent);
    fill(open, waiting.length ? [list("open", waiting).ul] : []);
    // the closed ones under how they ended, each group newest first
    closedTitle.hidden = done.length === 0;
    var groups = {};
    done.forEach(function (it) {
      (groups[it.status] = groups[it.status] || []).push(it);
    });
    var under = [];
    order
      .concat(
        Object.keys(groups).filter(function (k) {
          return order.indexOf(k) < 0;
        }),
      )
      .forEach(function (k) {
        if (!groups[k]) return;
        var l = list(k, groups[k]);
        under.push(l.title, l.ul);
      });
    fill(closed, under);
    fit();
    // (its row was drawn anew: the focus went with the old one)
    if (had && document.activeElement !== links(had) && links(had) && !links(had).hidden) links(had).focus({ preventScroll: true });
    if (win) hold(at);
    if (first && wanted && win && made[wanted]) {
      // the item the link asked for, in view: in the middle, or where it is
      // taller than the window from its start
      var li = made[wanted].li;
      li.scrollIntoView({ block: li.offsetHeight > win.innerHeight ? "start" : "center" });
    }
  }

  // a text's "Show all", by its key
  function links(key) {
    var m = made[key.split(" ")[0]];
    var f =
      m &&
      m.folds.filter(function (x) {
        return x.key === key;
      })[0];
    return f ? f.more : null;
  }

  // What could not be read ("" takes it away). Nothing read yet: in the
  // count's own line, whose room is always there. Later: over the page's
  // foot, so the list stays where it is. (The same words again are not
  // written again: a screen reader would say them each time.)
  function say(line) {
    if (line && (shown === null ? state : lost).textContent === line) return;
    if (shown === null) {
      if (line) {
        mark(state, line);
        state.className = "state bad";
      } else if (state.className === "state bad") {
        // (it is still being asked for)
        state.textContent = waited ? "Loading…" : "";
        state.className = "state";
      }
      return;
    }
    mark(lost, line);
    lost.hidden = !line;
    document.body.classList.toggle("lost", !!line);
  }

  // The Inbox as harness told it last, drawn when that is new, or the day is
  // (at midnight "20:34" becomes "20 Dec 20:34", with harness gone too).
  var last = null;
  function show() {
    var items = Array.isArray(last.items) ? last.items : [];
    offset = typeof last.utc_offset === "number" ? last.utc_offset : null;
    changes = Array.isArray(last.utc_changes) ? last.utc_changes : [];
    var now = JSON.stringify([items, last.alerts, offset, changes, last.conversations, dayOf(Date.now())]);
    if (now === shown) return;
    var first = shown === null;
    shown = now;
    titles = {};
    (last.conversations || []).forEach(function (c) {
      titles[c.name] = c.title;
    });
    draw(items, first, last.alerts || 0);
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
          // (the browser's own words differ from one web view to the next)
          var e = new Error("harness isn't answering.");
          e.gone = true;
          throw e;
        },
      )
      .then(function (data) {
        misses = 0;
        say("");
        last = data;
        show();
      })
      .catch(function (e) {
        if (shown !== null) show();
        // harness is gone, or could not answer: the header of harness's page,
        // above, says so and tries again; what was read stays, and this page
        // says nothing twice. But while nothing has been read yet it is said
        // here too, as Files says it: there is nothing else to see
        if (e.gone && shown !== null) {
          misses = 0;
          say("");
          return;
        }
        // harness answered that this app may not read it: said from the
        // second time in a row, at once when nothing has been read yet
        misses += 1;
        if (shown !== null && misses < 2) return;
        say(because("The items didn't load", plain(e.message)) + " Trying again…");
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
  // (a list drawn again under a pointer that rests is no move of it)
  document.addEventListener("pointermove", function (e) {
    var now = e.screenX + " " + e.screenY;
    if (spot && spot !== now) close();
    spot = now;
  });
  document.addEventListener("keydown", close);
  if (win) {
    win.addEventListener("resize", fit);
    // (scrolled past it, its going moves nothing)
    win.addEventListener("scroll", function () {
      if (gap && win.scrollY >= parseFloat(gap.style.marginTop)) close();
      // (scrolled up, what is under the window by now goes unseen)
      if (foot) under(win.scrollY);
    });
  }
  // harness's page has the owner's theme and says when it changes: only that
  // page's word is taken (the one this frame is in), and only a theme's name.
  if (win)
    win.addEventListener("message", function (e) {
      var name = e.source === win.parent && e.data && e.data.theme;
      if (/^(system|bright|dark)$/.test(name)) document.documentElement.setAttribute("data-theme", name);
    });
  poll();
  setInterval(poll, 3000);
  document.addEventListener("visibilitychange", poll);
})();
