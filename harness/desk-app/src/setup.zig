//! The app's own "Set up" screen, apart from the window: the providers it
//! offers, the form, what's wrong with it, and the command line of each
//! step ([Continue]: `harness init`, `harness config set`, the key piped to
//! `harness secret add NAME --stdin`). The key itself never comes here.
const std = @import("std");

pub const Provider = enum { anthropic, openai, openrouter, opencode, venice, omnigate, other };

/// The format an address of one's own speaks (`[provider NAME] api`).
pub const Api = enum { openai, anthropic };

pub const Entry = struct {
    id: Provider,
    /// As the screen shows it.
    label: []const u8,
    /// harness's name for it (model.zig's presets); "" for Other, whose
    /// section is named when it is written.
    name: []const u8,
    /// The model the form starts with; "" when harness names none.
    model: []const u8,
    /// `memory_model` and `worker_model`; null: the model.
    helper: ?[]const u8,
    /// Whether it takes an address.
    address: bool,
};

/// The screen's providers, in its order. The models are the ones harness's
/// own code and README use with each provider (none is named for opencode,
/// nor for an address of one's own: the owner types it).
pub const entries = [_]Entry{
    // claude-haiku-5-5: the owner's choice. It thinks before it answers
    // unless a request turns that off, and thinking counts toward
    // max_tokens. The helpers' calls are capped at 100 to 1024 tokens
    // (trigger checks, summaries, memory), so they stay with
    // claude-haiku-4-5, which thinks only when a request asks for it
    .{ .id = .anthropic, .label = "Anthropic", .name = "anthropic", .model = "claude-haiku-5-5", .helper = "claude-haiku-4-5", .address = false },
    .{ .id = .openai, .label = "OpenAI", .name = "openai", .model = "gpt-5", .helper = null, .address = false },
    .{ .id = .openrouter, .label = "OpenRouter", .name = "openrouter", .model = "anthropic/claude-sonnet-4", .helper = null, .address = false },
    .{ .id = .opencode, .label = "opencode", .name = "opencode", .model = "", .helper = null, .address = false },
    // Venice's own "private" models, as harness init's (config.zig's starters)
    .{ .id = .venice, .label = "Venice", .name = "venice", .model = "deepseek-v4-1-flash-1017", .helper = "mistral-small-3-2-24b-instruct", .address = false },
    // harness init's routes
    .{ .id = .omnigate, .label = "omnigate", .name = "omnigate", .model = "claude-sonnet", .helper = "claude-haiku", .address = true },
    .{ .id = .other, .label = "Other", .name = "", .model = "", .helper = null, .address = true },
};

pub fn entry(p: Provider) Entry {
    return entries[@backingInt(p)];
}

/// The preset `name` is, or null (a section of one's own, or nothing).
fn presetOf(name: []const u8) ?Provider {
    for (entries) |e| if (e.name.len > 0 and std.mem.eql(u8, e.name, name)) return e.id;
    return null;
}

pub const Form = struct {
    provider: Provider = .anthropic,
    model: []const u8 = "",
    url: []const u8 = "",
    api: Api = .openai,
    /// "Provider and key…": ask for the key again.
    replace: bool = false,
    /// "Private model" ("Provider and key…" only): the model of
    /// `[provider local]` that answers private conversations; "": none.
    private_model: []const u8 = "",
    private_url: []const u8 = "",
    private_api: Api = .openai,
};

/// The section the screen's private model is a model of (the README's
/// example name), and what `[model] private_model` starts with for it.
pub const private_section = "local";
const private_prefix = private_section ++ ":";

/// What `harness config get` printed for the values in use.
pub const InUse = struct {
    /// `model.provider`
    provider: []const u8 = "",
    /// `model.model`
    model: []const u8 = "",
    /// `model.url` (omnigate's address)
    url: []const u8 = "",
    /// `model.key` (omnigate's secret)
    model_key: []const u8 = "",
    /// `provider NAME.api`, `.url` and `.key` of the provider in use.
    api: []const u8 = "",
    section_url: []const u8 = "",
    section_key: []const u8 = "",
    /// `provider NAME.auth` of the provider in use ("": its format's own).
    auth: []const u8 = "",
    /// `model.private_model` ("": none), and `provider local.api`, `.url`
    /// and `.auth` ("" each: no such section).
    private_model: []const u8 = "",
    private_api: []const u8 = "",
    private_url: []const u8 = "",
    private_auth: []const u8 = "",
};

/// Whether the private model is the screen's to show and write: there is
/// none or it is a model of `[provider local]`, that section isn't there
/// or takes no key (`auth = none`), and it isn't the provider in use.
/// Anything else is config.ini's own, shown as it is and left alone.
pub fn privateOwned(before: ?InUse) bool {
    const u = before orelse return true;
    if (std.mem.eql(u8, u.provider, private_section)) return false;
    if (u.private_model.len > 0 and !std.mem.startsWith(u8, u.private_model, private_prefix)) return false;
    const there = u.private_api.len > 0 or u.private_url.len > 0 or u.private_auth.len > 0;
    return !there or std.mem.eql(u8, u.private_auth, "none");
}

