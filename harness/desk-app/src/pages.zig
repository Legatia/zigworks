//! The app's own pages, shown while there's no desk to show.
const std = @import("std");

const bridge = @import("bridge.zig");
const setup = @import("setup.zig");

/// The desk's display face (harness/src/desk/fonts), in the two weights
/// these pages use: carried in the page, which loads nothing.
const chakra_600 = @embedFile("chakra_petch_600");
const chakra_700 = @embedFile("chakra_petch_700");

pub const Screen = enum { setup, down, connecting };

/// The "Set up" screen's state: before harness was ever set up (`first`),
/// or opened from "Provider and key…" (`change`).
pub const Mode = enum { first, change };

pub const View = struct {
    mode: Mode = .first,
    form: setup.Form = .{},
    /// Its steps are running: Continue waits, and nothing on the form is
    /// changed meanwhile.
    busy: bool = false,
    /// "Provider and key": whether the private model is the screen's to
    /// edit (setup.privateOwned); when it isn't, `private_in_use`
    /// (`[model] private_model` as config.ini has it) is shown as it is.
    private_owned: bool = true,
    private_in_use: []const u8 = "",
    /// The owner's theme (`[desk] theme`), on every screen.
    theme: bridge.Theme = .system,
};

/// The owner's theme as HOME/config.ini has it now; the system's when the
/// file or the line isn't there. Null when the file can't be read: what is
/// known already stays.
pub fn ownTheme(io: std.Io, a: std.mem.Allocator, home: []const u8) ?bridge.Theme {
    const p = std.fs.path.join(a, &.{ home, "config.ini" }) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(1 << 20)) catch |e|
        return if (e == error.FileNotFound) .system else null;
    return bridge.themeOfConfig(text);
}

/// The script that gives the page on screen another theme, with nothing
/// else on it touched.
pub fn retheme(theme: bridge.Theme) [:0]const u8 {
    return switch (theme) {
        inline else => |th| "document.documentElement.setAttribute(\"data-theme\", \"" ++ @tagName(th) ++ "\");",
    };
}

/// The page for `screen`, with `note` under it; the setup page shows
/// `view`'s form and the data folder. Each is in `view`'s theme from its
/// first frame. Text is escaped. Nothing is loaded from anywhere.
pub fn html(a: std.mem.Allocator, screen: Screen, note: []const u8, home: []const u8, view: View) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.print(a, "<!doctype html>\n<html lang=\"en\" data-theme=\"{t}\">\n", .{view.theme});
    try out.appendSlice(a, head);
    try fontFace(&out, a, "600", chakra_600);
    try fontFace(&out, a, "700", chakra_700);
    try out.appendSlice(a, style);
    switch (screen) {
        .setup => return setupPage(a, &out, note, home, view),
        .down => try out.appendSlice(a, "<h1>harness isn't running</h1>\n<button id=\"start\" type=\"button\">Start harness</button>\n"),
        .connecting => try out.appendSlice(a, "<h1 class=\"live\">Connecting…</h1>\n"),
    }
    if (note.len > 0) {
        // what failed is an alert; what the app is still trying is a status
        try out.appendSlice(a, if (screen == .down) "<p class=\"note\" id=\"note\" role=\"alert\">" else "<p class=\"note\" id=\"note\" role=\"status\">");
        try escape(&out, a, note);
        try out.appendSlice(a, "</p>\n");
    }
    try out.appendSlice(a, "</main>\n");
    if (screen == .down) try out.appendSlice(a, start_script);
    try out.appendSlice(a, "</body>\n</html>\n");
    return out.toOwnedSlice(a);
}

/// One weight of Chakra Petch as a rule of the page's own style sheet.
fn fontFace(out: *std.ArrayList(u8), a: std.mem.Allocator, weight: []const u8, woff2: []const u8) !void {
    try out.appendSlice(a, "@font-face { font-family: \"Chakra Petch\"; font-style: normal; font-weight: ");
    try out.appendSlice(a, weight);
    try out.appendSlice(a, "; font-display: block; src: url(data:font/woff2;base64,");
    const encoder = std.base64.standard.Encoder;
    _ = encoder.encode(try out.addManyAsSlice(a, encoder.calcSize(woff2.len)), woff2);
    try out.appendSlice(a, ") format(\"woff2\"); }\n");
}

/// A field of the form a failing line can be about.
const Field = enum { model, url, pmodel, purl };

/// The field `note` is about: when `note` is setup.problem's line for this
/// form, the field whose mending takes that line away. Null for a step's
/// own line.
fn atFault(f: setup.Form, note: []const u8) ?Field {
    const why = setup.problem(f) orelse return null;
    if (!std.mem.eql(u8, why, note)) return null;
    for ([_]Field{ .model, .url, .pmodel, .purl }) |field| {
        var mended = f;
        switch (field) {
            .model => mended.model = "m",
            .url => mended.url = "https://a",
            .pmodel => mended.private_model = "m",
            .purl => mended.private_url = "https://a",
        }
        const then = setup.problem(mended) orelse return field;
        if (!std.mem.eql(u8, then, why)) return field;
    }
    return null;
}

fn is(fault: ?Field, field: Field) bool {
    return if (fault) |x| x == field else false;
}

/// A field's state, as its attributes: the bar of its http:// warning, the
/// mark of the failing line, what describes it to a screen reader (what it
/// belongs to, its warning while shown, the failing line), and off while
/// the steps run.
const FieldState = struct {
    off: bool = false,
    bad: bool = false,
    risk: bool = false,
    by: [3]?[]const u8 = .{ null, null, null },
};

fn fieldState(out: *std.ArrayList(u8), a: std.mem.Allocator, s: FieldState) !void {
    if (s.risk) try out.appendSlice(a, " class=\"risk\"");
    if (s.bad) try out.appendSlice(a, " aria-invalid=\"true\"");
    var any = false;
    for (s.by) |by| if (by) |id| {
        try out.appendSlice(a, if (any) " " else " aria-describedby=\"");
        try out.appendSlice(a, id);
        any = true;
    };
    if (any) try out.appendSlice(a, "\"");
    if (s.off) try out.appendSlice(a, " disabled");
}

/// "Set up" (or "Provider and key"): Provider, Model, Address (omnigate and
/// Other), Format (Other), [Continue]. The key isn't asked for here: the
/// app asks for it in a field of its own, outside the page. "Provider and
/// key" also has the private model: a server that takes no key; its group
/// is a column of its own beside the first in a window as wide as the
/// app's.
fn setupPage(a: std.mem.Allocator, out: *std.ArrayList(u8), note: []const u8, home: []const u8, view: View) ![]u8 {
    const f = view.form;
    const e = setup.entry(f.provider);
    const off: []const u8 = if (view.busy) " disabled" else "";
    var fault = atFault(f, note);
    // (a field that isn't on this page can't be marked)
    if ((is(fault, .pmodel) or is(fault, .purl)) and (view.mode == .first or !view.private_owned)) fault = null;
    const plain = e.address and setup.plainRemote(f.url);
    try out.appendSlice(a, if (view.mode == .first) "<h1>Set up</h1>\n" else "<h1>Provider and key</h1>\n");
    try out.appendSlice(a, "<form id=\"setup\"");
    if (view.mode == .change) try out.appendSlice(a, " class=\"two\"");
    if (view.busy) try out.appendSlice(a, " aria-busy=\"true\"");
    // where a key is made, as text (the page opens no links): behind the
    // "i", one provider to a line, no full stop after an address. A bubble is in its row, after its "i",
    // and opens over the form.
    try out.appendSlice(a, " autocomplete=\"off\" novalidate>\n<div class=\"col\">\n<div class=\"row\"><label for=\"provider\">Provider</label>" ++
        "<button class=\"i\" id=\"i-provider\" type=\"button\" aria-label=\"About Provider\" aria-expanded=\"false\" aria-controls=\"bubble-provider\">i</button>" ++
        "<div class=\"bubble\" id=\"bubble-provider\" hidden><p>The key comes from an API account at the provider; a chat subscription is not one.</p>" ++
        "<ul><li>Anthropic: <code>platform.claude.com/settings/keys</code></li><li>OpenAI: <code>platform.openai.com/api-keys</code></li>" ++
        "<li>OpenRouter: <code>openrouter.ai/settings/keys</code></li><li>opencode (OpenCode Zen): <code>opencode.ai/console</code></li>" ++
        "<li>Venice: <code>venice.ai/settings/api</code></li>" ++
        "<li>omnigate and Other: the key your server takes, or none</li></ul></div>");
    try out.print(a, "<select id=\"provider\"{s}>", .{off});
    for (setup.entries) |x| {
        try out.print(a, "<option value=\"{t}\"{s}>", .{ x.id, if (x.id == f.provider) " selected" else "" });
        try escape(out, a, x.label);
        try out.appendSlice(a, "</option>");
    }
    try out.appendSlice(a, "</select></div>\n<div class=\"row\"><label for=\"model\">Model</label><input id=\"model\" value=\"");
    try escape(out, a, f.model);
    try out.appendSlice(a, "\" spellcheck=\"false\" required");
    try fieldState(out, a, .{ .off = view.busy, .bad = is(fault, .model), .by = .{ null, null, if (is(fault, .model)) "note" else null } });
    try out.appendSlice(a, "></div>\n");
    try out.print(a, "<div class=\"row\" id=\"address-row\"{s}>", .{if (e.address) "" else " hidden"});
    try out.appendSlice(a, "<label for=\"url\">Address</label>" ++
        "<button class=\"i\" id=\"i-address\" type=\"button\" aria-label=\"About Address\" aria-expanded=\"false\" aria-controls=\"bubble-address\">i</button>" ++
        "<div class=\"bubble\" id=\"bubble-address\" hidden>Where the provider answers: the part before <code>/messages</code> or " ++
        "<code>/chat/completions</code>, like <code>https://gateway.example.com/v1</code>. For omnigate, its own address. " ++
        "A server of your own that takes no key: leave the key empty.</div>" ++
        "<input id=\"url\" value=\"");
    try escape(out, a, f.url);
    try out.appendSlice(a, "\" spellcheck=\"false\" inputmode=\"url\"");
    try fieldState(out, a, .{ .off = view.busy, .bad = is(fault, .url), .risk = plain, .by = .{ null, if (plain) "warn-address" else null, if (is(fault, .url)) "note" else null } });
    try out.appendSlice(a, "></div>\n");
    try out.print(a, "<div class=\"row\" id=\"api-row\"{s}>", .{if (f.provider == .other) "" else " hidden"});
    try out.print(a, "<label for=\"api\">Format</label><select id=\"api\"{s}><option value=\"openai\"{s}>OpenAI Chat Completions</option>" ++
        "<option value=\"anthropic\"{s}>Anthropic Messages</option></select></div>\n", .{
        off,
        if (f.api == .openai) " selected" else "",
        if (f.api == .anthropic) " selected" else "",
    });
    // a risk to see before Continue: on the page, not behind the "i".
    // "Provider and key" says it under the group's fields, "Set up" beside
    // Continue. Its room is kept while it isn't shown: its coming moves
    // nothing. (On a "Set up" that comes back with a line and no warning,
    // that room is under the line, which is right under Continue then.)
    const warning = "<p class=\"warn\" id=\"warn-address\" role=\"status\"{s}>" ++
        "http:// is not encrypted: what goes to this address, the key included, can be read on the network.</p>\n";
    const warned: []const u8 = if (plain) "" else " hidden";
    if (view.mode == .change) {
        try out.print(a, warning, .{warned});
        try out.print(a, "<div class=\"row check\"><label for=\"replace\"><input id=\"replace\" type=\"checkbox\"{s}{s}>Replace the key</label></div>\n", .{ if (f.replace) " checked" else "", off });
        try out.appendSlice(a, "</div>\n");
        try privateRows(a, out, view, fault);
    }
    const beside = view.mode == .first and (plain or note.len == 0);
    if (view.mode == .first and !beside) try out.print(a, warning, .{warned});
    try out.appendSlice(a, "<p class=\"note\" id=\"note\" role=\"alert\">");
    try escape(out, a, note);
    try out.appendSlice(a, "</p>\n<div class=\"buttons\">");
    if (beside) try out.print(a, warning, .{warned});
    if (view.mode == .change) try out.print(a, "<button id=\"cancel\" class=\"plain\" type=\"button\"{s}>Cancel</button>", .{off});
    // waiting, Continue is off by aria-disabled: the focus stays on it and
    // it says so. A step's own line is read with it.
    try out.appendSlice(a, if (view.busy)
        "<button id=\"continue\" type=\"submit\" aria-disabled=\"true\">Working…</button>"
    else if (note.len > 0 and fault == null)
        "<button id=\"continue\" type=\"submit\" aria-describedby=\"note\">Continue</button>"
    else
        "<button id=\"continue\" type=\"submit\">Continue</button>");
    try out.appendSlice(a, "<span class=\"sr\" id=\"state\" role=\"status\"></span></div>\n");
    // ("Set up" has one group: the line and the buttons are its last rows)
    try out.appendSlice(a, if (view.mode == .first) "</div>\n</form>\n" else "</form>\n");
    try out.appendSlice(a, "<p class=\"home\">Data folder: ");
    try escape(out, a, home);
    try out.appendSlice(a, "</p>\n</main>\n<script>\nvar models = {");
    for (setup.entries, 0..) |x, i| {
        // fixed strings of ours: no quote or backslash in them
        try out.print(a, "{s}\"{t}\":\"{s}\"", .{ if (i > 0) "," else "", x.id, x.model });
    }
    try out.appendSlice(a, "};\nvar addressed = {");
    for (setup.entries, 0..) |x, i| try out.print(a, "{s}\"{t}\":{}", .{ if (i > 0) "," else "", x.id, x.address });
    try out.appendSlice(a, "};\n");
    try out.appendSlice(a, setup_script);
    try out.appendSlice(a, "</script>\n</body>\n</html>\n");
    return out.toOwnedSlice(a);
}

