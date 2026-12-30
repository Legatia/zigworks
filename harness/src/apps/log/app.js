// The action log: its runs, newest first, as `harness log runs` lists them;
// a run's lines as `harness log session RID`; the lines as they are
// written, with a filter over what the rows say; and `harness log verify`.
// Nothing here moves by itself: what is written after the page was drawn
// waits behind "N new lines", and a run that started since behind "N new
// runs", so the line being read and the row being pressed stay where they are. The
// open run is in the frame's own address (#run-9), so Back leads out of it.
(function () {
  "use strict";
  function $(id) {
    return document.getElementById(id);
  }
  var state = $("state");
  var lost = $("lost");
  var runs = $("runs");
  var runsTitle = $("runsTitle");
  var runsState = $("runsState");
  var runsMore = $("runsMore");
  var runsFresh = $("runsFresh");
  var lines = $("lines");
  var filter = $("filter");
  var title = $("title");
  var verify = $("verify");
  var verified = $("verified");
  var back = $("back");
  var fresh = $("fresh");
  var going = $("going");
  var win = typeof window === "undefined" ? null : window;
  // (the fonts' addresses end with this start of harness, as this page's own does)
  if (document.fonts)
    document.fonts.forEach(function (face) {
      face.load().catch(function () {});
    });

  // the lines of "all lines" as drawn, and those written since (they wait)
  var live = [];
  var late = [];
  var last = 0;
  // the log holds lines from before the first one read here
  var older = false;
  // the open run: { rid, label, lines, late, members, last }
  var run = null;
  // the newest run asked for: an answer to an earlier press is dropped
  var asked = 0;
  var loaded = false;
  var misses = 0;
  // the runs as read, whether all of them are shown, and whether lines came since
  var runList = [];
  var runsRead = false;
  var begun = false;
  var runsAll = false;
  var runsStale = false;
  // the runs that started since the list was read, by rid: they wait
  var since = [];
  // the day the times were drawn on, and the zone they were drawn by (null: none drawn yet)
  var day = null;
  // harness's zone, in minutes east of UTC (null: not said, so this computer's)
  var offset = null;
  // the changes of its clocks, in order: [from this second on, minutes] (none: `offset` always)
  var changes = [];
  // the conversations' titles, by name (any word may be one: "constructor" too)
  var titles = Object.create(null);
  // the lines shown whole, by seq; the rows as drawn
  var whole = {};
  var made = [];
  // the count as last said; a run on its way takes long ("Loading…" stands for
  // the count); why the lines could not be read, while none ever were
  var counted = "";
  var slowly = false;
  var unread = "";
  // a run in the list may have ended since it was read: the list is to say so
  var ended = false;
  // how the runs ended whose last line was read here, and what started them, by rid
  var ends = {};
  var whose = {};
  // the filter over all lines, while a run is open (which has its own)
  var typed = "";
  // the run asked for and not opened yet, by a press or by the page's address
  var opening = 0;
  // why the runs, the lines or a run could not be read ("": they could)
  // `away`: harness gave no answer while nothing at all had been read yet
  var trouble = { runs: "", lines: "", run: "", away: "" };
  // the run is asked for again by itself
  var tries = false;
  // why the check was not made
  var unchecked = "";
  // a run was not opened, the check was not made, because harness was gone
  var unopenedGone = false;
  var uncheckedGone = false;
  // where harness's calls are: beside this page, until harness's page says
  // otherwise; and why none can be answered any more, in that page's words
  var base = "";
  var shut = "";
  var AWAY = "harness isn't answering.";
  // the first 300 ms are over: a first answer still out is "Loading…"
  var waited = false;

  // between the facts of a line: the dot stays with what follows it when the line wraps
  // The program's errors in words, by the name it has for them (errwords.zig
  // has the same table, for harness log).
  var ERRORS = {
    AccessDenied: "not allowed",
    AddressInUse: "the port is in use",
    AlreadyRunning: "harness runs already",
    AuthRequired: "it asks for a sign-in",
    BadReply: "its answer could not be read",
    BadResponse: "its answer could not be read",
    BadUrl: "its address is not valid",
    BudgetSpent: "the budget is used up",
    CantBeRead: "it can't be read",
    CertificateRejected: "the server's certificate was not accepted",
    ConnectFailed: "no connection could be opened",
    ConnectionClosed: "the connection was closed",
    ConnectionRefused: "connection refused",
    ConnectionResetByPeer: "the connection was closed",
    ConnectionTimedOut: "no answer in time",
    DiskQuota: "the disk is full",
    FileBusy: "the file is in use",
    FileNotFound: "the file is not there",
    FileTooBig: "too large",
    HostUnreachable: "no connection could be opened",
    IMessageNoEdits: "a sent message can't be changed there",
    IMessageNoFiles: "no files can be sent there",
    IMessageNoPins: "nothing can be pinned there",
    InputOutput: "the disk answers with an error",
    KeyRefused: "the key was refused",
    LinkOnTheWay: "a symbolic link on the way",
    MayNotControlMessages: "Messages doesn't let harness send",
    MessageGone: "the message is gone",
    MessagesRefused: "Messages didn't take it",
    NameServerFailure: "the server's address was not found",
    NetworkDown: "no connection could be opened",
    NetworkUnreachable: "no connection could be opened",
    NoChannel: "nothing to send it through",
    NoFiles: "no files can be sent there",
    NoKey: "no key is stored",
    NoSpaceLeft: "the disk is full",
    NoUrl: "no address is set",
    NotPaired: "not paired yet",
    OutOfMemory: "not enough memory",
    OutsideWindow: "past WhatsApp's 24 hours",
    PermissionDenied: "not allowed",
    RateLimited: "asked to wait",
    ReadOnlyFileSystem: "the disk is read-only",
    Refused: "refused",
    Rejected: "the request was refused",
    SearchFailed: "the search failed",
    SearchRateLimited: "the search asked to wait",
    ServerExited: "the server ended",
    ServerNotRunning: "the server isn't running",
    SpeechOnly: "the provider is for speech only",
    Stopped: "stopped",
    StreamTooLong: "too large",
    SystemResources: "not enough memory",
    TelegramOff: "Telegram is off",
    TelegramRefused: "Telegram answers with an error",
    TimeUp: "its time was up",
    TimedOut: "no answer in time",
    Timeout: "no answer in time",
    TlsFailed: "no secure connection could be opened",
    TooBig: "too large",
    TooLarge: "too large",
    UnknownHostName: "the server's address was not found",
    Upstream: "the provider answers with an error",
    WhatsAppNoEdits: "a sent message can't be changed there",
    WhatsAppNoFiles: "no files can be sent there",
    WhatsAppNoPins: "nothing can be pinned there",
    WhatsAppRefused: "WhatsApp answers with an error",
    WorkerExited: "the worker ended",
  };
  // Why a message did not get through, by the error's name in a log of
  // before 0.5.2: the desk's words for it. Names that other work has too (a
  // model's answer, a voice note) mean this of a message alone (UNSENT).
  var WHY = {};
  ["TelegramRefused", "WhatsAppRefused", "OutsideWindow", "MessagesRefused", "MayNotControlMessages", "MessageGone"].forEach(function (name) {
    WHY[name] = "it answers with an error";
  });
  var WHY_UNSENT = { BadReply: WHY.TelegramRefused, BadResponse: WHY.TelegramRefused, TooLarge: WHY.TelegramRefused, RateLimited: "it asked to wait" };
  var UNSENT = /\bnot (delivered|sent|told|edited|posted|pinned)\b/;
  // a field that says why with an error's name alone: a word with a capital
  var NAMED = /^[A-Z][A-Za-z0-9]+$/;
  // An error's name in words; `unsent`: of a message that did not get
  // through. "": it has none.
  function errorWords(name, unsent) {
    return (WHY.hasOwnProperty(name) && WHY[name]) || (unsent && WHY_UNSENT.hasOwnProperty(name) && WHY_UNSENT[name]) || (ERRORS.hasOwnProperty(name) && ERRORS[name]) || "";
  }
  // How a run ended, as errwords.say has it: a sentence as it is, an error's
  // name in words, also in the middle of an older log's failed model call.
  function endWords(s) {
    if (typeof s !== "string") return s;
    if (NAMED.test(s)) return errorWords(s, false) || "it failed (error name: " + s + ")";
    var m = /^(Model call failed[^:]*): ([A-Z][A-Za-z0-9]+)(?: ([^]*))?$/.exec(s);
    if (!m) return s;
    var more = (m[3] || "").trim();
    var w = errorWords(m[2], false);
    return m[1] + (w ? ": " + w : "") + (more ? " (" + more + ")" : "") + (w ? "" : " (error name: " + m[2] + ")");
  }
  var SEP = " ·\u00a0";
  // the same before a paragraph of its own: folded, its line break is a blank
  var BELOW = "\n·\u00a0";
  // inside a fact that is read as one (a date, a count and its word, "Run 9"): it goes on to the next line whole
  var TIE = "\u00a0";
  var months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
  // at most this many runs are read, this many rows drawn, and this many lines kept
  var RUNS = 100;
  var ROWS = 500;
  var KEPT = 2000;

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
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

  // the same as a line of this page, a name in Hebrew or Arabic apart in it
  // (bidi.js); `as`: "code" for what holds a tool's call
  function say(e, s, as, names) {
    return bidi.text(put(e, s), as || "label", names && names.map(plain));
  }

  // the same where there is only text
  function plain(s) {
    return String(s).replace(HIDDEN, function (all, hidden) {
      return hidden ? code(hidden) : all;
    });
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

  // what the page needs of an answer: the runs, some lines, what the check found
  function withRuns(d) {
    return objects(d.runs);
  }
  function withLines(d) {
    return objects(d.lines) && typeof d.last === "number";
  }
  function checked(d) {
    return typeof d.ok === "boolean" && typeof d.lines === "number" && (d.ok || d.broken_at > 0 || (d.missing === true && typeof d.wrote === "number"));
  }

  // harness's answer to `path`, whole and as `fits` needs it; a failure in its
  // own words, or `gone`: it isn't answering. What doesn't fit (a page of
  // something between, another shape) is not "no lines", and no finding of
  // the check: it is said, and nothing of it is shown.
  function get(path, fits) {
    return fetch(base + path).then(function (r) {
      return r.text().then(function (t) {
        var d = null;
        try {
          d = JSON.parse(t);
        } catch (_) {}
        if (r.ok && d && fits(d)) return d;
        // (the link this page asks by ended with an earlier start of harness: the
        // page around it says so, and from where after that)
        if (r.status === 404 && d === null) away();
        var own = !r.ok && d && typeof d.error === "string" ? d.error : "";
        var e = new Error(own || "It didn't work" + (r.ok ? "." : " (" + r.status + ")."));
        e.failed = r.status >= 500;
        throw e;
      }, away);
    }, away);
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

  function cap(s) {
    s = String(s || "");
    return s.charAt(0).toUpperCase() + s.slice(1);
  }

  // what failed and why, as one sentence with its stop; a reason that has a
  // colon of its own is a sentence after it ("harness" keeps its small h)
  function because(what, why) {
    why = String((shut && why === AWAY ? shut : why) || "").trim();
    if (!why) return what + ".";
    var stop = /[.!?…]$/.test(why) ? "" : ".";
    if (why.indexOf(": ") < 0) return what + ": " + why + stop;
    return what + ". " + (why.indexOf("harness") === 0 ? why : cap(why)) + stop;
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

  // harness's zone, as an answer of its says it
  function clocks(d) {
    if (typeof d.utc_offset !== "number") return;
    offset = d.utc_offset;
    changes = Array.isArray(d.utc_changes) ? d.utc_changes : [];
  }

  function dayOf(ms) {
    return Math.floor(local(ms).getTime() / 86400000);
  }

  function clock(ms, seconds) {
    var d = local(ms);
    return two(d.getUTCHours()) + ":" + two(d.getUTCMinutes()) + (seconds ? ":" + two(d.getUTCSeconds()) : "");
  }

  // the log's time (2026-12-21T22:37:50Z) as the desk writes it: "23:37"
  // today, "21 Dec 23:37" on any other day, "19 Nov 2025 18:20" on one of
  // another year more than 180 days away; a line's with its seconds, and one
  // in a line's words with its day always (they are not written again at midnight)
  function when(iso, seconds, dated) {
    var ms = Date.parse(iso);
    if (!iso || isNaN(ms)) return iso || "";
    var now = Date.now();
    var away = Math.abs(dayOf(now) - dayOf(ms));
    if (!away && !dated) return clock(ms, seconds);
    var d = local(ms);
    var year = d.getUTCFullYear();
    return [d.getUTCDate(), months[d.getUTCMonth()]].concat(away > 180 && year !== local(now).getUTCFullYear() ? year : [], clock(ms, seconds)).join(TIE);
  }

  // what started a run, in words: "you", "the schedule “morning”"
  function starter(by) {
    by = String(by);
    var colon = by.indexOf(":");
    if (by === "owner") return "you";
    return colon < 0 ? by : "the " + by.slice(0, colon) + " “" + by.slice(colon + 1).split("/")[0] + "”";
  }

  // a value as the log keeps it: its words, or for a private line its size
  // alone (which the runs' list has as "(private, N bytes)")
  function text(v) {
    if (v == null) return "";
    if (typeof v === "object" && v.bytes != null) return "Private, " + v.bytes + TIE + "bytes";
    var m = /^\(private, (\d+) bytes\)$/.exec(String(v));
    return m ? "Private, " + m[1] + TIE + "bytes" : String(v);
  }

  // How a run that harness's own stopping ended says so in its last line
  // (`harness_stopped_end` in agent.zig): "Stopped." is the owner's stop.
  var HARNESS_STOPPED = "Stopped: harness stopped.";

  // how a run ended is "answered", or the sentence that says why it did not
  // (a stop is none, the owner's or harness's own)
  function endedBadly(end) {
    return !!end && end !== "answered" && end !== "Stopped." && end !== HARNESS_STOPPED;
  }

  // The line harness writes at its next start for a run it was killed in, and
  // how such a run ended (`cut_off_words` in session.zig). (Before 0.5.2 it
  // had one for each folder, without the run's `rid`: that one reads as all
  // others do.)
  var CUT_OFF = "Cut off: harness stopped.";
  function cutOff(l) {
    return l.kind === "files" && l.event === "cut off" && l.rid != null;
  }

  // a run's label: that of a schedule's, a goal's or a trigger's own run by
  // the name the desk has for it ("Schedule: morning"; the log has "task
  // morning"). A message that begins with such a word stays as it is.
  var RUNS_OF = { task: ["schedule:", "Schedule: "], goal: ["goal:", "Goal: "], poll: ["trigger:", "Trigger: "] };
  function named(label, by) {
    var m = /^(task|goal|poll) (.+)$/.exec(label);
    var of = m && RUNS_OF[m[1]];
    return of && by === of[0] + m[2] ? of[1] + m[2] : text(label);
  }
  // A run's title: in quotation marks where harness says it is the words of
  // the owner's own message, as the desk has them.
  function titled(r) {
    var name = named(r.label, r.by);
    return name && r.said === true ? "“" + name + "”" : name;
  }

  // What a kind of line is about, where its events don't say it themselves,
  // and the field that has its number.
  var NOUN = { agent: "Agent", alert: "Alert", app: "App", brief: "Brief", env: "Environment", inbox: "Item", job: "Job", memory: "Memory", task: "Schedule", trigger: "Trigger", workflow: "Workflow" };
  var NUMBER = { alert: "alert", inbox: "item", job: "job" };
  // An event in other words than the log's: after the noun, or with a capital instead of both.
  var SAYS = {
    "alert open": "opened",
    "app desk code not written": "Sign-in code for the desk not written",
    "app desk code written": "Sign-in code for the desk written",
    "app desk entered": "Signed in to the desk",
    "app read": "read data",
    "app refused": "request refused",
    "chat rate limited": "Channel asked to wait",
    "chat reply shape": "Reply's shape",
    "config ending": "Harness stopping",
    "config reload": "Configuration reloaded",
    "config start": "Harness started",
    "config stop": "Harness stopped",
    "files snapshot": "Snapshot",
    "inbox not read": "Inbox not read",
    "inbox not written": "Inbox not written",
    "inbox open": "opened",
    "inbox remind": "Reminder of what waits",
    "inbox void": "cancelled",
    "job input-required": "needs input",
    "memory add": "added",
    "memory correct": "corrected",
    "memory forget": "forgotten",
    "memory known": "known already",
    "memory lesson": "Lesson added",
    "model ": "Model call",
    "send kept": "Not sent yet",
    "send refused": "Not sent",
    "send sent": "Sent",
    "task start": "started",
    "trigger start": "started",
    "workflow end": "ended",
    "workflow start": "started",
    "workflow wait": "waits",
  };
  // The event of these lines is what was tried, and a field says whether it
  // came to that. If not, that is what the row says first, and the filter
  // doesn't find it by the event.
  var CAME = { delivered: true, placed: true, shown: true, is_error: false };
  var FAILED = {
    "alert announced": "not announced",
    "alert escalated": "not delivered",
    "alert rang": "not placed",
    "chat away summary": "Away summary not delivered",
    "chat diary": "Diary not delivered",
    "chat held before, sent": "Still not sent",
    "workflow told": "Workflow message not delivered",
    "workflow told done": "Workflow message not delivered",
  };
  function failed(l) {
    var says = FAILED[l.kind + " " + l.event];
    var no =
      says &&
      Object.keys(CAME).some(function (k) {
        return l[k] === !CAME[k];
      });
    return no ? says : "";
  }

  // what a line is about: the first of these it has
  var ABOUT = ["title", "name", "text", "skill", "command", "key", "signal", "preset", "server", "instance"];
  // the log's own fields, and those the row's second line says
  var ASIDE = { seq: 1, time: 1, kind: 1, event: 1, prev: 1, rid: 1, parent: 1, run: 1, by: 1, started_by: 1, sha256: 1 };
  // where an answer came from, and an undo; another line's "via" stays as the log has it
  var VIA = { bar: "from the desk", desk: "from the desk", telegram: "from Telegram", terminal: "from the terminal", whatsapp: "from WhatsApp", imessage: "from iMessage", phone: "on a call", acp: "from a client", harness: "by harness", fallback: "by harness, as nobody answered" };
  // what didn't get through, where its log line says more than that it was a
  // message (`Outgoing.What` in core.zig)
  var OUTGOING = { list: "a list with buttons", echo: "what you typed on the desk", edit: "a change to a message", clear: "a change to a message", remove: "a change to a message", item: "an item", point: "an item", card: "the topic's card", again: "a post sent again", file: "a file", pin: "a pin" };
  // fields that are sentences
  var SENTENCE = { title: 1, text: 1, why: 1, detail: 1, note: 1 };

  // the run a line is about: its own, the one whose changes it put back, or
  // the one whose command, left by a killed harness, /stop ended or couldn't
  function about(l) {
    return l.rid != null ? l.rid : /^(undo|command ended|command not ended)$/.test(l.event) && typeof l.run === "number" ? l.run : null;
  }

  // Files that an undo or a restore left as they are though nobody changed
  // them: writing over them would lose what stands there.
  function uncopied(n) {
    return n + " left as " + (n === 1 ? "it is: no copy of it is kept" : "they are: no copy of them is kept");
  }

  // What an undo's line says: how many files were put back and where, and what
  // was not. (`harness log session` says it in the same words: `undoSaid` in
  // session.zig. A line has no number that is 0; an older one has only
  // `undone` and `left`.)
  function undid(l) {
    var folders = text(l.folders)
      .split(", ")
      .map(function (f) {
        return f === "/" ? "the workspace" : f;
      })
      .join(", ");
    return [
      l.undone > 0 ? "Undone: " + l.undone + (l.undone === 1 ? " file" : " files") + " in " + folders : folders ? "Undo: nothing put back in " + folders : "Undo: no changes to put back",
      l.left > 0 ? l.left + " changed since, left as " + (l.left === 1 ? "it is" : "they are") : "",
      l.kept > 0 ? uncopied(l.kept) : "",
      l.links > 0 ? l.links + (l.links === 1 ? " is a link now, not undone" : " are links now, not undone") : "",
      // (`unremoved`: those of `failed` that were to be removed)
      l.failed - (l.unremoved || 0) > 0 ? l.failed - (l.unremoved || 0) + " could not be put back" : "",
      l.unremoved > 0 ? l.unremoved + " could not be removed" : "",
      l.already > 0 ? l.already + " undone already" : "",
      l.theirs > 0 ? l.theirs + " of a run undone before, left as " + (l.theirs === 1 ? "it is" : "they are") : "",
      text(l.why),
    ]
      .filter(Boolean)
      .join("; ");
  }

  // What the line of a run that was cut off says of its files, and so the one
  // of a folder that only a later start could look at: the command that puts
  // them back first, as `harness log session` has it, then each folder beside
  // the snapshot of before the run.
  function looked(l, first) {
    var folders = Array.isArray(l.folders) ? l.folders : [];
    var way = typeof l.way === "string" && l.way ? l.way + "." : "";
    var stands = folders.map(function (f, i) {
      var is = { differ: "differs from", same: "is as in" }[(l.files || [])[i]] || "may differ from";
      return (f === "/" ? "the workspace" : text(f)) + " " + is + " snapshot" + TIE + text((l.before || [])[i]);
    });
    return { head: [first ? CUT_OFF : folders.length > 1 ? "Folders looked at." : "Folder looked at.", way].filter(Boolean).join(" "), stands: stands };
  }

  // The runs of a killed harness that had a command going in the folder a
  // restore wrote.
  function commanded(runs) {
    var last = runs[runs.length - 1];
    if (runs.length === 1) return "run " + last + " had a command going there";
    return "runs " + runs.slice(0, -1).join(", ") + " and " + last + " had commands going there";
  }

  // Where a run's outside text came from: a case and a job's report in the
  // words of harness's question (`line` in outside.zig), all else by the
  // log's name for it. null: the line names neither. A case's name comes back
  // in `names`.
  function sources(l, names) {
    var own = false;
    var said = [].concat(l.outside).map(function (s) {
      var m = /^(case|job) (.+)$/.exec(typeof s === "string" ? s : "");
      if (!m || (m[1] === "job" && !/^\d+$/.test(m[2]))) return words(s);
      own = true;
      if (m[1] === "job") return "the report of job" + TIE + m[2];
      names.push(m[2]);
      return "the case “" + m[2] + "”";
    });
    return own ? said.join(", ") + (l.outside_more > 0 ? ", and " + l.outside_more + " more" : "") : null;
  }

  function spaced(k) {
    return k.replace(/_/g, " ").trim();
  }

  // a field's value in words
  function words(v) {
    if (typeof v === "boolean") return v ? "yes" : "no";
    if (Array.isArray(v)) return v.map(words).filter(Boolean).join(", ");
    if (v && typeof v === "object" && v.bytes == null)
      return Object.keys(v)
        .map(function (k) {
          return spaced(k) + ": " + words(v[k]);
        })
        .join(", ");
    return typeof v === "string" && /^\d{4}-\d\d-\d\dT\d\d:\d\d(:\d\d)?(\.\d+)?Z$/.test(v) ? when(v, false, true) : text(v);
  }

  // A line of an event: what happened and to what ("Schedule done: check",
  // "Item 3 answered: Call Anna"), then all else the log has of it, by the
  // log's names. Each part goes to `add`; the names in them come back, with
  // the texts that are somebody's own words.
  function told(l, add) {
    var event = String((l.kind === "job" && l.event == null ? l.state : l.event) || "");
    var id = l.kind + " " + event;
    var left = {};
    // an error that has no words, by its name in the program
    var unnamed = "";
    Object.keys(l).forEach(function (k) {
      // (a message's number is the messenger's, of no use to a reader)
      if (!ASIDE[k] && l[k] != null && l[k] !== "" && !(k === "message" && typeof l[k] === "number")) left[k] = l[k];
    });
    function value(k) {
      var v = left[k];
      // (some lines have a time as its seconds)
      if (typeof v === "number" && v > 1e9 && /(^|_)(at|until)$/.test(k)) v = new Date(v * 1000).toISOString();
      // (and some why in a word of the program's, "first_home")
      if (k === "why" && /^[a-z]+(_[a-z]+)+$/.test(v)) v = spaced(v);
      // (or an error by the name the program has for it: in words; of one
      // that has none what is known, and its name behind all else)
      var unsent = l.delivered === false || UNSENT.test(event);
      if ((k === "why" || k === "err" || k === "write_error") && NAMED.test(v)) {
        if (!errorWords(v, unsent)) unnamed = v;
        v = errorWords(v, unsent) || (unsent ? "it was not sent" : "it failed");
      }
      // (or behind a file's name: "b.pdf was not delivered (TooLarge)")
      if (k === "why" && typeof v === "string")
        v = v.replace(/ was not delivered \(([A-Z][A-Za-z0-9]+)\)$/, function (whole, name) {
          return " was not delivered (" + (errorWords(name, true) || "it was not sent; error name: " + name) + ")";
        });
      return v == null ? "" : words(v);
    }
    function take(k) {
      var said = value(k);
      delete left[k];
      return said;
    }
    // only what is so, of a line that lists what is not as well
    function drop(k) {
      if (!left[k]) delete left[k];
    }
    if (l.kind === "job" && l.event == null) delete left.state;
    // (why a goal's run failed stands before whether its message was sent)
    if (id === "task goal run failed" && left.sent != null) {
      delete left.sent;
      left.sent = l.sent;
    }
    if (left.agent === "main") delete left.agent;
    drop("is_error");
    var number = NUMBER[l.kind] ? take(NUMBER[l.kind]) : "";
    var noun = NOUN[l.kind] || "";
    var not = failed(l);
    if (not) for (var had in CAME) delete left[had];
    var says = not || SAYS[id] || event;
    // (an event that has the noun in it, or is a goal's, says it all)
    var whole = !noun || /^[A-Z]/.test(says) || new RegExp("\\b" + noun + "s?\\b", "i").test(says) || (l.kind === "task" && /^goal /.test(says));
    var head = whole ? cap(says || l.kind) + (number ? SEP + noun.toLowerCase() + TIE + number : "") : [noun, number, says].filter(Boolean).join(" ");
    head = head.replace(/^(iMessage|MCP|WhatsApp)\b/i, function (w) {
      return { imessage: "iMessage", mcp: "MCP", whatsapp: "WhatsApp" }[w.toLowerCase()];
    });
    var of = "";
    var own = "";
    var sentence = false;
    var rest = [];
    var names = [];
    function place(name) {
      var title = text(titles[name] || name);
      names.push(title);
      return title;
    }
    if (id === "chat command") of = [take("command"), take("args")].filter(Boolean).join(" ");
    else if (id === "config change undone") of = [take("what"), take("name")].filter(Boolean).join(" ");
    else if (id === "chat not delivered") of = OUTGOING[take("what")] || "";
    else if (id === "files snapshot") of = take("folder").replace(/^\/$/, "the workspace");
    else if (id === "config quiet" && left.on != null) {
      head = left.on ? "Quiet hours on" : "Quiet hours off";
      delete left.on;
      of = take("hours");
    } else if (id === "chat reply shape") {
      of = left.words === 1 ? "1 word" : (left.words || 0) + " words";
      delete left.words;
      Object.keys(left).forEach(function (k) {
        if (left[k] === true) rest.push(spaced(k));
        if (typeof left[k] === "boolean") delete left[k];
      });
    } else if (id === "chat stop") {
      // (the commands a killed harness left going, which this stop ended or
      // could not: each has its own line after it)
      [
        ["earlier_ended", " ended"],
        ["earlier_left", " not ended"],
      ].forEach(function (was) {
        var n = left[was[0]];
        delete left[was[0]];
        if (n > 0) rest.push(n + TIE + (n === 1 ? "command" : "commands") + " from before harness stopped" + was[1]);
      });
      Object.keys(left).forEach(drop);
      if (!Object.keys(left).length && !rest.length) of = "nothing was running";
    } else if (id === "files undo") {
      head = undid(left);
      left = {};
    } else if (cutOff(l) || id === "files folder looked at") {
      var is = looked(left, cutOff(l));
      head = is.head;
      rest = is.stands;
      sentence = true;
      left = { conversation: left.conversation };
    } else if (/^files restore( begun)?$/.test(id)) {
      ["left", "kept"].forEach(drop);
      if (Array.isArray(left.going) && !left.going.length) delete left.going;
    } else if (id === "chat rate limited") of = left.wait_s == null ? "" : take("wait_s") + TIE + "s";
    else if (/^(chat|config) (context|conversation) /.test(id) && typeof left.name === "string") of = place(take("name"));
    else if (l.kind === "model") {
      of = take(left.model != null ? "model" : "provider");
      if (left.provider != null) rest.push(take("provider"));
      if (left.result === "ok") delete left.result;
      else if (left.result != null) {
        var failure = take("result");
        var known = NAMED.test(failure) ? errorWords(failure, false) : failure;
        if (!known) unnamed = failure;
        rest.push("failed" + (known ? ": " + known : ""));
      }
      if (left.detail != null) rest.push(take("detail"));
      if (left.input_tokens != null || left.output_tokens != null) rest.push("tokens: " + (left.input_tokens || 0) + " in, " + (left.output_tokens || 0) + " out");
      delete left.input_tokens;
      delete left.output_tokens;
      drop("cache_read");
      drop("cache_write");
    } else if (l.kind === "send") {
      // (its channel asked to wait: it goes out there after that, or what its
      // first messages don't have; one that then fails has a line of its own)
      if (left.later === true) {
        head = left.parts > 0 ? "Sent in part, the rest later" : "Sent later";
        rest.push("its channel asked to wait");
      }
      // (a long one goes in several messages: the first arrived, the rest not)
      else if (left.rest > 0) head = "Sent in part";
      // (its words went out before a file of it didn't: harness counts those
      // that arrived; an older line has no count)
      else if (event === "failed" && left.parts > 0) {
        var of_it = left.files_total;
        if (!(of_it > 0)) head = "Sent, but not whole";
        else if (left.files_sent > 0) head = "Sent with " + left.files_sent + " of " + of_it + " files";
        else head = of_it > 1 ? "Sent without its files" : "Sent without its file";
      }
      // (what stood in front of it, "[check]")
      if (left.tag != null) head += ": " + take("tag");
      of = take("text");
      // (harness's own lines behind it, or their size)
      own = take("after");
      if (!of) {
        of = own;
        own = "";
      }
      sentence = true;
      // (how a message was cut and handed over says nothing of it)
      left = { why: left.why, files: left.files, to: left.to === "main" ? null : left.to, item: left.item };
    } else {
      if (l.kind === "inbox") {
        // (its key where the answer's own words are not in the log)
        if (left.answer == null) left.answer = left.key;
        delete left.key;
        if (left.answer != null) delete left.bytes;
      }
      ABOUT.some(function (k) {
        if (left[k] == null) return false;
        sentence = !!SENTENCE[k];
        // (an older log's title of a write ends with the colon before its text)
        of = k === "title" ? take(k).replace(/:\s*$/, "") : take(k);
        return true;
      });
      if (id === "app read" && left.read === of) delete left.read;
    }
    var from = left.outside == null ? null : sources(left, names);
    if (from) delete left.outside_more;
    add(head + (of ? (l.kind === "send" && l.tag ? " " : ": ") + of : ""), sentence);
    if (own) add("added by harness: " + own, true, BELOW);
    rest.forEach(function (s) {
      add(s, false);
    });
    Object.keys(left).forEach(function (k) {
      if (left[k] == null) return;
      if (k === "conversation") {
        if (left[k] !== "main") add("in " + place(left[k]), false);
      } else if (id === "files restore" && (k === "left" || k === "kept")) add(uncopied(left[k]), false);
      else if (/^files restore( begun)?$/.test(id) && k === "going" && Array.isArray(left[k])) add(commanded(left[k]), false);
      else if (k === "outside" && from) add("outside: " + from, false);
      else if (k === "via" && VIA[left[k]]) add(VIA[left[k]], false);
      else if (l.kind === "inbox" && k === "rest") add("only the first part was delivered", false);
      else add((k === "is_error" ? "error" : k === "err" ? "why" : spaced(k)) + ": " + value(k), !!SENTENCE[k]);
    });
    if (unnamed) add("error name: " + unnamed, false);
    // (their last full stop may have gone with what came after it)
    [of, own].forEach(function (s) {
      names = names.concat(s.split("\n"), s.replace(/\.\s*$/, "").split("\n"));
    });
    return names;
  }

  // What a log line's row says: its first line (what happened) and its
  // second (when, its kind, its run, who started it). The filter looks at
  // these words, as the log has them and as they are read, so whatever can
  // be read in a row finds it.
  function drawn(l) {
    var what = [];
    var sentence = false;
    // (a sentence before more of the line loses its full stop, for " · " ends
    // it; an ellipsis, "?" and "!" stay, and so does all that a command, a path
    // or an output ends with)
    function add(s, words, sep) {
      if (sentence) what.push(what.pop().replace(/([^.\s])\.\s*$/, "$1"));
      what.push((what.length ? sep || SEP : "") + s);
      sentence = words;
    }
    var of;
    if (l.event || /^(brief|job|model|recovered)$/.test(l.kind)) of = told(l, add);
    else {
      ["tool", "call", "decision", "why", "name", "arg", "output", "text"].forEach(function (k) {
        if (l[k] == null || l[k] === "") return;
        // (what a tool of harness's own ends with may be an error's name)
        var said = k === "output" && l.is_error && NAMED.test(l[k]) ? errorWords(l[k], false) || text(l[k]) : text(l[k]);
        add(k === "tool" || k === "text" ? said : k + ": " + said, k === "why" || k === "text");
      });
      // a run's last line: its answer, or why it ended without one
      if (l.ended_by) add("ended: " + (l.ended_by === HARNESS_STOPPED ? "harness stopped." : text(endWords(l.ended_by))), true);
      else if (l.answer != null) add("answered" + (l.answer === "" ? "" : ": " + text(l.answer)), true);
      if (l.cut) add("cut at the model's output limit", false);
      if (l.steps != null) add(l.steps + TIE + (l.steps === 1 ? "step" : "steps"), false);
    }
    var rid = about(l);
    var label = rid === l.run ? "" : named(l.run, l.by || whose[l.rid]);
    // (a schedule's own run that was started by hand names both)
    var by = l.started_by || l.by;
    var meta = [when(l.time, true), l.kind === "task" ? NOUN.task : cap(l.kind), rid ? "Run" + TIE + rid : "", label, by ? (l.rid ? "started by " : "by ") + starter(by) : ""].filter(Boolean);
    var d = { l: l, what: what.join("") || cap(l.kind), of: of, meta: meta.join(SEP), names: [label] };
    var hay = [d.what, d.meta, l.kind, (!failed(l) && l.event) || "", l.state || "", text(l.run)].join(" ");
    var read = plain(hay);
    d.hay = (read === hay ? hay : hay + " " + read).toLowerCase();
    return d;
  }

  // The filter's words. "run 9", two words in a row, is that run alone
  // (not run 19 or 90), "line 9" the log's line of that number and what
  // names a line 9 itself; every other word must be in the row.
  function query() {
    var typed = filter.value.toLowerCase().split(/\s+/).filter(Boolean);
    var q = { rids: [], nos: [], words: [], any: typed.length > 0 };
    for (var i = 0; i < typed.length; i++) {
      var no = /^\d+$/.test(typed[i + 1] || "") ? { run: q.rids, line: q.nos }[typed[i]] : null;
      if (no) {
        no.push(Number(typed[i + 1]));
        i += 1;
      } else q.words.push(typed[i]);
    }
    return q;
  }

  function matches(d, q) {
    for (var i = 0; i < q.rids.length; i++) if (about(d.l) !== q.rids[i]) return false;
    for (i = 0; i < q.nos.length; i++) if (d.l.seq !== q.nos[i] && !new RegExp("\\bline " + q.nos[i] + "\\b").test(d.hay)) return false;
    return q.words.every(function (w) {
      return d.hay.indexOf(w) !== -1;
    });
  }

  // Folded by its own "Show less": the link `b` stays under the pointer as far
  // as a scroll can do it (it was at `top`), with `head`, what it folds from
  // its start on, in view. As on the desk (and in view itself, before all).
  function folded(b, top, head) {
    if (!win) return;
    var y = win.scrollY;
    if (!b.hidden) win.scrollBy(0, b.getBoundingClientRect().top - top);
    head.scrollIntoView({ block: "nearest" });
    if (!b.hidden) b.scrollIntoView({ block: "nearest" });
    if (win.scrollY !== y) hold(true);
  }

  // "Show all" under a row's long text, and "Show less" once it is whole
  function more(m) {
    if (m.more) return;
    var b = el("button", "link more");
    var seq = m.d.l.seq;
    b.type = "button";
    function show(all) {
      m.what.classList.toggle("clamp", !all);
      m.what.classList.toggle("whole", all);
      b.textContent = all ? "Show less" : "Show all";
      b.setAttribute("aria-expanded", String(all));
    }
    show(!!whole[seq]);
    b.addEventListener("click", function (e) {
      if (stray(e)) return;
      var top = win ? b.getBoundingClientRect().top : 0;
      whole[seq] = !whole[seq];
      show(whole[seq]);
      if (whole[seq]) return;
      // (folded again in a window now wide enough for all of it: no link is left that does nothing)
      fit();
      folded(b, top, m.li.firstElementChild);
    });
    // under the text, above the row's second line
    m.li.append(b, m.meta);
    m.more = b;
  }

  // A row's text is never cut without a sign: it wraps, and past 4 rows it
  // folds behind "Show all". (Measured, so it holds at any width.)
  function fit() {
    var cut = made.filter(function (m) {
      if (whole[m.d.l.seq]) more(m);
      else m.what.classList.add("clamp");
      return !whole[m.d.l.seq];
    });
    cut.forEach(function (m) {
      m.over = typeof m.what.scrollHeight === "number" ? m.what.scrollHeight > m.what.clientHeight + 1 : m.d.what.length > 600;
    });
    cut.forEach(function (m) {
      // (a link that has the focus stays: the focus is never dropped)
      if (!m.over && m.more && document.activeElement === m.more) return;
      if (m.over) more(m);
      else m.what.classList.remove("clamp");
      if (m.more) m.more.hidden = !m.over;
    });
  }

  // The lines of what is open (a run, or all), newest first, and their count.
  function draw() {
    var q = query();
    var all = run ? run.lines : live;
    var hit = [];
    function look(l) {
      var d = drawn(l);
      if (matches(d, q)) hit.push(d);
    }
    // the line the check named, asked for by its number and older than those
    // read here: it came with the check
    var named = !run && found && found.d.line;
    if (named && q.nos.indexOf(named.seq) >= 0 && all.every(function (l) { return l.seq !== named.seq; })) look(named);
    named = hit.length > 0;
    all.forEach(look);
    lines.textContent = "";
    made = hit
      .slice(-ROWS)
      .reverse()
      .map(function (d) {
        var l = d.l;
        var m = { d: d, li: el("li", l.decision === "deny" || l.is_error || endedBadly(l.ended_by) || cutOff(l) ? "bad" : null), what: say(el("div", "what"), d.what, l.arg == null && l.output == null ? "" : "code", d.of), meta: say(el("div", "meta"), d.meta, "label", d.names), more: null };
        m.li.append(m.what, m.meta);
        lines.append(m.li);
        return m;
      });
    fit();
    // the count: of what was read, said as that when the log holds more
    var n = hit.length;
    var total = all.length;
    var part = !run && older;
    if (!q.any) {
      if (total === 0) counted = "No lines yet.";
      else if (total > ROWS) counted = "The newest " + ROWS + (part ? "" : " of " + total) + " lines";
      else counted = (part ? "The newest " : "") + total + (total === 1 ? " line" : " lines");
    } else if (n === 0) counted = part ? "No match in the newest " + total + (total === 1 ? " line." : " lines.") : "No line matches.";
    else if (named) counted = n === 1 ? "1 line" : n + " lines";
    else counted = n + " of " + (part ? "the newest " : "") + total + (total === 1 ? " line" : " lines") + (n > ROWS ? SEP + "the newest " + ROWS + " shown" : "");
    status();
  }

  // The line over the lines: their count. While none were ever read there is
  // nothing to count, whatever is typed: why they could not be read, or that
  // they are on their way (after the desk's 300 ms; with harness gone the
  // runs' line has said it for the page). The filter applies as they come.
  function status() {
    var none = !run && !loaded;
    var why = none && !slowly ? unread : "";
    var line = why || (slowly || (none && waited && !trouble.away) ? "Loading…" : none ? "" : counted);
    state.className = why ? "state bad" : "state";
    if (state.textContent !== plain(line)) say(state, line);
  }

  // The times are written anew when the day changes ("23:58" is "21 Dec
  // 23:58" from then on), by harness's zone, or when that zone does. The rows
  // stay the same ones; the one being read stays where it is in the window.
  function redate() {
    var now = JSON.stringify([dayOf(Date.now()), offset, changes]);
    if (day === null) day = now;
    if (day === now) return;
    day = now;
    held(function () {
      made.forEach(function (m) {
        m.d = drawn(m.d.l);
        say(m.meta, m.d.meta, "label", m.d.names);
      });
      runList.forEach(function (r) {
        var b = button(r.rid);
        if (b) b.querySelector(".meta").replaceWith(facts(r));
      });
      sayFound();
    });
  }

  // What the last check of the log found (null: none, or one is on its
  // way), with when, so it is never read as the log's state now.
  var found = null;
  function sayFound() {
    if (!found) return;
    var d = found.d;
    var at = "Checked at " + when(found.at, false) + ": ";
    verified.className = d.ok ? "" : "bad";
    // (the lines left have whole chains: what is gone was cut off their end)
    if (d.missing) verified.textContent = at + (d.lines === 0 ? "all " + d.wrote + " lines harness wrote are missing." : "lines are missing from the end of the log." + (d.lines < d.wrote ? " It has " + d.lines + (d.lines === 1 ? " line" : " lines") + ", harness wrote " + d.wrote + "." : ""));
    // (by its own number: in the place of a line that was removed stands the next one)
    else if (!d.ok) {
      var named = "line " + (d.line ? d.line.seq : d.broken_at) + (d.line && !isNaN(Date.parse(d.line.time)) ? " (" + when(d.line.time, true) + ")" : "");
      verified.textContent = at + (d.after ? "the log can't be read after " + named + "." : named + ", or one before it, was changed, removed or reordered.");
    }
    else verified.textContent = at + (d.lines === 0 ? "the log has no lines yet." : d.lines === 1 ? "its 1 line is as harness wrote it." : "all " + d.lines + " lines are as harness wrote them.");
  }

  // The lines are in view under the bar with their count, the runs from the
  // window's top on.
  function under(list) {
    return list === lines ? fresh.parentNode.getBoundingClientRect().bottom : 0;
  }
  // the first row in view, a run or a line
  function first() {
    function of(list) {
      var top = under(list);
      for (var i = 0; i < list.children.length; i++) if (list.children[i].getBoundingClientRect().bottom > top) return list.children[i];
      return null;
    }
    return of(runs) || of(lines);
  }
  // the focus in `list`, where it is in view: one left behind out of view is not where the reader is
  function focused(list) {
    var on = document.activeElement;
    if (!on || on === list || !list.contains(on)) return null;
    var box = on.getBoundingClientRect();
    return box.bottom > under(list) && box.top < win.innerHeight ? on : null;
  }
  // The page moves itself, for something in it to stay where it is in the
  // window. (`stoodAt`: a scroll that is not the page's own is the reader's.)
  function shift(by) {
    var y = win.scrollY;
    win.scrollBy(0, by);
    stoodAt += win.scrollY - y;
  }
  // `e`, a line's row or its "Show all", to be asked for later: once the lines
  // are drawn anew it is the same of that line's new row (null: the line is not
  // shown any more). What is no part of a line stays itself.
  function lasting(e) {
    var old = made.filter(function (m) {
      return e && m.li.contains(e);
    })[0];
    return function () {
      if (!old || lines.contains(e)) return e;
      var m = made.filter(function (m) {
        return m.d.l.seq === old.d.l.seq;
      })[0];
      return (m && (e === old.li ? m.li : m.more)) || null;
    };
  }
  // The row the reader is at (under the pointer, with the focus in view, else
  // the first in view) stays where it is in the window, whatever `change` does
  // to the others, and the focus in the row it is in.
  function held(change) {
    var at = win && (runs.querySelector("li:hover") || lines.querySelector("li:hover") || focused(runs) || focused(lines) || (win.scrollY > 0 ? first() : null));
    var was = at ? at.getBoundingClientRect().top : 0;
    var on = document.activeElement;
    var stood = places();
    var its = [at, on].map(lasting);
    change();
    at = its[0]();
    if (at) shift(at.getBoundingClientRect().top - was);
    if (its[1]() !== on && its[1]()) its[1]().focus({ preventScroll: true });
    moved(stood);
  }
  // Where the runs and the page's buttons stand in the window, and the hold
  // where one of them stands elsewhere by now.
  function places() {
    if (!win) return [];
    return [verify, back].concat(Array.prototype.slice.call(runs.querySelectorAll("button")), Array.prototype.slice.call(lines.querySelectorAll(".more"))).map(function (b) {
      return b.getBoundingClientRect().top;
    });
  }
  function moved(stood) {
    if (places().some(function (top, i) {
      return Math.abs(top - stood[i]) > 1;
    })) hold(true);
  }

  // a run that takes long to read is said (after the desk's 300 ms)
  function busy(on) {
    lines.classList.toggle("busy", on);
    lines.setAttribute("aria-busy", on ? "true" : "false");
    slowly = on;
    status();
  }

  // What could not be read. Before the first read of the runs or the lines:
  // in their own line. Later: over the page's foot, so nothing moves.
  function tell() {
    var again = shut ? "" : " Trying again…";
    // (a list once read is read again when the reader asks for it)
    var runsLine = trouble.runs ? because("The runs didn't load", trouble.runs) + (runsRead ? "" : again) : "";
    var linesLine = trouble.lines ? because("The lines didn't load", trouble.lines) + again : "";
    // no answer at all, and nothing read: one sentence for the page, as Files has it
    if (trouble.away) {
      runsLine = because("The log didn't load", trouble.away) + again;
      linesLine = "";
    }
    var out = [];
    if (runsRead && runsLine) out.push(runsLine);
    else if (runsLine) {
      say(runsState, runsLine);
      runsState.className = "state bad";
    } else if (runsState.className === "state bad") {
      // (it is still being asked for)
      runsState.textContent = waited ? "Loading…" : "";
      runsState.className = "state";
    }
    // (a run can be open before the lines were read: the line over its lines is its own)
    unread = loaded || run ? "" : linesLine;
    if (linesLine && !unread) out.push(linesLine);
    status();
    if (out.length === 2 && trouble.runs === trouble.lines) out = [because("The log didn't load", trouble.runs) + again];
    if (trouble.run) out.push(because("Not opened", trouble.run) + (tries ? again : ""));
    var line = out.join(" ");
    if (lost.textContent !== plain(line)) say(lost, line);
    lost.hidden = !line;
    document.body.classList.toggle("lost", !!line);
  }

  // harness answers: what only said that it did not is no longer so
  function answers() {
    if (trouble.away) trouble.runs = trouble.lines = trouble.away = "";
  }

  // the runs that started since the list was read are offered, never put in it under the hand
  // (one older than the newest in it is not in it only because it holds no more: it is not new)
  function offer(got) {
    (got || []).forEach(function (l) {
      if (runsRead && l.rid != null && l.seq === l.rid && since.indexOf(l.rid) < 0) since.push(l.rid);
    });
    since = since.filter(function (rid) {
      return !(runList[0] && rid <= runList[0].rid);
    });
    runsFresh.textContent = since.length === 1 ? "1 new run" : since.length + " new runs";
    runsFresh.hidden = since.length === 0;
  }

  // how many lines wait, of those the filter lets through: the button's room
  // is always there, so it moves nothing
  function news() {
    var wait = run ? run.late : late;
    var q = query();
    var hit = q.any
      ? wait.filter(function (l) {
          return matches(drawn(l), q);
        })
      : wait;
    var n = hit.length || wait.length;
    if (n === 0 && !fresh.hidden && document.activeElement === fresh) lines.focus({ preventScroll: true });
    fresh.textContent = (n === 1 ? "1 new line" : n + " new lines") + (hit.length || n === 0 ? "" : n === 1 ? ", no match" : ", none match");
    fresh.hidden = n === 0;
  }

  // the lines that waited are the view's now (the reader asked, or looks at another view)
  function take() {
    if (late.length) {
      if (live.length + late.length > KEPT) older = true;
      live = live.concat(late).slice(-KEPT);
      late = [];
    }
    if (run && run.late.length) {
      run.lines = run.lines.concat(run.late);
      run.late = [];
    }
    news();
  }

  // is this line of the open run: its own, or a helper's it delegated, or one
  // of what became of it later: an undo, a command it left (those are what
  // harness gives as the run's: `raw` in session.zig)
  function ofRun(l) {
    if (l.seq <= run.last) return false;
    if (l.seq === l.rid && l.parent != null && run.members[l.parent]) run.members[l.rid] = true;
    return !!run.members[about(l)];
  }

  function button(rid) {
    var found = null;
    Array.prototype.forEach.call(runs.querySelectorAll("button"), function (b) {
      if (b.getAttribute("data-run") === String(rid)) found = b;
    });
    return found;
  }

  // A press that was on its way opens nothing: the second one of a double
  // click, and any in the first half second of a list with other rows than
  // before, or that moved, as with a row of answers on the desk.
  var HOLD = 500;
  var drawnAt = -HOLD;
  var rowsWere = "";
  function early(e) {
    return e.detail > 1 || Date.now() - drawnAt < HOLD;
  }
  // The other buttons wait only where the page itself was moved.
  var movedAt = -HOLD;
  function stray(e) {
    return e.detail > 1 || Date.now() - movedAt < HOLD;
  }
  // The half second counts from the first frame that shows the rows, and has
  // no end until then (Infinity): in a hidden window, or before a frame that
  // comes late, it would run out with nothing of them seen. `page`: the page
  // itself was moved, the other buttons with it.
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
  // run, or the second one of a double click that began on one. Any other, in
  // the filter's field or on the page's text, is the reader's own.)
  var began = false;
  document.addEventListener("mousedown", function (e) {
    var on = runs.contains(e.target);
    if (e.detail < 2) began = on;
    if ((on || began) && Date.now() - drawnAt < HOLD) e.preventDefault();
  });
  // The focus, set by the page: where its ring doesn't show (after a press of
  // the mouse) nothing is scrolled under the hand for it; where it does, it is
  // brought into view, and the rows wait as they do for any other move.
  function go(e) {
    e.focus({ preventScroll: true });
    if (!win || !e.matches(":focus-visible")) return;
    var y = win.scrollY;
    e.scrollIntoView({ block: "nearest" });
    if (win.scrollY !== y) hold(true);
  }
  // Enter held down is one press
  document.addEventListener("keydown", function (e) {
    if (e.key === "Enter" && e.repeat) e.preventDefault();
  });

  // The runs' list is one stop for the Tab key (the arrow keys move in it):
  // the open run's row, else the one last used, else the first.
  function stop(b) {
    Array.prototype.forEach.call(runs.querySelectorAll("button"), function (x) {
      x.tabIndex = x === b ? 0 : -1;
    });
  }

  // the run in the list, as read
  function listed(rid) {
    return runList.filter(function (r) {
      return r.rid === rid;
    })[0];
  }

  // the open run is marked in the list; the bar over its lines says it is still going
  function mark() {
    var all = runs.querySelectorAll("button");
    var open = null;
    Array.prototype.forEach.call(all, function (b) {
      var is = !!run && b.getAttribute("data-run") === String(run.rid);
      b.setAttribute("aria-current", is ? "true" : "false");
      if (is) open = b;
    });
    var at = document.activeElement && runs.contains(document.activeElement) ? document.activeElement : null;
    if (all.length) stop(open || at || all[0]);
    var r = run && listed(run.rid);
    going.hidden = !r || !r.running || !!r.end;
  }

  // a run's facts, its row's second line
  function facts(r) {
    var said = ["Run" + TIE + r.rid, when(r.time, false), r.by ? "started by " + starter(r.by) : "", r.conversation && r.conversation !== "main" ? "in " + (titles[r.conversation] || r.conversation) : "", r.steps != null ? r.steps + TIE + (r.steps === 1 ? "step" : "steps") : ""];
    var m = el("span", "meta");
    say(m, said.filter(Boolean).join(SEP), "label", [titles[r.conversation] || r.conversation || ""]);
    // how it ended: "Answered", or the sentence that says why it did not;
    // a run still going says so
    if (r.running && !r.end) m.append(document.createTextNode(SEP), el("span", null, "Running"));
    if (r.end) m.append(document.createTextNode(SEP), say(el("span", endedBadly(r.end) ? "bad" : null), r.end === "answered" ? "Answered" : text(endWords(r.end))));
    return m;
  }

  // A run's own last line says how it ended (a last line has the run's steps),
  // and of one that harness was killed in the line it has from the next start:
  // the list as read may not say it yet, and never does of a run that is older
  // by then than the newest it holds.
  // Its first line has what started it, the lines after it only its label.
  // An older log's waiting workflow and call of a worker have a second
  // `kind`, and that is the one read here: what it waits on, which call.
  function mended(l) {
    var as = l.event === "wait" && l.instance != null && l.kind !== "workflow" ? ["waits_on", "workflow"] : l.tool === "worker" && l.decision != null && l.kind !== "gate" ? ["call", "gate"] : null;
    if (!as) return;
    l[as[0]] = l.kind;
    l.kind = as[1];
  }
  function learn(got) {
    got.forEach(function (l) {
      mended(l);
      if (l.rid != null && l.seq === l.rid) whose[l.rid] = l.by;
      if (l.kind === "turn" && l.rid != null && l.steps != null) ends[l.rid] = { end: l.ended_by || "answered", steps: l.steps, running: false };
      else if (cutOff(l) && l.rid != null && !ends[l.rid]) ends[l.rid] = { end: CUT_OFF, steps: null, running: false };
    });
  }
  function over(list) {
    return list.map(function (r) {
      if (r.by != null) whose[r.rid] = r.by;
      return r.end || !ends[r.rid] ? r : Object.assign({}, r, ends[r.rid]);
    });
  }

  // A run in the list that ended, or was cut off, says so by itself, in its
  // own row; the runs that started since wait, as the lines do. The row being
  // read stays where it is should another grow by a line. `now`: runs as they
  // are; one that has an end keeps it.
  function turned(now) {
    var at = win && (runs.querySelector("button:hover") || focused(runs) || (title.getBoundingClientRect().top < win.innerHeight ? title : win.scrollY > 0 ? first() : null));
    var top = at ? at.getBoundingClientRect().top : 0;
    var stood = places();
    now.forEach(function (n) {
      var r = listed(n.rid);
      if (!r || r.end || (!n.end && !n.running === !r.running)) return;
      r.end = n.end;
      r.steps = n.steps;
      r.running = n.running;
      var b = button(r.rid);
      if (b) b.querySelector(".meta").replaceWith(facts(r));
    });
    mark();
    if (at) shift(at.getBoundingClientRect().top - top);
    moved(stood);
  }
  function endings() {
    get("api/log/runs?limit=" + RUNS, withRuns)
      .then(function (d) {
        ended = false;
        turned(over(d.runs));
      })
      .catch(function () {
        // (asked again with the next lines)
      });
  }

  // `keep`: the list is drawn again without the reader asking for the list
  // itself, so what is under it stays where it is in the window.
  function drawRuns(keep) {
    var list = runList;
    var top = keep && win ? title.getBoundingClientRect().top : 0;
    // the focus on a run stays on that run
    var at = document.activeElement && runs.contains(document.activeElement) ? document.activeElement.getAttribute("data-run") : null;
    runsTitle.textContent = list.length >= RUNS ? "The newest " + RUNS + " runs" : list.length ? "Runs (" + list.length + ")" : "Runs";
    runsState.textContent = list.length ? "" : "No runs yet.";
    runsState.hidden = list.length > 0;
    runs.textContent = "";
    // (the open run's row is always among those shown, from the first drawing on)
    var some = list.filter(function (r, i) {
      return runsAll || i < 5 || (run && r.rid === run.rid) || r.rid === opening;
    });
    some.forEach(function (r) {
      var li = el("li");
      // the whole row is the button: the run's label, and under it its facts
      var b = el("button", "open");
      b.type = "button";
      b.setAttribute("data-run", String(r.rid));
      b.append(bidi.name(put(el("span", "name"), titled(r) || "Run " + r.rid)));
      b.append(facts(r));
      b.addEventListener("click", function (e) {
        if (!early(e)) press(r.rid);
      });
      li.append(b);
      runs.append(li);
    });
    runsMore.hidden = list.length <= 5;
    runsMore.textContent = runsAll ? "Show less" : "Show all";
    runsMore.setAttribute("aria-expanded", String(runsAll));
    // (the same rows with other facts are where they were: they take a press)
    var rows = some.map(function (r) {
      return r.rid;
    }).join(" ");
    if (rows !== rowsWere) hold(false);
    rowsWere = rows;
    mark();
    var again = at == null ? null : button(at);
    if (again) again.focus({ preventScroll: true });
    if (keep && win) shift(title.getBoundingClientRect().top - top);
  }

  // `wanted`: the reader pressed "N new runs"; the list's top stays where it is
  function showRuns(wanted) {
    runsStale = false;
    get("api/log/runs?limit=" + RUNS, withRuns)
      .then(function (d) {
        answers();
        trouble.runs = "";
        tell();
        clocks(d);
        redate();
        (d.conversations || []).forEach(function (c) {
          titles[c.name] = c.title;
        });
        var opens = runsRead ? 0 : asksFor();
        opening = opens;
        runList = over(d.runs || []);
        runsRead = true;
        // (at the first answer nothing is under the list yet: the lines are asked for after it)
        drawRuns(begun && !wanted);
        // (the button goes: the focus to the newest run)
        if (wanted === true && document.activeElement === runsFresh && runs.querySelector("button")) runs.querySelector("button").focus({ preventScroll: true });
        offer();
        begin();
        if (opens) openRun(opens, "load");
      })
      .catch(function (e) {
        // The runs read before stay. harness gone: the header of harness's
        // page, above, says so; an answer that says no is said here, and
        // while there are none to see so is no answer.
        trouble.runs = e.gone && runsRead ? "" : e.message;
        trouble.away = e.gone && !runsRead && !loaded ? e.message : "";
        tell();
        runsStale = true;
        if (!runsRead) retry(showRuns);
        begin();
      });
  }

  // The filter and the lines are drawn, and the lines asked for, once the
  // runs' first answer is in, so the page is drawn from its top down and
  // nothing drawn is pushed away.
  function begin() {
    if (begun) return;
    begun = true;
    $("linesPart").hidden = false;
    follow();
  }

  // the run in the frame's address (0: none, all lines)
  function asksFor() {
    var m = /^#run-(\d+)$/.exec(location.hash || "");
    return m ? Number(m[1]) : 0;
  }

  // a press is a step of the frame's history
  function step(hash) {
    if (!win || (location.hash || "") === hash) return;
    try {
      win.history.pushState(null, "", hash || "#");
    } catch (_) {
      // (a web view that keeps no history for a frame: "All lines" still leads back)
    }
    tellPlace();
  }

  // The place in the page is kept with its address in the frame's history, as
  // in Files: a page that is come back to from another one is loaded anew, and
  // the browser puts back only what was drawn before the load was over. It is
  // the number of the first row in view, and how far under the window's top
  // that stands (what was written since stands over it: pixels say nothing);
  // with it the filter's words, and whether all runs are shown.
  // `entry`: what was kept with the address the page is at (null: nothing, or
  // it is the reader's no more); `owed`: its place is still to be gone back to.
  var entry = null;
  var owed = false;
  var filled = "";
  var stoodAt = 0;
  var keeping = 0;
  function come(kept) {
    clearTimeout(keeping);
    entry = kept && typeof kept.words === "string" ? kept : null;
    owed = !!entry;
    stoodAt = win.scrollY;
  }
  // The reader's own key, press or scroll ends the going back (the page's own
  // moves are in `stoodAt`), but not what scrolls nothing: Shift alone, or a
  // sideways wheel, which may be the end of the swipe that went back.
  var SCROLLS = { ArrowUp: 1, ArrowDown: 1, PageUp: 1, PageDown: 1, Home: 1, End: 1, " ": 1, Tab: 1 };
  function elsewhere(e) {
    if (e && (e.type === "keydown" ? !SCROLLS[e.key] : e.type === "wheel" && !e.deltaY)) return;
    owed = false;
  }
  function still() {
    if (Math.abs(win.scrollY - stoodAt) > 1) owed = false;
    return owed;
  }
  if (win) {
    // (the browser's own place, in pixels, stays out of it)
    try {
      win.history.scrollRestoration = "manual";
    } catch (_) {}
    ["keydown", "pointerdown", "click", "wheel", "touchmove"].forEach(function (kind) {
      document.addEventListener(kind, elsewhere, { capture: true, passive: true });
    });
    fill("");
    starts(win.history && win.history.state);
  }
  // the page's first drawing: as it was left
  function starts(kept) {
    come(kept);
    if (!entry) return;
    runsAll = entry.all === true;
    // (a run opens over the filter of all lines)
    fill((asksFor() ? entry.typed : entry.words) || "");
  }
  // What stands in the filter is the reader's word or the page's own. A browser
  // that puts back what it remembers of the field, once the page is loaded,
  // mixes up the run's and the list's: the page's own is put back over it.
  function fill(words) {
    filter.value = filled = String(words);
  }
  if (win)
    win.addEventListener("pageshow", function () {
      if (filter.value === filled) return;
      fill(filled);
      if (!run && !loaded) return;
      take();
      draw();
    });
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
    if (first && !came && kept && /^(#run-\d+)?$/.test(kept.at) && !win.history.state && (!asksFor() || location.hash === kept.at)) {
      try {
        win.history.replaceState(kept.state || null, "", kept.at || "#");
      } catch (_) {}
      if (runsRead || loaded || run) {
        if (kept.state && asksFor() && !run) fill(kept.state.typed || "");
        returned(kept.state, "load");
      } else starts(kept.state);
    }
    tellPlace();
  }
  // the page as it stands, to be come back to
  function stands() {
    var s = { words: filter.value, typed: run ? typed : "", all: runsAll };
    var at = !owed && win.scrollY > 0 ? first() : null;
    if (owed) {
      // (not gone back to yet: it stays the one that was kept)
      ["run", "line", "top"].forEach(function (k) {
        if (k in entry) s[k] = entry[k];
      });
    } else if (at) {
      if (runs.contains(at)) s.run = Number(at.querySelector("button").getAttribute("data-run"));
      else s.line = made[Array.prototype.indexOf.call(lines.children, at)].d.l.seq;
      s.top = Math.round(at.getBoundingClientRect().top * 10) / 10;
    }
    if (entry && entry.pressed) s.pressed = entry.pressed;
    return s;
  }
  // `at`: the address, where it is to be another one; `pressed`: the run
  // whose row was pressed here
  function keep(at, pressed) {
    clearTimeout(keeping);
    if (!win || (at == null && asksFor() !== (run ? run.rid : 0))) return;
    var s = stands();
    if (pressed) s.pressed = pressed;
    try {
      if (at == null) win.history.replaceState(s, "");
      else win.history.replaceState(s, "", at);
    } catch (_) {}
    tellPlace();
  }
  function soon() {
    clearTimeout(keeping);
    keeping = setTimeout(keep, 200);
  }
  if (win) {
    win.addEventListener("scroll", soon);
    // (left within those 200 ms)
    win.addEventListener("pagehide", function () {
      keep();
    });
  }
  // What the address was left with is drawn: back to that row. Where it is not
  // among those drawn, to the nearest newer one. False: there is no place to
  // go back to, or the reader is elsewhere by now.
  function putBack() {
    if (!owed) return false;
    owed = false;
    var y = win.scrollY;
    var list = entry.run ? runs : lines;
    var wanted = entry.run || entry.line;
    var at = null;
    // (newest first: the last one that is not older)
    if (wanted)
      Array.prototype.forEach.call(list.children, function (li, i) {
        var no = entry.run ? Number(li.querySelector("button").getAttribute("data-run")) : made[i].d.l.seq;
        if (!at || no >= wanted) at = li;
      });
    if (!at) win.scrollTo(0, 0);
    else {
      var box = at.getBoundingClientRect();
      var bar = fresh.parentNode.getBoundingClientRect();
      var top = list === lines ? bar.bottom - bar.top : 0;
      // (a row that was higher then is not left out of view)
      win.scrollBy(0, box.top - (entry.top + box.bottom - box.top > top ? entry.top : top));
    }
    if (win.scrollY !== y) hold(true);
    return true;
  }

  // Back: the focus is on the row that was pressed here, else on the one of
  // the run `left`, where it is in view.
  function pressed(left) {
    return [entry && entry.pressed, left].map(button).filter(function (b) {
      return b && inView(b);
    })[0];
  }
  // The page was loaded by Back: the focus as without a load (where a row was
  // pressed, and the reader has it nowhere yet). Any other load moves none.
  function refocus() {
    var on = document.activeElement;
    if (!came || !entry.pressed || (on && on !== document.body) || !document.hasFocus()) return;
    var b = pressed() || button(entry.pressed);
    if (b) stop(b);
    (b || filter).focus({ preventScroll: true });
  }
  function inView(e) {
    if (!e || e === document.body) return false;
    var box = e.getBoundingClientRect();
    return box.bottom > 0 && box.top < win.innerHeight;
  }

  // The run asked for is let go of, and what was said about it with it.
  function forget() {
    asked += 1;
    opening = 0;
    trouble.run = "";
    tell();
    busy(false);
  }
  // So it is as soon as the reader goes elsewhere, by a word in the filter or
  // a press that leads away: nothing opens over what they do now. The address
  // says what the page shows.
  function letGo() {
    var on = run ? run.rid : 0;
    var other = asksFor() !== on;
    if (!opening && !other) return;
    forget();
    entry = null;
    owed = false;
    if (other) keep(on ? "#run-" + on : "#");
  }
  // A press on a run's row. (The one the address asks for already is asked for
  // at once, and on as before.)
  function press(rid) {
    var on = asksFor() === rid && !(run && run.rid === rid);
    if (!on) letGo();
    openRun(rid, on ? "back" : "press");
  }

  // A run opened from further down the list than the window is high: its
  // title and lines come into view, and the focus with them (one that opened
  // by itself, `later`, takes it from nothing that has it).
  function reveal(later, quiet) {
    if (!win) return;
    if (title.getBoundingClientRect().top >= 0 && lines.getBoundingClientRect().top + 44 <= win.innerHeight) return;
    win.scrollBy(0, title.parentNode.getBoundingClientRect().top - 12);
    hold(true);
    if (quiet) return;
    if (later && document.activeElement && document.activeElement !== document.body) return;
    if (document.hasFocus()) title.focus({ preventScroll: true });
  }

  // `how`: "press" (a row), "back" (Back or Forward), "load" (the page's first).
  // `again`: asked for before, under this number, and not got.
  function openRun(rid, how, again) {
    var mine = again || ++asked;
    var slow = setTimeout(function () {
      if (mine === asked && !again) busy(true);
    }, 300);
    // (it is opened anew: at its title, with all its lines)
    if (how === "press") {
      entry = null;
      owed = false;
    }
    opening = rid;
    if (!again) {
      trouble.run = "";
      tell();
    }
    get("api/log/session/" + rid, withLines)
      .then(function (d) {
        if (mine !== asked) return;
        clearTimeout(slow);
        // the page as it is left; or the reader has scrolled since they came
        if (how === "press") keep(null, rid);
        else if (win) still();
        clocks(d);
        var got = d.lines || [];
        learn(got);
        turned(over(runList));
        var members = {};
        members[rid] = true;
        got.forEach(function (l) {
          if (l.rid != null) members[l.rid] = true;
        });
        // the filter over all lines waits for them: a run opens with all of its
        // own, or as it was left
        var left = run ? run.rid : null;
        if (!run) typed = filter.value;
        fill(entry ? entry.words : "");
        // it follows while it runs: its lines written from now on wait behind "N new lines"
        run = { rid: rid, lines: got, late: [], members: members, last: d.last || 0 };
        opening = 0;
        // (why it did not open before goes; why the lines were not read goes from the line over them to the page's foot)
        trouble.run = "";
        tell();
        if (again) hold(true);
        // (a run older than the list has its label from its first line)
        var first = got[0] || {};
        var of = listed(rid) || { label: first.run, by: first.by };
        var label = titled(of);
        say(title, "Run " + rid + (label ? ": " + label : ""), "label", [named(of.label, of.by)]);
        back.hidden = false;
        if (how === "press") step("#run-" + rid);
        take();
        // (opened by the address, further down the list than it shows)
        if (listed(rid) && !button(rid)) drawRuns(true);
        mark();
        draw();
        busy(false);
        // (a load moves no focus; Back and Forward do, loaded or not)
        var quiet = how === "load" && !came;
        if (!putBack()) reveal(!!again, quiet);
        else if (!quiet && document.hasFocus() && (!inView(document.activeElement) || document.activeElement === title)) {
          // (Forward to where the runs are out of view: on the title, as it opened)
          var b = pressed(left) || (inView(title) ? title : null);
          if (b) b.focus({ preventScroll: true });
        }
        if (how === "press") keep();
      })
      .catch(function (e) {
        if (mine !== asked) return;
        clearTimeout(slow);
        busy(false);
        // What is shown stays as it is. The run the address names is asked for
        // until harness answers, or the reader goes elsewhere; a row is there
        // to be pressed again.
        var on = how !== "press" && (e.gone || e.failed) && asksFor() === rid;
        if (!on) opening = 0;
        unopenedGone = !!e.gone && !on;
        trouble.run = e.message;
        tries = on;
        tell();
        if (on)
          retry(function () {
            if (mine === asked) openRun(rid, how, mine);
          });
      });
  }

  // The lines as they are written: each call waits for a new one. The first
  // does not wait (an empty log is said at once), nor does one after a miss
  // (harness being back shows at once).
  function follow() {
    get("api/log?after=" + last + "&limit=" + ROWS + "&wait=" + (loaded && !misses ? 20 : 0), withLines)
      .then(function (d) {
        var got = d.lines || [];
        last = d.last || last;
        // (harness was away: it may have been started again, and a run it was at cut off)
        if (misses && runsRead) ended = true;
        misses = 0;
        answers();
        trouble.lines = "";
        // harness answers again: what only said that it did not is no longer so
        if (unopenedGone) trouble.run = "";
        unopenedGone = false;
        tell();
        clocks(d);
        learn(got);
        redate();
        offer(got);
        if (uncheckedGone) {
          uncheckedGone = false;
          unchecked = "";
          verified.className = "";
          verified.textContent = "";
        }
        if (!loaded) {
          live = got;
          older = got.length > 0 && got[0].seq > 1;
          loaded = true;
          if (!run) {
            if (win) still();
            draw();
            if (!asksFor() && putBack()) refocus();
          }
        } else if (got.length) {
          // written since the page was drawn: they wait; the runs' list is asked for again with them
          late = late.concat(got);
          if (run)
            got.forEach(function (l) {
              if (ofRun(l)) run.late.push(l);
            });
          runsStale = true;
          news();
        }
        turned(over(runList));
        if (ended) endings();
        setTimeout(follow, 200);
      })
      .catch(function (e) {
        // What was read stays. harness gone: the header of harness's page,
        // above, says so; an answer that says no is said here, from the
        // second in a row (at once when nothing has been read yet).
        misses += 1;
        if (e.gone && loaded) trouble.lines = "";
        else if (!loaded || misses > 1) trouble.lines = e.message;
        trouble.away = e.gone && !runsRead && !loaded ? e.message : "";
        tell();
        redate();
        retry(follow);
      });
  }

  // all lines again, by "All lines" or by Back (`there`: as they were left)
  function close(there) {
    var was = run ? run.rid : null;
    asked += 1;
    opening = 0;
    if (there && entry) fill(entry.words);
    else if (run) fill(typed);
    run = null;
    back.hidden = true;
    title.textContent = "Lines, newest first";
    trouble.run = "";
    tell();
    take();
    mark();
    draw();
    busy(false);
    // the button is gone: the focus to the run that was open, else to the filter
    var b = was == null ? null : button(was);
    // (the page stands where it was left: nothing is scrolled for the focus)
    var known = there && owed;
    if (known && loaded) {
      putBack();
      b = pressed(was) || b;
    }
    if (b) stop(b);
    if (known) (b || filter).focus({ preventScroll: true });
    else go(b || filter);
  }
  back.addEventListener("click", function (e) {
    if (stray(e)) return;
    letGo();
    keep();
    step("");
    close(false);
    keep();
  });
  fresh.addEventListener("click", function () {
    take();
    draw();
    if (runsStale) showRuns();
    // to the list's top, where the newest are; the focus to the list
    if (win) {
      var gap = lines.getBoundingClientRect().top - fresh.parentNode.getBoundingClientRect().bottom;
      if (gap < 0) {
        win.scrollBy(0, gap);
        hold(true);
      }
    }
    lines.focus({ preventScroll: true });
  });
  filter.addEventListener("input", function () {
    elsewhere(); // (words may come without a key: pasted from a menu, dictated)
    letGo();
    filled = filter.value;
    take();
    draw();
    soon();
  });
  runsMore.addEventListener("click", function (e) {
    if (early(e)) return;
    var top = win ? runsMore.getBoundingClientRect().top : 0;
    runsAll = !runsAll;
    var had = Array.prototype.map.call(runs.querySelectorAll("button"), function (b) { return b.getAttribute("data-run"); });
    drawRuns(false);
    if (!runsAll) folded(runsMore, top, runsTitle);
    // by a key: on to the first run that came, for the link is behind them all
    else if (e.detail === 0) {
      var came = Array.prototype.filter.call(runs.querySelectorAll("button"), function (b) { return had.indexOf(b.getAttribute("data-run")) < 0; })[0];
      if (came) go(came);
    }
    soon();
  });
  runsFresh.addEventListener("click", function () {
    showRuns(true);
  });
  runs.addEventListener("keydown", function (e) {
    var step = { ArrowDown: 1, ArrowUp: -1, Home: -Infinity, End: Infinity }[e.key];
    if (!step) return;
    var all = Array.prototype.slice.call(runs.querySelectorAll("button"));
    var i = all.indexOf(document.activeElement);
    if (i < 0) return;
    e.preventDefault();
    var to = all[Math.max(0, Math.min(all.length - 1, i + step))];
    stop(to);
    to.focus();
  });
  runs.addEventListener("focusin", function (e) {
    if (e.target && e.target.getAttribute && e.target.getAttribute("data-run")) stop(e.target);
  });
  if (win) win.addEventListener("resize", fit);
  // the page as it was left, with the address it is at by now
  function returned(kept, how) {
    var rid = asksFor();
    come(kept);
    // (the list of runs is the same over every run and over all lines)
    if (entry && runsAll !== (entry.all === true)) {
      runsAll = entry.all === true;
      if (runsRead) drawRuns(true);
    }
    if (rid && !(run && run.rid === rid)) openRun(rid, how || "back");
    else if (!rid && run) close(true);
    else {
      // (it shows that: a run asked for meanwhile is let go, and why another didn't open goes with it)
      forget();
      if (entry && filter.value !== entry.words) {
        fill(entry.words);
        take();
        draw();
      }
      if (run || loaded) putBack();
    }
  }
  if (win)
    win.addEventListener("popstate", function (e) {
      returned(e.state);
      tellPlace();
    });
  function sayUnchecked() {
    verified.className = "bad";
    verified.textContent = "";
    verified.append(say(el("span"), because("Not checked", unchecked)));
  }
  // The button keeps its name and the focus while it checks; what the check
  // found is said beside it.
  verify.addEventListener("click", function (e) {
    if (stray(e)) return;
    if (verify.getAttribute("aria-disabled") === "true") return;
    verify.setAttribute("aria-disabled", "true");
    verified.className = "";
    verified.textContent = "Checking…";
    found = null;
    unchecked = "";
    uncheckedGone = false;
    get("api/log/verify", checked)
      .then(function (d) {
        if (d.line) mended(d.line);
        found = { at: new Date(Date.now()).toISOString(), d: d };
        sayFound();
        if (!run && query().nos.length) held(draw);
      })
      .catch(function (e) {
        uncheckedGone = !!e.gone;
        unchecked = e.message;
        sayUnchecked();
      })
      .then(function () {
        verify.setAttribute("aria-disabled", "false");
      });
  });

  // a slow first answer is said, after the desk's 300 ms
  setTimeout(function () {
    waited = true;
    status();
    if (!runsRead && !runsState.textContent) runsState.textContent = "Loading…";
  }, 300);
  // harness's page has the owner's theme and says when it changes; it also says
  // that no answer can come any more, and where from after that; and where this
  // page stood. Only that page's word is taken (the one this frame is in), and
  // only a theme's name, and an address of harness's own.
  if (win)
    win.addEventListener("message", function (e) {
      var said = (e.source === win.parent && e.data) || {};
      if (/^(system|bright|dark)$/.test(said.theme)) document.documentElement.setAttribute("data-theme", said.theme);
      // (its line lies over this page's foot, so high: `p.lost` in style.css)
      if (typeof said.under === "number" && said.under >= 0 && said.under < 1000) document.documentElement.style.setProperty("--under", said.under + "px");
      if (typeof said.ended === "string") setShut(said.ended, said.from);
      if (said.place !== undefined) given(said.place);
    });
  function setShut(why, from) {
    var to = /^\/a\/[\w-]+\/$/.test(from) ? from : base;
    if (why === shut && to === base) return;
    base = to;
    shut = why;
    // (what was said stays until there is an answer)
    if (!shut)
      return asks.slice().forEach(function (ask) {
        ask.go();
      });
    tell();
    if (unchecked) sayUnchecked();
  }
  lines.tabIndex = -1;
  title.tabIndex = -1;
  news();
  showRuns();
  tellPlace({ place: null });
})();