/// What [Continue] does about the key: nothing (`keep`), one was typed
/// (`given`), or none, for a server that takes none (Other only).
pub const KeyChoice = enum { keep, given, none };

/// Whether the key may be left empty: an address of one's own may take
/// none (a local server), so its section gets `auth = none`.
pub fn keyOptional(p: Provider) bool {
    return p == .other;
}

/// The key as typed, without the spaces or line ends around it (a pasted
/// key often brings one).
pub fn trimKey(key: []const u8) []const u8 {
    return std.mem.trim(u8, key, " \t\r\n");
}

/// The form for the values in use. A provider that is no preset is a
/// section of one's own: Other, with its format and address.
pub fn formOf(u: InUse) Form {
    const name = if (u.provider.len == 0) "omnigate" else u.provider;
    var f: Form = if (presetOf(name)) |p| .{ .provider = p, .model = u.model, .url = if (p == .omnigate) u.url else "" } else .{
        .provider = .other,
        .model = u.model,
        .url = u.section_url,
        .api = if (std.mem.eql(u8, u.api, "anthropic")) .anthropic else .openai,
    };
    if (privateOwned(u)) {
        if (u.private_model.len > 0) f.private_model = u.private_model[private_prefix.len..];
        f.private_url = u.private_url;
        if (std.mem.eql(u8, u.private_api, "anthropic")) f.private_api = .anthropic;
    }
    return f;
}

/// The `[provider NAME]` Other is written to: the one in use when it is of
/// one's own, else "other".
pub fn sectionOf(before: ?InUse) []const u8 {
    const u = before orelse return "other";
    if (u.provider.len == 0 or presetOf(u.provider) != null) return "other";
    return u.provider;
}

/// harness's name for the form's provider.
fn nameOf(f: Form, before: ?InUse) []const u8 {
    return if (f.provider == .other) sectionOf(before) else entry(f.provider).name;
}

/// What's wrong with the form, as the line under it; null: nothing.
pub fn problem(f: Form) ?[]const u8 {
    const m = trim(f.model);
    if (m.len == 0) return "Model is empty.";
    // one value on `harness config set`'s line and one line in config.ini:
    // nothing that reads as an option, no line end
    if (m[0] == '-') return "Model can't start with a dash.";
    for (m) |c| if (std.ascii.isControl(c)) return "Model has a character that can't be used.";
    if (entry(f.provider).address) {
        const u = trim(f.url);
        if (u.len == 0) return "Address is empty.";
        // as harness reads it (model.validUrl): lower case
        if (!std.mem.startsWith(u8, u, "http://") and !std.mem.startsWith(u8, u, "https://")) return "Address must start with http:// or https://.";
        for (u) |c| if (std.ascii.isControl(c) or c == ' ') return "Address has a character that can't be used.";
    }
    const pm = trim(f.private_model);
    if (pm.len > 0) {
        if (pm[0] == '-') return "Private model: Model can't start with a dash.";
        for (pm) |c| if (std.ascii.isControl(c)) return "Private model: Model has a character that can't be used.";
        const u = trim(f.private_url);
        if (u.len == 0) return "Private model: Address is empty.";
        if (!std.mem.startsWith(u8, u, "http://") and !std.mem.startsWith(u8, u, "https://")) return "Private model: Address must start with http:// or https://.";
        for (u) |c| if (std.ascii.isControl(c) or c == ' ') return "Private model: Address has a character that can't be used.";
    }
    return null;
}

/// An address that starts http:// and isn't this computer: what goes to it,
/// the key included, crosses the network unencrypted. The "Set up" page
/// says so under the Address field (its script holds the same rule).
pub fn plainRemote(url: []const u8) bool {
    const u = trim(url);
    if (!std.mem.startsWith(u8, u, "http://")) return false;
    var h = u["http://".len..];
    if (std.mem.indexOfAny(u8, h, "/?#")) |i| h = h[0..i];
    if (std.mem.lastIndexOfScalar(u8, h, '@')) |i| h = h[i + 1 ..];
    if (h.len > 0 and h[0] == '[') {
        h = h[0 .. (std.mem.indexOfScalar(u8, h, ']') orelse h.len - 1) + 1];
    } else if (std.mem.indexOfScalar(u8, h, ':')) |i| h = h[0..i];
    if (h.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(h, "localhost") or std.ascii.endsWithIgnoreCase(h, ".localhost") or std.mem.eql(u8, h, "[::1]")) return false;
    // 127.0.0.0/8
    var parts = std.mem.splitScalar(u8, h, '.');
    var n: usize = 0;
    var loop = true;
    while (parts.next()) |part| : (n += 1) {
        if (n == 0 and !std.mem.eql(u8, part, "127")) loop = false;
        if (part.len == 0) loop = false;
        for (part) |c| if (!std.ascii.isDigit(c)) {
            loop = false;
        };
    }
    return !(loop and n == 4);
}