/// "Private model": the model of a server of one's own that answers private
/// conversations. What it is sits behind the "i"; what crosses the network
/// unencrypted is said on the page. One that config.ini set another way is
/// shown and not edited.
fn privateRows(a: std.mem.Allocator, out: *std.ArrayList(u8), view: View, fault: ?Field) !void {
    const f = view.form;
    const off: []const u8 = if (view.busy) " disabled" else "";
    try out.appendSlice(a, "<div class=\"col\">\n<div class=\"group\"><h2 id=\"private-title\">Private model</h2>" ++
        "<button class=\"i\" id=\"i-private\" type=\"button\" aria-label=\"About Private model\" aria-expanded=\"false\" aria-controls=\"bubble-private\">i</button>" ++
        "<div class=\"bubble\" id=\"bubble-private\" hidden>Answers the conversations set to private with <code>/private on</code>; " ++
        "no other model is sent them. A server of your own that takes no key, like Ollama at <code>http://127.0.0.1:11434/v1</code>. " ++
        "With no model here, private conversations go to the model above. A provider that takes a key is set in config.ini.</div></div>\n");
    if (!view.private_owned) {
        try out.appendSlice(a, "<p class=\"fixed\">Model: ");
        if (view.private_in_use.len > 0) {
            try out.appendSlice(a, "<code>");
            try escape(out, a, view.private_in_use);
            try out.appendSlice(a, "</code>, set in config.ini.</p>\n");
        } else try out.appendSlice(a, "none, set in config.ini.</p>\n");
        try out.appendSlice(a, "</div>\n");
        return;
    }
    const plain = std.mem.trim(u8, f.private_model, " \t\r\n").len > 0 and setup.plainRemote(f.private_url);
    try out.appendSlice(a, "<div class=\"row\"><label for=\"pmodel\">Model</label><input id=\"pmodel\" value=\"");
    try escape(out, a, f.private_model);
    try out.appendSlice(a, "\" placeholder=\"None\" spellcheck=\"false\"");
    try fieldState(out, a, .{ .off = view.busy, .bad = is(fault, .pmodel), .by = .{ "private-title", null, if (is(fault, .pmodel)) "note" else null } });
    try out.appendSlice(a, "></div>\n<div class=\"row\"><label for=\"purl\">Address</label><input id=\"purl\" value=\"");
    try escape(out, a, f.private_url);
    try out.appendSlice(a, "\" spellcheck=\"false\" inputmode=\"url\"");
    try fieldState(out, a, .{ .off = view.busy, .bad = is(fault, .purl), .risk = plain, .by = .{ "private-title", if (plain) "warn-private" else null, if (is(fault, .purl)) "note" else null } });
    try out.appendSlice(a, "></div>\n");
    try out.print(a, "<div class=\"row\"><label for=\"papi\">Format</label><select id=\"papi\" aria-describedby=\"private-title\"{s}><option value=\"openai\"{s}>OpenAI Chat Completions</option>" ++
        "<option value=\"anthropic\"{s}>Anthropic Messages</option></select></div>\n", .{
        off,
        if (f.private_api == .openai) " selected" else "",
        if (f.private_api == .anthropic) " selected" else "",
    });
    // a risk to see before Continue: on the page, its room kept
    try out.print(a, "<p class=\"warn\" id=\"warn-private\" role=\"status\"{s}>" ++
        "http:// is not encrypted: what is said in a private conversation can be read on the network on its way to this address.</p>\n", .{
        if (plain) "" else " hidden",
    });
    try out.appendSlice(a, "</div>\n");
}

