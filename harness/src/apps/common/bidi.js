// The order in which text stands, and where its lines may break: every page of
// harness has it (the desk and its floating window, the shell round the apps,
// the built-in apps).
//
// A line of prose runs from the side its own first letter asks for. In a line
// of either direction what is written the other way stands apart (a <bdi>), so
// it turns nothing beside it: a name in Hebrew letters leaves the amount after
// it where it was written, and in an Arabic line a command, an address or an
// amount reads from left to right. The letters stay as they were, for a copy
// and a screen reader. A text with no right-to-left letter is left alone.
//
//   bidi.text(e)            prose: each line of `e` by its own first letter
//   bidi.text(e, "label")   a sentence or label of the page's own, with names
//                           and titles in it: from left to right
//   bidi.text(e, "code")    a command, code: from left to right, word by word
//   bidi.text(e, bidi.call(title, text))  an item's title, and the text under it:
//                           the lines of a tool's call as they are, else prose
//   bidi.text(e, "label", names)  a sentence of the page's that says a name
//                           someone gave (a conversation's title, a run's
//                           label): each of `names` in it runs as it does alone
//   bidi.name(e)            a name that has a line for itself: it runs its own
//                           way, is cut at its own end, and stays on the left
//   bidi.apart(e)           a name beside something else in `e` (a sign before
//                           it): it alone runs its own way
//   bidi.line(s, as, names) the same for a plain string (a tooltip); `as` may
//                           be "name" too
//   bidi.side(s)            "rtl", "ltr" or "": which way its first letter runs
//   bidi.paths(e, asIs)     where the words of `e` may break: never at an option's
//                           dashes, in a title also after a path's slash. Before
//                           `text`, which takes note of its boxes
(function () {
  "use strict";
  // the letters of Unicode's classes R and AL
  var R = "[\\u0590\\u05be\\u05c0\\u05c3\\u05c6\\u05c8-\\u05ff\\u0608\\u060b\\u060d\\u061b-\\u064a\\u066d-\\u066f\\u0671-\\u06d5\\u06e5\\u06e6\\u06ee\\u06ef\\u06fa-\\u0710\\u0712-\\u072f\\u074b-\\u07a5\\u07b1-\\u07ea\\u07f4\\u07f5\\u07fa-\\u07fc\\u07fe-\\u0815\\u081a\\u0824\\u0828\\u082e-\\u0858\\u085c-\\u088f\\u0892-\\u0896\\u08a0-\\u08c9\\u200f\\ufb1d\\ufb1f-\\ufb28\\ufb2a-\\ufbc2\\ufbd3-\\ufd3d\\ufd50-\\ufd8f\\ufd92-\\ufdc7\\ufdf0-\\ufdfc\\ufe70-\\ufefe\\u{10800}-\\u{1091e}\\u{10920}-\\u{10a00}\\u{10a10}-\\u{10a37}\\u{10a40}-\\u{10ae4}\\u{10ae7}-\\u{10b38}\\u{10b40}-\\u{10d23}\\u{10d4a}-\\u{10d68}\\u{10d6f}-\\u{10e5f}\\u{10e80}-\\u{10ecf}\\u{10ed9}-\\u{10fff}\\u{1e800}-\\u{1e8cf}\\u{1e8d7}-\\u{1e943}\\u{1e94b}-\\u{1eeef}\\u{1eef2}-\\u{1efff}]";
  // the digits written with the Arabic letters: two numbers of them change places at a sign between them
  var AN = "[\\u0660-\\u0669\\u066b\\u066c]";
  // a number in digits of any of the scripts here, and one that has such a digit or sign (the Persian digits themselves run as Latin ones)
  var DIGIT = "[\\d\\u0660-\\u0669\\u06f0-\\u06f9]";
  var NUMBER = "[\\u0660-\\u0669\\u066b\\u066c\\u06f0-\\u06f9]+";
  var MARK = "[\\p{Mn}\\u200c\\u200d]";
  var ANY = new RegExp(R + "|" + AN, "u");
  var FIRST = new RegExp("(" + R + ")|\\p{L}", "u");
  var WORD = R + "(?:" + MARK + "|['\"\\u2019-]?" + R + ")*";
  var QUOTED = "\\u201c[^\\u201c\\u201d]*\\u201d|\\u201e[^\\u201c-\\u201e]*[\\u201c\\u201d]|\\u00ab[^\\u00ab\\u00bb]*\\u00bb|\\u2039[^\\u2039\\u203a]*\\u203a";
  // the same in quotes whose sign may be another thing too, with what stands before them (one between two letters is no quote: "צה"ל", "Dana's")
  var quoted = function (open, shut, letter) {
    return open + "(?!\\s)(?:[^" + open + shut + "]|" + letter + "[" + shut + "](?=" + letter + "))+[" + shut + "](?![\\p{L}\\p{N}" + shut + "])";
  };
  var STRAIGHT = "(?:^|[\\s([{<\\u2013\\u2014-])(?:" + [
    quoted("\"", "\"", R), quoted("'", "'", "\\p{L}"), quoted("\\u2018", "\\u2019", "\\p{L}"), quoted("\\u201a", "\\u2018\\u2019", "\\p{L}"),
    quoted("\\u00bb", "\\u00ab", "\\p{L}"), quoted("\\u203a", "\\u2039", "\\p{L}"),
  ].join("|") + ")";
  // a time, a day or an amount among them ("9:00", "24", "500 €", "5%")
  var AMOUNT = "\\p{Sc}?" + DIGIT + "+(?:[.,:/\\u2013\\u066b\\u066c-]" + DIGIT + "+)*(?:[ \\u00a0]?[\\p{Sc}%\\u066a])?";
  var WORDS = WORD + "(?:-" + AMOUNT + ")?";
  var NUMBERS = new RegExp(DIGIT);
  // from left to right: a few words of the other direction are one part, with the
  // amounts between them (what comes after the last one stays where it is);
  // in a command each word is its own
  var IN_LTR = new RegExp("`[^`]+`|" + QUOTED + "|" + STRAIGHT + "|" + WORDS + "(?:[,.!?\\u2026\\u060c]?[ \\t\\u00a0]+(?:" + AMOUNT + "[ \\t\\u00a0]+)?" + WORDS + ")*|" + NUMBER, "gu");
  // what joins the word after it to the run before it, at a text's end
  var JOINS = new RegExp(R + MARK + "*(?:-" + AMOUNT + ")?[,.!?\\u2026\\u060c]?[ \\t\\u00a0]+(?:" + AMOUNT + "[ \\t\\u00a0]+)?$", "u");
  var IN_CODE = new RegExp(WORD + "|" + NUMBER, "gu");
  // from right to left: what may hold such letters and still is no part of the sentence
  var IN_RTL = new RegExp("`[^`]+`|" + QUOTED + "|[^\\s`\\u201c-\\u201e\\u00ab\\u00bb\\u2039\\u203a]+", "gu");
  var PATH = new RegExp("^([(\\['\"{]*(?:" + R + "{1,3}-(?=[~./\\w]))?)((?:~?/|\\.{1,2}/|--)?.*)$", "u");
  var LETTERS = new RegExp("(?:" + R + MARK + "*)+", "gu");
  // a picture; one at the start of a part, with the blanks and signs there, and one at its end
  var PICTURE = "(?![\u00a9\u00ae\u2122])\\p{Extended_Pictographic}[\\ufe0f\\u200d\\u{1f3fb}-\\u{1f3ff}]*";
  var LEAD = new RegExp("^(?:\\s|[-–—=+|&<>*,;:•·←-⇿]+(?=\\s)|" + PICTURE + ")*", "u");
  var LAST = new RegExp("(?:" + PICTURE + ")+$", "u");
  // letters, or a flag; and the signs that make one amount or sum of the numbers beside them ("500 €", "5%", "2 × 3")
  var LETTER = /[\p{L}\p{Mc}\p{Nl}\u{1f1e6}-\u{1f1ff}]/u;
  // an amount alone ("-200", "1,200 PLN", "50 %"), and a "=" that stands apart after it
  var IS = /^([^\p{L}\p{N}=]{0,8}\p{N}[\p{N}.,:'’\u00a0\u202f\u066b\u066c]*(?:\s?[%‰\u066a\p{Sc}])?(?:\s?\p{L}{1,4})?)\s=(?=\s)/u;
  var SIGN = /[\p{Sc}\p{Sm}\p{No}%‰°#@&*\/\\_^№←-⇿[\]{}]/u;
  // a call of a tool as harness writes its question (askshow.zig), whose lines are the call's own
  var CALL = /^[^\n]*(?:Run a command|Use a connected service|Spend or move money|Run a tool it wrote) \(/;
  var SHELL = /^[^\n]*Run a command \(/;
  // what a page says of an answer: the answer's own label is the rest of it
  var ANSWERED = /^Answered: (.*[^.])\.?$/;
  // what beside a name says that it is a part of something longer, or in quotation marks
  var EDGE = /[\p{L}\p{N}\p{M}"'\u2018-\u201e\u00ab\u00bb\u2039\u203a]/u;

  /** What an item's lines are: "shell" (a command's), "call" (another tool's), or undefined: prose. (`text` says it itself where the title is another.) */
  function call(title, text) {
    return SHELL.test(title) ? "shell" : CALL.test(title) ? "call" : text ? call(text) : undefined;
  }

  /** "rtl" or "ltr" by the first letter of `s`; "" when it has none. */
  function side(s) {
    var m = FIRST.exec(s);
    return m ? (m[1] ? "rtl" : "ltr") : "";
  }

  // the mark of a task that is done at a line's start ("- [x] "): its letter is no letter of the line
  var DONE = /^\s*(?:(?:[-*+\u2022]|\d{1,9}[.)])\s+)?\[[xX]\](?=\s)/;
  var way = function (l) { return side(l.replace(DONE, "")); };
  var marked = function (s, w) { return w[1] - w[0] === 3 && /^\[[xX]\]$/.test(s.slice(w[0], w[1])) && DONE.test(s.slice(s.lastIndexOf("\n", w[0]) + 1, w[1] + 1)); };

  // stands for the site's name after a right-to-left link while a line is read
  var SITE = "\ufffc";
  var same = function (n) { return new Array(n + 1).join("\u05d0"); };
  var count = function (s, c) { return s.split(c).length - 1; };

  /** Whether a word with right-to-left letters in it is a path, an address or an option, not a word of the sentence. */
  function pathlike(w) {
    return /^(?:~?\/.|\.{1,2}\/|--)/.test(w) || /:\/\//.test(w) || (/[A-Za-z0-9]/.test(w) && /[\/\\@=]/.test(w));
  }

  /**
   * The part of `t` between `a` and `b` (it holds no right-to-left letter)
   * that is written from left to right: without the hyphen that ties it to the
   * word before or after it, the sign that ends the sentence, a bracket whose
   * other half stands elsewhere, a picture at its end, and a dash or a bullet
   * that stands alone.
   */
  function trimmed(t, a, b, twin) {
    var was, turns = 0;
    var lead = function (re) { a += re.exec(t.slice(a, b))[0].length; };
    if (a > 0) lead(/^(?:[)\]}.,:;!?…\u060c]|["'’](?=[\s.,:;!?\u060c)\]}-]|$))*(?:-(?!-\w\w)|[–—])?/);
    if (b < t.length && b > a && /[-–—]/.test(t[b - 1])) b--;
    // (a text of brackets alone is no sentence: some turns are enough, and a long one takes no time)
    do {
      was = b - a;
      lead(LEAD);
      b = back(t, a, b, twin);
      var end = ends(t, a, b, /[.,:;!?…\u060c]/);
      if (end > a && !/\s/.test(t[end - 1])) b = end;
      ["()", "[]", "{}", "\"\""].forEach(function (p) {
        if (b <= a || (t[a] !== p[0] && t[b - 1] !== p[1])) return;
        var x = t.slice(a, b), more = p === "\"\"" ? count(x, "\"") % 2 : count(x, p[0]) - count(x, p[1]);
        if (more > 0 && t[a] === p[0]) a++;
        else if ((more < 0 || p === "\"\"") && more && t[b - 1] === p[1]) b--;
      });
    } while (b > a && b - a !== was && ++turns < 16);
    return b > a ? [a, b] : null;
  }

  // what each sign may shut. A quote's sign may open one too: “ opens in English and shuts in German
  var SHUTS = { ")": "(", "]": "[", "}": "{", "\"": "\"", "'": "'", "”": "“„”", "“": "„", "’": "‘‚’", "‘": "‚", "»": "«", "«": "»", "›": "‹", "‹": "›" };

  /**
   * Where the other half of each bracket and quote of `t` stands, by its
   * place. Brackets are paired as the browser pairs them, with its limit
   * of 63 open ones (so a long text of them takes no time).
   */
  function twins(t) {
    var open = [], out = {};
    for (var i = 0; i < t.length; i++) {
      var c = t[i], before = t[i - 1] || " ", after = t[i + 1] || " ", quote = /["'“”„‘’‚«»‹›]/.test(c);
      var first = quote ? (/[\s([{–—-]/.test(before) || (i && open[open.length - 1] === i - 1)) && /\S/.test(after) && !(/[–—-]/.test(before) && /[\s.,:;!?…\u060c)\]}'"“”‘’«»‹›]/.test(after)) : /[([{]/.test(c);
      if (first) {
        if (open.length === 63) break;
        open.push(i);
        continue;
      }
      // (one between letters is a Hebrew abbreviation's or an apostrophe, one after a blank nobody's)
      var half = quote && (/\s/.test(before) || /[\p{L}\p{N}]/u.test(after)) ? "" : SHUTS[c];
      if (!half) continue;
      var k = open.length - 1;
      while (k >= 0 && half.indexOf(t[open[k]]) < 0) k--;
      if (k < 0) continue;
      out[i] = open[k];
      out[open[k]] = i;
      open.length = k;
    }
    return out;
  }

  /** Where the signs `re` that end `t` before `b` begin (not before `a`). */
  function ends(t, a, b, re) {
    while (b > a && re.test(t[b - 1])) b--;
    return b;
  }

  /** `b` without the blanks and the opening brackets and quotes before it, the signs after a blank and the pictures. */
  function back(t, a, b, twin) {
    for (;;) {
      var i = b;
      // (a sign that shuts what the part itself opens is the part's: „Mail“)
      while (i > a && /[\s([{“„«»‹›‘‚]/.test(t[i - 1]) && !(twin[i - 1] >= a && twin[i - 1] < i - 1) && !(/[»›]/.test(t[i - 1]) && !/\s/.test(t[i - 2] || " "))) i--;
      if (i === b) {
        var j = ends(t, a, b, /[-–—=+|&<>,;:•·\u060c←-⇿]/), m;
        if (j < b && j > a && /\s/.test(t[j - 1])) i = j;
        else if ((m = LAST.exec(t.slice(Math.max(a, b - 32), b)))) i = b - m[0].length;
      }
      if (i === b) return b;
      b = i;
    }
  }

  /** Adds to `out` what stands apart in `s`, a line running to `dir` ("rtl", "ltr", or "code"), as [from, to, dir]; `at` is where `s` begins. */
  function parts(s, dir, at, out) {
    if (!ANY.test(s)) return;
    if (dir !== "rtl") {
      s.replace(dir === "code" ? IN_CODE : IN_LTR, function (m, i) {
        if (typeof i !== "number") i = arguments[arguments.length - 2];
        if (m[0] === "`") return parts(m.slice(1, -1), "code", at + i + 1, out);
        var open = /^(?:[“„«‹]|[\s([{<–—-]?["'‘‚»›])/.exec(m);
        if (open) {
          if (!ANY.test(m)) return;
          var own = side(m) || "ltr", in_ = i + open[0].length;
          if (own === "rtl") out.push([at + in_, at + i + m.length - 1, "rtl"]);
          return parts(m.slice(open[0].length, -1), own, at + in_, out);
        }
        if (!ANY.test(m)) return;
        var way = side(m) === "rtl" ? "rtl" : "ltr";
        out.push([at + i, at + i + m.length, way]);
        if (way === "rtl" && NUMBERS.test(m)) parts(m, way, at + i, out);
      });
      return;
    }
    // `t`: every right-to-left letter as one and the same, and what holds some but is no part of the sentence without any
    var t = s.replace(IN_RTL, function (m) {
      var n = m.length;
      if (!ANY.test(m)) return m;
      var i = arguments[arguments.length - 2];
      if (m[0] === "`") return new Array(n + 1).join("x");
      if (/^[“„«‹]/.test(m)) {
        if (side(m) === "ltr") return new Array(n + 1).join("x");
        parts(m.slice(1, -1), "rtl", at + i + 1, out);
        return same(n);
      }
      var p = PATH.exec(m);
      if (!p || !pathlike(p[2])) return m;
      // (the signs that end it may be the sentence's)
      var end = ends(m, m.length - p[2].length, m.length, /[.,:;!?\u2026\u060c)\]}'"]/);
      return p[1] + new Array(end - p[1].length + 1).join("x") + m.slice(end);
    }).replace(LETTERS, function (m) { return same(m.length); });
    var twin = twins(t);
    // (a bracket or a quote whose other half stands outside a part is the line's: the part ends there)
    var cut = function (from, end, each) {
      for (var i = from, j = from; j <= end; j++) {
        if (j < end && !(twin[j] < from || twin[j] >= end)) continue;
        if (j > i) each(i, j);
        i = j + 1;
      }
    };
    t.replace(/[^\u05d0]+/g, function (m, i) { cut(i, i + m.length, latin); });
    // "50% מ-200 = 100": the amount before "=" goes with the words before it, and what it comes to stands apart from it.
    // (What is worked out, "3 x 4 = 12", is held together, and so is a name with its value.)
    function latin(i, end) {
      for (var is; i > 0 && (is = IS.exec(t.slice(i, end))); i += is[0].length) held(i, i + is[1].length);
      held(i, end);
    }
    function held(i, end) {
      var r = trimmed(t, i, end, twin);
      if (!r) return;
      var x = t.slice(r[0], r[1]);
      var add = function (a, b) {
        out.push([at + a, at + b, "ltr"]);
        parts(s.slice(a, b), "ltr", at + a, out);
      };
      if (LETTER.test(x)) return add(r[0], r[1]);
      // without letters: each amount or sum of a list ("5 %, 20 €") alone,
      var from = 0;
      x.replace(/[.,:;!?…\u060c](?=\s)|$/g, function (m, j) {
        var own = trimmed(t, from ? r[0] + from : i, r[0] + j, twin);
        from = j + m.length;
        if (own) cut(own[0], own[1], function (a, b) {
          var one = b - a === own[1] - own[0] ? own : trimmed(t, a, b, twin);
          if (one) amount(one[0], one[1]);
        });
      });
      function amount(a, b) {
        var y = t.slice(a, b);
        if (/\p{N}/u.test(y) && SIGN.test(y)) return add(a, b);
        // and the numbers, as they were written ("-500", "2026-12-24", "1 500", "١٬٢٠٠٫٥٠")
        y.replace(/((?:^|[\s(])[-−])?\p{N}+(?:[.,:'’ \u00a0\u2009\u202f\u066b\u066c–-]\p{N}+)*/gu, function (n, sign, k) {
          var from = a + k + (/^[\s(]/.test(n) ? 1 : 0), to = a + k + n.length;
          if (!/[^\p{N}\s]|\p{N}\s\p{N}/u.test(n)) return;
          // (the percent sign stays where the browser puts it: beside Persian digits it runs with them)
          if (/[\u06f0-\u06f9]/.test(t[to - 1]) && t[to] === "\u066a") to++;
          add(from, to);
        });
      }
    }
  }

  /** Where the names `names` (a conversation's title, a run's label) stand in the line `t`, as [from, to]: whole words only, and not in quotation marks, which hold a name together already. */
  function named(t, names) {
    var out = [], seen = Object.create(null), far = 0;
    (names || []).forEach(function (n) {
      n = String(n == null ? "" : n);
      if (seen[n] || !ANY.test(n)) return;
      seen[n] = true;
      for (var i = t.indexOf(n); i >= 0; i = t.indexOf(n, i + n.length)) {
        if (!EDGE.test(t.charAt(i - 1)) && !EDGE.test(t.charAt(i + n.length))) out.push([i, i + n.length]);
      }
    });
    out.sort(function (x, y) { return x[0] - y[0] || y[1] - x[1]; });
    // (one that begins before all those before it have ended is none; in one pass, for a text can have hundreds)
    return out.filter(function (r) {
      var free = far <= r[0];
      far = Math.max(far, r[1]);
      return free;
    });
  }

  /** What stands apart in the lines of `s`, from the first to the last, the outer before the inner. `plain`: `s` with what doesn't count for a line's direction as blanks; `turned(from, to)` is told each line that runs from the right. */
  function all(s, as, plain, turned, held) {
    var out = [], at = 0;
    s.split("\n").forEach(function (l) {
      if (ANY.test(l)) {
        // (in a call, a text of several lines is set in by two blanks: prose)
        var own = as && !(as === "call" && /^ {2}/.test(l)) ? as : way(plain ? plain.slice(at, at + l.length) : l) || way(l);
        var said = own === "label" && ANSWERED.exec(l), end = at + l.length;
        var mine = own === "label" && held ? held.filter(function (r) { return r[0] >= at && r[1] <= end; }) : [];
        l = l.split(SITE).join(own === "rtl" ? "\u05d0" : "x");
        if (mine.length) {
          // a name runs as it does where it stands alone; what is before and after it, as in any line
          var from = at;
          mine.concat([[end, end]]).forEach(function (r) {
            parts(s.slice(from, r[0]), "ltr", from, out);
            var n = s.slice(r[0], r[1]), its = side(n) === "rtl" ? "rtl" : "ltr";
            if (n) out.push([r[0], r[1], its]);
            parts(n, its, r[0], out);
            from = r[1];
          });
        } else if (said && side(said[1]) === "rtl") {
          out.push([at + 10, at + 10 + said[1].length, "rtl"]);
          parts(said[1], "rtl", at + 10, out);
        } else {
          var done = own === "rtl" && DONE.exec(l), n = done ? done[0].length : 0;
          if (n) out.push([at + n - 3, at + n, "ltr"]);
          parts(l.slice(n), own === "rtl" || own === "code" ? own : own === "shell" || SHELL.test(l) ? "code" : "ltr", at + n, out);
        }
        if (turned && own === "rtl") turned(at, at + l.length);
      }
      at += l.length + 1;
    });
    return out.sort(function (x, y) { return x[0] - y[0] || y[1] - x[1]; });
  }

  /** The text in `e` piece by piece: { node, from, to, whole }. What stands apart already (a link, code, a character's code) is one piece. */
  function pieces(e) {
    var list = [], opts = [], s = "", plain = "", site = "x";
    (function walk(p) {
      for (var n = p.firstChild; n; n = n.nextSibling) {
        var len = n.nodeType === 3 || n.nodeType === 1 ? n.textContent.length : 0;
        if (!len) continue;
        if (n.nodeType === 3) {
          list.push({ node: n, from: s.length, to: s.length + len });
          s += n.data;
          plain += n.data;
        } else if (/^(?:A|CODE|PRE|BDI)$/.test(n.tagName) || n.classList.contains("spelled") || n.classList.contains("host")) {
          var kind = n.tagName === "PRE" ? "\n" : /^(?:A|BDI)$/.test(n.tagName) && side(n.textContent) === "rtl" ? "\u05d0" : n.classList.contains("host") ? site : "x";
          // (the site's name after a right-to-left link stays with that link: in the run the link ends, or by itself, not with a Latin word after it)
          if (n.tagName === "A") site = kind === "x" ? "x" : JOINS.test(s.slice(-80)) ? "\u05d0" : SITE;
          if (n.tagName === "A") name(n, true);
          else if (n.tagName === "CODE" || n.tagName === "PRE") text(n, "code");
          list.push({ node: n, from: s.length, to: s.length + len, whole: true });
          s += new Array(len + 1).join(kind);
          plain += new Array(len + 1).join(kind === "\n" ? "\n" : " ");
        } else {
          if (n.classList.contains("opt")) opts.push([s.length, n]);
          walk(n);
        }
      }
    })(e);
    return { list: list, opts: opts, text: s, plain: plain };
  }

  /** `e` with what stands apart in it in a <bdi> each. `names`: the names that stand in it, a label's line: each in one of its own. */
  function text(e, as, names) {
    if (!ANY.test(e.textContent) || e.tagName === "OPTION" || e.tagName === "TEXTAREA") return e;
    var got = pieces(e), list = got.list;
    // (no rule of a stylesheet is needed for it: with letters of one direction alone nothing changes)
    if (!as || as === "call") {
      e.style.unicodeBidi = "plaintext";
      e.style.textAlign = "start";
    }
    var turned = [];
    // (lines and words both come from the first to the last)
    var next = 0, turn = function (from, to) {
      for (; next < got.opts.length && got.opts[next][0] < to; next++) if (got.opts[next][0] >= from) turned.push(got.opts[next][1]);
    };
    var where = function (at) {
      var lo = 0, hi = list.length - 1;
      while (lo < hi) {
        var mid = (lo + hi) >> 1;
        if (list[mid].to <= at) lo = mid + 1;
        else hi = mid;
      }
      return lo;
    };
    // a place in the middle of a piece of text parts it in two
    var parted = function (at) {
      var i = where(at), x = list[i];
      if (at <= x.from || at >= x.to || x.whole) return;
      list.splice(i + 1, 0, { node: x.node.splitText(at - x.from), from: at, to: x.to });
      x.to = at;
    };
    // a line of links alone: the browser passes over what stands apart, so the first link is let in for the line to run its way
    var lead = function (from, to) {
      if (way(got.plain.slice(from, to))) return;
      for (var i = where(from); i < list.length && list[i].from < to; i++) {
        if (list[i].whole && list[i].node.dir === "rtl") {
          list[i].node.style.unicodeBidi = "normal";
          return;
        }
      }
    };
    var range = null;
    all(got.text, as, got.plain, function (from, to) { turn(from, to); if (!as || as === "call") lead(from, to); }, named(e.textContent, names)).reverse().forEach(function (w) {
      parted(w[1]);
      parted(w[0]);
      var i = where(w[0]), j = where(w[1] - 1), a = list[i].node, b = list[j].node;
      if (list[i].from !== w[0] || list[j].to !== w[1] || (i === j && a.tagName === "BDI")) return;
      // an element that begins or ends with it goes along whole
      while (a !== b && !a.previousSibling && a.parentNode !== e && !a.parentNode.contains(b)) a = a.parentNode;
      while (a !== b && !b.nextSibling && b.parentNode !== e && !b.parentNode.contains(a)) b = b.parentNode;
      var box = document.createElement("bdi");
      box.dir = w[2];
      // (an argument's name before its value: a box, or the browser puts the line to the right for its letters)
      // (and so a done task's mark: its letter counts for the browser, also in here)
      if ((as === "call" && w[2] === "rtl" && (!w[0] || got.text[w[0] - 1] === "\n")) || (w[2] === "ltr" && marked(got.text, w))) box.style.display = "inline-block";
      // (a range is slow in a long text: only where it takes parts of two elements)
      if (a.parentNode === b.parentNode) {
        a.before(box);
        while (box.lastChild !== b) box.append(box.nextSibling);
      } else {
        range = range || document.createRange();
        range.setStartBefore(a);
        range.setEndAfter(b);
        box.append(range.extractContents());
        range.insertNode(box);
      }
      list.splice(i, j - i + 1, { node: box, from: w[0], to: w[1], whole: true });
    });
    // (a word kept whole is a box of its own: it runs as its line does)
    turned.forEach(function (o) { if (!o.closest("bdi")) o.dir = "rtl"; });
    return e;
  }

  /** A name on its own. `flows`: it is a link in a text, and stands where the text puts it. */
  function name(e, flows) {
    var own = side(e.textContent);
    if (own !== "rtl") {
      e.removeAttribute("dir");
      return text(e, "label");
    }
    e.dir = "rtl";
    if (!flows) e.style.textAlign = "left";
    return text(e, "rtl");
  }

  /** `e`'s words, where they begin with a right-to-left letter, in an element of their own: `e` itself, and what its stylesheet puts before them, stay as they are. */
  function apart(e) {
    if (!e || side(e.textContent) !== "rtl") return e && text(e, "label");
    var box = document.createElement("bdi");
    while (e.firstChild) box.append(e.firstChild);
    name(box, true);
    e.append(box);
    return e;
  }

  /** `s` with what stands apart in it between the characters that say so (they are in no text a person copies: tooltips and the like). `names` as for `text`. */
  function line(s, as, names) {
    s = String(s == null ? "" : s);
    if (!ANY.test(s)) return s;
    if (as === "name") return side(s) === "rtl" ? "\u2067" + line(s, "rtl") + "\u2069" : line(s);
    var marks = [];
    all(s, as || "label", null, null, named(s, names)).forEach(function (w, i) {
      marks.push([w[0], 1, w[2] === "rtl" ? "\u2067" : "\u2066", i], [w[1], 0, "\u2069", i]);
    });
    // (put in from the last to the first: of those at one place the outer opens first and closes last)
    marks.sort(function (x, y) { return y[0] - x[0] || y[1] - x[1] || (x[1] ? y[3] - x[3] : x[3] - y[3]); });
    marks.forEach(function (m) { s = s.slice(0, m[0]) + m[2] + s.slice(m[0]); });
    return s;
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
  function piece(cls, text) {
    var e = document.createElement("span");
    e.className = cls;
    if (text) e.textContent = text;
    return e;
  }
  function paths(e, asIs) {
    [].slice.call(e.childNodes).forEach(function (n) {
      if (n.nodeType !== 3 || !/[-/]/.test(n.data)) return;
      n.data.split(/(\s+)/).forEach(function (w) {
        // ("~/" and a slash that begins the word stay with the first name)
        var parts = !asIs && w.split("/").length > 2 && w.match(/^[~.`"'(]*\/+[^/]+\/*|[^/]+\/*/g);
        (parts || [w]).forEach(function (s, i) {
          if (i) e.insertBefore(document.createElement("wbr"), n);
          var from = 0;
          OPTION.lastIndex = 0;
          for (var m; (m = OPTION.exec(s)); ) {
            // (what closes one may stand before the next)
            var to = OPTION.lastIndex--;
            if (hyphen(m)) continue;
            e.insertBefore(document.createTextNode(s.slice(from, to - m[2].length)), n);
            var option = e.insertBefore(piece("opt"), n);
            m[2].split(DASHES).forEach(function (t, j) {
              if (t) option.append(j % 2 ? piece("dash", t) : document.createTextNode(t));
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

  globalThis.bidi = { text: text, name: name, apart: apart, line: line, side: side, call: call, all: all, paths: paths };
})();