/// The host an address names (no user, port or path), "" when it isn't an
/// http or https address.
pub fn hostOf(url: []const u8) []const u8 {
    const u = trim(url);
    var h = if (std.mem.startsWith(u8, u, "https://")) u["https://".len..] else if (std.mem.startsWith(u8, u, "http://")) u["http://".len..] else return "";
    if (std.mem.indexOfAny(u8, h, "/?#")) |i| h = h[0..i];
    if (std.mem.lastIndexOfScalar(u8, h, '@')) |i| h = h[i + 1 ..];
    if (h.len > 0 and h[0] == '[') return h[0 .. (std.mem.indexOfScalar(u8, h, ']') orelse h.len - 1) + 1];
    if (std.mem.indexOfScalar(u8, h, ':')) |i| h = h[0..i];
    return h;
}

/// Whether two addresses name the same host: what a key stored for one
/// may be sent to without asking.
pub fn sameHost(x: []const u8, y: []const u8) bool {
    return std.ascii.eqlIgnoreCase(hostOf(x), hostOf(y));
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

/// `harness init`.
pub fn initArgv(a: std.mem.Allocator, binary: []const u8, home: []const u8) ![]const []const u8 {
    return a.dupe([]const u8, &.{ binary, "init", "--home", home });
}

/// `harness config set` with every pair in one call (written together, or
/// none is): the provider, the model, the address. `memory_model` and
/// `worker_model` follow at the first setup and when the provider changes
/// (the old ones were the old provider's); otherwise they stay as the
/// owner left them. `before`: the values in use ("Provider and key…").
/// For Other, `key` sets how the key is sent: `none` writes `auth = none`;
/// a key `given` where `none` was in use writes the format's own way back.
/// The private model, where it is the screen's (`privateOwned`): its
/// `[provider local]` (no key: `auth = none`) and `private_model`; emptied
/// where one was set, `private_model` alone is cleared.
pub fn configArgv(a: std.mem.Allocator, binary: []const u8, home: []const u8, f: Form, before: ?InUse, key: KeyChoice) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, &.{ binary, "config", "set" });
    const name = nameOf(f, before);
    const model = trim(f.model);
    if (f.provider == .other) {
        try out.appendSlice(a, &.{
            try std.fmt.allocPrint(a, "provider {s}.api", .{name}), @tagName(f.api),
            try std.fmt.allocPrint(a, "provider {s}.url", .{name}), trim(f.url),
        });
        const was_none = if (before) |u| std.mem.eql(u8, u.provider, name) and std.mem.eql(u8, u.auth, "none") else false;
        const auth: ?[]const u8 = switch (key) {
            .none => "none",
            .given => if (was_none) (if (f.api == .anthropic) "x-api-key" else "bearer") else null,
            .keep => null,
        };
        if (auth) |v| try out.appendSlice(a, &.{ try std.fmt.allocPrint(a, "provider {s}.auth", .{name}), v });
    }
    try out.appendSlice(a, &.{ "model.provider", name, "model.model", model });
    if (f.provider == .omnigate) try out.appendSlice(a, &.{ "model.url", trim(f.url) });
    const same = if (before) |u| std.mem.eql(u8, if (u.provider.len == 0) "omnigate" else u.provider, name) else false;
    if (!same) {
        const helper = entry(f.provider).helper orelse model;
        try out.appendSlice(a, &.{ "model.memory_model", helper, "model.worker_model", helper });
    }
    if (privateOwned(before)) {
        const pm = trim(f.private_model);
        if (pm.len > 0) {
            try out.appendSlice(a, &.{
                "provider " ++ private_section ++ ".api",  @tagName(f.private_api),
                "provider " ++ private_section ++ ".url",  trim(f.private_url),
                "provider " ++ private_section ++ ".auth", "none",
                "model.private_model",                     try std.fmt.allocPrint(a, private_prefix ++ "{s}", .{pm}),
            });
        } else if (before != null and before.?.private_model.len > 0) {
            try out.appendSlice(a, &.{ "model.private_model", "" });
        }
    }
    try out.appendSlice(a, &.{ "--home", home });
    return out.toOwnedSlice(a);
}

/// The stored secret the provider's key goes under: the one config.ini
/// names for the provider in use (omnigate: `[model] key`; another:
/// its section's `key`), else harness's default, the provider's name.
pub fn keyName(f: Form, before: ?InUse) []const u8 {
    const name = nameOf(f, before);
    if (before) |u| {
        const in_use = if (u.provider.len == 0) "omnigate" else u.provider;
        if (f.provider == .omnigate) {
            if (u.model_key.len > 0) return u.model_key;
        } else if (std.mem.eql(u8, in_use, name) and u.section_key.len > 0) return u.section_key;
    }
    return name;
}

/// `harness secret add NAME --stdin`: the key comes on its input.
pub fn secretArgv(a: std.mem.Allocator, binary: []const u8, home: []const u8, name: []const u8) ![]const []const u8 {
    return a.dupe([]const u8, &.{ binary, "secret", "add", name, "--stdin", "--home", home });
}

/// `harness config get KEY`.
pub fn readArgv(a: std.mem.Allocator, binary: []const u8, home: []const u8, key: []const u8) ![]const []const u8 {
    return a.dupe([]const u8, &.{ binary, "config", "get", key, "--home", home });
}