/// The form's own behaviour. Each provider keeps its model: the one the
/// page came with, or what was typed for it; a provider met for the first
/// time brings its usual one, unless the owner's own text is in the field.
/// An http:// warning comes without moving anything, and not while the
/// address typed may still become this computer's. Continue posts the form
/// to the app, which runs the steps and shows the page again; meanwhile
/// nothing on the form is changed.
const setup_script =
    \\function post(m) {
    \\  var w = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness;
    \\  if (w) w.postMessage(m);
    \\  else if (window.chrome && window.chrome.webview) window.chrome.webview.postMessage(m);
    \\}
    \\// the host of an http:// address, as setup.plainRemote reads it; "" when it is not one
    \\function plainHost(u) {
    \\  u = u.trim();
    \\  if (u.indexOf("http://") !== 0) return "";
    \\  var h = u.slice(7).split(/[\/?#]/)[0];
    \\  h = h.slice(h.lastIndexOf("@") + 1);
    \\  if (h.charAt(0) === "[") { var j = h.indexOf("]"); return j < 0 ? h : h.slice(0, j + 1); }
    \\  return h.split(":")[0];
    \\}
    \\// setup.plainRemote's rule: http:// and not this computer
    \\function plainRemote(u) {
    \\  var h = plainHost(u);
    \\  if (h === "") return false;
    \\  var l = h.toLowerCase();
    \\  if (l === "localhost" || /\.localhost$/.test(l) || h === "[::1]") return false;
    \\  return !/^127\.\d+\.\d+\.\d+$/.test(h);
    \\}
    \\// while an address is typed: a host that may still become this computer's (127.0.0.1, localhost, [::1])
    \\function mayBeLocal(u) {
    \\  var l = plainHost(u).toLowerCase();
    \\  return /(^|\.)(l|lo|loc|loca|local|localh|localho|localhos|localhost)$/.test(l) || /^(1|12|127(\.\d*){0,3})$/.test(l) || "[::1]".indexOf(l) === 0;
    \\}
    \\(function () {
    \\  var $ = function (id) { return document.getElementById(id); };
    \\  var form = $("setup"), provider = $("provider"), model = $("model"), url = $("url"), api = $("api");
    \\  var pmodel = $("pmodel"), purl = $("purl"), papi = $("papi"), replace = $("replace");
    \\  var cancel = $("cancel"), go = $("continue");
    \\  var fields = [provider, model, url, api, replace, pmodel, purl, papi].filter(Boolean);
    \\  var busy = form.getAttribute("aria-busy") === "true";
    \\  // what describes a field to a screen reader, kept right as a warning or the failing line comes and goes
    \\  function describe(f, id, on) {
    \\    var ids = (f.getAttribute("aria-describedby") || "").split(" ").filter(function (x) { return x && x !== id; });
    \\    if (on) ids.push(id);
    \\    if (ids.length) f.setAttribute("aria-describedby", ids.join(" "));
    \\    else f.removeAttribute("aria-describedby");
    \\  }
    \\  // a value longer than its field ends in an ellipsis: the whole of it is the field's tooltip then
    \\  function fit(f) { f.title = f.scrollWidth > f.clientWidth ? f.value : ""; }
    \\  [model, url, pmodel, purl].forEach(function (f) {
    \\    if (!f) return;
    \\    fit(f);
    \\    f.addEventListener("input", function () { fit(f); });
    \\  });
    \\  // the focus, set by the page: without its ring (after a press of the mouse) it scrolls nothing under the hand;
    \\  // with it, what is not wholly in the window is brought to its middle
    \\  function to(e) {
    \\    e.focus({preventScroll: true});
    \\    var r = e.getBoundingClientRect();
    \\    if (e.matches(":focus-visible") && (r.top < 0 || r.bottom > window.innerHeight)) e.scrollIntoView({block: "center"});
    \\  }
    \\  // a key held down is one press: its repeats go past no warning, flip no bubble and lose nothing typed
    \\  document.addEventListener("keydown", function (ev) {
    \\    if (!ev.repeat || (ev.key !== "Enter" && ev.key !== "Escape")) return;
    \\    ev.preventDefault();
    \\    ev.stopPropagation();
    \\  }, true);
    \\  // the second press of a double press does nothing on another control than the first was on (the page may have
    \\  // scrolled for a bubble or a warning meanwhile), and nothing at all after a first on an "i"
    \\  var hit = null, stray = false;
    \\  function second(ev) {
    \\    if (ev.type === "mousedown" && ev.detail < 2) hit = ev.target;
    \\    if (ev.type === "mousedown") stray = ev.detail > 1 && (ev.target !== hit || !!hit.closest(".i"));
    \\    if (stray && ev.detail > 1) { ev.preventDefault(); ev.stopPropagation(); }
    \\  }
    \\  document.addEventListener("mousedown", second, true);
    \\  document.addEventListener("click", second, true);
    \\  // the "i" bubbles: one open at a time, over the form
    \\  var shown = null, pressedIn = false;
    \\  function shut(refocus) {
    \\    var s = shown;
    \\    if (!s) return;
    \\    shown = null;
    \\    s.b.hidden = true;
    \\    clocks(false);
    \\    s.i.setAttribute("aria-expanded", "false");
    \\    var at = document.activeElement;
    \\    if (refocus && (!at || at === document.body)) to(s.i);
    \\  }
    \\  // whether the open bubble lies over `w`: it can't be read then
    \\  function covered(w) {
    \\    if (!shown) return false;
    \\    var r = w.getBoundingClientRect(), b = shown.b.getBoundingClientRect();
    \\    return b.top < r.bottom && b.bottom > r.top && b.left < r.right && b.right > r.left;
    \\  }
    \\  function clocks(over) { [warn, pwarn].forEach(function (x) { if (x) x.clock(over); }); }
    \\  // An http:// warning comes at once when its field is left or set from outside, after a pause while the
    \\  // address is typed, and not while what is typed may still become this computer's; it goes at once.
    \\  // Its room is kept on the page, so its coming moves nothing.
    \\  function watch(w, f, due) {
    \\    var timer = 0, since = w.hidden ? 0 : Infinity, seen = false;
    \\    // (counted from the first frame that shows it: a hidden window draws none; and anew where the window is hidden
    \\    // before its second is over)
    \\    function count() { if (since === Infinity && !covered(w)) since = Date.now(); }
    \\    if (!w.hidden) requestAnimationFrame(count);
    \\    document.addEventListener("visibilitychange", function () {
    \\      if (!document.hidden || Date.now() - since >= 1000) return;
    \\      since = Infinity;
    \\      requestAnimationFrame(count);
    \\    });
    \\    function show(yes) {
    \\      clearTimeout(timer);
    \\      if (w.hidden !== yes) return;
    \\      w.hidden = !yes;
    \\      since = Infinity;
    \\      requestAnimationFrame(count);
    \\      seen = false;
    \\      f.classList[yes ? "add" : "remove"]("risk");
    \\      describe(f, w.id, yes);
    \\      // (written again, so a screen reader says it as it comes)
    \\      if (yes) w.textContent = w.textContent;
    \\    }
    \\    function look(ev) {
    \\      if (!due()) return show(false);
    \\      if (!w.hidden) return;
    \\      if (!(ev && ev.type === "input" && document.activeElement === ev.target)) return show(true);
    \\      clearTimeout(timer);
    \\      if (!mayBeLocal(f.value)) timer = setTimeout(function () { if (due()) show(true); }, 400);
    \\    }
    \\    // Continue waits for a warning that has only just come (with the page too), and for one that is not wholly in the window (its coming
    \\    // scrolls nothing): it is to be seen first. A press brings it into sight once; the next one goes on
    \\    look.fresh = function () {
    \\      if (!due()) { show(false); return false; }
    \\      show(true);
    \\      var r = w.getBoundingClientRect();
    \\      return Date.now() - since < 1000 || !(seen || (r.top >= 0 && r.bottom <= window.innerHeight));
    \\    };
    \\    // the second a warning is to be seen for is one with nothing over it: a bubble that opens over it within that
    \\    // second stops the count, and it starts again when the bubble goes
    \\    look.clock = function (over) {
    \\      if (!over && since === Infinity) since = Date.now();
    \\      if (over && Date.now() - since < 1000 && covered(w)) since = Infinity;
    \\    };
    \\    look.bring = function () {
    \\      seen = true;
    \\      to(f);
    \\      w.scrollIntoView({block: "nearest"});
    \\    };
    \\    return look;
    \\  }
    \\  var warn = watch($("warn-address"), url, function () { return addressed[provider.value] && plainRemote(url.value); });
    \\  url.addEventListener("input", warn);
    \\  url.addEventListener("blur", warn);
    \\  // each provider keeps its model: what the page came with, or what was typed for it
    \\  var kept = {}, at = provider.value, own = false;
    \\  model.addEventListener("input", function () { own = true; });
    \\  provider.addEventListener("change", function () {
    \\    var p = provider.value, m = model.value;
    \\    var usual = m.trim() === "" || m === models[at];
    \\    if (usual) delete kept[at];
    \\    else kept[at] = {m: m, own: own};
    \\    // back at a provider: the model it had. A new one: its usual model, unless the owner's own text is in the field
    \\    if (kept[p]) { model.value = kept[p].m; own = kept[p].own; }
    \\    else if (usual || !own) { model.value = models[p]; own = false; }
    \\    at = p;
    \\    $("address-row").hidden = !addressed[p];
    \\    $("api-row").hidden = p !== "other";
    \\    if (!addressed[p] && shown && shown.i === $("i-address")) shut(false);
    \\    warn();
    \\    fit(model);
    \\    fit(url);
    \\  });
    \\  function info(name) {
    \\    var i = $("i-" + name), b = $("bubble-" + name);
    \\    if (i) i.addEventListener("click", function (ev) {
    \\      var again = shown && shown.i === i;
    \\      shut(false);
    \\      if (again) return to(i);
    \\      var y = window.scrollY;
    \\      b.classList.remove("pop");
    \\      b.hidden = false;
    \\      b.style.transformOrigin = (i.offsetLeft + i.offsetWidth / 2 - b.offsetLeft) + "px 0";
    \\      i.setAttribute("aria-expanded", "true");
    \\      shown = {i: i, b: b};
    \\      to(i);
    \\      clocks(true);
    \\      // in a short window it can open under the fold. A pointer's press grows it from the "i"; the keyboard shows it at
    \\      // once, and so does a page that had to scroll for it (grown, it would be longer than the page was then)
    \\      b.scrollIntoView({block: "nearest"});
    \\      if (ev.detail > 0 && window.scrollY === y) b.classList.add("pop");
    \\    });
    \\  }
    \\  info("provider");
    \\  info("address");
    \\  info("private");
    \\  // what the form held when the page came
    \\  function values() {
    \\    return JSON.stringify(fields.map(function (f) { return f.type === "checkbox" ? f.checked : f.value; }));
    \\  }
    \\  var first = values();
    \\  // Escape closes an open bubble and puts the focus on its "i". With none open it is Cancel: at once while
    \\  // nothing on the form was changed; after a change it goes to Cancel first, so one key loses nothing typed.
    \\  // (An open list of choices closes on Escape by itself.)
    \\  document.addEventListener("keydown", function (ev) {
    \\    if (ev.key !== "Escape" || ev.isComposing) return;
    \\    if (shown) {
    \\      ev.preventDefault();
    \\      var i = shown.i;
    \\      shut(false);
    \\      to(i);
    \\      return;
    \\    }
    \\    if (!cancel || busy || ev.target.tagName === "SELECT") return;
    \\    ev.preventDefault();
    \\    if (document.activeElement === cancel || values() === first) post({cancel: true});
    \\    else to(cancel);
    \\  });
    \\  // a press outside it or the focus going elsewhere closes it; the focus is not left nowhere.
    \\  // A drag that began in the bubble (picking an address) and ended outside it is no press outside.
    \\  document.addEventListener("mousedown", function (ev) { pressedIn = !!shown && shown.b.contains(ev.target); });
    \\  function away(ev) {
    \\    if (!shown || ev.target === shown.i || shown.b.contains(ev.target)) return;
    \\    if (ev.type === "click" && pressedIn) return;
    \\    shut(ev.type === "click");
    \\  }
    \\  document.addEventListener("click", away);
    \\  document.addEventListener("focusin", away);
    \\  var pwarn = purl ? watch($("warn-private"), purl, function () { return pmodel.value.trim() !== "" && plainRemote(purl.value); }) : null;
    \\  if (purl) {
    \\    purl.addEventListener("input", pwarn);
    \\    purl.addEventListener("blur", pwarn);
    \\    pmodel.addEventListener("input", pwarn);
    \\    pmodel.addEventListener("blur", pwarn);
    \\  }
    \\  if (cancel) cancel.addEventListener("click", function () { if (!busy) post({cancel: true}); });
    \\  form.addEventListener("submit", function (ev) {
    \\    ev.preventDefault();
    \\    if (busy) return;
    \\    // a warning that was not seen yet is shown by this press; the next one goes on
    \\    var a = warn.fresh(), b = pwarn ? pwarn.fresh() : false;
    \\    if (a || b) return (a ? warn : pwarn).bring();
    \\    post({setup: {provider: provider.value, model: model.value, url: url.value, api: api.value, replace: !!(replace && replace.checked),
    \\      private_model: pmodel ? pmodel.value : "", private_url: purl ? purl.value : "", private_api: papi ? papi.value : "openai"}});
    \\    // its steps run: nothing on the form is changed meanwhile, the app takes no Cancel, and Continue says so
    \\    busy = true;
    \\    form.setAttribute("aria-busy", "true");
    \\    go.setAttribute("aria-disabled", "true");
    \\    go.removeAttribute("aria-describedby");
    \\    go.textContent = "Working…";
    \\    $("state").textContent = go.textContent;
    \\    if (cancel) cancel.disabled = true;
    \\    fields.forEach(function (f) { f.disabled = true; });
    \\    to(go);
    \\  });
    \\  // with no failing line the page opens at its top. The focus starts on the field the failing line is about, on an empty
    \\  // Model, else on Continue, which says so while the steps run
    \\  var bad = form.querySelector("[aria-invalid]");
    \\  if (bad) {
    \\    to(bad);
    \\    // the reason goes with the field's mark once it isn't true any more: the field was changed (by its provider too), or is
    \\    // not asked for (its provider has no address, the private Model is empty). Its room stays, so nothing moves
    \\    var was = bad.value.trim();
    \\    var mended = function () { bad.removeAttribute("aria-invalid"); describe(bad, "note", false); $("note").classList.add("old"); };
    \\    bad.addEventListener("input", mended);
    \\    provider.addEventListener("change", function () { if (bad.value.trim() !== was || bad.closest("[hidden]")) mended(); });
    \\    if (bad === purl) pmodel.addEventListener("input", function () { if (pmodel.value.trim() === "") mended(); });
    \\  } else if (!busy && !model.value) to(model);
    \\  else go.focus({preventScroll: true});
    \\  // why the page came back is in sight, in a window of any height
    \\  if ($("note").textContent) $("note").scrollIntoView({block: "nearest"});
    \\  if (busy) setTimeout(function () { $("state").textContent = go.textContent; }, 100);
    \\})();
    \\
;

fn escape(out: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8) !void {
    for (text) |ch| switch (ch) {
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '&' => try out.appendSlice(a, "&amp;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&#39;"),
        else => try out.append(a, ch),
    };
}

/// The page from its <head> to its style sheet's first rules: the two font
/// faces come between this and `style`.
const head =
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\<title>Gweyn Harness</title>
    \\<style>
    \\
;

const style =
    \\/* the desk's own colours, sizes and type (harness/src/desk/desk.css), dark or bright as the owner set it; left to the system,
    \\   by its setting: the bright ones stand here twice, the same */
    \\:root { color-scheme: dark; --bg: #07070D; --fg: #E8E9F3; --muted: #9A9CB8; --soft: #B9BBD3; --field: #0E0F1A; --raised: #14152A;
    \\  --line: #24263A; --line-hi: #3A3D5C; --field-line: #62668F; --accent: #22E5FF; --accent-hi: #9AF3FF; --on-accent: #07070D;
    \\  --alert: #FF4D3D; --bad: #FF8A7D; --display: "Chakra Petch", system-ui, sans-serif; --mono: "JetBrains Mono", ui-monospace, Menlo, Consolas, monospace; }
    \\:root[data-theme="bright"] { color-scheme: light; --bg: #EEF0F6; --fg: #10122B; --muted: #5A5E7C; --soft: #3A3D58; --field: #FFFFFF; --raised: #E3E6F0;
    \\  --line: #CDD1DF; --line-hi: #A4A9C0; --field-line: #7A7F9A; --accent: #006C8A; --accent-hi: #004E66; --on-accent: #FFFFFF;
    \\  --alert: #C4261A; --bad: #B3261A; }
    \\@media (prefers-color-scheme: light) { :root[data-theme="system"] { color-scheme: light; --bg: #EEF0F6; --fg: #10122B; --muted: #5A5E7C; --soft: #3A3D58; --field: #FFFFFF; --raised: #E3E6F0;
    \\  --line: #CDD1DF; --line-hi: #A4A9C0; --field-line: #7A7F9A; --accent: #006C8A; --accent-hi: #004E66; --on-accent: #FFFFFF;
    \\  --alert: #C4261A; --bad: #B3261A; } }
    \\html { scrollbar-gutter: stable both-edges; scroll-padding-block: 16px; }
    \\html, body { margin: 0; height: 100%; background: var(--bg); color: var(--fg);
    \\  font: 14px/1.5 system-ui, -apple-system, "Segoe UI", Roboto, sans-serif; -webkit-font-smoothing: antialiased; }
    \\::selection { background: var(--accent); color: var(--on-accent); }
    \\.sr { position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0 0 0 0); white-space: nowrap; }
    \\/* from the top, at one place on every page: what opens or appears pushes down only, never up */
    \\main { box-sizing: border-box; min-height: 100%; padding: 24px; padding-top: clamp(32px, 50vh - 290px, 18vh); display: flex; flex-direction: column;
    \\  align-items: center; justify-content: flex-start; gap: 24px; text-align: center; }
    \\/* (on whole pixels in a window of any height, where the web view can round: a drawn 1 px edge stays sharp) */
    \\@supports (padding-top: round(1.5px, 1px)) { main { padding-top: round(clamp(32px, 50vh - 290px, 18vh), 1px); } }
    \\h1, h2, button { font-family: var(--display); }
    \\h1 { position: relative; margin: 0; font-size: 19px; line-height: 28px; font-weight: 700; letter-spacing: 0.06em; }
    \\h2 { margin: 0; font-size: 15px; font-weight: 600; letter-spacing: 0.04em; }
    \\p { margin: 0; max-width: 440px; color: var(--muted); word-break: break-word; overflow-wrap: anywhere; }
    \\/* what failed, in the colour the desk says it in: one line is centred under the title, a longer one reads from the left of its column */
    \\main > .note { margin-top: -8px; color: var(--bad); text-align: left; }
    \\.note.old { visibility: hidden; }
    \\code { font: 13px var(--mono); color: var(--fg); }
    \\/* the keyboard's ring, as the desk's: 2 px inside the control's own box, around a small mark; where :focus-visible is not
    \\   known, every focus shows it */
    \\:focus { outline: 2px solid var(--accent); outline-offset: -2px; }
    \\:focus:not(:focus-visible) { outline: none; }
    \\button { position: relative; box-sizing: border-box; min-height: 44px; min-width: 124px; margin: 0; padding: 0 20px; font-size: 13px; font-weight: 700;
    \\  letter-spacing: 0.02em; color: var(--on-accent); background: var(--accent); border: 0; border-radius: 0; cursor: pointer;
    \\  -webkit-appearance: none; appearance: none; transition: transform 120ms cubic-bezier(0.23, 1, 0.32, 1); }
    \\button:not(:disabled):not([aria-disabled="true"]):active { transform: scale(0.97); }
    \\button:disabled, button[aria-disabled="true"] { cursor: default; }
    \\#start { min-width: 160px; }
    \\button.plain { font-weight: 600; color: var(--fg); background: transparent; border: 1px solid var(--field-line); }
    \\button.plain:disabled { color: var(--muted); border-color: var(--line-hi); }
    \\/* waiting (off by aria-disabled, so the focus stays on it): the desk's Send while it is off, with an edge that keeps its shape */
    \\button[aria-disabled="true"] { color: var(--muted); background: var(--raised); }
    \\/* The desk's cut corners (its .cut-s): the button itself is cut, and its edge is one drawn frame that follows the cut, 1 px
    \\   at rest and the keyboard's ring, 2 px, when the focus is on it (2 px in on a filled one). A web view that can't cut such
    \\   a frame keeps a plain border and the ring above. */
    \\button:not(.i) { clip-path: polygon(0 0, calc(100% - 8px) 0, 100% 8px, 100% 100%, 8px 100%, 0 calc(100% - 8px)); }
    \\@supports (clip-path: polygon(evenodd, 0 0, 8px 0, 8px 8px)) {
    \\  button:not(.i) { border: 0; --edge: transparent; }
    \\  button.plain, button[aria-disabled="true"] { --edge: var(--field-line); }
    \\  button.plain:disabled { --edge: var(--line-hi); }
    \\  button:not(.i)::after { content: ""; position: absolute; inset: var(--focus-in, 0px); pointer-events: none; background: var(--focus-edge, var(--edge));
    \\    --w: var(--focus-w, 1px); --co: calc(8px - 0.586 * var(--focus-in, 0px)); --ci: calc(var(--co) - 0.586 * var(--w));
    \\    clip-path: polygon(evenodd, 0 0, calc(100% - var(--co)) 0, 100% var(--co), 100% 100%, var(--co) 100%, 0 calc(100% - var(--co)), 0 0,
    \\      var(--w) var(--w), calc(100% - var(--w) - var(--ci)) var(--w), calc(100% - var(--w)) calc(var(--w) + var(--ci)), calc(100% - var(--w)) calc(100% - var(--w)), calc(var(--w) + var(--ci)) calc(100% - var(--w)), var(--w) calc(100% - var(--w) - var(--ci)), var(--w) var(--w)); }
    \\  button:not(.i):focus { outline: none; --focus-edge: var(--on-accent); --focus-w: 2px; --focus-in: 2px; }
    \\  button.plain:focus, button[aria-disabled="true"]:focus { --focus-edge: var(--accent); --focus-in: 0px; }
    \\  button:not(.i):focus:not(:focus-visible) { --focus-edge: initial; --focus-w: initial; --focus-in: initial; }
    \\}
    \\/* a sign of life, as the desk's card has it: a small square that blinks, beside "Connecting…" and in a button that waits */
    \\@keyframes blink { 50% { opacity: 0.35; } }
    \\h1.live::before, button[aria-disabled="true"]::before { content: ""; width: 6px; height: 6px; background: var(--accent); animation: blink 1.6s steps(2) infinite; }
    \\h1.live::before { position: absolute; right: 100%; top: 50%; margin: -3px 12px 0 0; box-shadow: 0 0 10px var(--accent); }
    \\button[aria-disabled="true"]::before { display: inline-block; margin: 0 10px 1px 0; vertical-align: middle; }
    \\form { width: 100%; max-width: 440px; display: flex; flex-direction: column; gap: 24px; text-align: left; }
    \\/* a group of fields; a second one starts under a rule */
    \\.col { display: flex; flex-direction: column; gap: 12px; min-width: 0; }
    \\.col + .col { padding-top: 12px; border-top: 1px solid var(--line); }
    \\/* a row: its label, the "i" right after it where it has one, then its field; every field starts and ends at the same place */
    \\.row { position: relative; display: flex; align-items: center; gap: 4px 8px; min-height: 44px; }
    \\.row[hidden], .bubble[hidden] { display: none; }
    \\.row > label { flex: none; }
    \\label { color: var(--soft); }
    \\/* One field: a text field and a list are filled and edged one way, drawn by the page so they are the same in every web view.
    \\   A field is the lighter well on its ground in both themes (the desk's --field: #0E0F1A on #07070D, white on #EEF0F6). */
    \\input:not([type=checkbox]), select { -webkit-appearance: none; appearance: none; box-sizing: border-box; min-width: 0; height: 44px; margin: 0; padding: 0 10px;
    \\  font: inherit; color: var(--fg); background-color: var(--field); border: 1px solid var(--field-line); border-radius: 0; text-overflow: ellipsis; }
    \\/* a list's arrow is the desk's chevron, drawn: two strokes */
    \\select { padding-right: 32px; background-repeat: no-repeat; background-size: 5px 5px; background-position: right 17px center, right 12px center;
    \\  background-image: linear-gradient(45deg, transparent calc(50% - 0.8px), var(--muted) calc(50% - 0.8px) calc(50% + 0.8px), transparent calc(50% + 0.8px)),
    \\    linear-gradient(-45deg, transparent calc(50% - 0.8px), var(--muted) calc(50% - 0.8px) calc(50% + 0.8px), transparent calc(50% + 0.8px)); }
    \\.row > input, .row > select { flex: none; width: calc(100% - 106px); margin-left: auto; }
    \\input:not([type=checkbox]):focus, select:focus { border-color: var(--accent); }
    \\::placeholder { color: var(--muted); opacity: 1; }
    \\/* the field the failing line is about, as the desk marks one; with the focus on it the ring is in that colour */
    \\input[aria-invalid="true"], input[aria-invalid="true"]:focus { border-color: var(--bad); outline-color: var(--bad); }
    \\/* while the steps run nothing on the form is changed */
    \\input:disabled, select:disabled { color: var(--muted); -webkit-text-fill-color: var(--muted); border-color: var(--line-hi); opacity: 1; cursor: default; }
    \\/* the address its http:// warning is about: the warning's own bar on its left edge */
    \\input.risk { border-left-color: var(--alert); box-shadow: inset 1px 0 0 var(--alert); }
    \\/* the tick box, as the desk draws it: a square that fills when ticked, the tick two strokes; in a 44 px row, and its words tick it too */
    \\.check > label { display: inline-flex; align-items: center; gap: 10px; min-height: 44px; margin-left: 106px; color: var(--fg); cursor: pointer; }
    \\input[type=checkbox] { position: relative; -webkit-appearance: none; appearance: none; flex: none; box-sizing: border-box; width: 18px; height: 18px; margin: 0; padding: 0;
    \\  color: inherit; background: var(--field); border: 1px solid var(--field-line); border-radius: 0; cursor: pointer;
    \\  transition: transform 120ms cubic-bezier(0.23, 1, 0.32, 1); }
    \\input[type=checkbox]:checked { background: var(--accent); border-color: var(--accent); }
    \\input[type=checkbox]:checked::after { content: ""; position: absolute; left: 5px; top: 1px; width: 5px; height: 10px; border: solid var(--on-accent); border-width: 0 2px 2px 0;
    \\  transform: rotate(45deg); }
    \\/* the press: the box gives a little, as a button does (more, being small) */
    \\input[type=checkbox]:not(:disabled):active { transform: scale(0.9); }
    \\input[type=checkbox]:focus { outline-offset: 2px; }
    \\input[type=checkbox]:disabled { opacity: 0.5; cursor: default; }
    \\form[aria-busy="true"] .check > label { cursor: default; }
    \\/* a risk to see before Continue, under its group's fields. Its room is kept while it is not shown, so its coming moves nothing */
    \\.warn { margin-left: 106px; max-width: none; padding: 2px 0 2px 9px; border-left: 2px solid var(--alert); color: var(--fg); }
    \\.warn[hidden] { display: block; visibility: hidden; }
    \\#address-row[hidden] ~ .warn { display: none; }
    \\/* a value that is not this page's to change, where a field's value is */
    \\.fixed { margin-left: 106px; max-width: none; padding: 11px 0 12px; }
    \\/* the "i" as the desk draws it: a 26 px circle in a 44 px box, right after what it is about, the ring close around the circle */
    \\button.i { flex: none; width: 44px; min-width: 44px; height: 44px; margin: -9px; padding: 0; border-radius: 50%;
    \\  font: 500 13px/1 var(--mono); letter-spacing: 0; color: var(--muted);
    \\  background: radial-gradient(circle, var(--field) 0 12px, var(--line-hi) 12px 13px, transparent 13.5px); }
    \\button.i:active { background: radial-gradient(circle, var(--raised) 0 12px, var(--line-hi) 12px 13px, transparent 13.5px); }
    \\button.i[aria-expanded="true"] { color: var(--accent); background: radial-gradient(circle, var(--field) 0 12px, var(--accent) 12px 13px, transparent 13.5px); }
    \\button.i:focus { outline-offset: -9px; }
    \\.group { position: relative; display: flex; align-items: center; gap: 8px; min-height: 44px; }
    \\/* its bubble: over the form, under its row, so nothing on the page moves when it opens; a band of the page's colour around
    \\   it keeps what it lies over apart from it */
    \\.bubble { position: absolute; z-index: 5; top: 100%; left: 0; right: 0; max-width: 380px; box-sizing: border-box; margin-top: 6px; padding: 12px 14px;
    \\  font-weight: 400; letter-spacing: 0; color: var(--fg); background: var(--raised); border: 1px solid var(--field-line);
    \\  box-shadow: 0 0 0 6px var(--bg), 0 12px 28px rgba(0, 0, 0, 0.4); word-break: break-word; overflow-wrap: anywhere; }
    \\.bubble p { max-width: none; color: inherit; }
    \\.bubble ul { margin: 6px 0 0; padding-left: 18px; }
    \\.bubble li + li { margin-top: 6px; }
    \\/* an address in it is picked whole */
    \\.bubble code { -webkit-user-select: all; user-select: all; }
    \\@keyframes pop { from { opacity: 0; transform: scale(0.96); } }
    \\.bubble.pop { animation: pop 160ms cubic-bezier(0.23, 1, 0.32, 1); }
    \\/* Continue and Cancel stay where they are: the step's line comes under them, and at the first setup the address's warning
    \\   beside Continue, from its top down (under the step's line, when that was there first) */
    \\.buttons { order: 1; display: flex; justify-content: flex-end; align-items: flex-start; gap: 10px; }
    \\.buttons > .warn { flex: 1 1 0; margin: 0 6px 0 0; }
    \\#address-row[hidden] ~ .buttons > .warn { display: none; }
    \\.note:empty { display: none; }
    \\form .note { order: 2; margin-top: -12px; max-width: none; color: var(--bad); }
    \\.col > .buttons { margin-top: 12px; }
    \\.col > .note { margin-top: 0; }
    \\form:not(.two) > .col > .warn { order: 3; margin-left: 0; }
    \\.home { width: 100%; margin-top: -8px; font-size: 13px; text-align: left; }
    \\/* "Provider and key" in a window as wide as the app's: its two groups side by side with a rule between, so the whole form is
    \\   in sight in the smallest window. The first row is the groups' own, as high as the taller one, and the rule runs its
    \\   height; the tick box is at the foot of its column, level with the buttons, both 24 px under that row */
    \\@media (min-width: 1000px) {
    \\  form.two { max-width: 920px; display: grid; grid-template-columns: minmax(0, 1fr) minmax(0, 1fr); grid-template-rows: 1fr auto; gap: 24px 40px; }
    \\  form.two::before { content: ""; grid-column: 1 / -1; grid-row: 1; justify-self: center; width: 1px; background: var(--line); }
    \\  form.two > .col { grid-column: 1; grid-row: 1 / span 2; }
    \\  form.two > .col + .col { grid-column: 2; grid-row: 1; padding-top: 0; border-top: 0; }
    \\  form.two > .col > .check { margin-top: auto; padding-top: 12px; }
    \\  form.two > .buttons { grid-column: 2; grid-row: 2; align-self: end; }
    \\  form.two > .note { grid-column: 1 / -1; grid-row: 3; }
    \\  form.two ~ .home { max-width: 920px; }
    \\}
    \\/* in a narrow window a label is over its field, and a bubble takes the form's width */
    \\@media (max-width: 480px) {
    \\  .row { flex-wrap: wrap; }
    \\  .row > input, .row > select { width: 100%; }
    \\  .check > label, .warn, .fixed { margin-left: 0; }
    \\  .bubble { max-width: none; padding: 10px 12px; }
    \\  .bubble ul { padding-left: 16px; }
    \\}
    \\@media (hover: hover) and (pointer: fine) {
    \\  button:not(.plain):not(.i):not([aria-disabled="true"]):hover { background: var(--accent-hi); }
    \\  button.plain:not(:disabled):hover { border-color: var(--muted); --edge: var(--muted); }
    \\  input:not(:disabled):not([aria-invalid="true"]):hover, select:not(:disabled):hover { border-color: var(--muted); }
    \\  input:not([type=checkbox]):focus:hover, select:focus:hover { border-color: var(--accent); }
    \\  input[type=checkbox]:checked:not(:disabled):hover { background: var(--accent-hi); border-color: var(--accent-hi); }
    \\  button.i:not([aria-expanded="true"]):hover { color: var(--fg); }
    \\}
    \\@media (prefers-reduced-motion: reduce) {
    \\  button, input[type=checkbox] { transition: none; }
    \\  button:not(:disabled):not([aria-disabled="true"]):active, input[type=checkbox]:not(:disabled):active { transform: none; }
    \\  .bubble.pop, h1.live::before, button[aria-disabled="true"]::before { animation: none; }
    \\}
    \\/* a contrast theme of the system's: every button keeps an edge, the "i" its ring, the tick box and a list the system's own marks */
    \\@media (forced-colors: active) {
    \\  button:not(.i) { clip-path: none; border: 1px solid ButtonText; }
    \\  button:not(.i)::after { content: none; }
    \\  button:not(.i):focus { outline: 2px solid Highlight; outline-offset: -4px; }
    \\  button:not(.i):focus:not(:focus-visible) { outline: none; }
    \\  button.i { background: none; }
    \\  button.i::after { content: ""; position: absolute; inset: 9px; border: 1px solid ButtonText; border-radius: 50%; }
    \\  input[type=checkbox], select { -webkit-appearance: auto; appearance: auto; }
    \\  input[type=checkbox]:checked::after { content: none; }
    \\  select { padding-right: 10px; background-image: none; }
    \\  h1.live::before, button[aria-disabled="true"]::before { background: CanvasText; box-shadow: none; }
    \\}
    \\</style>
    \\</head>
    \\<body>
    \\<main>
    \\
;

/// [Start harness] tells the app through the same bridge the desk uses
/// (WebKit's here and on Linux, WebView2's on Windows). While it starts the
/// button waits with the focus on it, and the line of the last try is out
/// of sight; when the app has shown no other page 15 s on, the button is
/// back and the line says so, the last try's line after it.
const start_script =
    \\<script>
    \\(function () {
    \\  var b = document.getElementById("start"), n = document.getElementById("note");
    \\  var last = n ? n.textContent : "";
    \\  if (n) b.setAttribute("aria-describedby", "note");
    \\  b.addEventListener("click", function () {
    \\    if (b.getAttribute("aria-disabled") === "true") return;
    \\    b.setAttribute("aria-disabled", "true");
    \\    b.textContent = "Starting…";
    \\    if (n) n.classList.add("old");
    \\    var w = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.harness;
    \\    if (w) w.postMessage({start: true});
    \\    else if (window.chrome && window.chrome.webview) window.chrome.webview.postMessage({start: true});
    \\    setTimeout(function () {
    \\      b.removeAttribute("aria-disabled");
    \\      b.textContent = "Start harness";
    \\      if (!n) {
    \\        n = document.createElement("p");
    \\        n.className = "note";
    \\        n.id = "note";
    \\        n.setAttribute("role", "alert");
    \\        b.parentNode.insertBefore(n, b.nextSibling);
    \\        b.setAttribute("aria-describedby", "note");
    \\      }
    \\      n.classList.remove("old");
    \\      n.textContent = "Not running yet after 15 seconds." + (last ? " " + last : "");
    \\    }, 15000);
    \\  });
    \\  b.focus();
    \\})();
    \\</script>
    \\
;

const t = std.testing;

test "screens_say_the_fixed_copy" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const down = try html(a, .down, "", "/h", .{});
    try t.expect(std.mem.indexOf(u8, down, "harness isn't running") != null);
    try t.expect(std.mem.indexOf(u8, down, ">Start harness</button>") != null);
    try t.expect(std.mem.indexOf(u8, down, "messageHandlers.harness") != null);
    try t.expect(std.mem.indexOf(u8, down, "{start: true}") != null);

    const conn = try html(a, .connecting, "No answer from harness yet. Trying again…", "/h", .{});
    try t.expect(std.mem.indexOf(u8, conn, "Connecting…") != null);
    try t.expect(std.mem.indexOf(u8, conn, "No answer from harness yet. Trying again…") != null);
    const set = try html(a, .setup, "", "/Users/me/.local/share/harness", .{});
    for ([_][]const u8{ set, down, conn }) |page| {
        try t.expect(std.mem.startsWith(u8, page, "<!doctype html>"));
        try t.expect(std.mem.indexOf(u8, page, "<title>Gweyn Harness</title>") != null);
        // nothing from outside: no address to load anything from
        try t.expect(std.mem.indexOf(u8, page, "src=\"http") == null);
        try t.expect(std.mem.indexOf(u8, page, "href=\"http") == null);
        try t.expect(std.mem.indexOf(u8, page, "url(http") == null);
        try t.expect(std.mem.indexOf(u8, page, "@import") == null);
        // the desk's display face is in the page itself, as woff2 data, in the two weights used
        try t.expect(std.mem.indexOf(u8, page, "font-weight: 600; font-display: block; src: url(data:font/woff2;base64,d09GMg") != null);
        try t.expect(std.mem.indexOf(u8, page, "font-weight: 700; font-display: block; src: url(data:font/woff2;base64,d09GMg") != null);
    }
}

fn has(page: []const u8, text: []const u8) bool {
    return std.mem.indexOf(u8, page, text) != null;
}

test "every_page_is_in_the_owners_theme" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // in the page itself, so from its first frame, as desk, float and apps have it
    for ([_]Screen{ .setup, .down, .connecting }) |screen| {
        try t.expect(has(try html(a, screen, "", "/h", .{}), "<html lang=\"en\" data-theme=\"system\">"));
        try t.expect(has(try html(a, screen, "", "/h", .{ .theme = .bright }), "<html lang=\"en\" data-theme=\"bright\">"));
        try t.expect(has(try html(a, screen, "", "/h", .{ .theme = .dark }), "<html lang=\"en\" data-theme=\"dark\">"));
    }
    // the bright colours twice, the same: the owner's choice, and the system's when it is left to it
    const own = ":root[data-theme=\"bright\"] {";
    const sys = ":root[data-theme=\"system\"] {";
    const i = (std.mem.indexOf(u8, style, own) orelse return error.TestExpectedEqual) + own.len;
    const j = (std.mem.indexOf(u8, style, sys) orelse return error.TestExpectedEqual) + sys.len;
    try t.expect(std.mem.lastIndexOf(u8, style[0..j], "@media (prefers-color-scheme: light)") != null);
    try t.expectEqualStrings(style[i .. i + std.mem.indexOfScalar(u8, style[i..], '}').?], style[j .. j + std.mem.indexOfScalar(u8, style[j..], '}').?]);
    try t.expect(has(style, ":root { color-scheme: dark; --bg: #07070D;"));
    try t.expect(!has(style, "color-scheme: light dark"));
    // changed while a page is on screen: its attribute, and nothing but the theme's own name
    try t.expectEqualStrings("document.documentElement.setAttribute(\"data-theme\", \"dark\");", retheme(.dark));
    try t.expectEqualStrings("document.documentElement.setAttribute(\"data-theme\", \"system\");", retheme(.system));
}

test "the_owners_theme_is_config_inis" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    // no config.ini, no data folder, no theme in it: the system's
    try t.expectEqual(bridge.Theme.system, ownTheme(t.io, a, home).?);
    try t.expectEqual(bridge.Theme.system, ownTheme(t.io, a, try std.fs.path.join(a, &.{ home, "none" })).?);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config.ini", .data = "[model]\nprovider = openai\n" });
    try t.expectEqual(bridge.Theme.system, ownTheme(t.io, a, home).?);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config.ini", .data = "[desk]\ntheme = bright\n" });
    try t.expectEqual(bridge.Theme.bright, ownTheme(t.io, a, home).?);
    // one that can't be read says nothing about the theme: what is known stays
    try tmp.dir.deleteFile(t.io, "config.ini");
    try tmp.dir.createDirPath(t.io, "config.ini");
    try t.expect(ownTheme(t.io, a, home) == null);
}

test "the_small_pages_say_what_failed_as_the_desk_does" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // what failed is an alert, read with the button the focus is on
    const down = try html(a, .down, "Its config.ini can't be read.", "/h", .{});
    try t.expect(has(down, "<p class=\"note\" id=\"note\" role=\"alert\">Its config.ini can&#39;t be read.</p>"));
    try t.expect(has(down, "if (n) b.setAttribute(\"aria-describedby\", \"note\");"));
    // starting: the button waits with the focus on it, the old line out of sight
    try t.expect(has(down, "b.setAttribute(\"aria-disabled\", \"true\");"));
    try t.expect(has(down, "if (n) n.classList.add(\"old\");"));
    // 15 s on with no other page: the button is back and the line says so
    try t.expect(has(down, "n.textContent = \"Not running yet after 15 seconds.\" + (last ? \" \" + last : \"\");"));
    // still trying is a status; the page shows a sign of life
    const conn = try html(a, .connecting, "No answer from harness yet. Trying again…", "/h", .{});
    try t.expect(has(conn, "<h1 class=\"live\">Connecting…</h1>"));
    try t.expect(has(conn, "<p class=\"note\" id=\"note\" role=\"status\">No answer from harness yet. Trying again…</p>"));
    const quiet = try html(a, .connecting, "", "/h", .{});
    try t.expect(!has(quiet, "<p class=\"note\""));
}

test "a_plain_address_elsewhere_is_said_on_the_page" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = "http:// is not encrypted: what goes to this address, the key included, can be read on the network.";
    const far = try html(a, .setup, "", "/h", .{ .form = .{ .provider = .other, .model = "m", .url = "http://192.168.1.20:8080/v1" } });
    try t.expect(has(far, "<p class=\"warn\" id=\"warn-address\" role=\"status\">" ++ line ++ "</p>"));
    // its field carries its bar and is described by it
    try t.expect(has(far, "id=\"url\" value=\"http://192.168.1.20:8080/v1\" spellcheck=\"false\" inputmode=\"url\" class=\"risk\" aria-describedby=\"warn-address\">"));
    // not for this computer, not for https, and not while the Address row is hidden
    const here = try html(a, .setup, "", "/h", .{ .form = .{ .provider = .other, .model = "m", .url = "http://127.0.0.1:9/v1" } });
    try t.expect(has(here, "<p class=\"warn\" id=\"warn-address\" role=\"status\" hidden>" ++ line ++ "</p>"));
    try t.expect(has(here, "id=\"url\" value=\"http://127.0.0.1:9/v1\" spellcheck=\"false\" inputmode=\"url\">"));
    const tls = try html(a, .setup, "", "/h", .{ .form = .{ .provider = .omnigate, .model = "m", .url = "https://gate.example.com" } });
    try t.expect(has(tls, "<p class=\"warn\" id=\"warn-address\" role=\"status\" hidden>"));
    const none = try html(a, .setup, "", "/h", .{ .form = .{ .provider = .anthropic, .model = "m", .url = "http://192.168.1.20:8080/v1" } });
    try t.expect(has(none, "<p class=\"warn\" id=\"warn-address\" role=\"status\" hidden>"));
    // the page keeps it right as the address is typed and when the field is left
    try t.expect(has(far, "function plainRemote(u)"));
    try t.expect(has(far, "url.addEventListener(\"input\", warn)"));
    try t.expect(has(far, "url.addEventListener(\"blur\", warn)"));
    // not while what is typed may still become this computer's, and its room is kept so its coming moves nothing
    try t.expect(has(far, "if (!mayBeLocal(f.value)) timer = setTimeout(function () { if (due()) show(true); }, 400);"));
    try t.expect(has(far, ".warn[hidden] { display: block; visibility: hidden; }"));
    // a warning that has only just come, or is not wholly in the window, is seen before Continue goes on
    try t.expect(has(far, "return Date.now() - since < 1000 || !(seen || (r.top >= 0 && r.bottom <= window.innerHeight));"));
    try t.expect(has(far, "if (a || b) return (a ? warn : pwarn).bring();"));
    // and the second it is to be seen for is one with no bubble over it
    try t.expect(has(far, "since = Infinity;\n      requestAnimationFrame(count);"));
    // (one that is there from the load too)
    try t.expect(has(far, "since = w.hidden ? 0 : Infinity"));
    try t.expect(has(far, "if (!w.hidden) requestAnimationFrame(count);"));
    try t.expect(has(far, "if (!over && since === Infinity) since = Date.now();"));
    try t.expect(has(far, "if (over && Date.now() - since < 1000 && covered(w)) since = Infinity;"));
}

