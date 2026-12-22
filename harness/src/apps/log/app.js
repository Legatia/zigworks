// The action log: its runs, newest first, as `harness log runs` lists them;
// a run's lines as `harness log session RID`; the lines as they are
// written, with filters by run, starter, kind, tool and decision; and
// `harness log verify`.
(function () {
  "use strict";
  var state = document.getElementById("state");
  var lost = document.getElementById("lost");
  var runs = document.getElementById("runs");
  var runsTitle = document.getElementById("runsTitle");
  var runsLost = document.getElementById("runsLost");
  var lines = document.getElementById("lines");
  var filter = document.getElementById("filter");
  var title = document.getElementById("title");
  var verify = document.getElementById("verify");
  var verified = document.getElementById("verified");
  var back = document.getElementById("back");
  // the lines as they are written, kept apart from an opened run's: "All
  // lines" shows them again at once, and the place in the log is never lost
  var live = [];
  var last = 0;
  var run = null;
  var loaded = false;
  var misses = 0;
  var runsShown = "";

  var months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

  function el(tag, cls, text) {
    var e = document.createElement(tag);
    if (cls) e.className = cls;
    if (text != null) e.textContent = text;
    return e;
  }

  // harness's answer; a failure in its own words, or that it isn't answering
  // (the browser's own words differ from one web view to the next)
  function get(path) {
    return fetch(path).then(
      function (r) {
        return r.json().then(function (d) {
          if (!r.ok) throw new Error(d.error || String(r.status));
          return d;
        });
      },
      function () {
        var e = new Error("harness isn't answering.");
        e.gone = true;
        throw e;
      },
    );
  }

  function failed(what, e) {
    return e.gone ? e.message : what + " couldn't be read: " + e.message;
  }

  function two(n) {
    return n < 10 ? "0" + n : String(n);
  }

  // the log's time (2026-12-21T22:37:50Z) as this computer's day and clock:
  // "21 Dec 23:37", a line's with its seconds
  function when(iso, seconds) {
    var d = new Date(iso);
    if (!iso || isNaN(d.getTime())) return iso || "";
    return d.getDate() + " " + months[d.getMonth()] + " " + two(d.getHours()) + ":" + two(d.getMinutes()) + (seconds ? ":" + two(d.getSeconds()) : "");
  }

  // what started a run, in words: "you", "schedule morning"
  function starter(by) {
    var colon = by.indexOf(":");
    return by === "owner" ? "you" : colon < 0 ? by : by.slice(0, colon) + " " + by.slice(colon + 1);
  }

  function text(v) {
    if (v == null) return "";
    if (typeof v === "string") return v;
    if (typeof v === "object" && v.bytes != null) return "private, " + v.bytes + " bytes";
    return String(v);
  }

  // how a run ended is "answered", or the sentence that says why it did not
  function endedBadly(end) {
    return !!end && end !== "answered" && end !== "Stopped.";
  }

  // one log line as a row: what it says, then when, its kind and its run
  function row(l) {
    var li = el("li", l.decision === "deny" || l.is_error || endedBadly(l.ended_by) ? "bad" : null);
    var what = [];
    ["event", "tool", "decision", "why", "name", "arg", "output", "text"].forEach(function (k) {
      if (l[k] != null && l[k] !== "") what.push(k === "event" || k === "tool" || k === "text" ? text(l[k]) : k + ": " + text(l[k]));
    });
    // a run's last line: its answer, or why it ended without one
    if (l.ended_by) what.push("ended: " + text(l.ended_by));
    else if (l.answer != null) what.push("answered" + (l.answer === "" ? "" : ": " + text(l.answer)));
    if (l.steps != null) what.push(l.steps + (l.steps === 1 ? " step" : " steps"));
    li.append(el("div", null, (what.join(" · ") || l.kind || "").slice(0, 600)));
    var meta = [when(l.time, true), l.kind, l.rid ? "run " + l.rid : "", l.run, l.by ? "started by " + starter(l.by) : ""];
    li.append(el("div", "meta", meta.filter(Boolean).join(" · ")));
    return li;
  }

  function matches(l, words) {
    if (!words.length) return true;
    var hay = JSON.stringify(l).toLowerCase();
    return words.every(function (w) {
      return hay.indexOf(w) !== -1;
    });
  }

  function draw() {
    var words = filter.value.toLowerCase().split(/\s+/).filter(Boolean);
    var all = run ? run.lines : live;
    lines.textContent = "";
    var shown = all.filter(function (l) {
      return matches(l, words);
    });
    shown
      .slice(-500)
      .reverse()
      .forEach(function (l) {
        lines.append(row(l));
      });
    var n = shown.length;
    state.textContent = words.length ? (n === 0 ? "No line matches" : n === 1 ? "1 line matches" : n + " lines match") : n === 0 ? "No lines yet." : n === 1 ? "1 line" : n + " lines";
  }

  // the list of runs scrolls: it fades at its foot while there is more below
  function more() {
    runs.classList.toggle("more", runs.scrollTop + runs.clientHeight < runs.scrollHeight - 2);
  }

  function showRuns() {
    get("api/log/runs?limit=100")
      .then(function (d) {
        var list = d.runs || [];
        var now = JSON.stringify(list);
        runsLost.hidden = true;
        if (now === runsShown) return;
        runsShown = now;
        // the focus on a run stays on that run
        var at = document.activeElement && runs.contains(document.activeElement) ? document.activeElement.getAttribute("data-run") : null;
        runsTitle.textContent = list.length ? "Runs (" + list.length + ")" : "Runs";
        runs.textContent = "";
        list.forEach(function (r) {
          var li = el("li");
          var b = el("button", "link", r.label || "Run " + r.rid);
          b.type = "button";
          b.setAttribute("data-run", String(r.rid));
          b.addEventListener("click", function () {
            openRun(r.rid, r.label);
          });
          li.append(b);
          var meta = ["Run " + r.rid, when(r.time, false), r.by ? "started by " + starter(r.by) : "", r.conversation ? "in " + r.conversation : "", r.steps != null ? r.steps + (r.steps === 1 ? " step" : " steps") : ""];
          var m = el("div", "meta", meta.filter(Boolean).join(" · "));
          if (r.end) m.append(document.createTextNode(" · "), el("span", endedBadly(r.end) ? "bad" : null, r.end));
          li.append(m);
          runs.append(li);
          if (at === String(r.rid)) b.focus();
        });
        if (!list.length) runs.append(el("li", "empty", "No runs yet."));
        more();
      })
      .catch(function (e) {
        // the runs read before stay; the line goes when harness answers again
        runsLost.textContent = failed("The runs", e);
        runsLost.hidden = false;
      });
  }

  function openRun(rid, label) {
    get("api/log/session/" + rid)
      .then(function (d) {
        run = { rid: rid, lines: d.lines || [] };
        title.textContent = "Run " + rid + (label ? ": " + label : "");
        back.hidden = false;
        lost.hidden = true;
        draw();
      })
      .catch(function (e) {
        // what is shown stays as it is; the line says which run could not be read
        lost.textContent = failed("Run " + rid, e);
        lost.hidden = false;
      });
  }

  // The lines as they are written: each call waits for a new one. The first
  // does not wait (an empty log is said at once), nor does one after a miss
  // (harness being back shows at once).
  function follow() {
    get("api/log?after=" + last + "&limit=500&wait=" + (loaded && !misses ? 20 : 0))
      .then(function (d) {
        var fresh = d.lines || [];
        last = d.last || last;
        misses = 0;
        if (!run) lost.hidden = true;
        if (fresh.length) live = live.concat(fresh).slice(-2000);
        if ((fresh.length || !loaded) && !run) draw();
        // new lines may be a new run, or a run's end; a list that failed is asked for again
        if ((fresh.length && loaded) || !runsLost.hidden) showRuns();
        loaded = true;
        setTimeout(follow, 200);
      })
      .catch(function (e) {
        // said under the count, where the lines would be; what was read stays
        misses += 1;
        if (!loaded) state.textContent = "";
        if (!loaded || misses > 1) {
          lost.textContent = failed("The lines", e);
          lost.hidden = false;
        }
        setTimeout(follow, 3000);
      });
  }

  back.addEventListener("click", function () {
    run = null;
    back.hidden = true;
    title.textContent = "Lines, newest first";
    lost.hidden = true;
    draw();
    // the button is gone: the focus to the heading it stood beside
    title.tabIndex = -1;
    title.focus();
  });
  filter.addEventListener("input", draw);
  runs.addEventListener("scroll", more);
  window.addEventListener("resize", more);
  // the button keeps its name; what the check found is said beside it
  verify.addEventListener("click", function () {
    verify.disabled = true;
    verified.className = "";
    verified.textContent = "Checking…";
    get("api/log/verify")
      .then(function (d) {
        verified.className = d.ok ? "" : "bad";
        verified.textContent = d.ok ? "The chain holds: " + d.lines + (d.lines === 1 ? " line." : " lines.") : "Broken at line " + d.broken_at + ".";
      })
      .catch(function (e) {
        verified.className = "bad";
        verified.textContent = "Not checked: " + e.message;
      })
      .then(function () {
        verify.disabled = false;
      });
  });

  showRuns();
  follow();
})();