/// How many settings "Provider and key…" reads after `model.provider`.
pub const read_count = 11;

/// What "Provider and key…" reads with `harness config get`, after
/// `model.provider` said `provider`: in `inUse`'s order.
pub fn readKeys(a: std.mem.Allocator, provider: []const u8) ![read_count][]const u8 {
    return .{
        "model.model",
        "model.url",
        "model.key",
        try std.fmt.allocPrint(a, "provider {s}.api", .{provider}),
        try std.fmt.allocPrint(a, "provider {s}.url", .{provider}),
        try std.fmt.allocPrint(a, "provider {s}.key", .{provider}),
        try std.fmt.allocPrint(a, "provider {s}.auth", .{provider}),
        "model.private_model",
        "provider " ++ private_section ++ ".api",
        "provider " ++ private_section ++ ".url",
        "provider " ++ private_section ++ ".auth",
    };
}

/// The values in use from `readKeys`' answers.
pub fn inUse(provider: []const u8, values: [read_count][]const u8) InUse {
    return .{
        .provider = provider,
        .model = values[0],
        .url = values[1],
        .model_key = values[2],
        .api = values[3],
        .section_url = values[4],
        .section_key = values[5],
        .auth = values[6],
        .private_model = values[7],
        .private_api = values[8],
        .private_url = values[9],
        .private_auth = values[10],
    };
}

/// The harness the app carries: beside its own program, on every system
/// (macOS: `harness-desk.app/Contents/MacOS/harness`; Windows:
/// `harness.exe` beside `harness-desk.exe`; Linux: `harness` beside
/// `harness-desk`).
pub fn beside(a: std.mem.Allocator, exe_dir: []const u8, windows: bool) ![]const u8 {
    const dir = std.mem.trimEnd(u8, exe_dir, if (windows) "\\/" else "/");
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ dir, if (windows) "\\" else "/", if (windows) "harness.exe" else "harness" });
}

const t = std.testing;

fn expectArgv(want: []const []const u8, got: []const []const u8) !void {
    if (want.len != got.len) {
        std.debug.print("want {d} words, got {d}:\n", .{ want.len, got.len });
        for (got) |g| std.debug.print("  {s}\n", .{g});
        return error.TestExpectedEqual;
    }
    for (want, got) |w, g| try t.expectEqualStrings(w, g);
}

test "provider_table_matches_harness" {
    // the order and labels the screen shows
    const labels = [_][]const u8{ "Anthropic", "OpenAI", "OpenRouter", "opencode", "Venice", "omnigate", "Other" };
    try t.expectEqual(labels.len, entries.len);
    for (labels, entries, 0..) |l, e, i| {
        try t.expectEqualStrings(l, e.label);
        try t.expectEqual(@as(Provider, @fromBackingInt(@intCast(i))), e.id);
    }
    // harness's names (model.zig's presets)
    try t.expectEqualStrings("anthropic", entry(.anthropic).name);
    try t.expectEqualStrings("openai", entry(.openai).name);
    try t.expectEqualStrings("openrouter", entry(.openrouter).name);
    try t.expectEqualStrings("opencode", entry(.opencode).name);
    try t.expectEqualStrings("venice", entry(.venice).name);
    try t.expectEqualStrings("omnigate", entry(.omnigate).name);
    try t.expectEqualStrings("", entry(.other).name);
    // the usual models, as harness's own code and README use them
    try t.expectEqualStrings("claude-sonnet", entry(.omnigate).model);
    try t.expectEqualStrings("claude-haiku", entry(.omnigate).helper.?);
    try t.expectEqualStrings("claude-haiku-5-5", entry(.anthropic).model);
    try t.expectEqualStrings("claude-haiku-4-5", entry(.anthropic).helper.?);
    try t.expectEqualStrings("gpt-5", entry(.openai).model);
    try t.expectEqualStrings("anthropic/claude-sonnet-4", entry(.openrouter).model);
    try t.expectEqualStrings("deepseek-v4-1-flash-1017", entry(.venice).model);
    try t.expectEqualStrings("mistral-small-3-2-24b-instruct", entry(.venice).helper.?);
    // none named for these: the owner types it
    try t.expectEqualStrings("", entry(.opencode).model);
    try t.expectEqualStrings("", entry(.other).model);
    // an address for omnigate and Other only
    for (entries) |e| try t.expectEqual(e.id == .omnigate or e.id == .other, e.address);
}