test "setup_page_has_the_fields_and_labels" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try html(a, .setup, "", "/Users/me/.local/share/harness", .{ .form = .{ .provider = .anthropic, .model = "claude-haiku-5-5" } });
    try t.expect(has(page, "<h1>Set up</h1>"));
    for ([_][]const u8{ "Anthropic", "OpenAI", "OpenRouter", "opencode", "Venice", "omnigate", "Other" }) |label| {
        try t.expect(has(page, try std.fmt.allocPrint(a, ">{s}</option>", .{label})));
    }
    try t.expect(has(page, "<option value=\"anthropic\" selected>Anthropic</option>"));
    try t.expect(has(page, ">Provider<"));
    try t.expect(has(page, ">Model<"));
    try t.expect(has(page, "id=\"model\" value=\"claude-haiku-5-5\""));
    try t.expect(has(page, ">Address<"));
    try t.expect(has(page, ">Format<"));
    try t.expect(has(page, ">Continue</button>"));
    // Address and Format are hidden for Anthropic
    try t.expect(has(page, "<div class=\"row\" id=\"address-row\" hidden>"));
    try t.expect(has(page, "<div class=\"row\" id=\"api-row\" hidden>"));
    // the usual models come along for the page's own provider switch
    try t.expect(has(page, "\"openai\":\"gpt-5\""));
    try t.expect(has(page, "\"omnigate\":\"claude-sonnet\""));
    // where it sets up
    try t.expect(has(page, "/Users/me/.local/share/harness"));
    // where a key is made: behind the Provider row's "i", for every provider
    // that takes a key, not as a line on the page
    try t.expect(has(page, "<select id=\"provider\">"));
    try t.expect(has(page, "<label for=\"provider\">Provider</label><button class=\"i\" id=\"i-provider\" type=\"button\" aria-label=\"About Provider\" aria-expanded=\"false\" aria-controls=\"bubble-provider\">i</button>"));
    try t.expect(has(page, "<div class=\"bubble\" id=\"bubble-provider\" hidden>"));
    for ([_][]const u8{ "platform.claude.com/settings/keys", "platform.openai.com/api-keys", "openrouter.ai/settings/keys", "opencode.ai/console", "venice.ai/settings/api" }) |where|
        try t.expect(has(page, where));
    try t.expect(has(page, "info(\"provider\");"));
    try t.expect(!has(page, "id=\"key-from\""));
    try t.expect(!has(page, "<p class=\"home\">A key"));
    // the key is never asked for here, and nothing on the first setup to cancel or replace
    try t.expect(!has(page, "password"));
    try t.expect(!has(page, "Replace the key"));
    try t.expect(!has(page, ">Cancel<"));
    // an empty Model is answered by the app's own line, not by the web view's
    try t.expect(has(page, "<form id=\"setup\" autocomplete=\"off\" novalidate>"));
    // it posts the form through the bridge
    try t.expect(has(page, "messageHandlers.harness"));
    try t.expect(has(page, "{setup: "));

    const other = try html(a, .setup, "", "/h", .{ .form = .{ .provider = .other, .model = "m", .url = "http://127.0.0.1:8080/v1", .api = .anthropic } });
    try t.expect(has(other, "<div class=\"row\" id=\"address-row\">"));
    try t.expect(has(other, "<div class=\"row\" id=\"api-row\">"));
    try t.expect(has(other, "<option value=\"anthropic\" selected>Anthropic Messages</option>"));
    try t.expect(has(other, "id=\"url\" value=\"http://127.0.0.1:8080/v1\""));
    const og = try html(a, .setup, "", "/h", .{ .form = .{ .provider = .omnigate, .model = "claude-sonnet" } });
    try t.expect(has(og, "<div class=\"row\" id=\"address-row\">"));
    try t.expect(has(og, "<div class=\"row\" id=\"api-row\" hidden>"));

    // "Provider and key…": its own title, Cancel, and the key replaced only when chosen
    const change = try html(a, .setup, "", "/h", .{ .mode = .change, .form = .{ .provider = .openai, .model = "gpt-5" } });
    try t.expect(has(change, "<h1>Provider and key</h1>"));
    try t.expect(has(change, ">Cancel</button>"));
    try t.expect(has(change, "Replace the key"));
    try t.expect(has(change, "id=\"replace\" type=\"checkbox\">"));
    // its two groups, side by side in a window as wide as the app's
    try t.expect(has(change, "<form id=\"setup\" class=\"two\" autocomplete=\"off\" novalidate>"));
    const ticked = try html(a, .setup, "", "/h", .{ .mode = .change, .form = .{ .provider = .openai, .model = "gpt-5", .replace = true } });
    try t.expect(has(ticked, "id=\"replace\" type=\"checkbox\" checked>"));
    // the box is inside its label: the words tick it too
    try t.expect(has(ticked, "<label for=\"replace\"><input id=\"replace\" type=\"checkbox\" checked>Replace the key</label>"));
}