test "config_argv_per_provider" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectArgv(&.{
        "/b/harness",       "config",          "set",                "model.provider",   "anthropic",
        "model.model",      "claude-haiku-5-5", "model.memory_model", "claude-haiku-4-5", "model.worker_model",
        "claude-haiku-4-5", "--home",          "/h",
    }, try configArgv(a, "/b/harness", "/h", .{ .provider = .anthropic, .model = "claude-haiku-5-5" }, null, .keep));
    try expectArgv(&.{
        "/b/harness",  "config", "set",                "model.provider", "openai",
        "model.model", "gpt-5",  "model.memory_model", "gpt-5",          "model.worker_model",
        "gpt-5",       "--home", "/h",
    }, try configArgv(a, "/b/harness", "/h", .{ .provider = .openai, .model = "gpt-5" }, null, .keep));
    try expectArgv(&.{
        "/b/harness",   "config",             "set",          "model.provider",         "omnigate",
        "model.model",  "claude-sonnet",      "model.url",    "https://og.example.com", "model.memory_model",
        "claude-haiku", "model.worker_model", "claude-haiku", "--home",                 "/h",
    }, try configArgv(a, "/b/harness", "/h", .{ .provider = .omnigate, .model = "claude-sonnet", .url = "https://og.example.com" }, null, .keep));
    // an address of one's own: its section's format and address, in the same call
    try expectArgv(&.{
        "/b/harness",         "config",                   "set",            "provider other.api", "anthropic",
        "provider other.url", "http://127.0.0.1:8080/v1", "model.provider", "other",              "model.model",
        "m1",                 "model.memory_model",       "m1",             "model.worker_model", "m1",
        "--home",             "/h",
    }, try configArgv(a, "/b/harness", "/h", .{ .provider = .other, .model = "m1", .url = "http://127.0.0.1:8080/v1", .api = .anthropic }, null, .keep));
    // values are trimmed
    const trimmed = try configArgv(a, "/b/harness", "/h", .{ .provider = .openai, .model = "  gpt-5 \t" }, null, .keep);
    try t.expectEqualStrings("gpt-5", trimmed[6]);
}

test "helpers_follow_only_on_first_setup_or_a_new_provider" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before: InUse = .{ .provider = "openai", .model = "gpt-5" };
    // the same provider, another model: the helpers the owner may have tuned stay
    try expectArgv(&.{ "/b/harness", "config", "set", "model.provider", "openai", "model.model", "gpt-5-mini", "--home", "/h" }, try configArgv(a, "/b/harness", "/h", .{ .provider = .openai, .model = "gpt-5-mini" }, before, .keep));
    // another provider: they follow, since the old ones were the old provider's
    const moved = try configArgv(a, "/b/harness", "/h", .{ .provider = .anthropic, .model = "claude-haiku-5-5" }, before, .keep);
    try t.expectEqualStrings("model.memory_model", moved[7]);
    try t.expectEqualStrings("claude-haiku-4-5", moved[8]);
    // a section of one's own named as before: the same provider
    const own: InUse = .{ .provider = "local", .model = "llama3.1:8b", .api = "openai", .section_url = "http://127.0.0.1:11434/v1" };
    const same = try configArgv(a, "/b/harness", "/h", .{ .provider = .other, .model = "qwen", .url = "http://127.0.0.1:11434/v1" }, own, .keep);
    try expectArgv(&.{ "/b/harness", "config", "set", "provider local.api", "openai", "provider local.url", "http://127.0.0.1:11434/v1", "model.provider", "local", "model.model", "qwen", "--home", "/h" }, same);
}

test "key_name_per_provider" {
    // first setup: harness's defaults
    try t.expectEqualStrings("anthropic", keyName(.{ .provider = .anthropic }, null));
    try t.expectEqualStrings("openrouter", keyName(.{ .provider = .openrouter }, null));
    try t.expectEqualStrings("opencode", keyName(.{ .provider = .opencode }, null));
    try t.expectEqualStrings("openai", keyName(.{ .provider = .openai }, null));
    try t.expectEqualStrings("omnigate", keyName(.{ .provider = .omnigate }, null));
    try t.expectEqualStrings("other", keyName(.{ .provider = .other }, null));
    // later: the secret config.ini names
    try t.expectEqualStrings("og-work", keyName(.{ .provider = .omnigate }, .{ .provider = "anthropic", .model_key = "og-work" }));
    try t.expectEqualStrings("my-anthropic", keyName(.{ .provider = .anthropic }, .{ .provider = "anthropic", .section_key = "my-anthropic" }));
    // a section key belongs to the provider in use, not to another one
    try t.expectEqualStrings("openai", keyName(.{ .provider = .openai }, .{ .provider = "anthropic", .section_key = "my-anthropic" }));
    try t.expectEqualStrings("local", keyName(.{ .provider = .other }, .{ .provider = "local", .api = "openai" }));
    try t.expectEqualStrings("lan-key", keyName(.{ .provider = .other }, .{ .provider = "local", .api = "openai", .section_key = "lan-key" }));
}

test "problems_name_the_field" {
    try t.expectEqualStrings("Model is empty.", problem(.{ .provider = .opencode, .model = "  " }).?);
    try t.expectEqualStrings("Address is empty.", problem(.{ .provider = .omnigate, .model = "claude-sonnet" }).?);
    try t.expectEqualStrings("Address must start with http:// or https://.", problem(.{ .provider = .other, .model = "m", .url = "127.0.0.1:8080" }).?);
    try t.expect(problem(.{ .provider = .other, .model = "m", .url = " https://gw.example.com/v1 " }) == null);
    // an address is ignored where none is taken
    try t.expect(problem(.{ .provider = .anthropic, .model = "claude-haiku-5-5", .url = "junk" }) == null);
}

test "a_hand_made_section_reads_as_other_and_saves_to_it" {
    const own: InUse = .{ .provider = "local", .model = "llama3.1:8b", .api = "anthropic", .section_url = "http://127.0.0.1:11434/v1", .url = "" };
    const f = formOf(own);
    try t.expectEqual(Provider.other, f.provider);
    try t.expectEqual(Api.anthropic, f.api);
    try t.expectEqualStrings("http://127.0.0.1:11434/v1", f.url);
    try t.expectEqualStrings("llama3.1:8b", f.model);
    try t.expectEqualStrings("local", sectionOf(own));
    try t.expectEqualStrings("other", sectionOf(null));
    try t.expectEqualStrings("other", sectionOf(.{ .provider = "anthropic" }));
    // a preset reads as itself; omnigate's address is [model] url
    const og = formOf(.{ .provider = "omnigate", .model = "claude-sonnet", .url = "https://og.example.com" });
    try t.expectEqual(Provider.omnigate, og.provider);
    try t.expectEqualStrings("https://og.example.com", og.url);
    try t.expectEqual(Provider.openrouter, formOf(.{ .provider = "openrouter", .model = "x/y" }).provider);
    // no provider printed: harness's default
    try t.expectEqual(Provider.omnigate, formOf(.{}).provider);
}

test "values_are_single_argv_words" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try configArgv(a, "/b/harness", "/h", .{ .provider = .other, .model = "a b \"c\" ; d", .url = "https://x.example/v1?a=1&b=2" }, null, .keep);
    var seen_model = false;
    for (got) |w| if (std.mem.eql(u8, w, "a b \"c\" ; d")) {
        seen_model = true;
    };
    try t.expect(seen_model);
    try expectArgv(&.{ "/b/harness", "init", "--home", "/h" }, try initArgv(a, "/b/harness", "/h"));
    try expectArgv(&.{ "/b/harness", "secret", "add", "anthropic", "--stdin", "--home", "/h" }, try secretArgv(a, "/b/harness", "/h", "anthropic"));
    try expectArgv(&.{ "/b/harness", "config", "get", "provider local.url", "--home", "/h" }, try readArgv(a, "/b/harness", "/h", "provider local.url"));
}

test "provider_and_key_reads_these_settings" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const keys = try readKeys(arena.allocator(), "local");
    try expectArgv(&.{ "model.model", "model.url", "model.key", "provider local.api", "provider local.url", "provider local.key", "provider local.auth" }, keys[0..7]);
    const u = inUse("local", .{ "llama3.1:8b", "", "omnigate", "openai", "http://127.0.0.1:11434/v1", "", "none", "", "openai", "http://127.0.0.1:11434/v1", "none" });
    try t.expectEqualStrings("none", u.auth);
    try t.expectEqualStrings("local", u.provider);
    try t.expectEqualStrings("llama3.1:8b", u.model);
    try t.expectEqualStrings("omnigate", u.model_key);
    try t.expectEqualStrings("openai", u.api);
    try t.expectEqualStrings("http://127.0.0.1:11434/v1", u.section_url);
    try t.expectEqualStrings("", u.section_key);
}

test "the_private_model_is_read_with_the_values_in_use" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const keys = try readKeys(arena.allocator(), "anthropic");
    try t.expectEqual(@as(usize, read_count), keys.len);
    try expectArgv(&.{ "model.private_model", "provider local.api", "provider local.url", "provider local.auth" }, keys[7..]);
    const u = inUse("anthropic", .{ "claude-haiku-5-5", "", "", "", "", "", "", "local:llama3.1:8b", "anthropic", "http://127.0.0.1:11434/v1", "none" });
    try t.expectEqualStrings("local:llama3.1:8b", u.private_model);
    try t.expectEqualStrings("anthropic", u.private_api);
    try t.expectEqualStrings("http://127.0.0.1:11434/v1", u.private_url);
    try t.expectEqualStrings("none", u.private_auth);
    // the form for them: the model without the section's name
    const f = formOf(u);
    try t.expectEqualStrings("llama3.1:8b", f.private_model);
    try t.expectEqualStrings("http://127.0.0.1:11434/v1", f.private_url);
    try t.expectEqual(Api.anthropic, f.private_api);
    // none set: empty fields, the usual format
    const none = formOf(.{ .provider = "anthropic", .model = "m" });
    try t.expectEqualStrings("", none.private_model);
    try t.expectEqual(Api.openai, none.private_api);
}