test "provider_and_key_has_the_private_model" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try html(a, .setup, "", "/h", .{ .mode = .change, .form = .{ .provider = .anthropic, .model = "m", .private_model = "llama3.1:8b", .private_url = "http://127.0.0.1:11434/v1", .private_api = .anthropic } });
    try t.expect(has(page, "<h2 id=\"private-title\">Private model"));
    try t.expect(has(page, "<label for=\"pmodel\">Model</label><input id=\"pmodel\" value=\"llama3.1:8b\""));
    try t.expect(has(page, "<label for=\"purl\">Address</label><input id=\"purl\" value=\"http://127.0.0.1:11434/v1\""));
    // each of its three fields says which group it is in
    try t.expect(has(page, "<label for=\"papi\">Format</label><select id=\"papi\" aria-describedby=\"private-title\"><option value=\"openai\">OpenAI Chat Completions</option><option value=\"anthropic\" selected>Anthropic Messages</option>"));
    try t.expect(has(page, "placeholder=\"None\" spellcheck=\"false\" aria-describedby=\"private-title\">"));
    try t.expect(has(page, "spellcheck=\"false\" inputmode=\"url\" aria-describedby=\"private-title\">"));
    // what it is: behind the "i"
    try t.expect(has(page, "<button class=\"i\" id=\"i-private\" type=\"button\" aria-label=\"About Private model\" aria-expanded=\"false\" aria-controls=\"bubble-private\">i</button>"));
    try t.expect(has(page, "<div class=\"bubble\" id=\"bubble-private\" hidden>"));
    try t.expect(has(page, "<code>/private on</code>"));
    // it goes with the form
    try t.expect(has(page, "private_model: pmodel ? pmodel.value : \"\""));
    try t.expect(has(page, "private_url: purl ? purl.value : \"\""));
    try t.expect(has(page, "private_api: papi ? papi.value : \"openai\""));
    // this computer: no warning shown
    const line = "http:// is not encrypted: what is said in a private conversation can be read on the network on its way to this address.";
    try t.expect(has(page, "<p class=\"warn\" id=\"warn-private\" role=\"status\" hidden>" ++ line ++ "</p>"));
    const far = try html(a, .setup, "", "/h", .{ .mode = .change, .form = .{ .model = "m", .private_model = "x", .private_url = "http://192.168.1.20:11434/v1" } });
    try t.expect(has(far, "<p class=\"warn\" id=\"warn-private\" role=\"status\">" ++ line ++ "</p>"));
    try t.expect(has(far, "spellcheck=\"false\" inputmode=\"url\" class=\"risk\" aria-describedby=\"private-title warn-private\">"));
    try t.expect(has(far, "purl.addEventListener(\"input\", pwarn)"));
    // not at the first setup
    const first = try html(a, .setup, "", "/h", .{ .form = .{ .model = "m" } });
    try t.expect(!has(first, "id=\"pmodel\""));
    try t.expect(!has(first, "<h2"));
}

test "a_private_model_of_config_inis_own_is_shown_and_not_edited" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try html(a, .setup, "", "/h", .{ .mode = .change, .form = .{ .model = "m" }, .private_owned = false, .private_in_use = "openrouter:x/<y>" });
    try t.expect(has(page, "<h2 id=\"private-title\">Private model"));
    try t.expect(has(page, "<p class=\"fixed\">Model: <code>openrouter:x/&lt;y&gt;</code>, set in config.ini.</p>"));
    try t.expect(!has(page, "id=\"pmodel\""));
    try t.expect(!has(page, "id=\"purl\""));
    // none set, and [provider local] is config.ini's
    const none = try html(a, .setup, "", "/h", .{ .mode = .change, .form = .{ .model = "m" }, .private_owned = false });
    try t.expect(has(none, "<p class=\"fixed\">Model: none, set in config.ini.</p>"));
}

test "the_two_groups_end_at_one_place" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the rule between them runs to the taller one's end, whichever it is, and the buttons keep their 24 px under it
    const page = try html(a, .setup, "", "/h", .{ .mode = .change, .form = .{ .model = "m" }, .private_owned = false });
    try t.expect(has(page, "grid-template-rows: 1fr auto;"));
    try t.expect(has(page, "form.two > .col > .check { margin-top: auto; padding-top: 12px; }"));
}