test "the_screen_owns_the_private_model_only_as_a_keyless_local_section" {
    // nothing there yet, or what the screen (or the README's example) wrote
    try t.expect(privateOwned(null));
    try t.expect(privateOwned(.{ .provider = "anthropic" }));
    try t.expect(privateOwned(.{ .provider = "anthropic", .private_model = "local:llama3.1:8b", .private_api = "openai", .private_url = "http://127.0.0.1:11434/v1", .private_auth = "none" }));
    // another provider's model, [provider local] in use for the usual model,
    // or a [provider local] that takes a key: config.ini's
    try t.expect(!privateOwned(.{ .provider = "anthropic", .private_model = "openrouter:x/y" }));
    try t.expect(!privateOwned(.{ .provider = "local", .private_api = "openai", .private_url = "http://127.0.0.1:11434/v1", .private_auth = "none" }));
    try t.expect(!privateOwned(.{ .provider = "anthropic", .private_api = "openai", .private_url = "https://llm.example.com/v1", .private_auth = "" }));
    try t.expect(!privateOwned(.{ .provider = "anthropic", .private_model = "local:m", .private_api = "openai", .private_url = "https://llm.example.com/v1", .private_auth = "bearer" }));
    // and its form shows none of it
    try t.expectEqualStrings("", formOf(.{ .provider = "anthropic", .private_model = "openrouter:x/y" }).private_model);
}

test "the_private_model_is_written_with_its_section_in_the_same_call" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before: InUse = .{ .provider = "anthropic", .model = "claude-haiku-5-5" };
    const f: Form = .{ .provider = .anthropic, .model = "claude-haiku-5-5", .private_model = " llama3.1:8b ", .private_url = " http://127.0.0.1:11434/v1 ", .private_api = .openai };
    try expectArgv(&.{
        "/b/harness",         "config",                "set",
        "model.provider",     "anthropic",             "model.model",
        "claude-haiku-5-5",    "provider local.api",    "openai",
        "provider local.url", "http://127.0.0.1:11434/v1", "provider local.auth",
        "none",               "model.private_model",   "local:llama3.1:8b",
        "--home",             "/h",
    }, try configArgv(a, "/b/harness", "/h", f, before, .keep));
    // emptied where the screen had shown one: cleared, the section left
    var had = before;
    had.private_model = "local:llama3.1:8b";
    had.private_api = "openai";
    had.private_url = "http://127.0.0.1:11434/v1";
    had.private_auth = "none";
    const cleared = try configArgv(a, "/b/harness", "/h", .{ .provider = .anthropic, .model = "claude-haiku-5-5" }, had, .keep);
    try expectArgv(&.{ "/b/harness", "config", "set", "model.provider", "anthropic", "model.model", "claude-haiku-5-5", "model.private_model", "", "--home", "/h" }, cleared);
    // none before and none now: nothing about it
    const plain = try configArgv(a, "/b/harness", "/h", .{ .provider = .anthropic, .model = "claude-haiku-5-5" }, before, .keep);
    for (plain) |w| try t.expect(std.mem.indexOf(u8, w, "private") == null and std.mem.indexOf(u8, w, "local") == null);
    // config.ini's own (another provider's model): never written, whatever the form says
    var theirs = before;
    theirs.private_model = "openrouter:x/y";
    const kept = try configArgv(a, "/b/harness", "/h", f, theirs, .keep);
    for (kept) |w| try t.expect(std.mem.indexOf(u8, w, "private") == null and std.mem.indexOf(u8, w, "local") == null);
}

test "a_private_model_needs_an_address" {
    const ok: Form = .{ .provider = .anthropic, .model = "m", .private_model = "llama3.1:8b", .private_url = "http://127.0.0.1:11434/v1" };
    try t.expect(problem(ok) == null);
    var f = ok;
    f.private_url = " ";
    try t.expectEqualStrings("Private model: Address is empty.", problem(f).?);
    f.private_url = "127.0.0.1:11434";
    try t.expectEqualStrings("Private model: Address must start with http:// or https://.", problem(f).?);
    f.private_url = "http://127.0.0.1:11434/v 1";
    try t.expectEqualStrings("Private model: Address has a character that can't be used.", problem(f).?);
    f = ok;
    f.private_model = "-x";
    try t.expectEqualStrings("Private model: Model can't start with a dash.", problem(f).?);
    f.private_model = "a\nb";
    try t.expectEqualStrings("Private model: Model has a character that can't be used.", problem(f).?);
    // no model: the address isn't looked at
    try t.expect(problem(.{ .provider = .anthropic, .model = "m", .private_url = "nonsense" }) == null);
}

test "harness_sits_beside_the_apps_program" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("/Applications/harness-desk.app/Contents/MacOS/harness", try beside(a, "/Applications/harness-desk.app/Contents/MacOS", false));
    try t.expectEqualStrings("/opt/harness/harness", try beside(a, "/opt/harness/", false));
    try t.expectEqualStrings("C:\\Program Files\\harness\\harness.exe", try beside(a, "C:\\Program Files\\harness", true));
}