test "form_values_are_escaped" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try html(a, .setup, "<b>no</b>", "/h", .{ .form = .{ .provider = .other, .model = "\"><script>x</script>", .url = "https://a.example/?a=1&b='2'" } });
    try t.expect(!has(page, "<script>x</script>"));
    try t.expect(has(page, "value=\"&quot;&gt;&lt;script&gt;x&lt;/script&gt;\""));
    try t.expect(has(page, "value=\"https://a.example/?a=1&amp;b=&#39;2&#39;\""));
    try t.expect(has(page, "&lt;b&gt;no&lt;/b&gt;"));
}

test "busy_holds_the_form_still" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Continue waits and says so with the focus on it; the app takes no Cancel while a step runs; no field is changed
    const page = try html(a, .setup, "", "/h", .{ .mode = .change, .busy = true, .form = .{ .provider = .other, .model = "m", .url = "https://a.example/v1", .replace = true, .private_model = "p", .private_url = "https://b.example/v1" } });
    try t.expect(has(page, "<form id=\"setup\" class=\"two\" aria-busy=\"true\" autocomplete=\"off\" novalidate>"));
    try t.expect(has(page, "<button id=\"continue\" type=\"submit\" aria-disabled=\"true\">Working…</button>"));
    try t.expect(has(page, "<button id=\"cancel\" class=\"plain\" type=\"button\" disabled>Cancel</button>"));
    try t.expect(has(page, "<select id=\"provider\" disabled>"));
    try t.expect(has(page, "id=\"model\" value=\"m\" spellcheck=\"false\" required disabled>"));
    try t.expect(has(page, "id=\"url\" value=\"https://a.example/v1\" spellcheck=\"false\" inputmode=\"url\" disabled>"));
    try t.expect(has(page, "<select id=\"api\" disabled>"));
    try t.expect(has(page, "<input id=\"replace\" type=\"checkbox\" checked disabled>"));
    try t.expect(has(page, "id=\"pmodel\" value=\"p\" placeholder=\"None\" spellcheck=\"false\" aria-describedby=\"private-title\" disabled>"));
    try t.expect(has(page, "id=\"purl\" value=\"https://b.example/v1\" spellcheck=\"false\" inputmode=\"url\" aria-describedby=\"private-title\" disabled>"));
    try t.expect(has(page, "<select id=\"papi\" aria-describedby=\"private-title\" disabled>"));
    try t.expect(has(page, "<span class=\"sr\" id=\"state\" role=\"status\"></span>"));
    // the page does the same the moment it has posted the form
    try t.expect(has(page, "go.setAttribute(\"aria-disabled\", \"true\");"));
    try t.expect(has(page, "if (cancel) cancel.disabled = true;"));
    try t.expect(has(page, "fields.forEach(function (f) { f.disabled = true; });"));
    try t.expect(has(page, "if (cancel) cancel.addEventListener(\"click\", function () { if (!busy) post({cancel: true}); });"));
    const idle = try html(a, .setup, "Model is empty.", "/h", .{ .form = .{} });
    try t.expect(has(idle, "<button id=\"continue\" type=\"submit\">Continue</button>"));
    try t.expect(!has(idle, " disabled>"));
    // the failing step's line, where it can be read
    try t.expect(has(idle, "<p class=\"note\" id=\"note\" role=\"alert\">Model is empty.</p>"));
}