test "other_without_a_key_takes_none_and_a_new_key_takes_it_back" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f: Form = .{ .provider = .other, .model = "llama3.1:8b", .url = "http://127.0.0.1:11434/v1" };
    const none = try configArgv(a, "/b/harness", "/h", f, null, .none);
    try t.expectEqualStrings("provider other.auth", none[7]);
    try t.expectEqualStrings("none", none[8]);
    // a key now, where none was taken: the format's own way of sending it
    const was: InUse = .{ .provider = "other", .model = "m", .api = "anthropic", .section_url = "http://x/v1", .auth = "none" };
    const given = try configArgv(a, "/b/harness", "/h", .{ .provider = .other, .model = "m", .url = "http://x/v1", .api = .anthropic }, was, .given);
    try t.expectEqualStrings("provider other.auth", given[7]);
    try t.expectEqualStrings("x-api-key", given[8]);
    // a way of sending it set by hand stays
    var hand = was;
    hand.auth = "bearer";
    const kept = try configArgv(a, "/b/harness", "/h", .{ .provider = .other, .model = "m", .url = "http://x/v1", .api = .anthropic }, hand, .given);
    for (kept) |w| try t.expect(!std.mem.endsWith(u8, w, ".auth"));
    // presets never get an auth line
    for (try configArgv(a, "/b/harness", "/h", .{ .provider = .openai, .model = "gpt-5" }, null, .given)) |w| try t.expect(!std.mem.endsWith(u8, w, ".auth"));
    try t.expect(keyOptional(.other) and !keyOptional(.anthropic) and !keyOptional(.omnigate));
}

test "the_address_is_checked_as_harness_checks_it" {
    // harness takes http:// and https:// as written, lower case
    try t.expectEqualStrings("Address must start with http:// or https://.", problem(.{ .provider = .other, .model = "m", .url = "HTTPS://gw.example.com/v1" }).?);
}

test "a_key_loses_the_spaces_around_it" {
    try t.expectEqualStrings("sk-abc", trimKey(" sk-abc \r\n"));
    try t.expectEqualStrings("sk a", trimKey("\tsk a\n"));
    try t.expectEqualStrings("", trimKey(" \n"));
}

test "a_plain_address_that_is_not_this_computer_is_told_apart" {
    for ([_][]const u8{
        "http://gateway.example.com/v1",
        "http://192.168.1.20:8080/v1",
        " http://10.0.0.2 ",
        "http://localhost.example.com/v1",
        "http://127.0.0.1.example.com",
        "http://127.0.0.1@gateway.example.com/v1",
        "http://[2001:db8::1]:8080/v1",
        "http://1270.0.0.1/v1",
    }) |u| try t.expect(plainRemote(u));
    for ([_][]const u8{
        "https://gateway.example.com/v1",
        "http://localhost:8080/v1",
        "http://LOCALHOST/v1",
        "http://app.localhost/v1",
        "http://127.0.0.1:9/v1",
        "http://127.8.9.10",
        "http://[::1]:8080/v1",
        "http://me@127.0.0.1:9/v1",
        "http://",
        "",
        "gateway.example.com",
    }) |u| try t.expect(!plainRemote(u));
}

test "a_model_or_address_that_isnt_one_value_is_refused" {
    // what would read as an option, or carry a second line into config.ini
    try t.expectEqualStrings("Model can't start with a dash.", problem(.{ .provider = .anthropic, .model = "--home" }).?);
    try t.expectEqualStrings("Model can't start with a dash.", problem(.{ .provider = .anthropic, .model = "  -x" }).?);
    try t.expectEqualStrings("Model has a character that can't be used.", problem(.{ .provider = .anthropic, .model = "a\nmodel.url = http://x" }).?);
    try t.expectEqualStrings("Model has a character that can't be used.", problem(.{ .provider = .anthropic, .model = "a\x00b" }).?);
    try t.expectEqualStrings("Model has a character that can't be used.", problem(.{ .provider = .anthropic, .model = "a\x7fb" }).?);
    try t.expectEqualStrings("Address has a character that can't be used.", problem(.{ .provider = .other, .model = "m", .url = "http://a\r\nauth = none" }).?);
    try t.expectEqualStrings("Address has a character that can't be used.", problem(.{ .provider = .other, .model = "m", .url = "http://a b" }).?);
    // the usual ones pass, with the line end a paste brings
    try t.expect(problem(.{ .provider = .anthropic, .model = "claude-opus-4-5\n" }) == null);
    try t.expect(problem(.{ .provider = .other, .model = "llama3.1:8b", .url = " http://127.0.0.1:11434/v1 " }) == null);
    try t.expect(problem(.{ .provider = .other, .model = "meta/llama 3", .url = "https://x.example/v1" }) == null);
}

test "hosts_compare_without_case_port_or_path" {
    try t.expect(sameHost("https://a.example/v1", " https://A.Example:8443/v2?x "));
    try t.expect(sameHost("http://user@a.example", "https://a.example#f"));
    try t.expect(sameHost("http://[::1]:8080/v1", "http://[::1]/"));
    try t.expect(sameHost("", ""));
    try t.expect(!sameHost("https://a.example", "https://b.example"));
    try t.expect(!sameHost("https://a.example", "https://a.example.b.example"));
    try t.expect(!sameHost("https://a.example", "https://a.example@b.example/"));
    try t.expect(!sameHost("https://a.example", ""));
    try t.expectEqualStrings("a.example", hostOf("https://a.example:1/x"));
    try t.expectEqualStrings("", hostOf("a.example"));
}