test "a_failing_line_marks_the_field_it_is_about" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the form's own problem: its field is marked, described by the line, and takes the focus
    const model = try html(a, .setup, "Model is empty.", "/h", .{ .form = .{} });
    try t.expect(has(model, "id=\"model\" value=\"\" spellcheck=\"false\" required aria-invalid=\"true\" aria-describedby=\"note\">"));
    // a change there takes the line away with the mark, and its room stays
    try t.expect(has(model, "describe(bad, \"note\", false); $(\"note\").classList.add(\"old\"); };"));
    try t.expect(has(model, "bad.addEventListener(\"input\", mended);"));
    // so does its provider, when it brings another value or has no such field, and the private Model emptied
    try t.expect(has(model, "provider.addEventListener(\"change\", function () { if (bad.value.trim() !== was || bad.closest(\"[hidden]\")) mended(); });"));
    try t.expect(has(model, "if (bad === purl) pmodel.addEventListener(\"input\", function () { if (pmodel.value.trim() === \"\") mended(); });"));
    try t.expect(has(model, ".note.old { visibility: hidden; }"));
    try t.expect(has(model, "var bad = form.querySelector(\"[aria-invalid]\");"));
    const address = try html(a, .setup, "Address must start with http:// or https://.", "/h", .{ .form = .{ .provider = .omnigate, .model = "claude-sonnet", .url = "og.example.com" } });
    try t.expect(has(address, "id=\"url\" value=\"og.example.com\" spellcheck=\"false\" inputmode=\"url\" aria-invalid=\"true\" aria-describedby=\"note\">"));
    try t.expect(has(address, "id=\"model\" value=\"claude-sonnet\" spellcheck=\"false\" required>"));
    const pmodel = try html(a, .setup, "Private model: Model can't start with a dash.", "/h", .{ .mode = .change, .form = .{ .model = "m", .private_model = "-x", .private_url = "http://127.0.0.1:1/v1" } });
    try t.expect(has(pmodel, "id=\"pmodel\" value=\"-x\" placeholder=\"None\" spellcheck=\"false\" aria-invalid=\"true\" aria-describedby=\"private-title note\">"));
    const purl = try html(a, .setup, "Private model: Address is empty.", "/h", .{ .mode = .change, .form = .{ .model = "m", .private_model = "x" } });
    try t.expect(has(purl, "id=\"purl\" value=\"\" spellcheck=\"false\" inputmode=\"url\" aria-invalid=\"true\" aria-describedby=\"private-title note\">"));
    try t.expect(has(purl, "<button id=\"continue\" type=\"submit\">Continue</button>"));
    // a step's own line is about no field: it is read with Continue, where the focus is
    const step = try html(a, .setup, "harness config set failed.", "/h", .{ .form = .{ .model = "m" } });
    try t.expect(!has(step, " aria-invalid=\"true\""));
    try t.expect(has(step, "<button id=\"continue\" type=\"submit\" aria-describedby=\"note\">Continue</button>"));
    // nor is a line that only reads like the form's while the form is in order
    const other = try html(a, .setup, "Model is empty.", "/h", .{ .form = .{ .model = "m" } });
    try t.expect(!has(other, " aria-invalid=\"true\""));
}

test "the_reason_is_right_under_the_buttons_and_in_sight" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const warn = "id=\"warn-address\"";
    const buttons = "<div class=\"buttons\">";
    const note = "id=\"note\"";
    // the room kept for a warning that isn't shown is under the reason, not between it and Continue
    const step = try html(a, .setup, "harness config set failed.", "/h", .{ .form = .{ .provider = .omnigate, .model = "m", .url = "https://a.example" } });
    try t.expect(std.mem.indexOf(u8, step, warn).? < std.mem.indexOf(u8, step, note).?);
    try t.expect(has(step, "form:not(.two) > .col > .warn { order: 3; margin-left: 0; }"));
    // with no reason, or shown already, it is beside Continue
    const quiet = try html(a, .setup, "", "/h", .{ .form = .{ .provider = .omnigate, .model = "m", .url = "https://a.example" } });
    try t.expect(std.mem.indexOf(u8, quiet, warn).? > std.mem.indexOf(u8, quiet, buttons).?);
    const risk = try html(a, .setup, "harness config set failed.", "/h", .{ .form = .{ .provider = .omnigate, .model = "m", .url = "http://a.example" } });
    try t.expect(std.mem.indexOf(u8, risk, warn).? > std.mem.indexOf(u8, risk, buttons).?);
    // once on each page
    for ([_][]const u8{ step, quiet, risk }) |page| try t.expectEqual(1, std.mem.count(u8, page, warn));
    // a page that comes back with a reason shows it, wherever the focus is
    try t.expect(has(step, "if ($(\"note\").textContent) $(\"note\").scrollIntoView({block: \"nearest\"});"));
}

test "the_main_button_is_the_desks" {
    // (its Send is 700, its other buttons 600)
    try t.expect(has(style, "padding: 0 20px; font-size: 13px; font-weight: 700;"));
    try t.expect(has(style, "button.plain { font-weight: 600; color: var(--fg);"));
}

test "the_i_button_opens_a_bubble" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try html(a, .setup, "", "/h", .{ .form = .{ .provider = .other } });
    try t.expect(has(page, "<button class=\"i\" id=\"i-address\" type=\"button\" aria-label=\"About Address\" aria-expanded=\"false\" aria-controls=\"bubble-address\">i</button>"));
    try t.expect(has(page, "<div class=\"bubble\" id=\"bubble-address\" hidden>"));
    try t.expect(has(page, "A server of your own that takes no key: leave the key empty."));
    // one open at a time; Escape, a press outside it or the focus going elsewhere closes it
    try t.expect(has(page, "if (ev.key !== \"Escape\" || ev.isComposing) return;"));
    try t.expect(has(page, "document.addEventListener(\"click\", away);"));
    try t.expect(has(page, "document.addEventListener(\"focusin\", away);"));
    // picking an address out of it does not close it, and a double press leaves it open, wherever its second lands
    try t.expect(has(page, "if (ev.type === \"click\" && pressedIn) return;"));
    try t.expect(has(page, "stray = ev.detail > 1 && (ev.target !== hit || !!hit.closest(\".i\"));"));
    try t.expect(has(page, "if (stray && ev.detail > 1) { ev.preventDefault(); ev.stopPropagation(); }"));
    try t.expect(has(page, "document.addEventListener(\"mousedown\", second, true);"));
    try t.expect(has(page, "document.addEventListener(\"click\", second, true);"));
    // the focus the page sets scrolls only where its ring shows
    try t.expect(has(page, "if (e.matches(\":focus-visible\") && (r.top < 0 || r.bottom > window.innerHeight)) e.scrollIntoView({block: \"center\"});"));
    // and so it does after a second press on the "i", which a bubble longer than the window has pushed out of it
    try t.expect(has(page, "if (again) return to(i);"));
    // in a short window what was asked for is brought into sight, all of it: at its full size from the start, as the
    // page is as long as the bubble it holds
    try t.expect(has(page, "b.scrollIntoView({block: \"nearest\"});\n      if (ev.detail > 0 && window.scrollY === y) b.classList.add(\"pop\");"));
}

test "escape_is_cancel_and_loses_nothing_typed" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // with no bubble open: at once while nothing was changed, to Cancel first after a change; never while a step runs
    const page = try html(a, .setup, "", "/h", .{ .mode = .change, .form = .{ .provider = .openai, .model = "gpt-5" } });
    try t.expect(has(page, "if (!cancel || busy || ev.target.tagName === \"SELECT\") return;"));
    try t.expect(has(page, "if (document.activeElement === cancel || values() === first) post({cancel: true});"));
    try t.expect(has(page, "else to(cancel);"));
    // one key held down is one press: it does not go on to Cancel, nor does Enter go past a warning
    try t.expect(has(page, "if (!ev.repeat || (ev.key !== \"Enter\" && ev.key !== \"Escape\")) return;"));
}

test "inserted_text_is_escaped" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try html(a, .connecting, "<script>alert(1)</script> & \"x\" 'y'", "/Users/<b>me</b>", .{});
    try t.expect(std.mem.indexOf(u8, page, "<script>alert") == null);
    try t.expect(std.mem.indexOf(u8, page, "&lt;script&gt;alert(1)&lt;/script&gt; &amp; &quot;x&quot; &#39;y&#39;") != null);
    const set = try html(a, .setup, "", "/Users/<b>me</b>", .{});
    try t.expect(std.mem.indexOf(u8, set, "/Users/&lt;b&gt;me&lt;/b&gt;") != null);
}

test "a_provider_keeps_its_model" {
    // the model in use belongs to the provider in use: another provider
    // brings its usual one, and the first has its own again when the owner
    // comes back to it. What the owner typed is never replaced by a usual
    // model: it stays in the field until a provider that has a model of its
    // own is chosen, and is there again on coming back.
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try html(a, .setup, "", "/h", .{ .mode = .change, .form = .{ .provider = .openai, .model = "gpt-5-mini" } });
    try t.expect(has(page, "var kept = {}, at = provider.value, own = false;"));
    try t.expect(has(page, "model.addEventListener(\"input\", function () { own = true; });"));
    try t.expect(has(page, "var usual = m.trim() === \"\" || m === models[at];"));
    try t.expect(has(page, "else kept[at] = {m: m, own: own};"));
    try t.expect(has(page, "if (kept[p]) { model.value = kept[p].m; own = kept[p].own; }"));
    try t.expect(has(page, "else if (usual || !own) { model.value = models[p]; own = false; }"));
}
