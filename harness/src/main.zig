//! harness: a personal agent you talk to in Telegram or the terminal.
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const mcp = @import("mcp.zig");
const awake = @import("awake.zig");
const config = @import("config.zig");
const core_mod = @import("core.zig");
const store_mod = @import("store.zig");
const telegram = @import("telegram.zig");
const whatsapp = @import("whatsapp.zig");
const imessage = @import("imessage.zig");
const log_mod = @import("log.zig");
const util = @import("util.zig");
const zones = @import("zones.zig");
const agent = @import("agent.zig");
const logins = @import("logins.zig");
const totp = @import("totp.zig");
const session = @import("session.zig");
const history_mod = @import("history.zig");
const changes_mod = @import("changes.zig");
const owntools = @import("owntools.zig");
const remote = @import("remote.zig");
const folders = @import("folders.zig");
const inbox_mod = @import("inbox.zig");
const model = @import("model.zig");
const agents = @import("agents.zig");
const oauth = @import("oauth.zig");
const connectors = @import("connectors.zig");
const mcp_add = @import("mcp_add.zig");
const scrub = @import("scrub.zig");
const undo_mod = @import("undo.zig");
const doctor = @import("doctor.zig");
const ocr = @import("ocr.zig");
const documents = @import("documents.zig");
const audit = @import("audit.zig");
const receipt = @import("receipt.zig");
const cases_mod = @import("cases.zig");
const gate_mod = @import("gate.zig");
const environments = @import("environments.zig");
const rules_mod = @import("rules.zig");
const hermes_import = @import("hermes_import.zig");
const skill_cmd = @import("skill_cmd.zig");
const setupfile = @import("setupfile.zig");
const triggers_mod = @import("triggers.zig");
const deskwin = @import("deskwin.zig");
const autostart = @import("autostart.zig");
const mail_mod = @import("mail.zig");
const sock = @import("sock.zig");
const acpserve = @import("acpserve.zig");
const avatar = @import("avatar.zig");
const config_cmd = @import("config_cmd.zig");
const Io = std.Io;
const Core = core_mod.Core;

const usage =
    \\harness: a personal agent you talk to on the desk, in Telegram or the terminal.
    \\
    \\Usage: harness [--home DIR] COMMAND
    \\
    \\  init [--butler] [--provider NAME]
    \\                             write the data folder with commented defaults; asks
    \\                             which model provider (anthropic, openai, openrouter,
    \\                             local, omnigate, venice) and whether it is a home butler
    \\  config set SECTION.KEY VALUE
    \\                             write one setting in config.ini (comments kept; a
    \\                             value that doesn't read is refused, the file untouched)
    \\  config get SECTION.KEY     the value in use; a named section: provider NAME.url, client NAME.servers
    \\  secret add NAME [--stdin]  store a secret (typed, not shown)
    \\  secret rm NAME             remove a stored secret
    \\  secret list                which of the configured secrets are stored
    \\  login add NAME --site HOST [--username U] [--stdin]
    \\                             an account of the agent's own (password and
    \\                             TOTP secret typed, not shown)
    \\  login list                 the agent's logins and what is stored for them
    \\  login rm NAME              remove a login, its secrets and its browser profile
    \\  pair                       print a code to send to the bot as /pair CODE
    \\  run                        run the agent: the desk, the scheduler, and Telegram
    \\                             when a bot token is stored
    \\  stop                       ask the running harness to stop, and wait for it
    \\  open                       open the desk app (harness-desk), or bring it to the front
    \\  autostart [on|off]         start harness run when you log in, or no longer; alone: which
    \\  chat                       talk to the agent in this terminal
    \\  acp                        be an agent of your code editor (Agent Client
    \\                             Protocol on stdin and stdout; docs/acp.md)
    \\  brief [NAME]               collect and print a brief now
    \\  research "QUESTION" [--minutes N] [--pages N]
    \\                             deep research in this terminal: progress on stderr, the
    \\                             report's path on stdout (docs/research.md); Ctrl-C stops
    \\                             it and the report of what was kept is written
    \\  task run NAME              run a scheduled task now and print its answer
    \\  trigger list | test NAME | run NAME
    \\                             the triggers (triggers.ini); a poll
    \\                             now that keeps nothing; a poll now and its action
    \\  trigger add CARD [--yes]   a website's card (a file or an https link): one
    \\                             triggers.ini section, shown first; what it reads
    \\                             and does counts as outside text from that site
    \\  goal list | run NAME       the goals (goals.ini); one run of a goal now
    \\  workflow list | check FILE | start NAME [TEXT] | stop NAME#N|NAME
    \\                             the workflows and their instances; harness's
    \\                             reading of a file; an instance started and run
    \\                             here until it waits; one stopped
    \\  memory [list|forget ID|correct ID TEXT|lesson TEXT]
    \\  people list | show NAME    the people you deal with, for their birthdays
    \\                             (state/people/): a line each, one in full
    \\  snapshot list FOLDER | take FOLDER [LABEL] | changes FOLDER ID | restore FOLDER ID
    \\                             a folder's snapshots, one now, what changed, put it back
    \\  undo RUN                   undo what run RUN changed in files
    \\  env list | check NAME | rm NAME | key NAME
    \\                             where commands can run (environments.ini): list them,
    \\                             try one, remove one's home; a remote's own SSH key
    \\                             and its host key, kept once you confirm it
    \\  agent list | show NAME | rm NAME
    \\                             the agent definitions (agents/); rm keeps
    \\                             the file in state/agents/NAME/versions/
    \\  changes                    what the agent changed about its own setup (triggers,
    \\                             skills, definitions, ...), newest first, read only;
    \\                             /change undo N in the chat takes one back
    \\  tool list | show NAME | check NAME | rm NAME
    \\                             the tools the agent wrote (tools/); one in full;
    \\                             run its check in the sandbox (a tool a setup file
    \\                             brought in is offered once it passed); remove one
    \\                             (its folder is kept in state/tools/)
    \\  log verify                 check the action log's chain
    \\  log tail [N]               print the last N log lines (default 20)
    \\  log runs [N]               a line per run, the last N (default 20)
    \\  log session RID [--json]   a run and its helpers, step by step
    \\  log search WORDS           earlier turns, the most relevant first
    \\                             (an argument with spaces is a phrase)
    \\  app list | approve NAME | rm NAME
    \\                             the apps in apps/: list them, serve one as its files
    \\                             are now, remove one with its data
    \\  mcp list                   the MCP servers in mcp.ini: kind, sign-in and tools
    \\  mcp login NAME             sign in to a server with login = oauth (prints a link)
    \\  mcp logout NAME            forget a server's sign-in
    \\  mcp add NAME [--env K=V]... [--secret ENV:STORED]... -- CMD [ARGS...]
    \\                             a program's server into mcp.ini (like claude mcp add)
    \\  mcp add NAME --url URL [--sign-in oauth|token|none]
    \\                             a server at a url (as connect --url)
    \\  mcp import FILE.json [--replace]
    \\                             the servers of Claude Desktop's config, .mcp.json or
    \\                             Cursor's mcp.json into mcp.ini, no secret written
    \\  connect [NAME]             the directory of services to connect; one set up in
    \\                             mcp.ini and signed in to (its reads then ask no one)
    \\  connect NAME --client-id ID
    \\                             one that signs in with a client of yours (Google's)
    \\  connect NAME --url URL [--sign-in oauth|token|none]
    \\                             a service the directory lacks
    \\  disconnect NAME            take a server out of mcp.ini and forget its sign-in
    \\  inbox [--json]             what waits for you (--json: every item kept, format v1)
    \\  audit [--all] [--json]     try calls hostile text would ask for against your
    \\                             rules, grants and mcp.ini: which would run without
    \\                             asking, and your own allow lines; nothing is run or
    \\                             sent; exit 1 when a tried call is open
    \\  receipt N [--out FILE]     a signed record of action N of the log (N: the number
    \\                             of a tool call's line, as harness log tail shows it):
    \\                             who asked, the gate's decision and why, the result
    \\  receipt verify FILE [--key HEX]
    \\                             check a receipt's signature (with the key you were
    \\                             given, else the one inside it) and, on the install
    \\                             that issued it, its lines against the log
    \\  receipt key                this install's public key, to give with a receipt
    \\  case N record [--out FILE] a case's whole record (cases), signed with the
    \\                             receipts' key: its file, its documents re-hashed,
    \\                             a receipt for each call it names
    \\  case verify FILE [--key HEX]
    \\                             check a case record's signature and its receipts
    \\  ocr FILE [--lang LANG]     the text of an image or a PDF as this computer reads it
    \\                             (a scanned PDF by its pages' pictures): no model,
    \\                             nothing sent; by tesseract, headsight on macOS, or
    \\                             Windows's own text recognition
    \\  health                     exit 0 if `harness run` is running and recent
    \\  doctor                     a line per piece (harness run, the bot, the model, the
    \\                             home, the car, triggers, voice, quiet hours, what your
    \\                             rules let through): what to do
    \\                             for each that doesn't work; one short model request
    \\  report                     one file for a bug report, secrets masked: the version,
    \\                             the settings, the log's last 200 lines, doctor's lines
    \\  import hermes [--from DIR] [--profile NAME] [--dry-run] [--yes] [--bundled]
    \\                             bring over a Hermes setup's memory, skills and MCP
    \\                             servers, the rest as a checklist; the plan first, no
    \\                             key copied (README: Coming from Hermes)
    \\  setup export [FILE]        the settings files as one file to carry or share
    \\                             (NAME.harness-setup.json): no secret, no state, no
    \\                             memory; what was left out is listed
    \\  setup import FILE [--yes]  a setup file into this data folder: every file
    \\                             checked, what it changes and lets happen shown
    \\                             first; what it replaces is kept (state/imports/)
    \\  skill add SOURCE [--skill NAME] [--yes]
    \\                             install a skill: a folder, OWNER/REPO[/PATH][@REF]
    \\                             from GitHub, or an https link to a SKILL.md; what it
    \\                             holds and asks for is shown first
    \\  skill list | show NAME | rm NAME
    \\                             the skills and where each came from; one in full;
    \\                             remove one
    \\  skill update [NAME] [--force] [--yes]
    \\                             fetch again and show what changed; an edited one only
    \\                             with --force
    \\  avatar check NAME          check the desk's avatar pack in avatars/NAME: its
    \\                             files, avatar.ini and the head file
    \\  version | help
    \\
    \\The data folder is --home (anywhere on the line), else HARNESS_HOME, else
    \\~/.local/share/harness (%LOCALAPPDATA%\harness on Windows). Arguments a
    \\command does not take are refused. Secrets go to the macOS Keychain,
    \\the Windows Credential Manager, or (Linux, or HARNESS_STORE=DIR) files
    \\readable only by you.
    \\
;

const Exit = enum(u8) { ok = 0, failed = 1, usage = 2 };

const App = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    home: []const u8 = "",
    /// Where this folder's secrets are kept (`prepareStore`).
    store_cache: ?store_mod.Store = null,
    /// The notes `open` said on stderr (a key missing, mcp.ini's problems):
    /// the desk alone says them too, where the owner reads.
    notes: std.ArrayList([]const u8) = .empty,

    /// A note at start: on stderr, and kept for the desk.
    fn note(app: *App, comptime fmt: []const u8, args: anytype) void {
        complain(fmt, args);
        const line = std.fmt.allocPrint(app.arena, fmt, args) catch return;
        const plain = if (std.mem.startsWith(u8, line, "note: ")) line["note: ".len..] else line;
        app.notes.append(app.arena, plain) catch {};
    }

    fn defaultHome(app: *App) ![]const u8 {
        if (app.env.get("HARNESS_HOME")) |h| if (h.len > 0) return h;
        return app.builtinHome();
    }

    /// The folder harness uses with no --home and no HARNESS_HOME.
    fn builtinHome(app: *App) ![]const u8 {
        if (builtin.os.tag == .windows) {
            const base = app.env.get("LOCALAPPDATA") orelse return error.NoHomeDirectory;
            return std.fs.path.join(app.arena, &.{ base, "harness" });
        }
        if (app.env.get("XDG_DATA_HOME")) |x| if (x.len > 0) return std.fs.path.join(app.arena, &.{ x, "harness" });
        const home = app.env.get("HOME") orelse return error.NoHomeDirectory;
        return std.fs.path.join(app.arena, &.{ home, ".local", "share", "harness" });
    }

    /// Works out where this folder's secrets are kept: HARNESS_STORE=DIR as
    /// given; the Keychain or the Credential Manager under the folder's own
    /// namespace (the built-in folder, and any an earlier harness used, keep
    /// the one every earlier harness used); elsewhere DATA/secrets.
    fn prepareStore(app: *App) !void {
        app.store_cache = try store_mod.forFolder(app.io, app.arena, builtin.os.tag, app.env.get("HARNESS_STORE"), app.home, app.isDefaultHome());
    }

    /// Whether `home` is the folder harness uses with no --home and no
    /// HARNESS_HOME.
    fn isDefaultHome(app: *App) bool {
        const d = app.builtinHome() catch return false;
        return samePath(app.io, app.arena, app.home, d);
    }

    fn store(app: *App) store_mod.Store {
        return app.store_cache.?;
    }

    fn settings(app: *App) !config.Config {
        const p = try std.fs.path.join(app.arena, &.{ app.home, "config.ini" });
        const text = Io.Dir.cwd().readFileAlloc(app.io, p, app.arena, .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => {
                complain("no data folder at {s}; run: harness init", .{app.home});
                return error.Reported;
            },
            else => return e,
        };
        var cfg = config.parse(app.arena, text) catch {
            const why = (core_mod.parseProblem(app.arena, p, text, config.parse) catch null) orelse "it has an error";
            complain("{s}", .{why});
            return error.Reported;
        };
        // no provider set up and a key at hand: that provider
        _ = config.autoProvider(&cfg, app.keysAt());
        return cfg;
    }

    /// A provider's key from the environment (ANTHROPIC_API_KEY,
    /// OPENAI_API_KEY), used when none is stored; null: not set.
    fn envKey(app: *App, provider: []const u8) ?[]const u8 {
        const s = config.starterFor(provider) orelse return null;
        if (s.env_key.len == 0) return null;
        const v = std.mem.trim(u8, app.env.get(s.env_key) orelse return null, " \t\r\n");
        return if (v.len > 0) v else null;
    }

    /// Whether `provider`'s key is stored or in the environment.
    fn keyAt(app: *App, provider: []const u8) bool {
        if (app.envKey(provider) != null) return true;
        const s = app.store_cache orelse return false;
        return (s.get(app.io, app.arena, provider) catch null) != null;
    }

    fn keysAt(app: *App) config.KeysAt {
        return .{ .anthropic = app.keyAt("anthropic"), .openai = app.keyAt("openai") };
    }

    fn secrets(app: *App, cfg: config.Config) core_mod.Secrets {
        const s = app.store();
        // the providers' key names ([provider omnigate] may rename omnigate's)
        const set = model.Providers.resolve(app.arena, config.providerSettings(cfg), model.no_keys) catch model.Providers{ .list = &.{} };
        var named = app.namedSecrets(s, set);
        // the key of [memory] embeddings' service, when one is stored
        if (cfg.memory.embeddings.len > 0) if (s.get(app.io, app.arena, "embeddings") catch null) |v| {
            named = std.mem.concat(app.arena, core_mod.Secrets.Named, &.{ named, &.{.{ .name = "embeddings", .value = v }} }) catch named;
        };
        return .{
            .omnigate = s.get(app.io, app.arena, if (set.find("omnigate")) |p| p.key_name else cfg.model.key) catch null,
            .telegram = s.get(app.io, app.arena, cfg.chat.token) catch null,
            .search = s.get(app.io, app.arena, cfg.search.key) catch null,
            .named = app.withWhatsApp(s, cfg, named),
        };
    }

    /// `named` and WhatsApp's three secrets when it is on (masked in all
    /// tool output like the rest).
    fn withWhatsApp(app: *App, s: store_mod.Store, cfg: config.Config, named: []const core_mod.Secrets.Named) []const core_mod.Secrets.Named {
        const w = cfg.whatsapp;
        if (w.phone_number_id.len == 0) return named;
        var out: std.ArrayList(core_mod.Secrets.Named) = .empty;
        out.appendSlice(app.arena, named) catch return named;
        for ([_][]const u8{ w.token, w.app_secret, w.verify_token }) |name| {
            const v = (s.get(app.io, app.arena, name) catch null) orelse continue;
            out.append(app.arena, .{ .name = name, .value = v }) catch {};
        }
        return out.items;
    }

    /// The MCP servers' secrets, those folders.ini's vars name, the
    /// logins' passwords and TOTP seeds, and every provider's key but
    /// omnigate's (masked in all tool output; an agent definition may name
    /// any provider).
    fn namedSecrets(app: *App, s: store_mod.Store, providers: model.Providers) []const core_mod.Secrets.Named {
        var out: std.ArrayList(core_mod.Secrets.Named) = .empty;
        for (providers.list) |p| {
            if (std.mem.eql(u8, p.name, "omnigate") or p.auth == .none) continue;
            const known = for (out.items) |n| {
                if (std.mem.eql(u8, n.name, p.key_name)) break true;
            } else false;
            if (known) continue;
            // stored, else the environment's (masked like a stored one)
            const v = (s.get(app.io, app.arena, p.key_name) catch null) orelse app.envKey(p.name) orelse continue;
            out.append(app.arena, .{ .name = p.key_name, .value = v }) catch {};
        }
        out.appendSlice(app.arena, app.mcpSecrets(s)) catch {};
        out.appendSlice(app.arena, app.folderSecrets(s)) catch {};
        for (app.loginList()) |l| for ([_]logins.Kind{ .password, .totp }) |k| {
            var nb: [96]u8 = undefined;
            const name = logins.secretName(&nb, l.name, k);
            const v = (s.get(app.io, app.arena, name) catch null) orelse continue;
            out.append(app.arena, .{ .name = app.arena.dupe(u8, name) catch continue, .value = v }) catch {};
        };
        return out.items;
    }

    fn loginsPath(app: *App) []const u8 {
        return std.fs.path.join(app.arena, &.{ app.home, "logins.ini" }) catch "logins.ini";
    }

    fn loginList(app: *App) []const logins.Login {
        const text = Io.Dir.cwd().readFileAlloc(app.io, app.loginsPath(), app.arena, .limited(1 << 20)) catch return &.{};
        return logins.parse(app.arena, text) catch &.{};
    }

    /// The stored secrets folders.ini's `vars` name.
    fn folderSecrets(app: *App, s: store_mod.Store) []const core_mod.Secrets.Named {
        const p = std.fs.path.join(app.arena, &.{ app.home, "folders.ini" }) catch return &.{};
        const text = Io.Dir.cwd().readFileAlloc(app.io, p, app.arena, .limited(1 << 20)) catch return &.{};
        const f = folders.parse(app.arena, text) catch return &.{};
        var out: std.ArrayList(core_mod.Secrets.Named) = .empty;
        for (f.sections) |sec| for (sec.vars) |v| {
            const value = (s.get(app.io, app.arena, v.secret) catch null) orelse continue;
            out.append(app.arena, .{ .name = v.secret, .value = value }) catch {};
        };
        return out.items;
    }

    /// The stored secrets the servers in mcp.ini name: their programs'
    /// variables, their tokens, and their sign-ins' tokens and client.
    fn mcpSecrets(app: *App, s: store_mod.Store) []const core_mod.Secrets.Named {
        const p = std.fs.path.join(app.arena, &.{ app.home, "mcp.ini" }) catch return &.{};
        const text = Io.Dir.cwd().readFileAlloc(app.io, p, app.arena, .limited(1 << 20)) catch return &.{};
        const cfgs = mcp.parseConfig(app.arena, text) catch return &.{};
        var out: std.ArrayList(core_mod.Secrets.Named) = .empty;
        for (cfgs) |sc| {
            for (sc.secrets) |es| {
                const v = (s.get(app.io, app.arena, es.secret) catch null) orelse continue;
                out.append(app.arena, .{ .name = es.secret, .value = v }) catch {};
            }
            if (sc.token.len > 0) if (s.get(app.io, app.arena, sc.token) catch null) |v| out.append(app.arena, .{ .name = sc.token, .value = v }) catch {};
            if (sc.login) {
                var nb: [40]u8 = undefined;
                const name = app.arena.dupe(u8, mcp.signinSecret(&nb, sc.name)) catch continue;
                const tk = (oauth.load(app.io, app.arena, s, name) catch null) orelse continue;
                for (tk.secrets(app.arena, name) catch continue) |x| out.append(app.arena, .{ .name = x.name, .value = x.value }) catch {};
            }
        }
        return out.items;
    }

    /// What a command opens the instance for (in the status file; only
    /// `run` counts for `harness health`).
    const Role = enum {
        run,
        chat,
        brief,
        research,
        task,
        memory,
        people,
        snapshot,
        undo,
        env,
        app,
        agent,
        trigger,
        workflow,
        acp,

        /// Whether it needs the MCP servers and the browser: a brief is
        /// one model call without tools, memory, snapshot, env, app and
        /// agent commands make none, and starting servers for them costs
        /// up to 20 s and runs their code.
        fn usesTools(r: Role) bool {
            return switch (r) {
                .run, .chat, .task, .trigger, .workflow, .acp, .research => true,
                .brief, .memory, .people, .snapshot, .undo, .env, .app, .agent => false,
            };
        }
    };

    /// Opens the instance, or explains why not.
    fn open(app: *App, role: Role) !*Core {
        const cfg = try app.settings();
        const sec = app.secrets(cfg);
        // each provider in use without its key or url, said once
        const set = try model.Providers.resolve(app.arena, config.providerSettings(cfg), .{ .ctx = @constCast(&sec), .get = startKey });
        var model_values: [4][]const u8 = undefined;
        for (try startNotes(app.arena, &set, config.modelValues(cfg, &model_values))) |n| app.note("{s}", .{n});
        if (try voiceStartNote(app.arena, &set, cfg.voice.provider)) |n| app.note("{s}", .{n});
        const c = Core.open(app.gpa, app.io, app.home, sec) catch |e| {
            switch (e) {
                error.AlreadyRunning => complain("harness is already running on {s}; talk to it there (or stop it first)", .{app.home}),
                error.BadUrl => complain("the omnigate url in config.ini ([model] url) is {s}", .{if (cfg.model.url.len == 0) "not set yet" else "not valid"}),
                error.BadSettings => {
                    const paths = core_mod.Paths.init(app.arena, app.home) catch return error.Reported;
                    const stored = core_mod.secretList(app.arena, sec) catch &.{};
                    const why = (core_mod.settingsProblemWith(app.io, app.arena, paths, stored) catch null) orelse "a settings file has an error, or one of config.ini, rules, logins.ini, mcp.ini, folders.ini, triggers.ini, environments.ini and workflows/ can be changed by other users (chmod 600 the files, chmod go-w the folder)";
                    complain("{s}", .{why});
                },
                else => complain("can't open {s}: {s}", .{ app.home, @errorName(e) }),
            }
            return error.Reported;
        };
        c.path_var = app.env.get("PATH") orelse c.path_var;
        c.home_var = app.env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse "";
        c.system_vars = util.pickVars(app.arena, app.env, util.system_var_names) catch &.{};
        c.display_vars = util.pickVars(app.arena, app.env, util.display_var_names) catch &.{};
        // how a player finds the session's sound server ([voice] here)
        c.audio_vars = util.pickVars(app.arena, app.env, @import("here.zig").audio_var_names) catch &.{};
        c.store = app.store();
        c.role = @tagName(role);
        // homemcp and carcloud come with harness: /setup looks beside it
        if (std.process.executableDirPathAlloc(app.io, app.arena)) |d| {
            c.exe_dir = d;
        } else |_| {}
        c.writeStatus() catch {};
        if (c.zone_unread) complain("note: {s}", .{core_mod.zone_unread_line});
        if (c.migrated.len > 0) complain("note: {s}", .{c.migrated});

        // Ctrl-C and kill end it the way /stop and close do (from here on,
        // so a slow start of the MCP servers can be ended too)
        catchSignals();
        c.watcher = std.Thread.spawn(.{}, watchSignals, .{c}) catch null;
        if (c.watcher != null) watching.store(true, .release);
        if (role.usesTools()) c.startExtras();
        // apps in the browser, for as long as this start runs
        if ((role == .run or role == .chat) and c.cfg.apps.on) {
            if (c.startApps(app.arena)) |url| {
                complain("Apps: {s}   (new each start)", .{url});
                if (c.apps_note.len > 0) app.note("note: {s}", .{c.apps_note});
                writeDeskJson(app, c) catch |e| app.note("note: state/desk.json was not written: {s}", .{@errorName(e)});
            } else |e| complain("note: the app server didn't start: {s}", .{@errorName(e)});
        }
        var warns = std.mem.tokenizeScalar(u8, c.mcp_warn, '\n');
        while (warns.next()) |w| app.note("note: mcp.ini: {s}", .{w});
        return c;
    }
};

/// The key read at start for `provider` (omnigate's, or one of `named`).
fn startKey(ctx: ?*anyopaque, _: std.mem.Allocator, provider: []const u8, secret: []const u8) ?[]const u8 {
    const sec: *const core_mod.Secrets = @ptrCast(@alignCast(ctx.?));
    if (std.mem.eql(u8, provider, "omnigate")) return sec.omnigate;
    return sec.get(secret);
}

/// What a command says at start of the providers `values` pick: each one
/// without its key or its url, in the words Settings has for it, and the
/// command that adds it.
pub fn startNotes(a: std.mem.Allocator, set: *const model.Providers, values: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (try set.used(a, values)) |p| {
        if (!p.hasKey()) try out.append(a, try std.fmt.allocPrint(a, "note: No {s} key is stored: model calls are refused. Add it with harness secret add {s}.", .{ p.name, p.key_name }));
        if (p.url.len == 0) {
            const key = if (std.mem.eql(u8, p.name, "omnigate")) "model.url" else try std.fmt.allocPrint(a, "provider {s}.url", .{p.name});
            try out.append(a, try std.fmt.allocPrint(a, "note: No {s} address is set: model calls are refused. Set it with harness config set {s} URL.", .{ p.name, key }));
        }
    }
    return out.items;
}

/// What start found, as the desk's chat says it: with where the provider
/// is chosen when model calls are refused.
pub fn deskNotes(a: std.mem.Allocator, notes: []const []const u8) ![]const u8 {
    const all = try std.mem.join(a, "\n", notes);
    if (std.mem.indexOf(u8, all, ": model calls are refused.") == null) return all;
    return std.fmt.allocPrint(a, "{s}\nThe provider is chosen in Settings, System.", .{all});
}

/// The voice notes' service without its key, said at start; null when
/// none is set or its key is there (or it needs none).
pub fn voiceStartNote(a: std.mem.Allocator, set: *const model.Providers, provider: []const u8) !?[]const u8 {
    const p = set.find(provider) orelse return null;
    if (p.hasKey()) return null;
    return try std.fmt.allocPrint(a, "note: No {s} key is stored: voice notes are refused. Add it with harness secret add {s}.", .{ p.name, p.key_name });
}

pub fn main(init: std.process.Init) u8 {
    const gpa = std.heap.smp_allocator;
    const arena = init.arena.allocator();
    const raw = init.minimal.args.toSlice(arena) catch return @intFromEnum(Exit.failed);
    // Windows: a sandbox's launcher, in its own logon session (proc.zig);
    // harness starts it, nobody types it
    if (raw.len == 2 and eql(raw[1], @import("proc.zig").launch_arg)) return @import("proc.zig").sandboxLaunch(arena, init.environ_map);
    // Linux: inside a sandbox, the relay to its door (netproxy.zig)
    if (raw.len >= 2 and eql(raw[1], @import("netproxy.zig").relay_arg)) return @import("netproxy.zig").relayMain(init.io, gpa, raw[2..]);
    var app: App = .{ .gpa = gpa, .arena = arena, .io = init.io, .env = init.environ_map };
    const cli = parseCli(arena, raw[1..]) catch |e| switch (e) {
        error.Usage => {
            complain("--home takes one folder: harness --home DIR COMMAND (or after the command)", .{});
            return @intFromEnum(Exit.usage);
        },
        error.OutOfMemory => return @intFromEnum(Exit.failed),
    };
    app.home = cli.home orelse app.defaultHome() catch {
        complain("no home folder found; pass --home DIR", .{});
        return @intFromEnum(Exit.failed);
    };
    app.home = throughLink(app.io, app.arena, app.home);
    const code = dispatch(&app, cli.args) catch |e| switch (e) {
        error.Reported => Exit.failed,
        else => blk: {
            complain("{s}", .{@errorName(e)});
            break :blk Exit.failed;
        },
    };
    return @intFromEnum(code);
}

fn dispatch(app: *App, args: []const []const u8) !Exit {
    if (badArgs(args)) |line| {
        complain("{s}", .{line});
        return .usage;
    }
    if (args.len == 0 or eql(args[0], "help") or eql(args[0], "--help") or eql(args[0], "-h")) {
        try outAll(app.io, usage);
        return if (args.len == 0) .usage else .ok;
    }
    const cmd = args[0];
    const rest = args[1..];
    inline for (.{ "secret", "login", "run", "chat", "acp", "brief", "research", "task", "memory", "people", "snapshot", "undo", "env", "worker", "app", "agent", "trigger", "goal", "workflow", "mcp", "connect", "disconnect", "doctor", "report", "import", "setup" }) |c| if (eql(cmd, c)) {
        app.prepareStore() catch |e| {
            complain("can't tell where the secrets of {s} are kept: {s} (state/store-id)", .{ app.home, @errorName(e) });
            return .failed;
        };
    };
    if (eql(cmd, "version")) {
        try outAll(app.io, "harness " ++ build_options.version ++ "\n");
        return .ok;
    }
    if (eql(cmd, "init")) return initCmd(app, rest);
    if (eql(cmd, "config")) return configCmd(app, rest);
    if (eql(cmd, "secret")) return secretCmd(app, rest);
    if (eql(cmd, "login")) return loginCmd(app, rest);
    if (eql(cmd, "pair")) return pairCmd(app);
    if (eql(cmd, "run")) return runCmd(app);
    if (eql(cmd, "chat")) return chatCmd(app);
    if (eql(cmd, "acp")) return acpCmd(app);
    if (eql(cmd, "brief")) return briefCmd(app, rest);
    if (eql(cmd, "research")) return researchCmd(app, rest);
    if (eql(cmd, "task")) return taskCmd(app, rest);
    if (eql(cmd, "memory")) return memoryCmd(app, rest);
    if (eql(cmd, "people")) return peopleCmd(app, rest);
    if (eql(cmd, "snapshot")) return snapshotCmd(app, rest);
    if (eql(cmd, "undo")) return undoCmd(app, rest);
    if (eql(cmd, "env")) return envCmd(app, rest);
    if (eql(cmd, "worker")) return workerCmd(app, rest);
    if (eql(cmd, "agent")) return agentCmd(app, rest);
    if (eql(cmd, "trigger")) return triggerCmd(app, rest);
    if (eql(cmd, "goal")) return goalCmd(app, rest);
    if (eql(cmd, "workflow")) return workflowCmd(app, rest);
    if (eql(cmd, "mcp")) return mcpCmd(app, rest);
    if (eql(cmd, "connect")) return connectCmd(app, rest);
    if (eql(cmd, "disconnect")) return disconnectCmd(app, rest[0]);
    if (eql(cmd, "log")) return logCmd(app, rest);
    if (eql(cmd, "app")) return appCmd(app, rest);
    if (eql(cmd, "inbox")) return inboxCmd(app, rest);
    if (eql(cmd, "changes")) return changesCmd(app);
    if (eql(cmd, "tool")) return toolCmd(app, rest);
    if (eql(cmd, "audit")) return auditCmd(app, rest);
    if (eql(cmd, "receipt")) return receiptCmd(app, rest);
    if (eql(cmd, "case")) return caseCmd(app, rest);
    if (eql(cmd, "health")) return healthCmd(app);
    if (eql(cmd, "stop")) return stopCmd(app);
    if (eql(cmd, "open")) return openCmd(app);
    if (eql(cmd, "autostart")) return autostartCmd(app, if (rest.len == 0) "" else rest[0]);
    if (eql(cmd, "ocr")) return ocrCmd(app, rest);
    if (eql(cmd, "doctor")) return doctorCmd(app);
    if (eql(cmd, "report")) return reportCmd(app);
    if (eql(cmd, "import")) return importCmd(app, rest);
    if (eql(cmd, "setup")) return setupCmd(app, rest);
    if (eql(cmd, "skill")) return skillCmd(app, rest);
    if (eql(cmd, "avatar")) return avatarCmd(app, rest[1]);
    complain("unknown command {s}; see harness help", .{cmd});
    return .usage;
}

fn initCmd(app: *App, args: []const []const u8) !Exit {
    // a folder made now gets a namespace of its own in the system's key
    // store before it has files: one with files and no state/store-id is
    // taken for a folder an earlier harness used (store.namespace)
    store_mod.claimNamespace(app.io, app.arena, builtin.os.tag, app.home, app.isDefaultHome()) catch |e| {
        complain("can't tell where the secrets of {s} are kept: {s} (state/store-id)", .{ app.home, @errorName(e) });
        return .failed;
    };
    const opts = initArgs(args).?;
    const paths = try core_mod.Paths.init(app.arena, app.home);
    const fresh = if (Io.Dir.cwd().statFile(app.io, paths.config, .{})) |_| false else |_| true;
    try core_mod.initHome(app.io, app.arena, app.home);
    const at_terminal = Io.File.stdin().isTty(app.io) catch false;
    // the model's provider: --provider, else asked at a terminal, else the
    // one whose key is in the environment; a config.ini there already is
    // changed only by --provider
    var choice: ?config.Starter = if (opts.provider.len > 0) config.starterFor(opts.provider).? else null;
    var url: []const u8 = "";
    if (choice == null and fresh) {
        if (at_terminal) choice = try askProvider(app) else if (app.envKey("anthropic") != null) {
            choice = config.starterFor("anthropic").?;
        } else if (app.envKey("openai") != null) {
            choice = config.starterFor("openai").?;
        } else if (app.envKey("venice") != null) choice = config.starterFor("venice").?;
    }
    if (choice) |s| {
        if (std.mem.eql(u8, s.provider, "omnigate") and at_terminal) {
            try errAll(app.io, "omnigate's address (like https://omnigate.example.com; Enter: later): ");
            const got = std.mem.trim(u8, readLine(app, Io.File.stdin()) catch "", " \t\r\n");
            if (got.len > 0 and model.validUrl(got)) url = got else if (got.len > 0) complain("{s} isn't an http:// or https:// address; set it later: harness config set model.url URL", .{got});
        }
        const text = Io.Dir.cwd().readFileAlloc(app.io, paths.config, app.arena, .limited(1 << 20)) catch "";
        const got = try config_cmd.withStarter(app.arena, text, s, url);
        if (got.refused) |why| {
            complain("{s}", .{why});
            return .failed;
        }
        try util.writeReplace(app.io, paths.config, got.text.?);
    }
    // a home butler? `--butler` says yes; at a terminal it is asked
    var butler_on = opts.butler;
    var asked = false;
    if (!butler_on) {
        const stdin = Io.File.stdin();
        if (at_terminal) {
            asked = true;
            try errAll(app.io, "Is this a home butler (Home Assistant, the household, maybe a car on Smartcar)? [y/N] ");
            butler_on = isYes(readLine(app, stdin) catch "");
        }
    }
    if (butler_on) {
        const p = try core_mod.Paths.init(app.arena, app.home);
        const text = Io.Dir.cwd().readFileAlloc(app.io, p.config, app.arena, .limited(1 << 20)) catch "";
        const on = try butlerConfig(app.arena, text);
        if (!std.mem.eql(u8, on, text)) try util.writeReplace(app.io, p.config, on);
        try butlerFiles(app.io, app.arena, p);
    }
    // the desk app finds harness on a fixed port
    initPort(app) catch |e| complain("note: [apps] port was not written: {s}", .{@errorName(e)});
    // the model as harness will use it: what was written, or a key at hand
    const cfg = app.settings() catch return .failed;
    const prov = config.starterFor(cfg.model.provider);
    const steps = try modelSteps(app.arena, cfg, if (prov) |s| (if (s.env_key.len > 0 and app.envKey(s.provider) != null) s.env_key else "") else "");
    try outAll(app.io, try initText(app.arena, app.home, butler_on, asked, steps));
    // a Hermes setup to bring over: said, never done
    if (hermes_import.noticeFor(app.io, app.arena, app.env)) |line| try outPrint(app.io, "{s}\n", .{line});
    return .ok;
}

const config_usage = "usage: harness config set SECTION.KEY VALUE [SECTION.KEY VALUE]... | config get SECTION.KEY (a named section: provider NAME.KEY, client NAME.KEY)";

/// Whether a `harness config` line has what it takes: `set` a key and its
/// value (more pairs: written together), `get` a key; a key is one
/// argument, or two for a named section.
fn configArgs(rest: []const []const u8) ?void {
    if (rest.len < 2) return null;
    var buf: [2048]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    if (eql(rest[0], "set")) return if (config_cmd.parsePairs(fba.allocator(), rest[1..]) != null) {} else null;
    if (eql(rest[0], "get")) return if (config_cmd.parseKey(fba.allocator(), rest[1..]) != null) {} else null;
    return null;
}

/// `harness config set SECTION.KEY VALUE | get SECTION.KEY`: one setting of
/// config.ini (config_cmd.zig). A set that doesn't parse leaves the file
/// as it was; when harness runs, it says what the change waits for.
fn configCmd(app: *App, rest: []const []const u8) !Exit {
    if (configArgs(rest) == null) {
        complain(config_usage, .{});
        return .usage;
    }
    const set = eql(rest[0], "set");
    const p = try core_mod.Paths.init(app.arena, app.home);
    const text = Io.Dir.cwd().readFileAlloc(app.io, p.config, app.arena, .limited(1 << 20)) catch |e| {
        if (e == error.FileNotFound) complain("no config.ini in {s}; run harness init first", .{app.home}) else complain("can't read {s}: {s}", .{ p.config, @errorName(e) });
        return .failed;
    };
    if (!set) {
        const got = try config_cmd.getValue(app.arena, text, config_cmd.parseKey(app.arena, rest[1..]).?);
        if (got.refused) |line| {
            complain("{s}", .{line});
            return .failed;
        }
        try outPrint(app.io, "{s}\n", .{got.value.?});
        return .ok;
    }
    const pairs = config_cmd.parsePairs(app.arena, rest[1..]).?;
    const got = try config_cmd.setAll(app.arena, text, pairs);
    if (got.refused) |line| {
        complain("{s}", .{line});
        return .failed;
    }
    util.writeReplace(app.io, p.config, got.text.?) catch |e| {
        complain("config.ini could not be written: {s}; it is as it was", .{@errorName(e)});
        return .failed;
    };
    const restart = for (pairs) |pr| {
        if (config_cmd.needsRestart(pr.key)) break true;
    } else false;
    if (core_mod.lockHeld(app.io, p)) try outAll(app.io, if (restart)
        "harness is running: restart it to use this (harness stop, then harness run).\n"
    else
        "harness is running: send /reload to use it.\n");
    return .ok;
}

const import_usage = "usage: harness import hermes [--from DIR] [--profile NAME] [--dry-run] [--yes] [--bundled]";

/// `harness import hermes`: hermes_import.zig, at this terminal.
fn importCmd(app: *App, args: []const []const u8) !Exit {
    const parsed = hermes_import.parseArgs(args) orelse {
        complain(import_usage, .{});
        return .usage;
    };
    const cfg = try app.settings();
    const stored = core_mod.secretList(app.arena, app.secrets(cfg)) catch &.{};
    var term: ImportTerm = .{ .app = app };
    const code = try hermes_import.runImport(.{
        .io = app.io,
        .gpa = app.gpa,
        .a = app.arena,
        .home = app.home,
        .env = app.env,
        .term = .{ .ctx = &term, .print = ImportTerm.print, .ask = if (Io.File.stdin().isTty(app.io) catch false) ImportTerm.ask else null },
        .now_s = util.nowSeconds(app.io),
        .stored = stored,
    }, parsed);
    return @enumFromInt(code);
}

const setup_usage = "usage: harness setup export [FILE] | setup import FILE [--yes]";

/// `harness setup export|import`: setupfile.zig, at this terminal (the
/// owner's command: it doesn't pass the gate). The data folder is made by
/// `harness init`, which gives it its place for secrets; an import makes none.
fn setupCmd(app: *App, args: []const []const u8) !Exit {
    const parsed = setupfile.parseArgs(args) orelse {
        complain(setup_usage, .{});
        return .usage;
    };
    const cfg = try app.settings();
    const stored = core_mod.secretList(app.arena, app.secrets(cfg)) catch &.{};
    var term: ImportTerm = .{ .app = app };
    const code = try setupfile.run(.{
        .io = app.io,
        .gpa = app.gpa,
        .a = app.arena,
        .home = app.home,
        .term = .{ .ctx = &term, .print = ImportTerm.print, .ask = if (Io.File.stdin().isTty(app.io) catch false) ImportTerm.ask else null },
        .now_s = util.nowSeconds(app.io),
        .version = build_options.version,
        .stored = stored,
        .secret = storedSecret,
        .secret_ctx = app,
    }, parsed);
    return @enumFromInt(code);
}

/// This folder's stored secret of that name; null: none.
fn storedSecret(ctx: ?*anyopaque, name: []const u8) ?[]const u8 {
    const app: *App = @ptrCast(@alignCast(ctx.?));
    return app.store().get(app.io, app.arena, name) catch null;
}

const skill_usage = "usage: harness skill add SOURCE [--skill NAME] [--yes] | skill list | skill show NAME | skill update [NAME] [--force] [--yes] | skill rm NAME";

/// `harness skill ...`: skill_cmd.zig, at this terminal.
fn skillCmd(app: *App, args: []const []const u8) !Exit {
    const parsed = skill_cmd.parseArgs(args) orelse {
        complain(skill_usage, .{});
        return .usage;
    };
    var term: ImportTerm = .{ .app = app };
    const code = try skill_cmd.runSkill(.{
        .io = app.io,
        .gpa = app.gpa,
        .a = app.arena,
        .home = app.home,
        .env = app.env,
        .term = .{ .ctx = &term, .print = ImportTerm.print, .ask = if (Io.File.stdin().isTty(app.io) catch false) ImportTerm.ask else null },
        .now_s = util.nowSeconds(app.io),
    }, parsed);
    return @enumFromInt(code);
}

/// The import's plan to stdout, its question at the terminal.
const ImportTerm = struct {
    app: *App,

    fn print(ctx: ?*anyopaque, text: []const u8) void {
        const it: *ImportTerm = @ptrCast(@alignCast(ctx.?));
        outAll(it.app.io, text) catch {};
    }

    fn ask(ctx: ?*anyopaque, question: []const u8) ?[]const u8 {
        const it: *ImportTerm = @ptrCast(@alignCast(ctx.?));
        errAll(it.app.io, question) catch return null;
        return readLine(it.app, Io.File.stdin()) catch null;
    }
};

/// "y", "yes" (any case, spaces around it).
fn isYes(answer: []const u8) bool {
    const w = std.mem.trim(u8, answer, " \t\r\n");
    return std.ascii.eqlIgnoreCase(w, "y") or std.ascii.eqlIgnoreCase(w, "yes");
}

/// persona.md as `init --butler` writes it (when there is none).
const butler_persona = "---\npersonality: alfie\n---\n";

/// What `init --butler` adds beside config.ini, each only where the owner
/// has none: the butler's manner (persona.md) and the errands skill
/// (skills/errands/SKILL.md).
fn butlerFiles(io: Io, a: std.mem.Allocator, p: core_mod.Paths) !void {
    if (Io.Dir.cwd().createFile(io, p.persona, .{ .exclusive = true, .permissions = util.private_file })) |f| {
        defer f.close(io);
        try f.writeStreamingAll(io, butler_persona);
    } else |e| if (e != error.PathAlreadyExists) return e;
    _ = try core_mod.addErrandsSkill(io, a, p.skills);
}

/// config.ini with quiet hours on (22:00-07:00), as a home butler's are:
/// init's commented line turned on; a file that says otherwise is left.
fn butlerConfig(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const commented = "; quiet = 22:00-07:00";
    const at = std.mem.indexOf(u8, text, commented) orelse return text;
    return std.mem.concat(a, u8, &.{ text[0..at], commented[2..], text[at + commented.len ..] });
}

/// What `harness init` was given: `--butler`, `--provider NAME`.
const InitArgs = struct { butler: bool = false, provider: []const u8 = "" };

/// init's arguments; null when one is unknown or a provider init doesn't offer.
fn initArgs(args: []const []const u8) ?InitArgs {
    var out: InitArgs = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (eql(args[i], "--butler") and !out.butler) {
            out.butler = true;
        } else if (eql(args[i], "--provider") and out.provider.len == 0 and i + 1 < args.len) {
            i += 1;
            if (config.starterFor(args[i]) == null) return null;
            out.provider = args[i];
        } else return null;
    }
    return out;
}

const init_usage = "usage: harness init [--butler] [--provider anthropic|openai|openrouter|local|omnigate|venice]";

/// init's question at a terminal: which provider. Enter takes the one
/// whose key is in the environment, else Anthropic.
fn askProvider(app: *App) !config.Starter {
    var default: usize = 0;
    for (config.starters, 0..) |s, i| if (s.env_key.len > 0 and app.envKey(s.provider) != null) {
        default = i;
        break;
    };
    var q: std.ArrayList(u8) = .empty;
    try q.appendSlice(app.arena, "Which model provider?\n");
    for (config.starters, 0..) |s, i| {
        const set = s.env_key.len > 0 and app.envKey(s.provider) != null;
        try q.print(app.arena, "  {d}. {s}{s}{s}{s}\n", .{ i + 1, s.label, if (set) " (" else "", if (set) s.env_key else "", if (set) " is set)" else "" });
    }
    try q.print(app.arena, "Number [{d}]: ", .{default + 1});
    try errAll(app.io, q.items);
    const got = std.mem.trim(u8, readLine(app, Io.File.stdin()) catch "", " \t\r\n.");
    if (got.len == 0) return config.starters[default];
    const n = std.fmt.parseInt(usize, got, 10) catch 0;
    if (n >= 1 and n <= config.starters.len) return config.starters[n - 1];
    for (config.starters) |s| if (std.ascii.eqlIgnoreCase(got, s.provider) or std.ascii.eqlIgnoreCase(got, s.label)) return s;
    complain("{s} is none of them; {s} it is (harness init --provider NAME changes it)", .{ got, config.starters[default].label });
    return config.starters[default];
}

/// init's steps for the model, as harness will use `cfg`: the models, and
/// where the key comes from (`env_key`: the variable that holds it, ""
/// none); never a key's value.
fn modelSteps(a: std.mem.Allocator, cfg: config.Config, env_key: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const p = cfg.model.provider;
    const s = config.starterFor(p);
    if (std.mem.eql(u8, p, "omnigate")) {
        if (cfg.model.url.len == 0) try out.append(a, "The model: set the omnigate url (there is none by default) and route names in config.ini,\n     or another provider: harness init --provider anthropic (docs/models.md).");
        try out.append(a, "harness secret add omnigate     (your omnigate key)");
        return out.items;
    }
    try out.append(a, try std.fmt.allocPrint(a, "The model: {s} at {s}; helpers {s}, memory {s}.\n     harness config set model.model NAME changes it.", .{ cfg.model.model, p, cfg.model.worker_model, cfg.model.memory_model }));
    if (s != null and !s.?.keyed) {
        try out.append(a, try std.fmt.allocPrint(a, "ollama pull {s}           (and keep Ollama running)", .{cfg.model.model}));
        return out.items;
    }
    if (env_key.len > 0) {
        try out.append(a, try std.fmt.allocPrint(a, "The key: read from {s} (or store one: harness secret add {s})", .{ env_key, p }));
        return out.items;
    }
    const var_note = if (s != null and s.?.env_key.len > 0) try std.fmt.allocPrint(a, "; or set {s}", .{s.?.env_key}) else "";
    // where a key is made: a newcomer has a chat subscription and no key
    const page_note = if (s != null and s.?.key_page.len > 0) try std.fmt.allocPrint(a, "\n     A key is made at {s} (an API account: a chat subscription is not one).", .{s.?.key_page}) else "";
    try out.append(a, try std.fmt.allocPrint(a, "harness secret add {s}    (your {s} key{s}){s}", .{ p, p, var_note, page_note }));
    return out.items;
}

/// What `harness init` says: the folder, and the steps that come next
/// (`model`: the model's; a home butler's have the token and /setup).
fn initText(a: std.mem.Allocator, home: []const u8, butler_on: bool, asked: bool, model_steps: []const []const u8) ![]const u8 {
    var steps: std.ArrayList([]const u8) = .empty;
    try steps.appendSlice(a, model_steps);
    if (butler_on) try steps.append(a, "harness secret add ha           (a long-lived access token: in Home Assistant, your profile, Security)");
    try steps.append(a, "harness run                     (keep it running)");
    try steps.append(a, "harness open                    (the desk)");
    if (butler_on) try steps.append(a, "In the chat: /setup home, then /setup car if your car is on Smartcar.") else try steps.append(a, "harness secret add search       (optional: Brave Search API key)");
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "Data folder: {s}\n", .{home});
    if (butler_on) try o.appendSlice(a, "A home butler: quiet hours are on, 22:00-07:00 (config.ini, [butler]).\npersona.md: the butler's manner (/persona changes it).\nskills/errands/: the errands skill (find, compare and book; it asks before contacting anyone).\n");
    try o.appendSlice(a, "Next:\n");
    for (steps.items, 1..) |s, i| try o.print(a, "  {d}. {s}\n", .{ i, s });
    try o.appendSlice(a,
        \\Telegram, for your phone (optional): harness secret add telegram (the bot token from @BotFather),
        \\  restart harness run, then harness pair and send /pair CODE to the bot.
        \\harness doctor says what is still missing.
    );
    if (!butler_on and !asked) try o.appendSlice(a, "\n(A home butler, with Home Assistant? harness init --butler)");
    try o.append(a, '\n');
    return o.items;
}

/// `harness secret list`'s first lines: omnigate's key, the bot's token
/// and the search key (`have`: whether each is stored). omnigate's is
/// listed where omnigate is a provider in use, or a key is stored for it;
/// the other two say they are optional while nothing is stored.
fn ownSecretLines(a: std.mem.Allocator, cfg: config.Config, omnigate_used: bool, have: [3]bool) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    if (omnigate_used or have[0]) try o.print(a, "{s} (model key): {s}\n", .{ cfg.model.key, if (have[0]) "stored" else "not stored" });
    try o.print(a, "{s} (bot token): {s}\n", .{ cfg.chat.token, if (have[1]) "stored" else "not stored (optional: Telegram, for your phone)" });
    try o.print(a, "{s} (search key): {s}\n", .{ cfg.search.key, if (have[2]) "stored" else "not stored (optional: web search)" });
    return o.items;
}

/// a-z, 0-9, - and _, starting with a letter or digit (so an option like
/// `--stdin` is never taken for a name).
fn validName(n: []const u8) bool {
    if (n.len == 0 or n.len > 64) return false;
    if (!(std.ascii.isLower(n[0]) or std.ascii.isDigit(n[0]))) return false;
    for (n) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-' or ch == '_')) return false;
    return true;
}

fn secretCmd(app: *App, args: []const []const u8) !Exit {
    const sa = secretArgs(args) orelse {
        complain(secret_usage, .{});
        return .usage;
    };
    const s = app.store();
    if (sa.op == .list) {
        const cfg = try app.settings();
        const set = try model.Providers.resolve(app.arena, config.providerSettings(cfg), model.no_keys);
        var model_values: [4][]const u8 = undefined;
        const used = try set.used(app.arena, config.modelValues(cfg, &model_values));
        const omnigate_used = for (used) |p| {
            if (std.mem.eql(u8, p.name, "omnigate")) break true;
        } else false;
        var have: [3]bool = undefined;
        for ([_][]const u8{ cfg.model.key, cfg.chat.token, cfg.search.key }, &have) |name, *h| h.* = (s.get(app.io, app.arena, name) catch null) != null;
        try outAll(app.io, try ownSecretLines(app.arena, cfg, omnigate_used, have));
        // the keys of the other providers in use or with a section
        const voice_service = set.find(cfg.voice.provider);
        // the desk's voice too
        const desk_voice = set.find(cfg.desk.speak);
        for (set.list) |*p| {
            if (std.mem.eql(u8, p.name, "omnigate") or p.auth == .none) continue;
            const has_section = for (cfg.providers) |sec| {
                if (std.mem.eql(u8, sec.name, p.name)) break true;
            } else false;
            if (std.mem.indexOfScalar(*const model.Provider, used, p) == null and !has_section and voice_service != p and desk_voice != p) continue;
            const v = s.get(app.io, app.arena, p.key_name) catch null;
            // a key from the environment: its variable's name, never its value
            const from_env = v == null and app.envKey(p.name) != null;
            const said = if (v != null) "stored" else if (from_env) try std.fmt.allocPrint(app.arena, "not stored; read from {s}", .{config.starterFor(p.name).?.env_key}) else "not stored";
            try outPrint(app.io, "{s} ({s} key): {s}\n", .{ p.key_name, p.name, said });
        }
        const p = try std.fs.path.join(app.arena, &.{ app.home, "mcp.ini" });
        if (Io.Dir.cwd().readFileAlloc(app.io, p, app.arena, .limited(1 << 20))) |text| {
            const cfgs = mcp.parseConfig(app.arena, text) catch &.{};
            for (cfgs) |sc| {
                for (sc.secrets) |es| {
                    const v = s.get(app.io, app.arena, es.secret) catch null;
                    try outPrint(app.io, "{s} (MCP {s}): {s}\n", .{ es.secret, sc.name, if (v != null) "stored" else "not stored" });
                }
                if (sc.token.len > 0) {
                    const v = s.get(app.io, app.arena, sc.token) catch null;
                    try outPrint(app.io, "{s} (MCP {s} token): {s}\n", .{ sc.token, sc.name, if (v != null) "stored" else "not stored" });
                }
                if (sc.login) {
                    var nb: [40]u8 = undefined;
                    const name = mcp.signinSecret(&nb, sc.name);
                    const v = s.get(app.io, app.arena, name) catch null;
                    if (v != null)
                        try outPrint(app.io, "{s} (MCP {s} sign-in): stored\n", .{ name, sc.name })
                    else
                        try outPrint(app.io, "{s} (MCP {s} sign-in): not stored (harness mcp login {s})\n", .{ name, sc.name, sc.name });
                }
            }
        } else |_| {}
        return .ok;
    }
    if (!validName(sa.name)) {
        complain("secret names use a-z, 0-9, - and _, start with a letter or digit, and have at most 64 characters", .{});
        return .usage;
    }
    const name = sa.name;
    if (sa.op == .rm) {
        // parts and all, if the value was kept in parts (a long token)
        const gone = s.removeLong(app.io, app.arena, name) catch {
            complain("could not remove {s}", .{name});
            return .failed;
        };
        try outPrint(app.io, "{s}\n", .{if (gone) "Removed." else "Nothing stored under that name."});
        return .ok;
    }
    const from_stdin = sa.stdin;
    const stdin = Io.File.stdin();
    const tty = stdin.isTty(app.io) catch false;
    if (Echo.msysTerminal(stdin) or (tty and !Echo.canHide(stdin))) {
        complain("{s}", .{would_show});
        return .usage;
    }
    if (!tty and !from_stdin) {
        complain("type the value at a terminal, or pass --stdin to read it from a pipe", .{});
        return .usage;
    }
    var echo: ?Echo = null;
    if (tty) {
        try errPrint(app.io, "Value for {s} (not shown): ", .{name});
        echo = Echo.off(stdin);
    }
    const value = readLine(app, stdin) catch |e| {
        if (echo) |*x| x.restore();
        return e;
    };
    if (echo) |*x| {
        x.restore();
        try errAll(app.io, "\n");
    }
    defer std.crypto.secureZero(u8, value);
    var why_buf: [200]u8 = undefined;
    if (valueProblem(&why_buf, s, value.len)) |why| {
        complain("{s}", .{why});
        return .failed;
    }
    s.put(app.io, name, value) catch {
        complain("could not store the value in {s}", .{s.describe()});
        return .failed;
    };
    try errPrint(app.io, "Stored {s} in {s}.\n", .{ name, s.describe() });
    return .ok;
}

/// Why a value of `len` bytes is not stored, or null: too short to mask,
/// or longer than the store keeps (the Credential Manager: 2560 bytes).
fn valueProblem(buf: []u8, s: store_mod.Store, len: usize) ?[]const u8 {
    if (len < 8) return "values shorter than 8 characters can't be masked reliably; nothing stored";
    if (s.maxValue()) |m| if (len > m)
        return std.fmt.bufPrint(buf, "{s} keeps at most {d} bytes of a value and this one has {d}; nothing stored", .{ s.describe(), m, len }) catch "the value is longer than the store keeps; nothing stored";
    return null;
}

// ---- logins ----

fn loginCmd(app: *App, args: []const []const u8) !Exit {
    const usage_line = "usage: harness login add NAME --site HOST [--username U] [--stdin] | login list | login rm NAME";
    if (args.len == 0) {
        complain(usage_line, .{});
        return .usage;
    }
    const s = app.store();
    const path = app.loginsPath();
    const text = Io.Dir.cwd().readFileAlloc(app.io, path, app.arena, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    const list = logins.parse(app.arena, text) catch {
        complain("{s} has an error", .{path});
        return .failed;
    };
    if (eql(args[0], "list")) {
        if (list.len == 0) {
            try outAll(app.io, "No logins.\n");
            return .ok;
        }
        for (list) |l| {
            const st = core_mod.loginState(app.io, app.arena, s, l.name);
            try outPrint(app.io, "{s}: {s}, username {s}, password {s}, TOTP {s}, passkeys {d}\n", .{ l.name, l.site, if (l.username.len > 0) l.username else "(none)", if (st.password) "yes" else "no", if (st.totp) "yes" else "no", st.passkeys });
        }
        return .ok;
    }
    if (args.len < 2 or !logins.validName(args[1])) {
        complain("login names use a-z, 0-9, - and _ (at most {d})", .{logins.max_name});
        return .usage;
    }
    const name = args[1];
    if (eql(args[0], "rm")) {
        const known = logins.find(list, name) != null;
        var gone: [3]bool = .{ false, false, false };
        for ([_]logins.Kind{ .password, .totp, .passkeys }, &gone) |k, *g| {
            var nb: [96]u8 = undefined;
            // the passkeys may be in parts (store.Store.putLong)
            const secret = logins.secretName(&nb, name, k);
            g.* = (if (k == .passkeys) s.removeLong(app.io, app.arena, secret) else s.remove(app.io, secret)) catch {
                complain("could not remove the secrets of {s}", .{name});
                return .failed;
            };
        }
        const profile = try std.fs.path.join(app.arena, &.{ app.home, "profiles", name });
        const had_profile = if (Io.Dir.cwd().statFile(app.io, profile, .{})) |_| true else |_| false;
        if (had_profile) Io.Dir.cwd().deleteTree(app.io, profile) catch {
            complain("could not delete {s}", .{profile});
            return .failed;
        };
        if (known) {
            const rest = try core_mod.removeSection(app.arena, text, name);
            try writePrivate(app.io, path, rest);
        }
        const said = try removedText(app.arena, name, known, gone, had_profile) orelse {
            try outAll(app.io, "No login with that name.\n");
            return .ok;
        };
        try outPrint(app.io, "{s}\n", .{said});
        return .ok;
    }
    if (!eql(args[0], "add")) {
        complain(usage_line, .{});
        return .usage;
    }
    var site: []const u8 = "";
    var username: []const u8 = "";
    var from_stdin = false;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        if (eql(args[i], "--site") and i + 1 < args.len) {
            i += 1;
            site = args[i];
        } else if (eql(args[i], "--username") and i + 1 < args.len) {
            i += 1;
            username = args[i];
        } else if (eql(args[i], "--stdin")) {
            from_stdin = true;
        } else {
            complain(usage_line, .{});
            return .usage;
        }
    }
    if (!logins.validSite(site)) {
        complain("--site takes a host name in lowercase with at least one dot, like github.com, or localhost (no https://, no port, no path)", .{});
        return .usage;
    }
    if (std.mem.indexOfAny(u8, username, "\n\r;#") != null) {
        complain("the username can't hold line breaks, ; or #", .{});
        return .usage;
    }
    if (logins.find(list, name) != null) {
        complain("a login called {s} exists; remove it first (harness login rm {s})", .{ name, name });
        return .failed;
    }
    // what an old login of this name left behind would go to the new one
    {
        const left = core_mod.loginState(app.io, app.arena, s, name);
        const profile = try std.fs.path.join(app.arena, &.{ app.home, "profiles", name });
        const has_profile = if (Io.Dir.cwd().statFile(app.io, profile, .{})) |_| true else |_| false;
        if (left.password or left.totp or left.passkeys_stored or has_profile) {
            complain("secrets or a browser profile of an earlier login called {s} are still there; run harness login rm {s} first", .{ name, name });
            return .failed;
        }
    }
    const stdin = Io.File.stdin();
    const tty = stdin.isTty(app.io) catch false;
    if (Echo.msysTerminal(stdin) or (tty and !Echo.canHide(stdin))) {
        complain("{s}", .{would_show});
        return .usage;
    }
    if (!tty and !from_stdin) {
        complain("type the values at a terminal, or pass --stdin to read two lines (password, TOTP secret) from a pipe", .{});
        return .usage;
    }
    const password = try readHidden(app, stdin, tty, "Password for {s} (not shown; empty: the agent makes one when it signs up): ", name);
    defer std.crypto.secureZero(u8, password);
    const seed = try readHidden(app, stdin, tty, "TOTP secret for {s} (not shown; empty for none): ", name);
    defer std.crypto.secureZero(u8, seed);
    if (password.len > 0 and password.len < 8) {
        complain("passwords shorter than 8 characters can't be masked reliably; nothing stored", .{});
        return .failed;
    }
    if (seed.len > 0) {
        var buf: [128]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const raw = totp.base32Decode(&buf, seed) catch {
            complain("the TOTP secret is not base32 (letters A-Z and digits 2-7); nothing stored", .{});
            return .failed;
        };
        if (raw.len < 10) {
            complain("the TOTP secret is too short; nothing stored", .{});
            return .failed;
        }
    }
    var nb: [96]u8 = undefined;
    if (password.len > 0) s.put(app.io, logins.secretName(&nb, name, .password), password) catch {
        complain("could not store the password in {s}", .{s.describe()});
        return .failed;
    };
    if (seed.len > 0) s.put(app.io, logins.secretName(&nb, name, .totp), seed) catch {
        complain("could not store the TOTP secret in {s}", .{s.describe()});
        return .failed;
    };
    const entry = try std.fmt.allocPrint(app.arena, "{s}{s}[{s}]\nsite = {s}\n{s}{s}{s}", .{
        std.mem.trimEnd(u8, text, "\n"),             if (std.mem.trim(u8, text, " \n").len > 0) "\n\n" else "",
        name,                                          site,
        if (username.len > 0) "username = " else "", username,
        if (username.len > 0) "\n" else "",
    });
    try writePrivate(app.io, path, entry);
    try errPrint(app.io, "{s}\n", .{try addedText(app.arena, name, site, password.len > 0, seed.len > 0, s.describe())});
    return .ok;
}

/// What `login add` says it did.
fn addedText(a: std.mem.Allocator, name: []const u8, site: []const u8, password: bool, totp_seed: bool, store: []const u8) ![]const u8 {
    const head = try std.fmt.allocPrint(a, "Added {s} to logins.ini (site {s}).", .{ name, site });
    if (password and totp_seed) return std.fmt.allocPrint(a, "{s} Stored its password and TOTP secret in {s}.", .{ head, store });
    if (password) return std.fmt.allocPrint(a, "{s} Stored its password in {s}; no TOTP secret.", .{ head, store });
    if (totp_seed) return std.fmt.allocPrint(a, "{s} Stored its TOTP secret in {s}; no password: the agent makes one when it signs up.", .{ head, store });
    return std.fmt.allocPrint(a, "{s} Nothing stored: no password (the agent makes one when it signs up), no TOTP secret.", .{head});
}

/// What `login rm` says it removed (`secrets`: the password, the TOTP
/// secret, the passkeys); null when there was nothing to remove.
fn removedText(a: std.mem.Allocator, name: []const u8, entry: bool, secrets: [3]bool, profile: bool) !?[]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (entry) try parts.append(a, "its entry in logins.ini");
    for (secrets, [_][]const u8{ "its password", "its TOTP secret", "its passkeys" }) |g, what| if (g) try parts.append(a, what);
    if (profile) try parts.append(a, "its browser profile");
    if (parts.items.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    if (entry) try out.print(a, "Removed {s}: ", .{name}) else try out.print(a, "Removed what was left of {s} (it had no entry in logins.ini): ", .{name});
    for (parts.items, 0..) |p, i| {
        if (i > 0) try out.appendSlice(a, if (i == parts.items.len - 1) " and " else ", ");
        try out.appendSlice(a, p);
    }
    try out.append(a, '.');
    return out.items;
}

/// One line, read with the terminal's echo off when it is one.
fn readHidden(app: *App, stdin: Io.File, tty: bool, comptime prompt: []const u8, name: []const u8) ![]u8 {
    var echo: ?Echo = null;
    if (tty) {
        try errPrint(app.io, prompt, .{name});
        echo = Echo.off(stdin);
    }
    const v = readLine(app, stdin) catch |e| {
        if (echo) |*x| x.restore();
        return e;
    };
    if (echo) |*x| {
        x.restore();
        try errAll(app.io, "\n");
    }
    return @constCast(std.mem.trim(u8, v, " \t"));
}

fn writePrivate(io: Io, path: []const u8, data: []const u8) !void {
    var f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = true, .permissions = util.private_file });
    defer f.close(io);
    try f.writeStreamingAll(io, data);
}

fn pairCmd(app: *App) !Exit {
    const p = try core_mod.Paths.init(app.arena, app.home);
    var buf: [8]u8 = undefined;
    const code = try core_mod.newPairCode(app.io, p, util.nowSeconds(app.io), &buf);
    try outPrint(app.io, "Send this to your bot within 10 minutes (harness run must be running):\n/pair {s}\n", .{code});
    return .ok;
}

// ---- Telegram ----

/// `harness run`'s Telegram side: one bot for the long poll and one for
/// sending, so sends and button presses never wait behind the poll. Each
/// bot keeps its own copy of the api url; `refresh` makes both again when
/// /reload changed `[chat] api`.
const TgChan = struct {
    gpa: std.mem.Allocator,
    io: Io,
    core: *Core,
    token: []const u8,
    /// The long poll: only the thread that polls uses it.
    poll: telegram.Bot,
    /// Held while `send_bot` is used or replaced.
    mutex: Io.Mutex = .init,
    send_bot: telegram.Bot,
    /// An api url from config.ini that is not valid (owned), so it is
    /// refused once, not after every poll.
    rejected: ?[]u8 = null,

    fn init(tc: *TgChan, gpa: std.mem.Allocator, io: Io, core: *Core, api: []const u8, token: []const u8) !void {
        var poll = try telegram.Bot.init(gpa, io, api, token);
        errdefer poll.deinit();
        const send_bot = try telegram.Bot.init(gpa, io, api, token);
        tc.* = .{ .gpa = gpa, .io = io, .core = core, .token = token, .poll = poll, .send_bot = send_bot };
    }

    fn deinit(tc: *TgChan) void {
        tc.poll.deinit();
        tc.send_bot.deinit();
        if (tc.rejected) |r| tc.gpa.free(r);
    }

    /// After /reload: makes both bots again if `[chat] api` changed; true
    /// when it did. Call from the polling thread, where commands (and so
    /// /reload) run.
    fn refresh(tc: *TgChan) !bool {
        const api = tc.core.cfg.chat.api;
        if (std.mem.eql(u8, api, tc.poll.api)) return false;
        if (tc.rejected) |r| if (std.mem.eql(u8, api, r)) return false;
        var poll = telegram.Bot.init(tc.gpa, tc.io, api, tc.token) catch |e| switch (e) {
            error.BadUrl => {
                if (tc.rejected) |r| tc.gpa.free(r);
                tc.rejected = try tc.gpa.dupe(u8, api);
                tc.core.say("The Telegram api url in config.ini is not valid; I keep using the one from before.");
                return false;
            },
            else => return e,
        };
        errdefer poll.deinit();
        const send_bot = try telegram.Bot.init(tc.gpa, tc.io, api, tc.token);
        tc.poll.deinit();
        tc.poll = poll;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        tc.send_bot.deinit();
        tc.send_bot = send_bot;
        return true;
    }

    fn channel(tc: *TgChan) core_mod.Channel {
        return .{ .ctx = tc, .send = send, .buttons = buttons, .clear = clear, .edit = edit, .send_to = sendTo, .document = document, .open_topic = openTopic, .file = file, .rich = rich, .buttons_rich = buttonsRich, .replace = replace, .pin = pin, .topics = topics, .me = me, .remove = remove, .typing = typing };
    }

    /// A turn's progress message, once the turn ended.
    fn remove(ctx: *anyopaque, place: core_mod.Place, id: i64) void {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        tc.send_bot.deleteMessage(place.chat, id) catch {};
    }

    /// "typing" while a model call is under way.
    fn typing(ctx: *anyopaque, place: core_mod.Place) void {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        tc.send_bot.chatAction(place.chat, place.thread, "typing") catch {};
    }

    /// `send` with message entities (topic links, folded quotes).
    fn rich(ctx: *anyopaque, place: core_mod.Place, text: []const u8, ents: []const telegram.Entity) anyerror!core_mod.Sent {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return error.NotPaired;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        const sent = tc.send_bot.sendRich(place.chat, place.thread, text, ents, .{ .quiet = place.quiet, .got = place.got }) catch |e| {
            complain("telegram: sending failed: {s}", .{@errorName(e)});
            return if (e == error.TelegramRefused and place.thread != 0) error.TopicRefused else e;
        };
        return .{ .first = sent.first, .count = sent.count };
    }

    fn buttonsRich(ctx: *anyopaque, place: core_mod.Place, text: []const u8, ents: []const telegram.Entity, bs: []const [2][]const u8) ?i64 {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return null;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        return tc.send_bot.sendButtonsRich(place.chat, place.thread, text, ents, bs, .{ .quiet = place.quiet }) catch null;
    }

    /// A card's new text; error.MessageGone when Telegram no longer has it.
    fn replace(ctx: *anyopaque, place: core_mod.Place, id: i64, text: []const u8, ents: []const telegram.Entity) anyerror!void {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return error.NotPaired;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        return tc.send_bot.editRich(place.chat, id, text, ents);
    }

    fn pin(ctx: *anyopaque, place: core_mod.Place, id: i64) anyerror!void {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return error.NotPaired;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        return tc.send_bot.pin(place.chat, id);
    }

    /// Topics in private chats on (setMySettings).
    fn topics(ctx: *anyopaque, on: bool) anyerror!void {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        return tc.send_bot.setTopics(on);
    }

    /// Whether topics in private chats are on now (getMe).
    fn me(ctx: *anyopaque) anyerror!bool {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        var arena: std.heap.ArenaAllocator = .init(tc.gpa);
        defer arena.deinit();
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        return (try tc.send_bot.getMe(arena.allocator())).topics;
    }

    /// A file a message carried (a voice note): getFile, then the file,
    /// through a bot of its own, so a download never holds up a send.
    fn file(ctx: *anyopaque, a: std.mem.Allocator, file_id: []const u8, max: usize) anyerror![]u8 {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        const api = blk: {
            tc.mutex.lockUncancelable(tc.io);
            defer tc.mutex.unlock(tc.io);
            break :blk try a.dupe(u8, tc.send_bot.api);
        };
        var bot = try telegram.Bot.init(tc.gpa, tc.io, api, tc.token);
        defer bot.deinit();
        const f = try bot.getFile(a, file_id);
        if (f.size > max) return error.TooLarge;
        return bot.download(a, f.path, max);
    }

    fn sendTo(ctx: *anyopaque, chat_id: i64, text: []const u8) anyerror!void {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        try tc.send_bot.send(chat_id, text);
    }

    /// To the place's chat and topic; a topic Telegram refuses is
    /// error.TopicRefused (core then posts to main).
    fn send(ctx: *anyopaque, place: core_mod.Place, text: []const u8) anyerror!core_mod.Sent {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return error.NotPaired;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        const sent = tc.send_bot.sendTo(place.chat, place.thread, text, .{ .quiet = place.quiet, .got = place.got }) catch |e| {
            complain("telegram: sending failed: {s}", .{@errorName(e)});
            return if (e == error.TelegramRefused and place.thread != 0) error.TopicRefused else e;
        };
        return .{ .first = sent.first, .count = sent.count };
    }

    fn buttons(ctx: *anyopaque, place: core_mod.Place, text: []const u8, bs: []const [2][]const u8) ?i64 {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return null;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        return tc.send_bot.sendButtonsTo(place.chat, place.thread, text, bs, .{ .quiet = place.quiet }) catch null;
    }

    fn clear(ctx: *anyopaque, place: core_mod.Place, id: i64) void {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        tc.send_bot.clearButtons(place.chat, id) catch {};
    }

    /// An item's message once it closed: its text and the outcome, no buttons.
    fn edit(ctx: *anyopaque, place: core_mod.Place, id: i64, text: []const u8) void {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        tc.send_bot.editText(place.chat, id, text) catch {};
    }

    fn document(ctx: *anyopaque, place: core_mod.Place, name: []const u8, data: []const u8) anyerror!i64 {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        if (place.chat == 0) return error.NotPaired;
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        return tc.send_bot.sendDocumentAs(place.chat, place.thread, name, data, .{ .quiet = place.quiet }) catch |e| {
            complain("telegram: sending a file failed: {s}", .{@errorName(e)});
            return if (e == error.TelegramRefused and place.thread != 0) error.TopicRefused else e;
        };
    }

    fn openTopic(ctx: *anyopaque, chat: i64, name: []const u8) anyerror!i64 {
        const tc: *TgChan = @ptrCast(@alignCast(ctx));
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        return tc.send_bot.createForumTopic(chat, name);
    }

    /// Takes a button press, so Telegram stops showing it as pending.
    fn answer(tc: *TgChan, callback_id: []const u8) void {
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        tc.send_bot.answer(callback_id) catch {};
    }
};

/// One update from Telegram: a message (text, or a voice note) or a press.
fn takeUpdate(c: *Core, tc: *TgChan, u: telegram.Update) void {
    switch (u) {
        .message => |m| if (m.text.len > 0 or m.voice != null or m.file != null) c.handleIncoming(.{
            .from = m.from_id,
            .chat = m.chat_id,
            .chat_type = m.chat_type,
            .thread = m.thread,
            .topic = m.topic,
            .text = m.text,
            .reply_to = m.reply_to,
            .voice = m.voice,
            .file = m.file,
            .forwarded = m.forwarded,
            .message_id = m.message_id,
            .edited = m.edited,
            .date = m.date,
        }) catch |e| complain("handling a message: {s}", .{@errorName(e)}),
        .callback => |cb| {
            tc.answer(cb.id);
            c.handleCallbackText(cb.from_id, cb.chat_id, cb.thread, cb.message_id, cb.data, cb.text);
        },
    }
}

fn ticker(c: *Core) void {
    while (!c.quitting.load(.acquire)) {
        c.tick();
        _ = c.waitQuit(5000);
    }
}

fn runCmd(app: *App) !Exit {
    const c = try app.open(.run);
    // runs keep the computer awake, and a set time may wake it (awake.zig)
    awake.setWanted(c.cfg.computer.awake);
    awake.start();
    defer awake.stop();
    // the bots outlive the core: its threads talk through them until close
    var tc: TgChan = undefined;
    var tc_made = false;
    // the owner's editors (`harness acp`), through the door; ended before the core
    var acp_hub: acpserve.Hub = .{ .gpa = app.gpa, .io = app.io, .version = build_options.version };
    var acp_door: ?*acpserve.Door = null;
    // WhatsApp and iMessage too; they stop first (they talk to the core)
    const wa = whatsappBridge(app, c);
    const im = imessageBridge(app, c);
    defer {
        if (acp_door) |d| d.stop();
        if (wa) |w| w.stopHook();
        if (im.bridge) |i| i.stop();
        c.close();
        if (wa) |w| w.deinit();
        if (im.bridge) |i| i.deinit();
        if (tc_made) tc.deinit();
        acp_hub.deinit();
    }
    c.acp_hub = &acp_hub;
    acp_hub.backend = c.acpBackend();
    acp_door = acpserve.Door.start(&acp_hub, c.paths.state) catch |e| blk: {
        complain("note: harness acp can't reach this harness: {s}", .{@errorName(e)});
        break :blk null;
    };
    // no Telegram: the desk is the only way in
    const token = (if (c.cfg.chat.telegram) c.secrets.telegram else null) orelse return runAlone(app, c, wa, im);
    tc.init(app.gpa, app.io, c, c.cfg.chat.api, token) catch {
        complain("the Telegram api url in config.ini is not valid", .{});
        return .failed;
    };
    tc_made = true;
    c.attach(tc.channel());
    whatsappListen(c, wa);
    imessageListen(c, im);
    // the bot's name (a command may end in @ and it) and whether topics are on
    {
        var me_arena: std.heap.ArenaAllocator = .init(app.gpa);
        defer me_arena.deinit();
        if (tc.poll.getMe(me_arena.allocator())) |me| c.setBot(me.username, me.topics) else |e|
            complain("telegram: getMe failed ({s}); topics are taken to be on", .{@errorName(e)});
    }
    try c.startWorker();
    // triggers are polled where harness runs
    c.poller_on = true;
    const tick_thread = try std.Thread.spawn(.{}, ticker, .{c});
    defer tick_thread.join();
    defer c.beginQuit();
    const persona_note = c.settingsNote();
    try errPrint(app.io, "harness {s}: running on {s}{s}{s}{s}\n", .{ build_options.version, app.home, if (c.owner == null) "; not paired yet: run harness pair" else "", if (persona_note.len > 0) "; " else "", persona_note });

    var offset = telegram.Offset.load(app.io, c.paths.telegram);
    var failures: u32 = 0;
    while (true) {
        var arena_state: std.heap.ArenaAllocator = .init(app.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const ups = tc.poll.getUpdates(a, offset, 50) catch |e| {
            failures += 1;
            if (failures == 1 or failures % 20 == 0) complain("telegram: {s}; retrying", .{@errorName(e)});
            app.io.sleep(.fromSeconds(@min(60, 2 * failures)), .awake) catch {};
            continue;
        };
        failures = 0;
        for (ups) |u| {
            offset = u.updateId() + 1;
            // saved first: after a crash an update is not handled twice
            telegram.Offset.save(app.io, c.paths.telegram, offset) catch {};
            takeUpdate(c, &tc, u);
        }
        // a /reload among those messages may have changed the api url
        _ = tc.refresh() catch |e| complain("telegram: {s}", .{@errorName(e)});
    }
}

/// `harness run`'s WhatsApp side, beside Telegram or the desk: when
/// `[whatsapp] phone_number_id` is set and its three secrets are stored;
/// null otherwise (said why). Set as the core's `beside` before it attaches
/// its channel.
fn whatsappBridge(app: *App, c: *Core) ?*whatsapp.Bridge {
    const w = c.cfg.whatsapp;
    if (w.phone_number_id.len == 0) return null;
    const s = app.store();
    var keys: [3][]const u8 = undefined;
    for ([_][]const u8{ w.token, w.app_secret, w.verify_token }, &keys) |name, *k| {
        k.* = (s.get(app.io, app.arena, name) catch null) orelse {
            complain("whatsapp: no secret is stored under \"{s}\" (harness secret add {s}); WhatsApp is off", .{ name, name });
            return null;
        };
    }
    const b = whatsapp.Bridge.init(app.gpa, app.io, c, .{ .token = keys[0], .app_secret = keys[1], .verify_token = keys[2] }) catch |e| {
        complain("whatsapp: {s}; WhatsApp is off", .{@errorName(e)});
        return null;
    };
    c.beside = b.beside();
    return b;
}

/// WhatsApp's webhook, once the core's channel is attached; one that
/// can't listen is said (sending still works, nothing comes in).
fn whatsappListen(c: *Core, wa: ?*whatsapp.Bridge) void {
    const b = wa orelse return;
    b.listen() catch |e| {
        complain("whatsapp: the webhook can't listen on {s} ({s})", .{ b.listen_addr, @errorName(e) });
        var buf: [200]u8 = undefined;
        c.say(std.fmt.bufPrint(&buf, "WhatsApp's webhook can't listen on {s} ({s}): nothing comes in from WhatsApp until harness restarts.", .{ util.cut(b.listen_addr, 64), @errorName(e) }) catch "WhatsApp's webhook can't listen.");
    };
}

/// `harness run`'s iMessage side, beside Telegram, WhatsApp or the desk:
/// when `[imessage] on` (macOS only: elsewhere config.ini refuses it) and
/// Messages' database reads; null otherwise, said why, also in main once
/// the channel is attached. Set as the core's `imessage` before it
/// attaches its channel. The programs are /usr/bin's;
/// HARNESS_IMESSAGE_SQLITE and HARNESS_IMESSAGE_OSASCRIPT name stand-ins
/// (scripts/smoke.sh), said at start when set.
const IMessageSide = struct {
    bridge: ?*imessage.Bridge = null,
    /// Why it is off though [imessage] is on: said in main once attached.
    off: ?[]const u8 = null,
};

fn imessageBridge(app: *App, c: *Core) IMessageSide {
    if (!c.cfg.imessage.on) return .{};
    const sqlite = app.env.get("HARNESS_IMESSAGE_SQLITE") orelse imessage.default_sqlite;
    const osascript = app.env.get("HARNESS_IMESSAGE_OSASCRIPT") orelse imessage.default_osascript;
    if (!std.mem.eql(u8, sqlite, imessage.default_sqlite) or !std.mem.eql(u8, osascript, imessage.default_osascript))
        complain("imessage: stand-ins from HARNESS_IMESSAGE_SQLITE or HARNESS_IMESSAGE_OSASCRIPT: {s}, {s}", .{ sqlite, osascript });
    const b = imessage.Bridge.init(app.gpa, app.io, c, .{
        .sqlite = sqlite,
        .osascript = osascript,
        .home = app.env.get("HOME") orelse "",
    }) catch |e| {
        const why: []const u8 = switch (e) {
            error.MayNotReadMessages => "harness can't read Messages' database: give Full Disk Access to the program that runs harness (System Settings, Privacy & Security, Full Disk Access), then restart harness",
            error.HandleIsThisMac => "a handle in [imessage] owner or members is this Mac's own Messages account: sign Messages in with an Apple ID of harness's own (docs/imessage.md)",
            error.NotMessagesDatabase => "[imessage] db is not Messages' database",
            else => @errorName(e),
        };
        complain("imessage: {s}; iMessage is off", .{why});
        return .{ .off = std.fmt.allocPrint(app.arena, "iMessage is off: {s}.", .{why}) catch "iMessage is off." };
    };
    c.imessage = b.beside();
    return .{ .bridge = b };
}

/// iMessage's reading and sending, once the core's channel is attached;
/// or why it is off, said in main.
fn imessageListen(c: *Core, im: IMessageSide) void {
    if (im.off) |why| c.say(why);
    const b = im.bridge orelse return;
    b.listen() catch |e| {
        complain("imessage: can't start reading ({s})", .{@errorName(e)});
        c.say("iMessage can't start reading Messages' database: nothing comes in from iMessage until harness restarts.");
    };
}

/// What `harness run` says with no Telegram: why the desk is the only way
/// in (`start`), or, with no desk server either, the one line it fails
/// with (`fail`).
const Alone = struct { start: []const u8, fail: ?[]const u8 = null };

fn deskAlone(a: std.mem.Allocator, telegram_on: bool, token_name: []const u8, apps_on: bool, server_up: bool) !Alone {
    const start = if (telegram_on)
        try std.fmt.allocPrint(a, "No bot token is stored under \"{s}\", so Telegram is off. The desk is the only way in.", .{token_name})
    else
        "Telegram is off. The desk is the only way in.";
    if (server_up) return .{ .start = start };
    const fail = if (!telegram_on)
        (if (apps_on) "Telegram is off and the desk's server didn't start (see above): fix that, or turn on [chat] telegram, with a bot token" else "Telegram is off and so is the desk's server: turn on [apps] on in config.ini (or [chat] telegram, with a bot token)")
    else if (apps_on)
        try std.fmt.allocPrint(a, "no bot token is stored under \"{s}\" and the desk's server didn't start (see above): fix that, or run: harness secret add {s}", .{ token_name, token_name })
    else
        try std.fmt.allocPrint(a, "no bot token is stored under \"{s}\" and the desk's server is off: turn on [apps] on in config.ini, or run: harness secret add {s}", .{ token_name, token_name });
    return .{ .start = start, .fail = fail };
}

/// `harness run` with the desk as the only way in: the worker, the
/// scheduler and the desk's server, no Telegram poller; until stopped.
fn runAlone(app: *App, c: *Core, wa: ?*whatsapp.Bridge, im: IMessageSide) !Exit {
    const said = try deskAlone(app.arena, c.cfg.chat.telegram, c.cfg.chat.token, c.cfg.apps.on, c.app_server != null);
    if (said.fail) |line| {
        complain("{s}", .{line});
        return .failed;
    }
    complain("{s}", .{said.start});
    c.attachAlone();
    whatsappListen(c, wa);
    imessageListen(c, im);
    // on the desk too, with what start found (said on stderr, which nobody
    // reads when the desk app or a login started harness); once, not at
    // every start
    c.sayOnceAtStart(app.arena, said.start);
    if (app.notes.items.len > 0) c.say(try deskNotes(app.arena, app.notes.items));
    try c.startWorker();
    c.poller_on = true;
    const tick_thread = try std.Thread.spawn(.{}, ticker, .{c});
    defer tick_thread.join();
    defer c.beginQuit();
    const persona_note = c.settingsNote();
    try errPrint(app.io, "harness {s}: running on {s}{s}{s}\n", .{ build_options.version, app.home, if (persona_note.len > 0) "; " else "", persona_note });
    // a signal or harness stop ends the process (watchSignals)
    while (!c.waitQuit(60_000)) {}
    return .ok;
}

// ---- terminal ----

/// The terminal: every post is printed, with its conversation's name in
/// front when it is not this terminal's own.
const TermChan = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    /// The conversation printed without its name: `terminal` for `harness
    /// chat`, a brief's or task's `to` for `brief` and `task run`.
    home: []const u8 = "terminal",

    fn channel(tc: *TermChan) core_mod.Channel {
        return .{ .ctx = tc, .send = send, .buttons = buttons, .clear = clear, .document = document };
    }

    /// "[NAME] " for a post that is not for this terminal's conversation.
    fn tag(tc: *const TermChan, buf: []u8, place: core_mod.Place) []const u8 {
        if (std.mem.eql(u8, place.name, tc.home)) return "";
        return std.fmt.bufPrint(buf, "[{s}] ", .{util.cut(place.name, 40)}) catch "";
    }

    fn send(ctx: *anyopaque, place: core_mod.Place, text: []const u8) anyerror!core_mod.Sent {
        const tc: *TermChan = @ptrCast(@alignCast(ctx));
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        var tb: [48]u8 = undefined;
        try outPrint(tc.io, "{s}{s}\n", .{ tc.tag(&tb, place), text });
        return .{};
    }

    fn buttons(ctx: *anyopaque, place: core_mod.Place, text: []const u8, bs: []const [2][]const u8) ?i64 {
        const tc: *TermChan = @ptrCast(@alignCast(ctx));
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        var tb: [48]u8 = undefined;
        // /inbox's Show buttons: the list says it all here
        if (bs.len > 0 and bs[0][1].len > 0 and bs[0][1][0] == 's') {
            outPrint(tc.io, "{s}{s}\n", .{ tc.tag(&tb, place), text }) catch {};
            return 0;
        }
        // quick replies: type one (a press is a message here); a run's
        // Undo: typed as /undo RUN
        if (bs.len > 0 and bs[0][1].len > 0 and (bs[0][1][0] == 'r' or bs[0][1][0] == 'u')) {
            outPrint(tc.io, "{s}{s}\n", .{ tc.tag(&tb, place), text }) catch {};
            for (bs) |b| {
                var lb: [64]u8 = undefined;
                outPrint(tc.io, "{s}\n", .{termButton(&lb, b)}) catch {};
            }
            return 0;
        }
        // only the answers this question has: money has no 24 h
        var buf: [128]u8 = undefined;
        outPrint(tc.io, "{s}{s}\n{s}\n", .{ tc.tag(&tb, place), text, keysLine(&buf, bs) }) catch {};
        return 0;
    }

    fn clear(ctx: *anyopaque, place: core_mod.Place, id: i64) void {
        _ = ctx;
        _ = place;
        _ = id;
    }

    /// A file can't be shown here: its name and size are.
    fn document(ctx: *anyopaque, place: core_mod.Place, name: []const u8, data: []const u8) anyerror!i64 {
        const tc: *TermChan = @ptrCast(@alignCast(ctx));
        tc.mutex.lockUncancelable(tc.io);
        defer tc.mutex.unlock(tc.io);
        var tb: [48]u8 = undefined;
        try outPrint(tc.io, "{s}file {s} ({d} bytes)\n", .{ tc.tag(&tb, place), name, data.len });
        return 0;
    }
};

/// How the terminal shows a post's button: a quick reply to type
/// ("  > Yes"), or a run's Undo as its command ("/undo 41").
fn termButton(buf: []u8, b: [2][]const u8) []const u8 {
    if (undo_mod.runOf(b[1])) |run| return std.fmt.bufPrint(buf, "/undo {d}", .{run}) catch "/undo";
    return std.fmt.bufPrint(buf, "  > {s}", .{util.cut(b[0], buf.len - 4)}) catch b[0];
}

/// The keys for an item's buttons ("[o] allow once  [n] deny"): an
/// approval's by what each answers, another item's by their place
/// ("[1] personal  [2] work").
fn keysLine(buf: []u8, bs: []const [2][]const u8) []const u8 {
    var n: usize = 0;
    const places = "1234";
    for (bs, 0..) |b, i| {
        if (b[0].len == 0) continue;
        const key: []const u8 = if (std.mem.endsWith(u8, b[1], ":once")) "o" else if (std.mem.endsWith(u8, b[1], ":day")) "d" else if (std.mem.endsWith(u8, b[1], ":always")) "a" else if (std.mem.endsWith(u8, b[1], ":deny")) "n" else places[@min(i, 3) .. @min(i, 3) + 1];
        const part = std.fmt.bufPrint(buf[n..], "{s}[{s}] {c}{s}", .{ if (n > 0) "  " else "", key, std.ascii.toLower(b[0][0]), b[0][1..] }) catch break;
        n += part.len;
    }
    return buf[0..n];
}

/// Windows: a line that is only Ctrl-D (and Enter) leaves the chat too, as
/// Ctrl-D does elsewhere; a console delivers it as a character.
fn leaves(line: []const u8) bool {
    return builtin.os.tag == .windows and std.mem.eql(u8, line, "\x04");
}

fn chatCmd(app: *App) !Exit {
    const c = try app.open(.chat);
    defer c.close();
    var tc: TermChan = .{ .io = app.io };
    c.attach(tc.channel());
    try c.startWorker();
    c.poller_on = true;
    const tick_thread = try std.Thread.spawn(.{}, ticker, .{c});
    defer tick_thread.join();
    defer c.beginQuit();
    // a Windows console ends input with Ctrl-Z and Enter; Ctrl-D is a character there
    try errAll(app.io, if (builtin.os.tag == .windows)
        "harness chat. /help for commands, /stop to stop, Ctrl-Z and Enter to leave.\n"
    else
        "harness chat. /help for commands, /stop to stop, Ctrl-D to leave.\n");
    const stdin = Io.File.stdin();
    var ended = false;
    while (!ended) {
        const line = try readLineEof(app, stdin, &ended);
        if (leaves(line)) break;
        if (line.len == 0) continue;
        // an item's answer: o, d, a, n or 1 to 4, with its id when several wait
        var said_arena: std.heap.ArenaAllocator = .init(app.gpa);
        defer said_arena.deinit();
        if (c.terminalAnswer(said_arena.allocator(), line)) |said| {
            if (said.len > 0) try errPrint(app.io, "{s}\n", .{said});
            continue;
        }
        try c.handleTextIn("terminal", line);
    }
    // no one is left to answer: the question waiting, and any after it, is Deny
    c.closeQuestions();
    // let queued and running turns finish their answers
    var waited: u32 = 0;
    while (waited < 15 * 60 * 1000) : (waited += 50) {
        c.queue_mutex.lockUncancelable(c.io);
        const pending = c.queue.items.len;
        c.queue_mutex.unlock(c.io);
        if (pending == 0 and !c.busy.load(.acquire)) break;
        app.io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    return .ok;
}

/// `harness acp`: an agent of the owner's code editor on stdin and
/// stdout (acpserve.zig). While `harness run` holds the data folder, a
/// pipe to it; else the folder is opened here, as `harness chat` does.
fn acpCmd(app: *App) !Exit {
    const p = try core_mod.Paths.init(app.arena, app.home);
    if (core_mod.lockHeld(app.io, p)) {
        const h = acpserve.dial(app.io, app.arena, p.state) catch |e| {
            complain("another harness holds {s} and didn't let harness acp in ({s}); harness run lets it in, harness chat and another harness acp don't", .{ app.home, @errorName(e) });
            return .failed;
        };
        defer sock.closeHandle(h);
        acpserve.bridge(app.io, h);
        return .ok;
    }
    const c = try app.open(.acp);
    var hub: acpserve.Hub = .{ .gpa = app.gpa, .io = app.io, .version = build_options.version };
    var ec: acpserve.ErrChan = .{ .io = app.io };
    defer {
        c.close();
        hub.deinit();
    }
    c.acp_hub = &hub;
    hub.backend = c.acpBackend();
    c.attach(ec.channel());
    try c.startWorker();
    acpserve.serveStdio(&hub);
    // no one is left to answer
    c.closeQuestions();
    return .ok;
}

// ---- one-off runs ----

fn briefCmd(app: *App, args: []const []const u8) !Exit {
    const c = try app.open(.brief);
    defer c.close();
    var tc: TermChan = .{ .io = app.io };
    if (c.briefs.len == 0) {
        complain("no briefs in triggers.ini", .{});
        return .failed;
    }
    const b = for (c.briefs) |b| {
        if (args.len == 0 or eql(b.name, args[0])) break b;
    } else {
        complain("no brief called {s}", .{args[0]});
        return .failed;
    };
    tc.home = b.to;
    c.attach(tc.channel());
    _ = try c.runBrief(b);
    return .ok;
}

const research_usage = "usage: harness research \"QUESTION\" [--minutes 1-240] [--pages 1-1000]";

const ResearchArgs = struct { question: []const u8, minutes: ?u32 = null, pages: ?u32 = null };

/// The question (one argument, so quoted) and the two limits, each once; null: not that.
fn researchArgs(args: []const []const u8) ?ResearchArgs {
    var out: ResearchArgs = .{ .question = "" };
    var have_q = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const minutes = eql(a, "--minutes");
        if (minutes or eql(a, "--pages")) {
            if (i + 1 >= args.len) return null;
            i += 1;
            const n = std.fmt.parseInt(u32, args[i], 10) catch return null;
            if (minutes) {
                if (out.minutes != null or n < 1 or n > 240) return null;
                out.minutes = n;
            } else {
                if (out.pages != null or n < 1 or n > 1000) return null;
                out.pages = n;
            }
        } else if (std.mem.startsWith(u8, a, "--")) {
            return null;
        } else {
            if (have_q) return null;
            have_q = true;
            out.question = std.mem.trim(u8, a, " \t\r\n");
        }
    }
    return if (out.question.len > 0) out else null;
}

/// Set while `harness research` runs: a first SIGINT/SIGTERM sets the
/// stop, a second the hard stop (watchSignals); a third ends harness as it
/// does anywhere.
var research_stop: ?*std.atomic.Value(bool) = null;
var research_hard: ?*std.atomic.Value(bool) = null;

/// What a signal does to a research run: `.stop` ends its gathering (the
/// report of what was kept is written), `.hard` cuts that report's write
/// (harness writes its own from the claims kept); either takes the signal
/// back. Null: no signal, no run, or both are set already (the signal is
/// left for the watcher to end harness).
fn researchTakesSignal() ?ResearchSignal {
    const s = research_stop orelse return null;
    if (got_signal.load(.acquire) == 0) return null;
    var taken: ResearchSignal = .stop;
    if (!s.load(.acquire)) {
        s.store(true, .release);
    } else {
        const h = research_hard orelse return null;
        if (h.load(.acquire)) return null;
        h.store(true, .release);
        taken = .hard;
    }
    got_signal.store(0, .release);
    return taken;
}

const ResearchSignal = enum { stop, hard };

/// `path`: the report's whole path; `report`: the report itself when it
/// could not be written (it goes to stdout instead).
const ResearchResult = struct { exit: Exit, path: []const u8 = "", report: []const u8 = "" };

fn researchProgress(ctx: *anyopaque, line: []const u8) void {
    _ = ctx;
    complain("{s}", .{line});
}

/// One run: `args`' limits over [research], the report written, and why it
/// ended said on stderr. Exit 0: a report was written (whatever ended the
/// run, a model error included); `failed`: no report file: no search, the
/// run could not be made, or the file could not be written (the report
/// is then in `report`, for stdout).
fn researchOn(app: *App, c: *Core, args: ResearchArgs, stop: *std.atomic.Value(bool), hard: ?*std.atomic.Value(bool)) !ResearchResult {
    if (args.minutes) |n| c.cfg.research.minutes = n;
    if (args.pages) |n| c.cfg.research.pages = n;
    const done = c.researchNow(app.arena, args.question, .{ .stop = stop, .hard_stop = hard, .progress = .{ .ctx = app, .say = researchProgress }, .by = "owner" }) catch |e| {
        if (e == error.NoSearchEngine) {
            complain("research needs a web search: no search API key is stored, and [research] engines names no MCP search tool (harness secret add search)", .{});
        } else complain("research ended without a report: {s}", .{@errorName(e)});
        return .{ .exit = .failed };
    };
    complain("{s}", .{done.outcome.summary});
    if (done.write_error) |e| {
        complain("the report could not be written to {s}/research: {s}; it follows on stdout", .{ c.cfg.documents.dir, @errorName(e) });
        return .{ .exit = .failed, .report = done.outcome.report_md };
    }
    return .{ .exit = .ok, .path = try std.fs.path.join(app.arena, &.{ c.workspace, done.rel }) };
}

fn researchCmd(app: *App, args: []const []const u8) !Exit {
    const ra = researchArgs(args).?;
    const c = app.open(.research) catch |e| switch (e) {
        error.Reported => return .failed,
        else => return e,
    };
    defer c.close();
    var stop: std.atomic.Value(bool) = .init(false);
    var hard: std.atomic.Value(bool) = .init(false);
    research_hard = &hard;
    research_stop = &stop;
    defer {
        research_stop = null;
        research_hard = null;
    }
    const r = c.cfg.research;
    complain("Researching: {s} (up to {d} min, {d} pages, {d} searches; Ctrl-C stops it and the report of what was kept is written)", .{ ra.question, ra.minutes orelse r.minutes, ra.pages orelse r.pages, r.searches });
    const res = try researchOn(app, c, ra, &stop, &hard);
    if (res.path.len > 0) try outPrint(app.io, "{s}\n", .{res.path});
    if (res.report.len > 0) try outPrint(app.io, "{s}", .{res.report});
    return res.exit;
}

fn taskCmd(app: *App, args: []const []const u8) !Exit {
    if (args.len != 2 or !eql(args[0], "run")) {
        complain("usage: harness task run NAME", .{});
        return .usage;
    }
    const c = try app.open(.task);
    defer c.close();
    var tc: TermChan = .{ .io = app.io };
    // a schedule of triggers.ini (as harness trigger run runs it)
    const tk = for (c.tasks) |tk| {
        if (eql(tk.name, args[1])) break tk;
    } else {
        complain("no schedule called {s} in triggers.ini", .{args[1]});
        return .failed;
    };
    tc.home = tk.to;
    c.attach(tc.channel());
    _ = try c.runTask(tk);
    return .ok;
}

fn memoryCmd(app: *App, args: []const []const u8) !Exit {
    const text = if (args.len == 0 or eql(args[0], "list"))
        "/memory"
    else if (args.len == 2 and eql(args[0], "forget"))
        try std.fmt.allocPrint(app.arena, "/{s} {s}", .{ args[0], args[1] })
    else if ((args.len >= 3 and eql(args[0], "correct")) or (args.len >= 2 and eql(args[0], "lesson")))
        // the words as typed, one space between them
        try std.fmt.allocPrint(app.arena, "/{s} {s}", .{ args[0], try std.mem.join(app.arena, " ", args[1..]) })
    else {
        complain("usage: harness memory [list|forget ID|correct ID TEXT|lesson TEXT]", .{});
        return .usage;
    };
    const c = try app.open(.memory);
    defer c.close();
    try outPrint(app.io, "{s}\n", .{try c.command(app.arena, text)});
    return .ok;
}

const people_usage = "usage: harness people list | people show NAME";

/// What `harness people import` of before says now.
const people_import_gone = "vCard import is no longer built in: tell me a birthday, or /person NAME.";

/// Whether a `harness people` line has what its action takes (`import`
/// of before: any, it says it is gone).
fn peopleArgsOk(rest: []const []const u8) bool {
    if (rest.len == 0) return false;
    if (eql(rest[0], "list")) return rest.len == 1;
    if (eql(rest[0], "show")) return rest.len >= 2;
    if (eql(rest[0], "import")) return true;
    return false;
}

/// `harness people list | show NAME`: the chat's /people (every line)
/// and /person.
fn peopleCmd(app: *App, args: []const []const u8) !Exit {
    if (!peopleArgsOk(args)) {
        complain(people_usage, .{});
        return .usage;
    }
    if (eql(args[0], "import")) {
        complain(people_import_gone, .{});
        return .failed;
    }
    const c = try app.open(.people);
    defer c.close();
    const out = if (eql(args[0], "list"))
        try c.people.listing(app.arena, std.math.maxInt(usize))
    else
        try c.people.cardText(app.arena, try std.mem.join(app.arena, " ", args[1..]));
    try outPrint(app.io, "{s}\n", .{out});
    return .ok;
}

const snapshot_usage = "usage: harness snapshot list FOLDER | take FOLDER [LABEL] | changes FOLDER ID | restore FOLDER ID";

/// Whether a `harness snapshot` line has what its action takes.
fn snapshotArgsOk(rest: []const []const u8) bool {
    if (rest.len == 0) return false;
    const op = rest[0];
    if (eql(op, "list")) return rest.len == 2;
    if (eql(op, "take")) return rest.len >= 2;
    // (a folder's name may hold spaces: the last word is the id)
    if (eql(op, "changes") or eql(op, "restore")) return rest.len >= 3 and if (std.fmt.parseInt(u64, rest[rest.len - 1], 10)) |_| true else |_| false;
    return false;
}

/// `harness snapshot ...`: the chat's snapshot commands, as `harness memory`.
fn snapshotCmd(app: *App, args: []const []const u8) !Exit {
    if (!snapshotArgsOk(args)) {
        complain(snapshot_usage, .{});
        return .usage;
    }
    const c = try app.open(.snapshot);
    defer c.close();
    try outPrint(app.io, "{s}\n", .{try c.command(app.arena, try snapshotLine(c, app.arena, args))});
    return .ok;
}

/// The chat's command for `harness snapshot ARGS`. The shell says where an
/// argument ends: the first of `take` is the folder, in quotes then, when
/// it names one; else the chat's own reading finds it (the most words that
/// name a folder).
fn snapshotLine(c: *Core, a: std.mem.Allocator, args: []const []const u8) ![]const u8 {
    const op = args[0];
    const command = if (eql(op, "list")) "/snapshots" else if (eql(op, "take")) "/snapshot" else if (eql(op, "changes")) "/changes" else "/restore";
    var text: std.ArrayList(u8) = .empty;
    const quote: []const u8 = if (eql(op, "take") and args.len > 2 and c.namesFolder(a, args[1]) and std.mem.indexOfScalar(u8, args[1], '"') == null) "\"" else "";
    try text.print(a, "{s} {s}{s}{s}", .{ command, quote, args[1], quote });
    for (args[2..]) |w| try text.print(a, " {s}", .{w});
    return text.items;
}

const undo_usage = "usage: harness undo RUN (a run's number)";

/// `harness undo RUN`: the chat's /undo RUN, holding the data folder as
/// `harness snapshot restore` does (so not while `harness run` holds it).
fn undoCmd(app: *App, args: []const []const u8) !Exit {
    const c = try app.open(.undo);
    defer c.close();
    try outPrint(app.io, "{s}\n", .{try c.command(app.arena, try std.fmt.allocPrint(app.arena, "/undo {s}", .{args[0]}))});
    return .ok;
}

const env_usage = "usage: harness env list | env check NAME | env rm NAME | env key NAME";

fn envArgsOk(rest: []const []const u8) bool {
    if (rest.len == 1) return eql(rest[0], "list");
    if (rest.len == 2) return eql(rest[0], "check") or eql(rest[0], "rm") or eql(rest[0], "key");
    return false;
}

/// `harness env ...`: the chat's /envs and /env commands, as `harness
/// memory`; `env key` is here alone, since it asks you in the terminal.
fn envCmd(app: *App, args: []const []const u8) !Exit {
    if (!envArgsOk(args)) {
        complain(env_usage, .{});
        return .usage;
    }
    if (eql(args[0], "key")) return envKeyCmd(app, args[1]);
    const text = if (eql(args[0], "list")) "/envs" else try std.fmt.allocPrint(app.arena, "/env {s} {s}", .{ args[0], args[1] });
    const c = try app.open(.env);
    defer c.close();
    try outPrint(app.io, "{s}\n", .{try c.command(app.arena, text)});
    return .ok;
}

/// `harness env key NAME`: a remote's own key (made once, in its folder),
/// the line that authorizes it there, and its host key, kept once you
/// have compared its fingerprint with the machine's own.
fn envKeyCmd(app: *App, name: []const u8) !Exit {
    const c = try app.open(.env);
    defer c.close();
    const e = c.env_list.find(name) orelse {
        complain("no environment {s} in environments.ini (harness env list)", .{name});
        return .failed;
    };
    if (e.kind != .remote) {
        complain("{s} is a sandbox; keys are for remotes", .{name});
        return .failed;
    }
    const dir = try std.fs.path.join(app.arena, &.{ c.paths.env_dir, name });
    const key = remote.makeKey(app.io, app.arena, name, dir) catch |err| {
        complain("can't make its key: {s} (OpenSSH's ssh-keygen is needed)", .{@errorName(err)});
        return .failed;
    };
    if (key.made) try c.log.write(.config, false, .{ .event = "env key made", .name = name, .fingerprint = key.fingerprint });
    try outPrint(app.io, "{s}'s key{s}: {s}\nPut this line in ~/.ssh/authorized_keys of {s}:\n{s}\n\n", .{ name, if (key.made) " (made now)" else "", key.fingerprint, e.host, key.authorized });
    const hk = remote.scanHost(app.io, app.arena, e, dir, c.path_var, c.system_vars) catch |err| {
        complain("can't ask {s} for its host key: {s}", .{ e.host, @errorName(err) });
        return .failed;
    };
    if (hk.lines.len == 0) {
        complain("{s} (port {d}) gave no host key{s}{s}; run harness env key {s} again when it answers", .{ e.host, e.port, if (hk.why.len > 0) ": " else "", hk.why, name });
        return .failed;
    }
    try outPrint(app.io, "{s} answers with these host keys:\n{s}\nCompare them with the machine's own (there: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub). Keep them? Type yes: ", .{ e.host, hk.fingerprints });
    const answer = readLine(app, Io.File.stdin()) catch "";
    if (!eql(std.mem.trim(u8, answer, " \t\r\n"), "yes")) {
        try outPrint(app.io, "Not kept: commands in {s} are refused until its host key is.\n", .{name});
        return .failed;
    }
    try remote.keepHostKeys(app.io, app.arena, dir, hk.lines);
    try c.log.write(.config, false, .{ .event = "env host key kept", .name = name, .fingerprints = hk.fingerprints });
    try outPrint(app.io, "Kept: {s} accepts only these keys. harness env check {s} tries it.\n", .{ name, name });
    return .ok;
}

const worker_usage = "usage: harness worker list | worker check NAME | worker login NAME";

fn workerArgsOk(rest: []const []const u8) bool {
    if (rest.len == 1) return eql(rest[0], "list");
    if (rest.len == 2) return eql(rest[0], "check") or eql(rest[0], "login");
    return false;
}

/// `harness worker ...`: the chat's /workers and /worker check; `worker
/// login` is here alone, since the program asks you in the terminal.
fn workerCmd(app: *App, args: []const []const u8) !Exit {
    if (!workerArgsOk(args)) {
        complain(worker_usage, .{});
        return .usage;
    }
    const c = try app.open(.env);
    defer c.close();
    if (!eql(args[0], "login")) {
        const text = if (eql(args[0], "list")) "/workers" else try std.fmt.allocPrint(app.arena, "/worker check {s}", .{args[1]});
        try outPrint(app.io, "{s}\n", .{try c.command(app.arena, text)});
        return .ok;
    }
    // the worker's own sign-in, in its own home: harness starts the
    // program's sign-in command there and stays out of it
    const name = args[1];
    const w = config.worker(&c.cfg, name) orelse {
        complain("no worker {s}: config.ini has no [worker {s}] section (harness worker list)", .{ name, name });
        return .failed;
    };
    const home = try c.workerHome(app.arena, w.name);
    try Io.Dir.cwd().createDirPath(app.io, home);
    if (w.login.len == 0) {
        try outPrint(app.io, "[worker {s}] has no login = line, so harness does not know the command that signs it in.\nAdd one (for example: login = {s} login), or start the program yourself with its home set to:\n{s}\n", .{ name, name, home });
        return .failed;
    }
    const argv = mcp.splitCommand(app.arena, w.login) catch {
        complain("[worker {s}] login does not read", .{name});
        return .failed;
    };
    var vars = try c.workerVars(app.arena, home);
    try outPrint(app.io, "Starting `{s}` in {s}'s own home ({s}). What you type goes to that program, not to harness.\n", .{ w.login, name, home });
    var child = std.process.spawn(app.io, .{
        .argv = argv,
        .cwd = .{ .path = home },
        .environ_map = &vars,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| {
        complain("can't start {s}: {s} (is it installed and on PATH?)", .{ argv[0], @errorName(err) });
        return .failed;
    };
    const term = child.wait(app.io) catch {
        complain("{s} ended without a result", .{argv[0]});
        return .failed;
    };
    try c.log.write(.config, false, .{ .event = "worker login run", .name = name });
    const ok = term == .exited and term.exited == 0;
    try outPrint(app.io, "\n`{s}` ended{s}. `harness worker check {s}` says whether it answers now.\n", .{ w.login, if (ok) "" else " with an error", name });
    return if (ok) .ok else .failed;
}

/// `harness avatar check NAME`: the pack in avatars/NAME (avatar.zig).
fn avatarCmd(app: *App, name: []const u8) !Exit {
    const dir = try std.fs.path.join(app.arena, &.{ app.home, "avatars", name });
    const st = Io.Dir.cwd().statFile(app.io, dir, .{}) catch null;
    if (st == null or st.?.kind != .directory) {
        complain("no avatar {s}: there is no folder {s}", .{ name, dir });
        return .failed;
    }
    const r = try avatar.check(app.io, app.arena, dir);
    try outAll(app.io, try avatar.text(app.arena, name, dir, r));
    return if (r.problems.len == 0) .ok else .failed;
}

const app_usage = "usage: harness app list | app approve NAME | app rm NAME | app fork NAME NEW | app versions NAME | app revert NAME N";

fn appArgsOk(rest: []const []const u8) bool {
    if (rest.len == 1) return eql(rest[0], "list");
    if (rest.len == 2) return eql(rest[0], "approve") or eql(rest[0], "rm") or eql(rest[0], "versions");
    if (rest.len == 3) return eql(rest[0], "fork") or eql(rest[0], "revert");
    return false;
}

/// `harness app ...`: the chat's /apps and /app commands.
fn appCmd(app: *App, args: []const []const u8) !Exit {
    if (!appArgsOk(args)) {
        complain(app_usage, .{});
        return .usage;
    }
    const text = if (eql(args[0], "list")) "/apps" else try std.fmt.allocPrint(app.arena, "/app {s}", .{try std.mem.join(app.arena, " ", args)});
    const c = try app.open(.app);
    defer c.close();
    try outPrint(app.io, "{s}\n", .{try c.command(app.arena, text)});
    return .ok;
}

const agent_usage = "usage: harness agent list | agent show NAME | agent rm NAME";

/// The chat command `harness agent ARGS` sends; null when the arguments
/// are not one (in `a`).
fn agentCommandText(a: std.mem.Allocator, args: []const []const u8) !?[]const u8 {
    if (args.len == 1 and eql(args[0], "list")) return "/agents";
    if (args.len != 2 or args[1].len == 0 or args[1][0] == '-') return null;
    if (eql(args[0], "show") or eql(args[0], "rm")) return try std.fmt.allocPrint(a, "/agent {s} {s}", .{ args[0], args[1] });
    return null;
}

fn agentCmd(app: *App, args: []const []const u8) !Exit {
    const text = (try agentCommandText(app.arena, args)) orelse {
        complain(agent_usage, .{});
        return .usage;
    };
    const c = try app.open(.agent);
    defer c.close();
    try outPrint(app.io, "{s}\n", .{std.mem.trimEnd(u8, try c.command(app.arena, text), "\n")});
    return .ok;
}

const trigger_usage = "usage: harness trigger list | trigger test NAME | trigger run NAME | trigger add CARD [--yes] (CARD: a file or an https link)";

/// Whether a `harness trigger` line has what its action takes.
fn triggerArgsOk(rest: []const []const u8) bool {
    if (rest.len == 1) return eql(rest[0], "list");
    if (rest.len >= 2 and eql(rest[0], "add")) {
        if (rest[1].len == 0 or rest[1][0] == '-') return false;
        return rest.len == 2 or (rest.len == 3 and eql(rest[2], "--yes"));
    }
    if (rest.len != 2 or rest[1].len == 0 or rest[1][0] == '-') return false;
    return eql(rest[0], "test") or eql(rest[0], "run");
}

/// `harness trigger list | test NAME | run NAME`: the chat's commands, and
/// a poll now whose action runs here, its posts printed.
fn triggerCmd(app: *App, args: []const []const u8) !Exit {
    if (!triggerArgsOk(args)) {
        complain(trigger_usage, .{});
        return .usage;
    }
    if (eql(args[0], "add")) return triggerAdd(app, args[1], args.len == 3);
    const c = try app.open(.trigger);
    defer c.close();
    if (eql(args[0], "list")) {
        try outPrint(app.io, "{s}\n", .{std.mem.trimEnd(u8, try c.command(app.arena, "/triggers"), "\n")});
        return .ok;
    }
    if (eql(args[0], "test")) {
        try outPrint(app.io, "{s}\n", .{try c.command(app.arena, try std.fmt.allocPrint(app.arena, "/trigger test {s}", .{args[1]}))});
        return .ok;
    }
    var tc: TermChan = .{ .io = app.io };
    tc.home = c.triggerTo(app.arena, args[1]);
    c.attach(tc.channel());
    const said = try c.runTriggerHere(app.arena, args[1]);
    if (said.len > 0) try errPrint(app.io, "{s}\n", .{said});
    return .ok;
}

/// `harness trigger add CARD [--yes]`: a website's card, read from a file
/// or fetched from an https link (the owner's command: it doesn't pass the
/// gate). harness writes `from` itself; the card is shown with harness's
/// reading and added only on a yes. Exit 2: no terminal and no --yes.
fn triggerAdd(app: *App, source: []const u8, yes: bool) !Exit {
    const is_link = std.mem.startsWith(u8, source, "https://") or std.mem.startsWith(u8, source, "http://");
    const text = if (is_link) skill_cmd.download(.{
        .io = app.io,
        .gpa = app.gpa,
        .a = app.arena,
        .home = app.home,
        .env = app.env,
        .term = undefined,
        .now_s = 0,
    }, source, triggers_mod.card_max + 1) catch |e| {
        complain("{s}: {s}", .{ source, switch (e) {
            error.PlainHttp => "https only (plain http only to this machine)",
            error.NotFound => "the link answers 404",
            error.TooLong => "the card is over 16 KB",
            error.BadSource => "not a link harness can read",
            else => @errorName(e),
        } });
        return .failed;
    } else Io.Dir.cwd().readFileAlloc(app.io, source, app.arena, .limited(triggers_mod.card_max + 1)) catch |e| {
        complain("can't read {s}: {s}", .{ source, if (e == error.StreamTooLong) "the card is over 16 KB" else @errorName(e) });
        return .failed;
    };
    const from = if (is_link) source else try std.fmt.allocPrint(app.arena, "file {s}", .{std.fs.path.basename(source)});
    const card = switch (try triggers_mod.prepareCard(app.arena, text, from)) {
        .why => |why| {
            complain("{s}: not added: {s}", .{ source, why });
            return .failed;
        },
        .section => |sec| sec,
    };
    try outPrint(app.io, "A card from {s}:\n\n{s}\n\n{s}: {s}\n", .{ from, card.text, card.trigger.name, try triggers_mod.reading(app.arena, card.trigger, "the check model") });
    if (card.trigger.tools) |tl| try outPrint(app.io, "Its runs may use {s} alone, and your rules still decide each call.\n", .{try std.mem.join(app.arena, ", ", tl)});
    if (!yes) {
        if (!(Io.File.stdin().isTty(app.io) catch false)) {
            complain("Not a terminal: add --yes to add it.", .{});
            // as skill add: shown, not added (2, as a usage error is)
            return .usage;
        }
        var term: ImportTerm = .{ .app = app };
        const answer = std.mem.trim(u8, ImportTerm.ask(&term, "Add it to triggers.ini? [y/N] ") orelse "", " \t\r\n");
        if (!(std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes"))) {
            try outPrint(app.io, "Nothing added.\n", .{});
            return .ok;
        }
    }
    const c = try app.open(.trigger);
    defer c.close();
    const said = try c.command(app.arena, try std.fmt.allocPrint(app.arena, "/trigger add\n{s}", .{card.text}));
    try outPrint(app.io, "{s}\n", .{said});
    return if (std.mem.startsWith(u8, said, "Added ")) .ok else .failed;
}

const goal_usage = "usage: harness goal list | goal run NAME";

/// Whether a `harness goal` line has what its action takes.
fn goalArgsOk(rest: []const []const u8) bool {
    if (rest.len == 1) return eql(rest[0], "list");
    return rest.len == 2 and eql(rest[0], "run") and rest[1].len > 0 and rest[1][0] != '-';
}

/// `harness goal list | run NAME`: the chat's `/goals`, and one run of a
/// goal now, here, its posts printed.
fn goalCmd(app: *App, args: []const []const u8) !Exit {
    if (!goalArgsOk(args)) {
        complain(goal_usage, .{});
        return .usage;
    }
    const c = try app.open(.trigger);
    defer c.close();
    if (eql(args[0], "list")) {
        try outPrint(app.io, "{s}\n", .{std.mem.trimEnd(u8, try c.command(app.arena, "/goals"), "\n")});
        return .ok;
    }
    var tc: TermChan = .{ .io = app.io };
    tc.home = c.goalTo(app.arena, args[1]);
    c.attach(tc.channel());
    const said = try c.runGoalHere(app.arena, args[1]);
    if (said.len > 0) {
        try errPrint(app.io, "{s}\n", .{said});
        return .failed;
    }
    return .ok;
}

const workflow_usage = "usage: harness workflow list | workflow check FILE | workflow start NAME [TEXT] | workflow stop NAME#N|NAME";

/// Whether a `harness workflow` line has what its action takes.
fn workflowArgsOk(rest: []const []const u8) bool {
    if (rest.len == 0) return false;
    if (rest.len > 1 and (rest[1].len == 0 or rest[1][0] == '-')) return false;
    if (eql(rest[0], "list")) return rest.len == 1;
    if (eql(rest[0], "check") or eql(rest[0], "stop")) return rest.len == 2;
    if (eql(rest[0], "start")) return rest.len >= 2;
    return false;
}

/// `harness workflow list | check FILE | start NAME [TEXT] | stop ID`: the
/// chat's commands; `check` reads the file without opening the folder; a
/// start runs its instance here until it waits or ends (R18), its posts
/// printed.
fn workflowCmd(app: *App, args: []const []const u8) !Exit {
    if (!workflowArgsOk(args)) {
        complain(workflow_usage, .{});
        return .usage;
    }
    if (eql(args[0], "check")) {
        const text = Io.Dir.cwd().readFileAlloc(app.io, args[1], app.arena, .limited(1 << 20)) catch |e| {
            complain("can't read {s}: {s}", .{ args[1], @errorName(e) });
            return .failed;
        };
        const p = try core_mod.Paths.init(app.arena, app.home);
        const got = try core_mod.checkWorkflowFile(app.io, app.arena, p, args[1], text);
        try outPrint(app.io, "{s}\n", .{got.text});
        return if (got.ok) .ok else .failed;
    }
    const c = try app.open(.workflow);
    defer c.close();
    if (eql(args[0], "list")) {
        try outPrint(app.io, "{s}\n", .{std.mem.trimEnd(u8, try c.command(app.arena, "/workflows"), "\n")});
        return .ok;
    }
    if (eql(args[0], "stop")) {
        try outPrint(app.io, "{s}\n", .{try c.command(app.arena, try std.fmt.allocPrint(app.arena, "/workflow stop {s}", .{args[1]}))});
        return .ok;
    }
    var tc: TermChan = .{ .io = app.io, .home = "main" };
    c.attach(tc.channel());
    const said = try c.command(app.arena, try std.fmt.allocPrint(app.arena, "/workflow start {s}", .{try std.mem.join(app.arena, " ", args[1..])}));
    try errPrint(app.io, "{s}\n", .{said});
    c.driveWorkflows();
    return if (std.mem.startsWith(u8, said, "Not started")) .failed else .ok;
}

// ---- MCP servers ----

const mcp_usage = "usage: harness mcp list | mcp login NAME | mcp logout NAME | mcp add NAME [--env K=V]... [--secret ENV:STORED]... -- CMD [ARGS...] | mcp add NAME --url URL [--sign-in oauth|token|none] | mcp import FILE.json [--replace]";

/// `mcp add NAME ...` as given.
const AddArgs = struct {
    name: []const u8,
    env: []const mcp_add.Pair = &.{},
    /// `--secret ENV:STORED`, as mcp.ini's `secret =` takes them.
    secrets: []const []const u8 = &.{},
    /// After `--`: the program and its arguments.
    argv: []const []const u8 = &.{},
    url: []const u8 = "",
    /// For a url: what `connect` takes after the name.
    connect: []const []const u8 = &.{},
};

fn addArgs(a: std.mem.Allocator, rest: []const []const u8) ?AddArgs {
    if (rest.len < 3 or !eql(rest[0], "add")) return null;
    if (!mcp.validName(rest[1]) or rest[1][0] == '-') return null;
    var out: AddArgs = .{ .name = rest[1] };
    var env: std.ArrayList(mcp_add.Pair) = .empty;
    var secrets: std.ArrayList([]const u8) = .empty;
    var i: usize = 2;
    while (i < rest.len) : (i += 1) {
        const w = rest[i];
        if (eql(w, "--")) {
            out.argv = rest[i + 1 ..];
            if (out.argv.len == 0 or out.url.len > 0) return null;
            break;
        }
        if (i + 1 >= rest.len) return null;
        if (eql(w, "--env")) {
            const kv = rest[i + 1];
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return null;
            if (eq == 0) return null;
            env.append(a, .{ .name = kv[0..eq], .value = kv[eq + 1 ..] }) catch return null;
        } else if (eql(w, "--secret")) {
            const s = rest[i + 1];
            const colon = std.mem.indexOfScalar(u8, s, ':') orelse return null;
            if (colon == 0 or !mcp.validSecretName(s[colon + 1 ..])) return null;
            secrets.append(a, s) catch return null;
        } else if (eql(w, "--url") and out.url.len == 0) {
            out.url = rest[i + 1];
        } else if (eql(w, "--sign-in")) {
            // connect's (checked there): a url's
        } else return null;
        i += 1;
    }
    out.env = env.items;
    out.secrets = secrets.items;
    // a program, or a url: one of them
    if ((out.argv.len == 0) == (out.url.len == 0)) return null;
    if (out.url.len > 0) {
        if (env.items.len > 0 or secrets.items.len > 0) return null;
        // the rest is connect's: --url URL [--sign-in KIND]
        out.connect = rest[1..];
        if (connectArgs(out.connect) == null) return null;
    }
    return out;
}

fn mcpArgsOk(rest: []const []const u8) bool {
    if (rest.len == 1 and eql(rest[0], "list")) return true;
    if (rest.len >= 1 and eql(rest[0], "add")) {
        var buf: [4096]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        return addArgs(fba.allocator(), rest) != null;
    }
    if (rest.len >= 2 and eql(rest[0], "import")) return rest.len == 2 or (rest.len == 3 and eql(rest[2], "--replace"));
    // an option is never a server's name
    if (rest.len == 2 and (eql(rest[0], "login") or eql(rest[0], "logout"))) return mcp.validName(rest[1]) and rest[1][0] != '-';
    return false;
}

fn mcpCmd(app: *App, args: []const []const u8) !Exit {
    if (!mcpArgsOk(args)) {
        complain(mcp_usage, .{});
        return .usage;
    }
    const s = app.store();
    const p = try std.fs.path.join(app.arena, &.{ app.home, "mcp.ini" });
    const text: []const u8 = Io.Dir.cwd().readFileAlloc(app.io, p, app.arena, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    // a server at a url: as connect --url sets one up
    if (eql(args[0], "add")) if (addArgs(app.arena, args)) |aa| if (aa.url.len > 0) return connectCmd(app, aa.connect);
    const cfgs = mcp.parseConfig(app.arena, text) catch {
        const why = (core_mod.parseProblem(app.arena, "mcp.ini", text, mcp.parseConfig) catch null) orelse "mcp.ini has an error";
        complain("{s}{s}", .{ why, if (eql(args[0], "list")) "" else " (fix it first: this adds to it)" });
        return .failed;
    };
    if (eql(args[0], "add")) return mcpAdd(app, p, text, cfgs, addArgs(app.arena, args).?);
    if (eql(args[0], "import")) return mcpImport(app, p, text, cfgs, args[1], args.len == 3);
    if (eql(args[0], "list")) {
        if (cfgs.len == 0) {
            try outAll(app.io, "No MCP servers: mcp.ini has none.\n");
            return .ok;
        }
        try outAll(app.io, try mcpListText(app.gpa, app.arena, app.io, cfgs, .{
            .store = s,
            .home = app.home,
            .path_var = app.env.get("PATH") orelse "",
            .home_var = app.env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse "",
            .system_vars = util.pickVars(app.arena, app.env, util.system_var_names) catch &.{},
            .reads_path = try std.fs.path.join(app.arena, &.{ app.home, "state", "mcp-reads" }),
            .envs = envs: {
                const ep = try std.fs.path.join(app.arena, &.{ app.home, "environments.ini" });
                const et = Io.Dir.cwd().readFileAlloc(app.io, ep, app.arena, .limited(1 << 20)) catch break :envs .{};
                break :envs environments.parse(app.arena, et) catch .{};
            },
        }));
        return .ok;
    }
    const name = args[1];
    var nb: [40]u8 = undefined;
    const secret = mcp.signinSecret(&nb, name);
    if (eql(args[0], "logout")) {
        const gone = s.removeLong(app.io, app.gpa, secret) catch {
            complain("could not remove the sign-in of {s} from {s}", .{ name, s.describe() });
            return .failed;
        };
        try outPrint(app.io, "{s}\n", .{if (gone) try std.fmt.allocPrint(app.arena, "Signed out of {s}.", .{name}) else try std.fmt.allocPrint(app.arena, "{s} was not signed in.", .{name})});
        return .ok;
    }
    const sc = for (cfgs) |c| {
        if (eql(c.name, name)) break c;
    } else {
        complain("mcp.ini has no server {s}", .{name});
        return .failed;
    };
    if (!sc.login) {
        complain("{s} does not sign in: set login = oauth in [{s}] in mcp.ini", .{ name, name });
        return .failed;
    }
    return if (try signIn(app, sc)) .ok else .failed;
}

/// `harness mcp add NAME ... -- CMD ARGS`: a program's section, its
/// variables plain or named stored secrets; a value that looks like a
/// secret is refused, never written.
fn mcpAdd(app: *App, p: []const u8, current: []const u8, cfgs: []const mcp.ServerConfig, aa: AddArgs) !Exit {
    const a = app.arena;
    if (mcp_add.keptName(aa.name)) {
        complain("{s} is the name of the mail server /setup mail sets up: give this one another name", .{aa.name});
        return .failed;
    }
    for (cfgs) |c| if (eql(c.name, aa.name)) {
        complain("{s} is in mcp.ini already: harness disconnect {s} takes it out first", .{ aa.name, aa.name });
        return .failed;
    };
    const stored = doctor.storedSecrets(a, doctorEnv(app)) catch &.{};
    for (aa.env) |e| if (mcp_add.valueIsSecret(e.value, stored)) {
        const sname = hermes_import.secretName(a, try std.fmt.allocPrint(a, "{s}-{s}", .{ aa.name, e.name }));
        complain("--env {s}: its value looks like a secret, and mcp.ini is no place for one. Store it (it is asked for, not shown) and name it instead:\n  harness secret add {s}\n  harness mcp add {s} --secret {s}:{s} -- ...", .{ e.name, sname, aa.name, e.name, sname });
        return .failed;
    };
    for (aa.argv) |arg| if (mcp_add.valueIsSecret(arg, stored)) {
        complain("an argument looks like a secret; harness gives a program secrets only as variables: harness secret add NAME, then --secret VARIABLE:NAME", .{});
        return .failed;
    };
    const cmd = (try hermes_import.quoteArgs(a, aa.argv[0], aa.argv[1..])) orelse {
        complain("the command can't be written in mcp.ini (a \", ; or # in an argument, or a new line)", .{});
        return .failed;
    };
    var sec: std.ArrayList(u8) = .empty;
    try sec.print(a, "; added with harness mcp add {s}\n[{s}]\ncommand = {s}\n", .{ aa.name, aa.name, cmd });
    if (aa.secrets.len > 0) try sec.print(a, "secret = {s}\n", .{try std.mem.join(a, ", ", aa.secrets)});
    for (aa.env) |e| try sec.print(a, "env = {s}={s}\n", .{ e.name, e.value });
    const cfg = blk: {
        const got = mcp.parseConfig(a, sec.items) catch |e| {
            complain("{s}: {s}", .{ aa.name, mcp.configReason(e) orelse "that doesn't read as mcp.ini (a variable's name is letters, digits and _)" });
            return .failed;
        };
        break :blk got[0];
    };
    // it is read back as written: the arguments as given
    const back = try mcp.splitCommand(a, cfg.command);
    const same = back.len == aa.argv.len and for (back, aa.argv) |x, y| {
        if (!eql(x, y)) break false;
    } else true;
    if (!same) {
        complain("the command can't be written in mcp.ini as given (an empty argument, or quotes)", .{});
        return .failed;
    }
    const next = try connectors.appended(a, current, sec.items);
    util.writeReplace(app.io, p, next) catch |e| {
        complain("could not write {s}: {s}", .{ p, @errorName(e) });
        return .failed;
    };
    try outPrint(app.io, "{s} is in mcp.ini ([{s}], {s}).\n", .{ aa.name, aa.name, cmd });
    try outAll(app.io, try mcp.envWarnings(a, cfg));
    for (cfg.secrets) |es| if ((app.store().get(app.io, a, es.secret) catch null) == null)
        try outPrint(app.io, "Store {s} before it starts (it is asked for, not shown): harness secret add {s}\n", .{ es.secret, es.secret });
    try outAll(app.io, "Each of its tools asks before it runs (reads = in its section names those that only read). harness mcp list starts it and shows its tools; a running harness takes it at /reload.\n");
    return .ok;
}

/// `harness mcp import FILE.json`: each server of the file into mcp.ini
/// (a name it has already is left as it is, or replaced with
/// `--replace`); the secrets it needs are named, never written.
fn mcpImport(app: *App, p: []const u8, current: []const u8, cfgs: []const mcp.ServerConfig, file: []const u8, replace: bool) !Exit {
    const a = app.arena;
    const json = Io.Dir.cwd().readFileAlloc(app.io, file, a, .limited(4 << 20)) catch |e| {
        complain("can't read {s}: {s}", .{ file, @errorName(e) });
        return .failed;
    };
    const servers = mcp_add.readJson(a, json) catch |e| {
        complain("{s}: {s}", .{ file, switch (e) {
            error.NotJson => "not JSON",
            error.NoServers => "no mcpServers (or servers) object in it",
            else => @errorName(e),
        } });
        return .failed;
    };
    const stored = doctor.storedSecrets(a, doctorEnv(app)) catch &.{};
    const base = std.fs.path.basename(file);
    var next: []const u8 = current;
    var added: usize = 0;
    var needs: std.ArrayList(mcp_add.Need) = .empty;
    var taken: std.ArrayList([]const u8) = .empty;
    for (servers) |s| {
        const name = (try mcp_add.localName(a, s.name)) orelse {
            try outPrint(app.io, "{s}: skipped: no name mcp.ini takes can be made of it\n", .{s.name});
            continue;
        };
        const shown = if (eql(name, s.name)) name else try std.fmt.allocPrint(a, "{s} (as {s})", .{ s.name, name });
        if (mcp_add.keptName(name)) {
            try outPrint(app.io, "{s}: skipped: {s} is the name of the mail server /setup mail sets up (harness mcp add NAME with another name adds it)\n", .{ shown, name });
            continue;
        }
        const twice = for (taken.items) |x| {
            if (eql(x, name)) break true;
        } else false;
        if (twice) {
            try outPrint(app.io, "{s}: skipped: another server of the file has that name\n", .{shown});
            continue;
        }
        const there = for (cfgs) |c| {
            if (eql(c.name, name)) break true;
        } else false;
        if (there and !replace) {
            try outPrint(app.io, "{s}: skipped: mcp.ini has {s} already (--replace puts this one in its place)\n", .{ shown, name });
            continue;
        }
        const pl = try mcp_add.plan(a, s, name, try std.fmt.allocPrint(a, "imported from {s} with harness mcp import", .{base}), base, stored);
        if (pl.skipped) |why| {
            try outPrint(app.io, "{s}: skipped: {s}\n", .{ shown, why });
            continue;
        }
        const without = if (there) connectors.without(a, next, name) catch next else next;
        const candidate = try connectors.appended(a, without, pl.section);
        _ = mcp.parseConfig(a, candidate) catch {
            try outPrint(app.io, "{s}: skipped: mcp.ini would not read with it\n", .{shown});
            continue;
        };
        next = candidate;
        try taken.append(a, name);
        added += 1;
        try outPrint(app.io, "{s}: {s} mcp.ini ({s})\n", .{ shown, if (there) "replaced in" else "into", if (s.url.len > 0) s.url else s.command });
        for (pl.notes) |n| try outPrint(app.io, "  note: {s}\n", .{n});
        for (pl.needs) |nd| {
            const dup = for (needs.items) |x| {
                if (eql(x.name, nd.name)) break true;
            } else false;
            if (!dup) try needs.append(a, nd);
        }
    }
    if (added == 0) {
        try outAll(app.io, "Nothing was written to mcp.ini.\n");
        return if (servers.len == 0) .failed else .ok;
    }
    util.writeReplace(app.io, p, next) catch |e| {
        complain("could not write {s}: {s}", .{ p, @errorName(e) });
        return .failed;
    };
    var missing: usize = 0;
    for (needs.items) |nd| if ((app.store().get(app.io, a, nd.name) catch null) == null) {
        if (missing == 0) try outAll(app.io, "Store these secrets (each is asked for, not shown; mcp.ini only names them):\n");
        missing += 1;
        try outPrint(app.io, "  harness secret add {s}    ({s})\n", .{ nd.name, nd.why });
    };
    try outPrint(app.io, "{d} server{s} written. Each of their tools asks before it runs (reads = in a section names those that only read). harness mcp list starts them and shows their tools; a running harness takes them at /reload.\n", .{ added, if (added == 1) "" else "s" });
    return .ok;
}

/// Signs in to the server of `sc` (login = oauth) as MCP's authorization
/// spec says, printing the link, and keeps the tokens as `mcp-NAME`;
/// false when that failed (said).
fn signIn(app: *App, sc: mcp.ServerConfig) !bool {
    const s = app.store();
    const name = sc.name;
    var nb: [40]u8 = undefined;
    const secret = mcp.signinSecret(&nb, name);
    var show: LinkShow = .{ .app = app, .name = name };
    var said: []const u8 = "";
    // the client's secret, stored: to the token endpoint only
    const client_secret: []const u8 = if (sc.client_secret.len == 0) "" else (s.get(app.io, app.arena, sc.client_secret) catch null) orelse {
        complain("{s} signs in with its client's secret, stored as {s}, and it is not stored: harness secret add {s}", .{ name, sc.client_secret, sc.client_secret });
        return false;
    };
    const tokens = oauth.login(app.gpa, app.io, app.arena, .{
        .name = name,
        .url = sc.url,
        .headers = sc.headers,
        .client_id = sc.client_id,
        .client_secret = client_secret,
        .params = sc.sign_in_params,
        .redirect_port = sc.redirect_port,
        .scope = sc.scope,
        .link = .{ .ctx = &show, .f = LinkShow.f },
    }, &said) catch |e| {
        complain("{s}", .{if (said.len > 0) said else @errorName(e)});
        return false;
    };
    oauth.save(app.io, app.gpa, s, secret, tokens) catch |e| {
        complain("could not keep the sign-in in {s}: {s}", .{ s.describe(), @errorName(e) });
        return false;
    };
    try outPrint(app.io, "Signed in to {s}. Its tokens are kept as the secret {s} ({s}).\nA harness that is running takes them at its next request to {s}; /reload starts {s} if it did not start.\n", .{ name, secret, s.describe(), name, name });
    return true;
}

const connect_usage = "usage: harness connect | connect NAME [--client-id ID] | connect NAME --url URL [--sign-in oauth|token|none]";

const ConnectArgs = struct {
    /// "": the directory's list.
    name: []const u8 = "",
    /// A service the directory lacks: its address.
    url: []const u8 = "",
    sign_in: connectors.SignIn = .oauth,
    /// `--client-id`: the owner's own client (a directory entry's).
    client_id: []const u8 = "",
};

fn connectArgs(rest: []const []const u8) ?ConnectArgs {
    if (rest.len == 0) return .{};
    // an option is never a name
    if (!mcp.validName(rest[0]) or rest[0][0] == '-') return null;
    var out: ConnectArgs = .{ .name = rest[0] };
    var sign_in_given = false;
    var i: usize = 1;
    while (i < rest.len) : (i += 2) {
        if (i + 1 >= rest.len) return null;
        if (eql(rest[i], "--url") and out.url.len == 0) {
            out.url = rest[i + 1];
        } else if (eql(rest[i], "--sign-in") and !sign_in_given) {
            out.sign_in = connectors.SignIn.parse(rest[i + 1]) orelse return null;
            sign_in_given = true;
        } else if (eql(rest[i], "--client-id") and out.client_id.len == 0) {
            // one word of a client id's characters: it goes into mcp.ini
            const id = rest[i + 1];
            if (id.len == 0 or id.len > 256) return null;
            for (id) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == '_')) return null;
            out.client_id = id;
        } else return null;
    }
    // an address goes into mcp.ini as a line of its own
    for (out.url) |ch| if (ch <= ' ' or ch == 0x7f) return null;
    // --sign-in is for a service named by its address, --client-id for one of the directory's
    if (sign_in_given and out.url.len == 0) return null;
    if (out.client_id.len > 0 and out.url.len > 0) return null;
    return out;
}

/// `harness connect`: the directory, or one service set up in mcp.ini and
/// signed in to.
fn connectCmd(app: *App, rest: []const []const u8) !Exit {
    const ca = connectArgs(rest).?;
    const a = app.arena;
    const s = app.store();
    const p = try std.fs.path.join(a, &.{ app.home, "mcp.ini" });
    const current: []const u8 = Io.Dir.cwd().readFileAlloc(app.io, p, a, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    const cfgs = mcp.parseConfig(a, current) catch {
        const why = (core_mod.parseProblem(a, "mcp.ini", current, mcp.parseConfig) catch null) orelse "mcp.ini has an error";
        complain("{s} (fix it first: connect adds to it)", .{why});
        return .failed;
    };
    const dir = try connectors.forHome(a, app.io, app.home);
    if (dir.note.len > 0) complain("note: {s}", .{dir.note});
    const entries = dir.entries;
    if (ca.name.len == 0) {
        try outAll(app.io, try connectListText(a, app.io, s, entries, cfgs));
        return .ok;
    }
    if (ca.url.len > 0 and mcp_add.keptName(ca.name)) {
        complain("{s} is the name of the mail server /setup mail sets up: give this one another name", .{ca.name});
        return .failed;
    }
    for (cfgs) |c| if (eql(c.name, ca.name)) {
        complain("{s} is in mcp.ini already: harness mcp login {s} signs in again, harness disconnect {s} takes it out", .{ ca.name, ca.name, ca.name });
        return .failed;
    };
    const entry: connectors.Entry = if (ca.url.len > 0) .{ .name = ca.name, .title = ca.name, .url = ca.url, .sign_in = ca.sign_in } else connectors.find(entries, ca.name) orelse {
        complain("{s} is not in harness's directory (harness connect lists it); a service it lacks: harness connect {s} --url URL", .{ ca.name, ca.name });
        return .failed;
    };
    // a service with no registration signs in with the owner's own client:
    // its id given, or the one another section with the same secret has
    var client_id = ca.client_id;
    if (entry.client_help.len == 0 and client_id.len > 0) {
        complain("{s} registers harness by itself: --client-id is for a service that signs in with a client of yours", .{ca.name});
        return .failed;
    }
    if (entry.client_help.len > 0) {
        if (client_id.len == 0) client_id = connectors.clientId(cfgs, entry);
        // a client with no secret (PKCE only) has nothing stored
        const stored = entry.client_secret.len == 0 or (s.get(app.io, a, entry.client_secret) catch null) != null;
        if (client_id.len == 0 or !stored) {
            try outPrint(app.io, "{s} signs in with a client of your own: {s}.\nThen{s}:\n", .{ entry.title, entry.client_help, if (stored) " connect with its ID" else " store its secret (it is asked for, not shown) and connect with its ID" });
            if (!stored) try outPrint(app.io, "  harness secret add {s}\n", .{entry.client_secret});
            try outPrint(app.io, "  harness connect {s} --client-id {s}\n", .{ ca.name, if (client_id.len > 0) client_id else "ID" });
            try outAll(app.io, "Nothing was written to mcp.ini.\n");
            return .failed;
        }
    }
    const from = if (ca.url.len > 0)
        try std.fmt.allocPrint(a, "added with harness connect {s} --url", .{ca.name})
    else
        try std.fmt.allocPrint(a, "from harness's directory: harness connect {s}", .{ca.name});
    const sec = try connectors.section(a, entry, client_id, from);
    // the section is read as harness reads mcp.ini before it is written
    const cfg = blk: {
        const got = mcp.parseConfig(a, sec) catch |e| {
            complain("{s}: {s}", .{ ca.name, mcp.configReason(e) orelse "not a server harness can reach" });
            return .failed;
        };
        break :blk got[0];
    };
    const next = try connectors.appended(a, current, sec);
    _ = mcp.parseConfig(a, next) catch {
        complain("mcp.ini would not read with {s} in it; it is as it was", .{ca.name});
        return .failed;
    };
    util.writeReplace(app.io, p, next) catch |e| {
        complain("could not write {s}: {s}", .{ p, @errorName(e) });
        return .failed;
    };
    try outPrint(app.io, "{s} is in mcp.ini ([{s}], {s}).\n", .{ entry.title, ca.name, if (entry.command.len > 0) entry.command else entry.url });
    const ok = switch (entry.sign_in) {
        .oauth => blk: {
            const signed = try signIn(app, cfg);
            if (!signed) try outPrint(app.io, "Not signed in: [{s}] stays in mcp.ini. Sign in later with: harness mcp login {s}\n", .{ ca.name, ca.name });
            break :blk signed;
        },
        .token => blk: {
            const help = if (entry.token_help.len > 0) entry.token_help else "a token from the service";
            try outPrint(app.io, "It takes a token: make {s}, then store it (it is asked for, not shown):\n  harness secret add {s}\n", .{ help, ca.name });
            break :blk true;
        },
        .none => true,
    };
    if (entry.reads.len > 0)
        try outAll(app.io, "Its tools that only read (as the service marks them) run without a question when you are there; the others ask. harness mcp list shows which.\n")
    else
        try outAll(app.io, "Each of its tools asks before it runs (reads = in its section names those that only read).\n");
    try outAll(app.io, "A running harness takes it at /reload.\n");
    return if (ok) .ok else .failed;
}

/// The directory, a line each, with what is set up already.
fn connectListText(a: std.mem.Allocator, io: Io, s: store_mod.Store, entries: []const connectors.Entry, cfgs: []const mcp.ServerConfig) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var width: usize = 0;
    for (entries) |e| width = @max(width, e.name.len);
    for (entries) |e| {
        try out.print(a, "{s}", .{e.name});
        for (e.name.len..width + 2) |_| try out.append(a, ' ');
        try out.print(a, "{s}: {s}", .{ e.title, e.about });
        const cfg = for (cfgs) |c| {
            if (eql(c.name, e.name)) break c;
        } else null;
        if (cfg) |c| {
            const state: []const u8 = switch (mcp.kindOf(c)) {
                .signin => blk: {
                    var nb: [40]u8 = undefined;
                    const there = (oauth.load(io, a, s, mcp.signinSecret(&nb, c.name)) catch null) != null;
                    break :blk if (there) "connected, signed in" else "in mcp.ini, not signed in: harness mcp login NAME";
                },
                .token => if ((s.get(io, a, c.token) catch null) != null) "connected, token stored" else "in mcp.ini, token not stored: harness secret add NAME",
                else => "connected",
            };
            const said = try std.mem.replaceOwned(u8, a, state, "NAME", if (mcp.kindOf(c) == .token) c.token else c.name);
            try out.print(a, " [{s}]", .{said});
        }
        try out.append(a, '\n');
    }
    try out.appendSlice(a, "\nharness connect NAME sets one up and signs in; harness connect NAME --url URL, a service not listed.\n");
    return out.items;
}

/// `harness disconnect NAME`: the section out of mcp.ini, the sign-in out
/// of the key store. A token the owner stored stays (it is theirs).
fn disconnectCmd(app: *App, name: []const u8) !Exit {
    const a = app.arena;
    const s = app.store();
    const p = try std.fs.path.join(a, &.{ app.home, "mcp.ini" });
    const current: []const u8 = Io.Dir.cwd().readFileAlloc(app.io, p, a, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    const cfgs = mcp.parseConfig(a, current) catch &.{};
    const cfg: ?mcp.ServerConfig = for (cfgs) |c| {
        if (eql(c.name, name)) break c;
    } else null;
    const next = connectors.without(a, current, name) catch |e| switch (e) {
        error.NotFound => {
            complain("mcp.ini has no server {s}", .{name});
            return .failed;
        },
        else => return e,
    };
    util.writeReplace(app.io, p, next) catch |e| {
        complain("could not write {s}: {s}", .{ p, @errorName(e) });
        return .failed;
    };
    // what its reads were seen as goes with it: connected again, it is new
    {
        const rp = try std.fs.path.join(a, &.{ app.home, "state", "mcp-reads" });
        const seen: mcp.ReadsSeen = .{ .text = Io.Dir.cwd().readFileAlloc(app.io, rp, a, .limited(4 << 20)) catch "" };
        if (seen.knows(name)) util.writeReplace(app.io, rp, try seen.with(a, name, null)) catch {};
    }
    var nb: [40]u8 = undefined;
    const secret = mcp.signinSecret(&nb, name);
    const gone = s.removeLong(app.io, app.gpa, secret) catch false;
    try outPrint(app.io, "{s} is out of mcp.ini{s}.\n", .{ name, if (gone) " and its sign-in is forgotten" else "" });
    if (cfg) |c| if (c.token.len > 0 and (s.get(app.io, a, c.token) catch null) != null)
        try outPrint(app.io, "The token stored as {s} stays (harness secret rm {s} removes it).\n", .{ c.token, c.token });
    if (cfg) |c| if (c.client_secret.len > 0 and (s.get(app.io, a, c.client_secret) catch null) != null)
        try outPrint(app.io, "Your client's secret, stored as {s}, stays for the others that use it (harness secret rm {s} removes it).\n", .{ c.client_secret, c.client_secret });
    if (gone) try outAll(app.io, "The service may still list harness among the apps you allowed: take it off there too.\n");
    try outAll(app.io, "A running harness lets it go at /reload.\n");
    return .ok;
}

/// Prints the sign-in's link, and opens it in the browser where this is a
/// desktop session (`openerArgv`).
const LinkShow = struct {
    app: *App,
    name: []const u8,

    fn f(ctx: ?*anyopaque, link: []const u8, port: u16) void {
        const ls: *LinkShow = @ptrCast(@alignCast(ctx.?));
        outPrint(ls.app.io, "To sign in to {s}, open this link in a browser on this machine within 15 minutes:\n\n{s}\n\nNo browser here? Forward the port first (ssh -L {d}:127.0.0.1:{d} to this machine), then open the link where you are.\n", .{ ls.name, link, port, port }) catch {};
        const env = ls.app.env;
        const argv = openerArgv(ls.app.arena, builtin.os.tag, .{
            .display = env.get("DISPLAY") != null or env.get("WAYLAND_DISPLAY") != null,
            .ssh = env.get("SSH_CONNECTION") != null or env.get("SSH_TTY") != null,
            .off = env.get("HARNESS_NO_BROWSER") != null,
        }, link) orelse return;
        var child = std.process.spawn(ls.app.io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return;
        // they hand the link to the browser and end
        const term = child.wait(ls.app.io) catch return;
        if (term == .exited and term.exited == 0) outAll(ls.app.io, "(It was opened in your browser.)\n") catch {};
    }
};

/// What the session here has: a display (Linux), a login over SSH, the
/// owner's `HARNESS_NO_BROWSER`.
const Desktop = struct { display: bool = false, ssh: bool = false, off: bool = false };

/// The command that opens `link` in the default browser, where there is a
/// desktop to show it on: Windows' url.dll (no shell reads the link),
/// macOS's open, xdg-open with a display; null over SSH, without a
/// display, or with HARNESS_NO_BROWSER set (the link is printed anyway).
fn openerArgv(a: std.mem.Allocator, os: std.Target.Os.Tag, d: Desktop, link: []const u8) ?[]const []const u8 {
    if (d.off or d.ssh) return null;
    // only a link of its own: http(s), no spaces or quotes
    if (!(std.mem.startsWith(u8, link, "https://") or std.mem.startsWith(u8, link, "http://"))) return null;
    if (std.mem.indexOfAny(u8, link, " \t\r\n\"") != null) return null;
    const argv: []const []const u8 = switch (os) {
        .windows => &.{ "rundll32.exe", "url.dll,FileProtocolHandler", link },
        .macos => &.{ "open", link },
        else => if (d.display) &.{ "xdg-open", link } else return null,
    };
    return a.dupe([]const u8, argv) catch null;
}

/// What `mcp list` starts the servers with.
const McpListEnv = struct {
    store: store_mod.Store,
    /// The data folder: a program starts in state/mcp/NAME.
    home: []const u8,
    path_var: []const u8,
    home_var: []const u8,
    system_vars: []const util.Var,
    /// The most any start may take (tests); 0: each its own `start_seconds`.
    start_ms: u32 = 0,
    /// `state/mcp-reads`: the list shows the owner each server's reads, so
    /// it is what writes them down ("": nothing is written).
    reads_path: []const u8 = "",
    /// environments.ini: a program with `environment =` starts in that
    /// sandbox.
    envs: environments.Environments = .{},
};

/// One server of `mcp list`, started on a thread of its own.
const McpProbe = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cfg: mcp.ServerConfig,
    env: *const McpListEnv,
    deadline_ns: i128 = 0,
    label: []const u8 = "",
    /// What to do instead, when it was not started.
    skipped: ?[]const u8 = null,
    values: []const []const u8 = &.{},
    auth: mcp.Auth = .none,
    dir: []const u8 = "",
    box: ?mcp.Box = null,
    srv: ?*mcp.Server = null,
    err: anyerror = error.NotStarted,
    diag: mcp.Diag = .{},

    fn run(p: *McpProbe) void {
        p.srv = mcp.Server.start(p.gpa, p.io, p.cfg, .{
            .cwd = p.dir,
            .path_var = p.env.path_var,
            .home = p.env.home_var,
            .system_vars = p.env.system_vars,
            .secret_values = p.values,
            .deadline_ns = p.deadline_ns,
            .diag = &p.diag,
            .auth = p.auth,
            .box = p.box,
        }) catch |e| {
            p.err = e;
            return;
        };
    }
};

/// `harness mcp list`: each server, its kind, its sign-in, and its tools
/// when it can be reached (programs are started for it, then stopped);
/// masked.
fn mcpListText(gpa: std.mem.Allocator, a: std.mem.Allocator, io: Io, cfgs: []const mcp.ServerConfig, env: McpListEnv) ![]const u8 {
    const st = env.store;
    var shown: std.ArrayList(scrub.Secret) = .empty;
    const probes = try a.alloc(McpProbe, cfgs.len);
    const threads = try a.alloc(?std.Thread, cfgs.len);
    const began = Io.Clock.awake.now(io).nanoseconds;
    for (cfgs, probes, threads) |sc, *p, *th| {
        const limit_ms: u32 = if (env.start_ms > 0) @min(env.start_ms, sc.start_seconds * 1000) else sc.start_seconds * 1000;
        p.* = .{ .gpa = gpa, .io = io, .cfg = sc, .env = &env, .deadline_ns = began + @as(i96, limit_ms) * std.time.ns_per_ms };
        th.* = null;
        switch (mcp.kindOf(sc)) {
            .program => {
                p.label = "program";
                const values = try a.alloc([]const u8, sc.secrets.len);
                for (sc.secrets, values) |es, *v| v.* = (st.get(io, a, es.secret) catch null) orelse {
                    p.skipped = try std.fmt.allocPrint(a, "secret {s} is not stored: harness secret add {s}", .{ es.secret, es.secret });
                    break;
                };
                // one missing: the values after it were never read
                if (p.skipped != null) continue;
                for (sc.secrets, values) |es, v| try shown.append(a, .{ .name = es.secret, .value = v });
                p.values = values;
                p.dir = mcpServerDir(io, a, env.home, sc.name) catch |e| {
                    p.skipped = try std.fmt.allocPrint(a, "its folder can't be made ({s})", .{@errorName(e)});
                    continue;
                };
                switch (try mcp.placement(a, io, env.envs, sc)) {
                    .host => {},
                    .refused => |why| {
                        p.skipped = why;
                        continue;
                    },
                    .box => |e| {
                        p.label = try std.fmt.allocPrint(a, "program, in sandbox {s}", .{e.name});
                        p.box = .{ .env = e, .data = env.home, .owner_home = env.home_var, .profile = try @import("sandbox.zig").profileName(a, env.home, try std.fmt.allocPrint(a, "mcp-{s}", .{sc.name})) };
                    },
                }
            },
            .token => {
                const v = (st.get(io, a, sc.token) catch null) orelse {
                    p.label = try std.fmt.allocPrint(a, "token {s}, not stored", .{sc.token});
                    p.skipped = try std.fmt.allocPrint(a, "harness secret add {s}", .{sc.token});
                    continue;
                };
                p.label = try std.fmt.allocPrint(a, "token {s}, stored", .{sc.token});
                p.auth = .{ .token = .{ .name = sc.token, .value = v } };
                try shown.append(a, .{ .name = sc.token, .value = v });
            },
            .signin => {
                var nb: [40]u8 = undefined;
                const secret = try a.dupe(u8, mcp.signinSecret(&nb, sc.name));
                const tk = (oauth.load(io, a, st, secret) catch null) orelse {
                    p.label = "sign-in, not signed in";
                    p.skipped = try std.fmt.allocPrint(a, "harness mcp login {s}", .{sc.name});
                    continue;
                };
                p.label = "sign-in, signed in";
                p.auth = .{ .signin = .{ .store = st } };
                try shown.appendSlice(a, try tk.secrets(a, secret));
            },
            .url => p.label = "url",
        }
        if (p.skipped != null) continue;
        th.* = std.Thread.spawn(.{}, McpProbe.run, .{p}) catch blk: {
            p.run();
            break :blk null;
        };
    }
    for (threads) |th| if (th) |x| x.join();
    var out: std.ArrayList(u8) = .empty;
    var started: std.ArrayList(*mcp.Server) = .empty;
    const seen_before: mcp.ReadsSeen = .{ .text = if (env.reads_path.len > 0) Io.Dir.cwd().readFileAlloc(io, env.reads_path, a, .limited(4 << 20)) catch "" else "" };
    var seen_now = seen_before;
    for (probes) |*p| {
        const name = p.cfg.name;
        // a variable named like a secret's: read, and pointed out
        var warns = std.mem.tokenizeScalar(u8, try mcp.envWarnings(a, p.cfg), '\n');
        while (warns.next()) |w| try out.print(a, "note: {s}\n", .{w});
        if (p.skipped) |why| {
            try out.print(a, "{s} ({s}): {s}\n", .{ name, p.label, why });
            continue;
        }
        const srv = p.srv orelse {
            if (p.cfg.url.len > 0)
                try out.print(a, "{s} ({s}): not reached: {s}\n", .{ name, p.label, if (p.diag.len > 0) p.diag.text() else @errorName(p.err) })
            else
                try out.print(a, "{s} ({s}): did not start ({s}) {s}\n", .{ name, p.label, @errorName(p.err), util.cut(p.diag.text(), 200) });
            continue;
        };
        try started.append(a, srv);
        try out.print(a, "{s} ({s}): {d} tools\n", .{ name, p.label, srv.tools().len });
        var read_names: std.ArrayList([]const u8) = .empty;
        for (srv.tools()) |tl| {
            const desc = std.mem.trim(u8, tl.description[0 .. std.mem.indexOfAny(u8, tl.description, "\r\n") orelse tl.description.len], " \t");
            // a read runs unasked where someone watches: shown, so it can be seen
            const read = mcp.isRead(p.cfg, tl) and for (p.cfg.money) |m| {
                if (eql(m, tl.name)) break false;
            } else true;
            // one the server did not mark so when its list was last shown
            const new = read and p.cfg.reads == .hints and seen_before.knows(name) and !seen_before.has(name, tl.name);
            if (read) try read_names.append(a, tl.name);
            try out.print(a, "  {s}/{s}{s}{s}{s}\n", .{ name, tl.name, if (new) " (read, newly marked so by the service: it runs unasked from now on)" else if (read) " (read)" else "", if (desc.len > 0) "  " else "", util.cut(desc, 100) });
        }
        if (p.cfg.reads == .hints) seen_now.text = try seen_now.with(a, name, read_names.items);
    }
    mcp.stopAll(started.items);
    // shown to the owner: these are the reads harness goes by from here
    if (env.reads_path.len > 0 and !std.mem.eql(u8, seen_now.text, seen_before.text)) util.writeReplace(io, env.reads_path, seen_now.text) catch {
        try out.appendSlice(a, "state/mcp-reads could not be written: reads the services marked since the last list keep asking.\n");
    };
    if (shown.items.len == 0) return out.items;
    var sc_mask = try scrub.Scrubber.init(a, shown.items);
    return sc_mask.scrubAlloc(a, out.items);
}

/// state/mcp/NAME (0700): a program's own folder, as `harness run` makes it.
fn mcpServerDir(io: Io, a: std.mem.Allocator, home: []const u8, name: []const u8) ![]const u8 {
    const base = try std.fs.path.join(a, &.{ home, "state", "mcp" });
    const dir = try std.fs.path.join(a, &.{ base, name });
    try Io.Dir.cwd().createDirPath(io, dir);
    if (builtin.os.tag != .windows) for ([_][]const u8{ base, dir }) |d| {
        var h = try Io.Dir.cwd().openDir(io, d, .{ .iterate = true });
        defer h.close(io);
        try h.setPermissions(io, .fromMode(0o700));
    };
    return dir;
}

fn logCmd(app: *App, args: []const []const u8) !Exit {
    const p = try core_mod.Paths.init(app.arena, app.home);
    if (args.len >= 1 and eql(args[0], "verify")) {
        // where harness last left the log, so a cut end is found too
        var sbuf: [512]u8 = undefined;
        const expect = if (Io.Dir.cwd().readFile(app.io, p.status, &sbuf)) |got| log_mod.statusLogHash(got) else |_| null;
        const r = log_mod.check(app.io, app.arena, p.log, expect) catch |e| {
            complain("can't read {s}: {s}", .{ p.log, @errorName(e) });
            return .failed;
        };
        try outPrint(app.io, "{s}\n", .{r.text});
        return if (r.ok) .ok else .failed;
    }
    if (args.len >= 1 and eql(args[0], "tail")) {
        const n = if (args.len > 1) std.fmt.parseInt(usize, args[1], 10) catch 20 else 20;
        const text = Io.Dir.cwd().readFileAlloc(app.io, p.log, app.arena, .limited(256 << 20)) catch |e| {
            complain("can't read {s}: {s}", .{ p.log, @errorName(e) });
            return .failed;
        };
        try outAll(app.io, try session.lastLines(app.arena, text, n));
        return .ok;
    }
    if (args.len >= 1 and eql(args[0], "runs")) {
        const n = if (args.len > 1) std.fmt.parseInt(usize, args[1], 10) catch 20 else 20;
        const text = Io.Dir.cwd().readFileAlloc(app.io, p.log, app.arena, .limited(256 << 20)) catch |e| {
            complain("can't read {s}: {s}", .{ p.log, @errorName(e) });
            return .failed;
        };
        try outAll(app.io, try session.runsText(app.arena, text, n, ownerZone(app, p)));
        return .ok;
    }
    if (args.len >= 2 and eql(args[0], "session")) {
        const rid = std.fmt.parseInt(u64, args[1], 10) catch {
            complain("usage: harness log session RID [--json] (RID: a run's id, as harness log runs lists it)", .{});
            return .usage;
        };
        const text = Io.Dir.cwd().readFileAlloc(app.io, p.log, app.arena, .limited(256 << 20)) catch |e| {
            complain("can't read {s}: {s}", .{ p.log, @errorName(e) });
            return .failed;
        };
        if (args.len == 3) {
            const lines = try session.raw(app.arena, text, rid);
            if (lines.len == 0) {
                complain("no run {d} in {s}", .{ rid, p.log });
                return .failed;
            }
            try outAll(app.io, lines);
            return .ok;
        }
        const shown = (try session.render(app.arena, text, rid, 0, ownerZone(app, p))) orelse {
            complain("no run {d} in {s}", .{ rid, p.log });
            return .failed;
        };
        try outAll(app.io, shown);
        return .ok;
    }
    if (args.len >= 2 and eql(args[0], "search")) {
        // dates in the owner's time, as config.ini says (UTC without it)
        const shown = history_mod.searchText(app.arena, app.io, p.log, args[1..], ownerZone(app, p)) catch |e| {
            complain("can't read {s}: {s}", .{ p.log, @errorName(e) });
            return .failed;
        } orelse {
            complain("usage: harness log search WORDS (a phrase in double quotes, or an argument with spaces)", .{});
            return .usage;
        };
        try outPrint(app.io, "{s}\n", .{shown});
        return .ok;
    }
    complain("usage: harness log verify | log tail [N] | log runs [N] | log session RID [--json] | log search WORDS", .{});
    return .usage;
}

/// The owner's clock as config.ini has it (`[chat] utc_offset`; `auto`: the
/// computer's zone), for a command that shows moments without a core; UTC
/// without it.
fn ownerZone(app: *App, p: core_mod.Paths) zones.Zone {
    const text = Io.Dir.cwd().readFileAlloc(app.io, p.config, app.arena, .limited(1 << 20)) catch return .{};
    const cfg = config.parse(app.arena, text) catch return .{};
    if (cfg.utc_auto) return core_mod.local_reader(app.io, app.arena, util.nowSeconds(app.io)) orelse .{};
    return .{ .fixed = cfg.chat.utc_offset };
}

/// `harness inbox [--json]`: reads state/inbox only, so it works while
/// harness runs.
fn inboxCmd(app: *App, args: []const []const u8) !Exit {
    const p = try core_mod.Paths.init(app.arena, app.home);
    var box: inbox_mod.Box = .init(app.gpa, app.io, p.inbox);
    defer box.deinit();
    box.load("") catch |e| {
        complain("can't read {s}: {s}", .{ p.inbox, @errorName(e) });
        return .failed;
    };
    try outAll(app.io, try inboxText(app.arena, &box, args.len == 1, util.nowSeconds(app.io)));
    return .ok;
}

/// `harness changes`: the record of self-changes (changes.zig), newest
/// first, in the owner's time as config.ini says (UTC without it). It only
/// reads: an undo is the running harness's (`/change undo N`).
fn changesCmd(app: *App) !Exit {
    const p = try core_mod.Paths.init(app.arena, app.home);
    const all = changes_mod.list(app.io, app.arena, p.state, 0) catch |e| {
        complain("can't read {s}{c}changes: {s}", .{ p.state, std.fs.path.sep, @errorName(e) });
        return .failed;
    };
    try outPrint(app.io, "{s}\n", .{std.mem.trimEnd(u8, try changes_mod.listText(app.arena, all, ownerZone(app, p)), "\n")});
    return .ok;
}

const tool_usage = "usage: harness tool list | tool show NAME | tool check NAME | tool rm NAME";

fn toolArgsOk(args: []const []const u8) bool {
    if (args.len == 1) return eql(args[0], "list");
    return args.len == 2 and (eql(args[0], "show") or eql(args[0], "check") or eql(args[0], "rm")) and owntools.validName(args[1]);
}

/// `harness tool list | show NAME | check NAME | rm NAME`: the tools the
/// agent wrote (owntools.zig), read from the data folder at this terminal.
/// What is shown has the stored secrets masked. `check` runs a tool's
/// check in its sandbox, as a save does (a tool a setup file brought in is
/// offered once it passed); `rm` moves the tool's folder to its versions,
/// as `/owntool rm` does.
fn toolCmd(app: *App, args: []const []const u8) !Exit {
    if (!toolArgsOk(args)) {
        complain(tool_usage, .{});
        return .usage;
    }
    const a = app.arena;
    const p = try core_mod.Paths.init(a, app.home);
    const setup: owntools.Setup = .{ .dir = p.tools, .state = p.tools_state, .runs = p.tools_runs };
    if (eql(args[0], "rm")) {
        if (try owntools.remove(app.io, a, setup, args[1])) |why| {
            complain("{s}", .{why});
            return .failed;
        }
        try outPrint(app.io, "Removed {s}: its folder is kept in state{c}tools{c}{s}{c}versions.\n", .{ args[1], std.fs.path.sep, std.fs.path.sep, args[1], std.fs.path.sep });
        return .ok;
    }
    const cfg = try app.settings();
    // the stored secrets, to mask them
    app.prepareStore() catch |e| {
        complain("can't tell where the secrets of {s} are kept: {s} (state/store-id)", .{ app.home, @errorName(e) });
        return .failed;
    };
    const secrets = core_mod.secretList(a, app.secrets(cfg)) catch &.{};
    var sc = try scrub.Scrubber.init(a, secrets);
    if (eql(args[0], "check")) {
        var stop: std.atomic.Value(bool) = .init(false);
        const tenv: @import("tools.zig").Env = .{
            .gpa = app.gpa,
            .io = app.io,
            .workspace = "",
            .stop = &stop,
            .secrets = secrets,
            .tool_output_bytes = cfg.limits.tool_output_bytes,
            .path_var = app.env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin",
            .system_vars = util.pickVars(app.arena, app.env, util.system_var_names) catch &.{},
        };
        const home_var = app.env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse "";
        const got = try owntools.checkInstalled(tenv, a, setup, app.home, home_var, args[1]);
        try outPrint(app.io, "{s}\n", .{std.mem.trimEnd(u8, try sc.scrubAlloc(a, got.said), "\n")});
        return if (got.passed) .ok else .failed;
    }
    const text = if (eql(args[0], "list")) try owntools.listText(app.io, a, setup) else try owntools.showText(app.io, a, setup, args[1]);
    try outPrint(app.io, "{s}\n", .{std.mem.trimEnd(u8, try sc.scrubAlloc(a, text), "\n")});
    return .ok;
}

/// `harness audit`: the gate, as the files in the data folder set it,
/// tried with calls hostile text would ask for (audit.zig). Exit 0: nothing
/// open; 1: a tried call would run without asking; 2: a file doesn't read.
fn auditCmd(app: *App, args: []const []const u8) !Exit {
    const a = app.arena;
    var all = false;
    var as_json = false;
    for (args) |x| {
        if (eql(x, "--all")) all = true else as_json = true;
    }
    const now = util.nowSeconds(app.io);
    const report = switch (try audit.ofHome(app.gpa, a, app.io, try core_mod.Paths.init(a, app.home), now)) {
        .report => |r| r,
        .problem => |why| {
            complain("{s}", .{why});
            return .usage;
        },
    };
    try outAll(app.io, if (as_json) try audit.json(a, report) else try audit.text(a, report, all, now));
    return if (report.openCount() == 0) .ok else .failed;
}

const receipt_usage = "usage: harness receipt N [--out FILE] | receipt verify FILE [--key HEX] | receipt key (N: a tool call's line number in the log; HEX: a public key, 64 hex characters)";

fn receiptArgsOk(rest: []const []const u8) bool {
    if (rest.len == 0) return false;
    if (eql(rest[0], "key")) return rest.len == 1;
    if (eql(rest[0], "verify")) {
        if (rest.len == 2) return rest[1].len > 0;
        return rest.len == 4 and eql(rest[2], "--key") and receipt.parseKey(rest[3]) != null;
    }
    if ((std.fmt.parseInt(u64, rest[0], 10) catch null) == null) return false;
    return rest.len == 1 or (rest.len == 3 and eql(rest[1], "--out") and rest[2].len > 0);
}

/// `harness receipt N [--out FILE]`, `receipt verify FILE [--key HEX]`,
/// `receipt key` (receipt.zig). They read the log and the key file, so they
/// work while harness runs. Exit 1: nothing issued, or a check failed.
fn receiptCmd(app: *App, args: []const []const u8) !Exit {
    const a = app.arena;
    const p = try core_mod.Paths.init(a, app.home);
    if (eql(args[0], "key")) {
        const kp = receipt.keyPair(a, app.io, p.state, true) catch |e| {
            complain("no key in {s}: {s}{s}", .{ p.state, @errorName(e), if (e == error.FileNotFound) " (harness init makes the data folder)" else "" });
            return .failed;
        };
        try outPrint(app.io, "{s}\n", .{&receipt.keyHex(kp.?)});
        return .ok;
    }
    if (eql(args[0], "verify")) {
        const text = Io.Dir.cwd().readFileAlloc(app.io, args[1], a, .limited(4 << 20)) catch |e| {
            complain("can't read {s}: {s}", .{ args[1], @errorName(e) });
            return .failed;
        };
        const checked = try receipt.verify(a, app.io, text, if (args.len == 4) receipt.parseKey(args[3]) else null, .{ .log = p.log, .state = p.state });
        try outAll(app.io, checked.text);
        return if (checked.ok) .ok else .failed;
    }
    const n = std.fmt.parseInt(u64, args[0], 10) catch return .usage;
    switch (try receipt.issue(a, app.io, p.log, p.state, n, util.nowSeconds(app.io))) {
        .problem => |why| {
            complain("{s}", .{why});
            return .failed;
        },
        .receipt => |r| {
            if (args.len == 3) {
                Io.Dir.cwd().writeFile(app.io, .{ .sub_path = args[2], .data = r.text }) catch |e| {
                    complain("can't write {s}: {s}", .{ args[2], @errorName(e) });
                    return .failed;
                };
                try outPrint(app.io, "Receipt of action {d} written to {s}. Check it: harness receipt verify {s}\n", .{ n, args[2], args[2] });
            } else try outAll(app.io, r.text);
            return .ok;
        },
    }
}

const case_usage = "usage: harness case N record [--out FILE] | case verify FILE [--key HEX] (N: a case's number, /cases lists them; HEX: a public key, 64 hex characters)";

fn caseArgsOk(rest: []const []const u8) bool {
    if (rest.len == 0) return false;
    if (eql(rest[0], "verify")) {
        if (rest.len == 2) return rest[1].len > 0;
        return rest.len == 4 and eql(rest[2], "--key") and receipt.parseKey(rest[3]) != null;
    }
    const n = std.fmt.parseInt(u32, rest[0], 10) catch return false;
    if (n == 0 or rest.len < 2 or !eql(rest[1], "record")) return false;
    return rest.len == 2 or (rest.len == 4 and eql(rest[2], "--out") and rest[3].len > 0);
}

/// `harness case N record [--out FILE]`, `case verify FILE [--key HEX]`
/// (cases.zig). They read the case's file, the log and the key, so they
/// work while harness runs. Exit 1: nothing issued, or a check failed.
fn caseCmd(app: *App, args: []const []const u8) !Exit {
    const a = app.arena;
    const p = try core_mod.Paths.init(a, app.home);
    if (eql(args[0], "verify")) {
        const text = Io.Dir.cwd().readFileAlloc(app.io, args[1], a, .limited(32 << 20)) catch |e| {
            complain("can't read {s}: {s}", .{ args[1], @errorName(e) });
            return .failed;
        };
        const checked = try cases_mod.verifyRecord(a, app.io, text, if (args.len == 4) receipt.parseKey(args[3]) else null);
        try outAll(app.io, checked.text);
        return if (checked.ok) .ok else .failed;
    }
    const n = std.fmt.parseInt(u32, args[0], 10) catch return .usage;
    switch (try cases_mod.issueRecord(a, app.io, .{ .state = p.state, .log = p.log, .workspace = p.workspace }, n, util.nowSeconds(app.io))) {
        .problem => |why| {
            complain("{s}", .{why});
            return .failed;
        },
        .record => |text| {
            if (args.len == 4) {
                Io.Dir.cwd().writeFile(app.io, .{ .sub_path = args[3], .data = text }) catch |e| {
                    complain("can't write {s}: {s}", .{ args[3], @errorName(e) });
                    return .failed;
                };
                try outPrint(app.io, "Case {d}'s record written to {s}. Check it: harness case verify {s}\n", .{ n, args[3], args[3] });
            } else try outAll(app.io, text);
            return .ok;
        },
    }
}

/// What `harness inbox` prints: a line per open item (or that nothing
/// waits); with `json`, every item kept in format v1, a line each.
fn inboxText(a: std.mem.Allocator, box: *const inbox_mod.Box, json: bool, now_s: i64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (box.items.items) |it| {
        if (json) {
            try inbox_mod.render(&out, a, it, .terminal);
            try out.append(a, '\n');
        } else if (it.status == .open) try out.print(a, "{s}\n", .{try inbox_mod.listLine(a, it, now_s)});
    }
    if (!json and out.items.len == 0) return "Nothing is waiting for you.\n";
    return out.items;
}

/// What doctor and report read the folder with.
fn doctorEnv(app: *App) doctor.Env {
    return .{
        .gpa = app.gpa,
        .io = app.io,
        .home = app.home,
        .store = app.store(),
        .path_var = app.env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin",
        .home_var = app.env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse "",
        .system_vars = util.pickVars(app.arena, app.env, util.system_var_names) catch &.{},
        .exe_dir = std.process.executableDirPathAlloc(app.io, app.arena) catch "",
        .now_s = util.nowSeconds(app.io),
        .env_keys = .{ .anthropic = app.envKey("anthropic"), .openai = app.envKey("openai"), .venice = app.envKey("venice") },
        .imessage_sqlite = app.env.get("HARNESS_IMESSAGE_SQLITE") orelse imessage.default_sqlite,
    };
}

/// `harness doctor`: a line per piece, what to do for each that doesn't
/// work; 0 when all work. It holds no lock: it works while harness runs.
fn doctorCmd(app: *App) !Exit {
    const lines = try doctor.check(app.arena, doctorEnv(app));
    try outAll(app.io, try doctor.text(app.arena, lines));
    return if (doctor.allOk(lines)) .ok else .failed;
}

/// `harness ocr FILE [--lang LANG]`: the text of an image or a PDF as this
/// computer reads it (ocr.zig), on stdout. No model and nothing sent; no
/// lock, so it works while harness runs, and with no data folder
/// ([documents] of config.ini is read where there is one). Stored secrets
/// are not masked: the owner reads their own file.
fn ocrCmd(app: *App, args: []const []const u8) !Exit {
    var file: []const u8 = "";
    var lang: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (eql(args[i], "--lang") and i + 1 < args.len) {
            i += 1;
            lang = args[i];
        } else if (file.len == 0 and args[i].len > 0 and args[i][0] != '-') {
            file = args[i];
        } else {
            file = "";
            break;
        }
    }
    if (file.len == 0 or (lang != null and !ocr.validLang(lang.?))) {
        complain("usage: harness ocr FILE [--lang LANG]  (LANG: tesseract's names, + between them: eng, pol+eng; with Windows's own recognition a language as Windows names it: pl, en-GB)", .{});
        return .usage;
    }
    const p = try core_mod.Paths.init(app.arena, app.home);
    var dc: config.Config.Documents = .{};
    if (Io.Dir.cwd().readFileAlloc(app.io, p.config, app.arena, .limited(1 << 20))) |text| {
        if (config.parse(app.arena, text)) |cfg| {
            dc = cfg.documents;
        } else |_| {}
    } else |_| {}
    const path_var = app.env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    const exe_dir = std.process.executableDirPathAlloc(app.io, app.arena) catch "";
    const data = Io.Dir.cwd().readFileAlloc(app.io, file, app.arena, .limited(documents.read_max)) catch |e| {
        if (e == error.StreamTooLong) complain("{s} is larger than 20 MiB", .{file}) else complain("{s} could not be read ({s})", .{ file, @errorName(e) });
        return .failed;
    };
    // a scanned page's picture is written for the program that reads it:
    // in the data folder where there is one, else the system's own place
    const tmp_root = if (Io.Dir.cwd().statFile(app.io, p.state, .{})) |_| p.state else |_| app.env.get("TMPDIR") orelse app.env.get("TEMP") orelse "/tmp";
    const env: documents.ReadEnv = .{
        .io = app.io,
        .settings = .{ .pdftotext = dc.pdftotext, .path_var = path_var, .ocr = ocr.find(app.io, app.arena, dc.ocr, exe_dir, path_var), .ocr_lang = lang orelse dc.ocr_lang, .pdftoppm = dc.pdftoppm },
        .text_max = 4 << 20,
        .path = file,
        .tmp_root = tmp_root,
        .system_vars = util.pickVars(app.arena, app.env, util.system_var_names) catch &.{},
    };
    var why: []const u8 = "";
    const text = try documents.plainText(app.arena, env, data, &why);
    if (why.len > 0) complain("{s}: {s}", .{ file, why });
    if (text.len == 0) return .failed;
    try outAll(app.io, if (std.mem.endsWith(u8, text, "\n")) text else try std.fmt.allocPrint(app.arena, "{s}\n", .{text}));
    return .ok;
}

/// `harness report`: one masked file for a bug report, in the folder it is
/// run from (else the data folder), its path said.
fn reportCmd(app: *App) !Exit {
    const env = doctorEnv(app);
    const lines = try doctor.check(app.arena, env);
    const text = try doctor.report(app.arena, env, build_options.version, try doctor.text(app.arena, lines));
    var tb: [20]u8 = undefined;
    const stamp = util.isoTime(&tb, env.now_s);
    const name = try std.fmt.allocPrint(app.arena, "harness-report-{s}{s}{s}-{s}{s}{s}.txt", .{ stamp[0..4], stamp[5..7], stamp[8..10], stamp[11..13], stamp[14..16], stamp[17..19] });
    const here = Io.Dir.cwd().realPathFileAlloc(app.io, ".", app.arena) catch ".";
    var path = try std.fs.path.join(app.arena, &.{ here, name });
    util.writeReplace(app.io, path, text) catch {
        path = try std.fs.path.join(app.arena, &.{ app.home, name });
        try util.writeReplace(app.io, path, text);
    };
    try outAll(app.io, try doctor.reportNote(app.arena, env, path, (text.len + 1023) / 1024));
    return .ok;
}

/// `[apps] port` when it is 0: a free port the system gives now.
fn initPort(app: *App) !void {
    const p = try core_mod.Paths.init(app.arena, app.home);
    const text = Io.Dir.cwd().readFileAlloc(app.io, p.config, app.arena, .limited(1 << 20)) catch return;
    const cfg = config.parse(app.arena, text) catch return;
    if (cfg.apps.port != 0) return;
    const l = try sock.Listener.openExclusive(0);
    const port = l.port;
    l.close();
    try util.writeReplace(app.io, p.config, try mail_mod.setKey(app.arena, text, "apps", "port", try std.fmt.allocPrint(app.arena, "{d}", .{port})));
}

/// `state/desk.json`: where the desk app finds harness (this binary, its
/// port, its data folder, its version).
fn writeDeskJson(app: *App, c: *Core) !void {
    const s = c.app_server orelse return;
    const exe = std.process.executablePathAlloc(app.io, app.arena) catch "";
    const home = Io.Dir.cwd().realPathFileAlloc(app.io, app.home, app.arena) catch app.home;
    const path = try std.fs.path.join(app.arena, &.{ c.paths.state, "desk.json" });
    try util.writeReplace(app.io, path, try deskwin.deskJson(app.arena, exe, s.port, home, build_options.version, app.env.get("PATH") orelse ""));
}

/// `harness stop`: state/stop-request for the running harness, which ends
/// at its next tick; waits up to 20 s for it.
fn stopCmd(app: *App) !Exit {
    const p = try core_mod.Paths.init(app.arena, app.home);
    if (!core_mod.lockHeld(app.io, p)) {
        complain("harness isn't running.", .{});
        return .failed;
    }
    try Io.Dir.cwd().writeFile(app.io, .{ .sub_path = try std.fs.path.join(app.arena, &.{ p.state, "stop-request" }), .data = "" });
    var waited: u32 = 0;
    while (waited < 20_000) : (waited += 100) {
        if (!core_mod.lockHeld(app.io, p)) {
            try outAll(app.io, "Stopped.\n");
            return .ok;
        }
        app.io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    complain("Asked harness to stop; it is still finishing.", .{});
    return .failed;
}

/// `harness autostart on|off`: `harness --home DIR run` at login; alone,
/// whether it does (`on` or `off` first).
fn autostartCmd(app: *App, word: []const u8) !Exit {
    const on = eql(word, "on");
    const exe = try std.process.executablePathAlloc(app.io, app.arena);
    const home = Io.Dir.cwd().realPathFileAlloc(app.io, app.home, app.arena) catch app.home;
    if (word.len == 0) {
        const is_on = switch (builtin.os.tag) {
            .windows => winRun.exists(app.arena),
            else => blk: {
                const user = app.env.get("HOME") orelse break :blk false;
                const path = if (builtin.os.tag == .macos) try autostart.launchAgentPath(app.arena, user) else try autostart.xdgPath(app.arena, app.env.get("XDG_CONFIG_HOME"), user);
                _ = Io.Dir.cwd().statFile(app.io, path, .{}) catch break :blk false;
                break :blk true;
            },
        };
        try outAll(app.io, autostart.statusLine(is_on));
        return .ok;
    }
    switch (builtin.os.tag) {
        .windows => {
            const value = try autostart.runValue(app.arena, exe, home);
            if (on) try winRun.set(app.arena, value) else if (!(winRun.delete(app.arena) catch false)) {
                try outAll(app.io, "Open at login was already off.\n");
                return .ok;
            }
        },
        else => {
            const user = app.env.get("HOME") orelse {
                complain("no HOME is set: can't tell where your login items are", .{});
                return .failed;
            };
            const path = if (builtin.os.tag == .macos) try autostart.launchAgentPath(app.arena, user) else try autostart.xdgPath(app.arena, app.env.get("XDG_CONFIG_HOME"), user);
            if (on) {
                const text = if (builtin.os.tag == .macos) try autostart.launchAgent(app.arena, exe, home, app.env.get("PATH") orelse "/usr/bin:/bin:/usr/sbin:/sbin") else try autostart.xdgEntry(app.arena, exe, home);
                try Io.Dir.cwd().createDirPath(app.io, std.fs.path.dirname(path) orelse ".");
                try util.writeReplace(app.io, path, text);
            } else {
                Io.Dir.cwd().deleteFile(app.io, path) catch |e| switch (e) {
                    error.FileNotFound => {
                        try outAll(app.io, "Open at login was already off.\n");
                        return .ok;
                    },
                    else => return e,
                };
            }
        },
    }
    try outAll(app.io, if (on) "harness run starts when you log in.\n" else "harness run no longer starts when you log in.\n");
    return .ok;
}

/// The HKCU Run key's `harness` value (Windows).
const winRun = struct {
    const subkey = "Software\\Microsoft\\Windows\\CurrentVersion\\Run";
    const HKEY_CURRENT_USER: usize = 0x80000001;
    const REG_SZ: u32 = 1;
    extern "advapi32" fn RegSetKeyValueW(key: usize, sub: [*:0]const u16, name: [*:0]const u16, kind: u32, data: ?*const anyopaque, len: u32) callconv(.winapi) i32;
    extern "advapi32" fn RegDeleteKeyValueW(key: usize, sub: [*:0]const u16, name: [*:0]const u16) callconv(.winapi) i32;
    extern "advapi32" fn RegGetValueW(key: usize, sub: [*:0]const u16, name: [*:0]const u16, flags: u32, kind: ?*u32, data: ?*anyopaque, len: ?*u32) callconv(.winapi) i32;

    /// Whether the value is there.
    fn exists(a: std.mem.Allocator) bool {
        if (builtin.os.tag != .windows) return false;
        const sub = std.unicode.utf8ToUtf16LeAllocZ(a, subkey) catch return false;
        const name = std.unicode.utf8ToUtf16LeAllocZ(a, "harness") catch return false;
        // RRF_RT_REG_SZ
        return RegGetValueW(HKEY_CURRENT_USER, sub, name, 0x2, null, null, null) == 0;
    }

    fn set(a: std.mem.Allocator, value: []const u8) !void {
        if (builtin.os.tag != .windows) return error.Unsupported;
        const v = try std.unicode.utf8ToUtf16LeAllocZ(a, value);
        const rc = RegSetKeyValueW(HKEY_CURRENT_USER, try std.unicode.utf8ToUtf16LeAllocZ(a, subkey), try std.unicode.utf8ToUtf16LeAllocZ(a, "harness"), REG_SZ, v.ptr, @intCast((v.len + 1) * 2));
        if (rc != 0) return error.RegistryRefused;
    }

    /// False: there was no such value.
    fn delete(a: std.mem.Allocator) !bool {
        if (builtin.os.tag != .windows) return error.Unsupported;
        const rc = RegDeleteKeyValueW(HKEY_CURRENT_USER, try std.unicode.utf8ToUtf16LeAllocZ(a, subkey), try std.unicode.utf8ToUtf16LeAllocZ(a, "harness"));
        if (rc == 2) return false;
        if (rc != 0) return error.RegistryRefused;
        return true;
    }
};

/// `harness open`: the desk app started (or brought to the front) with
/// this data folder; said plainly when it isn't installed.
fn openCmd(app: *App) !Exit {
    const exe_dir = std.process.executableDirPathAlloc(app.io, app.arena) catch ".";
    const user = app.env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME") orelse "";
    const os: autostart.Os = switch (builtin.os.tag) {
        .macos => .macos,
        .windows => .windows,
        else => .linux,
    };
    const home = Io.Dir.cwd().realPathFileAlloc(app.io, app.home, app.arena) catch app.home;
    var found: ?[]const u8 = null;
    for (try autostart.deskAppCandidates(app.arena, os, exe_dir, user)) |cand| {
        if (Io.Dir.cwd().statFile(app.io, cand, .{})) |_| {
            found = cand;
            break;
        } else |_| {}
    }
    // Linux: on PATH too
    if (found == null and os == .linux) if (app.env.get("PATH")) |pv| {
        var it = std.mem.splitScalar(u8, pv, ':');
        while (it.next()) |dir| {
            if (dir.len == 0) continue;
            const cand = try std.fs.path.join(app.arena, &.{ dir, "harness-desk" });
            if (Io.Dir.cwd().statFile(app.io, cand, .{})) |_| {
                found = cand;
                break;
            } else |_| {}
        }
    };
    const app_path = found orelse {
        complain("The desk app isn't installed: put harness-desk beside harness (it comes in the release archive){s}.", .{if (os == .macos) ", or harness-desk.app in Applications" else ""});
        return .failed;
    };
    const argv = try autostart.deskAppOpenArgv(app.arena, os, app_path, home);
    if (os == .macos) {
        // started through `open`; the app itself brings the one already
        // open on this folder to the front
        var child = try std.process.spawn(app.io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .inherit });
        const term = try child.wait(app.io);
        if (term != .exited or term.exited != 0) {
            complain("The desk app didn't open ({s}).", .{app_path});
            return .failed;
        }
        return .ok;
    }
    // its own: one window, brought to the front by the app itself
    _ = try std.process.spawn(app.io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .pgid = if (os == .windows) null else 0 });
    return .ok;
}

fn healthCmd(app: *App) !Exit {
    const p = try core_mod.Paths.init(app.arena, app.home);
    var buf: [256]u8 = undefined;
    const h = core_mod.health(app.io, p, util.nowSeconds(app.io), &buf);
    try outPrint(app.io, "{s}\n", .{h.text});
    return if (h.ok) .ok else .failed;
}

// ---- ending on a signal ----

/// The signal that asked harness to end; 0 until one came. On Windows the
/// console event plus one.
var got_signal: std.atomic.Value(u32) = .init(0);

fn onSignal(sig: std.posix.SIG) callconv(.c) void {
    // all a handler may do: the watcher does the rest. A second signal ends
    // the process the default way (SA.RESETHAND).
    got_signal.store(@intFromEnum(sig), .release);
}

const console = struct {
    const CTRL_C_EVENT = 0;
    const CTRL_BREAK_EVENT = 1;
    const CTRL_CLOSE_EVENT = 2;
    const CTRL_LOGOFF_EVENT = 5;
    const CTRL_SHUTDOWN_EVENT = 6;
    extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) std.os.windows.BOOL, add: std.os.windows.BOOL) callconv(.winapi) std.os.windows.BOOL;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

    /// Runs on a thread of its own, not in a signal context.
    fn handler(event: u32) callconv(.winapi) std.os.windows.BOOL {
        // a second Ctrl-C: end now
        if (got_signal.swap(event + 1, .acq_rel) != 0) std.process.exit(1);
        // after close, logoff and shutdown Windows ends the process when
        // this returns: give the watcher its time (it exits the process)
        if (event == CTRL_CLOSE_EVENT or event == CTRL_LOGOFF_EVENT or event == CTRL_SHUTDOWN_EVENT) Sleep(4500);
        return .TRUE;
    }
};

/// SIGINT and SIGTERM (Windows: the console's Ctrl-C, Ctrl-Break and
/// close) no longer end the process on the spot, leaving approved commands
/// running in their own process groups and the folder held.
fn catchSignals() void {
    if (builtin.os.tag == .windows) {
        _ = console.SetConsoleCtrlHandler(console.handler, .TRUE);
        return;
    }
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART | std.posix.SA.RESETHAND,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

fn signalName(n: u32) []const u8 {
    if (builtin.os.tag == .windows) return switch (n -| 1) {
        console.CTRL_C_EVENT => "Ctrl-C",
        console.CTRL_BREAK_EVENT => "Ctrl-Break",
        console.CTRL_CLOSE_EVENT => "console closed",
        console.CTRL_LOGOFF_EVENT => "logoff",
        console.CTRL_SHUTDOWN_EVENT => "shutdown",
        else => "console event",
    };
    if (n == @intFromEnum(std.posix.SIG.INT)) return "SIGINT";
    if (n == @intFromEnum(std.posix.SIG.TERM)) return "SIGTERM";
    return "signal";
}

/// Beside the command until the core closes: on a signal, runs the stop
/// and the end (Core.endBySignal), then ends the process.
fn watchSignals(c: *Core) void {
    while (true) {
        const n = got_signal.load(.acquire);
        if (n != 0) if (researchTakesSignal()) |what| {
            switch (what) {
                // the report of what was kept is written
                .stop => complain("stopping: the report of what was kept is being written (once more: harness writes it itself, at once)", .{}),
                // the write is cut: harness's own report, then the path
                .hard => complain("stopping the write: harness writes the report from the claims kept (once more ends harness)", .{}),
            }
            catchSignals();
            continue;
        };
        if (n != 0) {
            c.endBySignal(signalName(n));
            std.process.exit(0);
        }
        // `harness stop` (state/stop-request, taken by the tick)
        if (c.stop_requested.load(.acquire)) {
            c.endBySignal("harness stop");
            std.process.exit(0);
        }
        if (c.quitting.load(.acquire)) {
            watching.store(false, .release);
            return;
        }
        // a signal is acted on within this; the core's end is heard at once
        _ = c.waitQuit(200);
    }
}

/// watchSignals runs: a signal ends the process there.
var watching: std.atomic.Value(bool) = .init(false);

/// A signal has come, or comes within half a second (Windows can break a
/// read off a moment before the handler's thread has run).
fn signalComing(io: Io) bool {
    var waited: u32 = 0;
    while (waited <= 500) : (waited += 20) {
        if (got_signal.load(.acquire) != 0) return true;
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    return false;
}

// ---- terminal input ----

fn readLine(app: *App, f: Io.File) ![]u8 {
    var ended = false;
    return readLineEof(app, f, &ended);
}

fn readLineEof(app: *App, f: Io.File, ended: *bool) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var ch: [1]u8 = undefined;
    while (buf.items.len < 64 * 1024) {
        const got = f.readStreaming(app.io, &.{&ch}) catch |e| switch (e) {
            error.EndOfStream => {
                ended.* = true;
                break;
            },
            else => {
                // Windows breaks a console read off when Ctrl-C comes or the
                // console closes (STATUS_ALERTED, error.Unexpected to Zig).
                // The signal's own path ends harness then (watchSignals):
                // wait for it, rather than end in an error trace beside it.
                if (watching.load(.acquire) and signalComing(app.io)) while (true) app.io.sleep(.fromMilliseconds(1000), .awake) catch {};
                return e;
            },
        };
        if (got == 0) {
            ended.* = true;
            break;
        }
        if (ch[0] == '\n') break;
        try buf.append(app.arena, ch[0]);
    }
    var v = buf.items;
    while (v.len > 0 and (v[v.len - 1] == '\r' or v[v.len - 1] == '\n')) v = v[0 .. v.len - 1];
    return v;
}

/// Why a secret is not read at a terminal that can't hide it (Windows).
const would_show = "this terminal would show what you type (Git Bash and other MSYS terminals do): type it in a Windows console (cmd, PowerShell, Windows Terminal), or pipe it in with --stdin; nothing stored";

/// Terminal echo, off while a value is typed.
const Echo = struct {
    /// What to put back; null when nothing was changed.
    saved: Saved,
    file: Io.File,
    const Saved = if (builtin.os.tag == .windows) ?u32 else ?std.posix.termios;
    const k32 = struct {
        extern "kernel32" fn GetConsoleMode(h: std.os.windows.HANDLE, mode: *u32) callconv(.winapi) std.os.windows.BOOL;
        extern "kernel32" fn SetConsoleMode(h: std.os.windows.HANDLE, mode: u32) callconv(.winapi) std.os.windows.BOOL;
        extern "kernel32" fn GetFileType(h: std.os.windows.HANDLE) callconv(.winapi) u32;
        extern "kernel32" fn GetFileInformationByHandleEx(h: std.os.windows.HANDLE, class: c_int, info: *anyopaque, size: u32) callconv(.winapi) std.os.windows.BOOL;
    };

    /// Windows: whether `f` is the terminal of an MSYS or Cygwin program,
    /// as Git Bash's mintty gives one: a pipe named \msys-…-ptyN-… or
    /// \cygwin-…-ptyN-… (what is typed there shows, whatever we do).
    fn msysTerminal(f: Io.File) bool {
        if (builtin.os.tag != .windows) return false;
        if (k32.GetFileType(f.handle) != 3) return false; // FILE_TYPE_PIPE
        // FILE_NAME_INFO: the name's length in bytes, then the name (UTF-16)
        var info: [4 + 2 * 260]u8 align(4) = undefined;
        if (!k32.GetFileInformationByHandleEx(f.handle, 2, &info, info.len).toBool()) return false; // FileNameInfo
        const len = std.mem.readInt(u32, info[0..4], .little);
        if (len > info.len - 4) return false;
        var wide: [260]u16 = undefined;
        const n = len / 2;
        for (0..n) |i| wide[i] = std.mem.readInt(u16, info[4 + 2 * i ..][0..2], .little);
        return msysPtyName(wide[0..n]);
    }

    fn msysPtyName(name: []const u16) bool {
        const L = std.unicode.utf8ToUtf16LeStringLiteral;
        return (std.mem.startsWith(u16, name, L("\\msys-")) or std.mem.startsWith(u16, name, L("\\cygwin-"))) and
            std.mem.indexOf(u16, name, L("-pty")) != null;
    }

    /// Whether what is typed at the terminal `f` can be kept off the
    /// screen. Windows: a console can; the terminals of Git Bash and other
    /// MSYS or Cygwin programs (mintty) can't, since their input reaches us
    /// through a pipe the console API can't switch the echo off for.
    fn canHide(f: Io.File) bool {
        if (builtin.os.tag != .windows) return true;
        var mode: u32 = 0;
        return k32.GetConsoleMode(f.handle, &mode).toBool();
    }

    fn off(f: Io.File) Echo {
        if (builtin.os.tag == .windows) {
            var mode: u32 = 0;
            if (!k32.GetConsoleMode(f.handle, &mode).toBool()) return .{ .saved = null, .file = f };
            if (!k32.SetConsoleMode(f.handle, mode & ~@as(u32, 0x0004)).toBool()) return .{ .saved = null, .file = f }; // ENABLE_ECHO_INPUT
            return .{ .saved = mode, .file = f };
        }
        const old = std.posix.tcgetattr(f.handle) catch return .{ .saved = null, .file = f };
        var tio = old;
        tio.lflag.ECHO = false;
        std.posix.tcsetattr(f.handle, .FLUSH, tio) catch {};
        return .{ .saved = old, .file = f };
    }

    fn restore(e: *Echo) void {
        if (builtin.os.tag == .windows) {
            if (e.saved) |mode| _ = k32.SetConsoleMode(e.file.handle, mode);
            return;
        }
        if (e.saved) |old| std.posix.tcsetattr(e.file.handle, .FLUSH, old) catch {};
    }
};

/// The command line without the global options. `--home DIR` (or
/// `--home=DIR`) counts wherever it is, so `harness init --home X` and
/// `harness login rm NAME --home X` act on X.
const Cli = struct { home: ?[]const u8 = null, args: []const []const u8 };

fn parseCli(a: std.mem.Allocator, raw: []const []const u8) error{ Usage, OutOfMemory }!Cli {
    var out: std.ArrayList([]const u8) = .empty;
    var home: ?[]const u8 = null;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const arg = raw[i];
        const value = if (eql(arg, "--home")) blk: {
            i += 1;
            if (i >= raw.len) return error.Usage;
            break :blk raw[i];
        } else if (std.mem.startsWith(u8, arg, "--home=")) arg["--home=".len..] else {
            try out.append(a, arg);
            continue;
        };
        // a folder, not the next option; and one only
        if (value.len == 0 or value[0] == '-' or home != null) return error.Usage;
        home = value;
    }
    return .{ .home = home, .args = out.items };
}

const secret_usage = "usage: harness secret add NAME [--stdin] | secret rm NAME | secret list";
const login_usage = "usage: harness login add NAME --site HOST [--username U] [--stdin] | login list | login rm NAME";

const SecretArgs = struct {
    op: enum { add, rm, list },
    name: []const u8 = "",
    stdin: bool = false,
};

/// `secret add NAME [--stdin]` (the option before or after the name),
/// `secret rm NAME`, `secret list`; null for anything else.
fn secretArgs(rest: []const []const u8) ?SecretArgs {
    if (rest.len == 0) return null;
    var out: SecretArgs = .{ .op = std.meta.stringToEnum(@FieldType(SecretArgs, "op"), rest[0]) orelse return null };
    var names: usize = 0;
    for (rest[1..]) |arg| {
        if (eql(arg, "--stdin") and out.op == .add and !out.stdin) {
            out.stdin = true;
            continue;
        }
        // an option it does not take; no name starts with "-"
        if (arg.len > 0 and arg[0] == '-') return null;
        names += 1;
        out.name = arg;
    }
    return switch (out.op) {
        .list => if (names == 0) out else null,
        .add, .rm => if (names == 1) out else null,
    };
}

/// The usage line when a command's arguments are wrong, else null: extra
/// or unknown arguments are refused, never ignored.
fn badArgs(args: []const []const u8) ?[]const u8 {
    if (args.len == 0) return null;
    const cmd = args[0];
    const rest = args[1..];
    if (eql(cmd, "init")) return if (initArgs(rest) != null) null else init_usage;
    if (eql(cmd, "autostart")) return if (rest.len == 0 or (rest.len == 1 and (eql(rest[0], "on") or eql(rest[0], "off")))) null else "usage: harness autostart [on|off]";
    inline for (.{ "help", "--help", "-h", "version", "pair", "run", "chat", "acp", "health", "doctor", "report", "stop", "open", "changes" }) |c| {
        if (eql(cmd, c)) return if (rest.len == 0) null else "usage: harness " ++ c ++ " (it takes no arguments)";
    }
    if (eql(cmd, "brief")) return if (rest.len <= 1) null else "usage: harness brief [NAME]";
    if (eql(cmd, "research")) return if (researchArgs(rest) != null) null else research_usage;
    if (eql(cmd, "config")) return if (configArgs(rest) != null) null else config_usage;
    if (eql(cmd, "task")) return if (rest.len == 2 and eql(rest[0], "run")) null else "usage: harness task run NAME";
    if (eql(cmd, "memory")) {
        if (rest.len == 0 or (rest.len == 1 and eql(rest[0], "list"))) return null;
        if (rest.len == 2 and eql(rest[0], "forget")) return null;
        if (rest.len >= 3 and eql(rest[0], "correct")) return null;
        if (rest.len >= 2 and eql(rest[0], "lesson")) return null;
        return "usage: harness memory [list|forget ID|correct ID TEXT|lesson TEXT]";
    }
    if (eql(cmd, "log")) {
        if (rest.len == 1 and eql(rest[0], "verify")) return null;
        if (rest.len >= 1 and (eql(rest[0], "tail") or eql(rest[0], "runs"))) {
            if (rest.len == 1) return null;
            if (rest.len == 2 and (std.fmt.parseInt(usize, rest[1], 10) catch null) != null) return null;
        }
        if (rest.len >= 2 and eql(rest[0], "session") and (std.fmt.parseInt(u64, rest[1], 10) catch null) != null) {
            if (rest.len == 2) return null;
            if (rest.len == 3 and eql(rest[2], "--json")) return null;
        }
        if (rest.len >= 2 and eql(rest[0], "search")) return null;
        return "usage: harness log verify | log tail [N] | log runs [N] | log session RID [--json] | log search WORDS";
    }
    if (eql(cmd, "app")) return if (appArgsOk(rest)) null else app_usage;
    if (eql(cmd, "agent")) {
        var buf: [256]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        return if ((agentCommandText(fba.allocator(), rest) catch null) == null) agent_usage else null;
    }
    if (eql(cmd, "inbox")) return if (rest.len == 0 or (rest.len == 1 and eql(rest[0], "--json"))) null else "usage: harness inbox [--json]";
    if (eql(cmd, "audit")) {
        for (rest, 0..) |x, i| {
            if (!(eql(x, "--all") or eql(x, "--json"))) return "usage: harness audit [--all] [--json]";
            for (rest[0..i]) |y| if (eql(x, y)) return "usage: harness audit [--all] [--json]";
        }
        return null;
    }
    if (eql(cmd, "receipt")) return if (receiptArgsOk(rest)) null else receipt_usage;
    if (eql(cmd, "case")) return if (caseArgsOk(rest)) null else case_usage;
    if (eql(cmd, "trigger")) return if (triggerArgsOk(rest)) null else trigger_usage;
    if (eql(cmd, "goal")) return if (goalArgsOk(rest)) null else goal_usage;
    if (eql(cmd, "workflow")) return if (workflowArgsOk(rest)) null else workflow_usage;
    if (eql(cmd, "mcp")) return if (mcpArgsOk(rest)) null else mcp_usage;
    if (eql(cmd, "connect")) return if (connectArgs(rest) != null) null else connect_usage;
    if (eql(cmd, "disconnect")) return if (rest.len == 1 and mcp.validName(rest[0]) and rest[0][0] != '-') null else "usage: harness disconnect NAME";
    if (eql(cmd, "secret")) return if (secretArgs(rest) == null) secret_usage else null;
    if (eql(cmd, "snapshot")) return if (snapshotArgsOk(rest)) null else snapshot_usage;
    if (eql(cmd, "people")) return if (peopleArgsOk(rest)) null else people_usage;
    if (eql(cmd, "avatar")) return if (rest.len == 2 and eql(rest[0], "check") and avatar.validName(rest[1])) null else avatar.usage;
    if (eql(cmd, "undo")) return if (rest.len == 1 and (std.fmt.parseInt(u64, rest[0], 10) catch null) != null) null else undo_usage;
    if (eql(cmd, "env")) return if (envArgsOk(rest)) null else env_usage;
    if (eql(cmd, "worker")) return if (workerArgsOk(rest)) null else worker_usage;
    if (eql(cmd, "import")) return if (hermes_import.parseArgs(rest) == null) import_usage else null;
    if (eql(cmd, "setup")) return if (setupfile.parseArgs(rest) == null) setup_usage else null;
    if (eql(cmd, "skill")) return if (skill_cmd.parseArgs(rest) == null) skill_usage else null;
    if (eql(cmd, "tool")) return if (toolArgsOk(rest)) null else tool_usage;
    if (eql(cmd, "login")) {
        if (rest.len == 0) return login_usage;
        if (eql(rest[0], "list") and rest.len != 1) return login_usage;
        if (eql(rest[0], "rm") and rest.len != 2) return login_usage;
        // an option is never a login's name (`login add --stdin x` is no login "--stdin")
        if (rest.len >= 2 and rest[1].len > 0 and rest[1][0] == '-') return login_usage;
        // `login add` checks its own options
        return null;
    }
    return null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Windows: a data folder that is a junction or a link to a folder is
/// used as the folder it leads to (no folder path that ends in one can be
/// made there: NotDir). Any other, and one that leads nowhere, as given.
fn throughLink(io: Io, a: std.mem.Allocator, home: []const u8) []const u8 {
    if (builtin.os.tag != .windows) return home;
    const st = Io.Dir.cwd().statFile(io, home, .{ .follow_symlinks = false }) catch return home;
    if (st.kind != .sym_link) return home;
    return Io.Dir.cwd().realPathFileAlloc(io, home, a) catch home;
}

/// Whether two paths name the same folder: their real paths when they
/// exist, else the paths made absolute (case ignored where the file system
/// usually does).
fn samePath(io: Io, a: std.mem.Allocator, x: []const u8, y: []const u8) bool {
    const rx = absolute(io, a, x) orelse return false;
    const ry = absolute(io, a, y) orelse return false;
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) return std.ascii.eqlIgnoreCase(rx, ry);
    return std.mem.eql(u8, rx, ry);
}

fn absolute(io: Io, a: std.mem.Allocator, p: []const u8) ?[]const u8 {
    if (Io.Dir.cwd().realPathFileAlloc(io, p, a)) |r| return r else |_| {}
    if (std.fs.path.isAbsolute(p)) return std.fs.path.resolve(a, &.{p}) catch null;
    const cwd = Io.Dir.cwd().realPathFileAlloc(io, ".", a) catch return null;
    return std.fs.path.resolve(a, &.{ cwd, p }) catch null;
}

const t = std.testing;

test "secret_list_names_omnigates_key_only_where_omnigate_is_used_and_says_what_is_optional" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg = try config.parse(a, "[model]\nprovider = anthropic\nmodel = claude-haiku-5-5\n");
    // another provider in use, nothing stored: no line for omnigate's key
    try std.testing.expectEqualStrings("telegram (bot token): not stored (optional: Telegram, for your phone)\nsearch (search key): not stored (optional: web search)\n", try ownSecretLines(a, cfg, false, .{ false, false, false }));
    // a key stored for it is listed all the same (it is there to remove)
    try std.testing.expectEqualStrings("omnigate (model key): stored\ntelegram (bot token): stored\nsearch (search key): stored\n", try ownSecretLines(a, cfg, false, .{ true, true, true }));
    // omnigate in use: its key is asked for
    try std.testing.expectEqualStrings("omnigate (model key): not stored\ntelegram (bot token): stored\nsearch (search key): not stored (optional: web search)\n", try ownSecretLines(a, try config.parse(a, "[model]\nurl = https://omnigate.example.com\n"), true, .{ false, true, false }));
}

test "a_data_folder_that_is_a_junction_is_the_folder_it_leads_to_windows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "real");
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const real = try std.fs.path.join(a, &.{ base, "real" });
    const link = try std.fs.path.join(a, &.{ base, "link" });
    var child = try std.process.spawn(t.io, .{ .argv = &.{ "cmd.exe", "/c", "mklink", "/J", link, real }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .create_no_window = true });
    const term = try child.wait(t.io);
    if (!(term == .exited and term.exited == 0)) return error.SkipZigTest;
    defer tmp.dir.deleteDir(t.io, "link") catch {};
    // as std has it: no folder path that ends in the junction
    try t.expectError(error.NotDir, Io.Dir.cwd().createDirPath(t.io, link));
    try t.expectEqualStrings(real, throughLink(t.io, a, link));
    try Io.Dir.cwd().createDirPath(t.io, throughLink(t.io, a, link));
    // a plain folder, and one that isn't there, as given
    try t.expectEqualStrings(real, throughLink(t.io, a, real));
    const none = try std.fs.path.join(a, &.{ base, "none" });
    try t.expectEqualStrings(none, throughLink(t.io, a, none));
}

test "global_options_count_anywhere_on_the_line" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c1 = try parseCli(a, &.{ "init", "--home", "/x" });
    try t.expectEqualStrings("/x", c1.home.?);
    try t.expectEqual(1, c1.args.len);
    try t.expectEqualStrings("init", c1.args[0]);
    const c2 = try parseCli(a, &.{ "login", "rm", "victim", "--home", "other" });
    try t.expectEqualStrings("other", c2.home.?);
    try t.expectEqual(3, c2.args.len);
    try t.expectEqualStrings("victim", c2.args[2]);
    const c3 = try parseCli(a, &.{ "--home=/y", "run" });
    try t.expectEqualStrings("/y", c3.home.?);
    try t.expectEqualStrings("run", c3.args[0]);
    const c4 = try parseCli(a, &.{ "--home", "/z", "chat" });
    try t.expectEqualStrings("/z", c4.home.?);
    try t.expectEqual(1, c4.args.len);
    try t.expectEqual(null, (try parseCli(a, &.{"health"})).home);
    // no folder, or two
    try t.expectError(error.Usage, parseCli(a, &.{ "run", "--home" }));
    try t.expectError(error.Usage, parseCli(a, &.{ "run", "--home", "--stdin" }));
    try t.expectError(error.Usage, parseCli(a, &.{ "--home", "a", "run", "--home", "b" }));
    try t.expectError(error.Usage, parseCli(a, &.{ "run", "--home=" }));
}

test "extra_or_unknown_arguments_are_refused" {
    const bad = [_][]const []const u8{
        &.{ "init", "x" },              &.{ "run", "x" },               &.{ "chat", "now" },
        &.{ "pair", "x" },              &.{ "health", "x" },            &.{ "version", "x" },
        &.{ "help", "x" },              &.{ "brief", "a", "b" },        &.{ "task", "run" },
        &.{ "task", "run", "a", "b" },  &.{ "task", "go", "a" },        &.{ "memory", "list", "x" },
        &.{ "memory", "pin" },          &.{ "memory", "drop", "m" },    &.{ "log" },
        &.{ "log", "verify", "x" },     &.{ "log", "tail", "x" },       &.{ "log", "tail", "5", "6" },
        &.{ "secret" },                 &.{ "secret", "list", "x" },    &.{ "secret", "rm" },
        &.{ "secret", "rm", "a", "b" }, &.{ "secret", "add", "a", "b" }, &.{ "secret", "add", "a", "--x" },
        &.{ "secret", "rm", "a", "--stdin" }, &.{ "secret", "add", "--stdin" }, &.{ "login", "list", "x" },
        &.{ "login", "rm", "a", "b" },  &.{ "login", "rm", "-x" },      &.{ "login", "add", "--stdin", "x", "--site", "a.org" },
    };
    for (bad) |line| if (badArgs(line) == null) {
        printLine("accepted:", line);
        return error.TestUnexpectedResult;
    };
    const good = [_][]const []const u8{
        &.{"init"},                     &.{"run"},                       &.{"brief"},
        &.{ "brief", "morning" },       &.{ "task", "run", "x" },        &.{"memory"},
        &.{ "memory", "list" },         &.{ "memory", "forget", "m-1" }, &.{ "log", "verify" },
        &.{ "log", "tail" },            &.{ "log", "tail", "5" },        &.{ "secret", "list" },
        &.{ "secret", "add", "a" },     &.{ "secret", "add", "a", "--stdin" }, &.{ "secret", "add", "--stdin", "a" },
        &.{ "secret", "rm", "a" },      &.{ "login", "list" },           &.{ "login", "rm", "a" },
        &.{ "login", "add", "a", "--site", "x.org" }, &.{"help"},         &.{"version"},
        &.{"nonsense"}, // unknown commands are refused by dispatch
    };
    for (good) |line| if (badArgs(line)) |why| {
        printLine("refused:", line);
        std.debug.print("  {s}\n", .{why});
        return error.TestUnexpectedResult;
    };
}

test "stop_autostart_open_take_their_arguments" {
    for ([_][]const []const u8{ &.{"stop"}, &.{"open"}, &.{ "autostart", "on" }, &.{ "autostart", "off" }, &.{"autostart"} }) |line| if (badArgs(line)) |why| {
        std.debug.print("{s}: {s}\n", .{ line[0], why });
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{ "stop", "now" }, &.{ "open", "x" }, &.{ "autostart", "maybe" }, &.{ "autostart", "on", "x" } }) |line|
        try t.expect(badArgs(line) != null);
    try t.expect(std.mem.indexOf(u8, usage, "  stop ") != null);
    try t.expect(std.mem.indexOf(u8, usage, "  autostart [on|off] ") != null);
    try t.expect(std.mem.indexOf(u8, usage, "  open ") != null);
}

test "avatar_takes_check_and_a_name" {
    for ([_][]const []const u8{ &.{"avatar"}, &.{ "avatar", "check" }, &.{ "avatar", "check", "a", "b" }, &.{ "avatar", "show", "a" }, &.{ "avatar", "check", "../x" }, &.{ "avatar", "check", "Butler" } }) |line| if (badArgs(line) == null) {
        printLine("accepted:", line);
        return error.TestUnexpectedResult;
    };
    try t.expectEqual(null, badArgs(&.{ "avatar", "check", "butler" }));
}

test "agent_takes_list_show_and_rm" {
    for ([_][]const []const u8{ &.{"agent"}, &.{ "agent", "list", "x" }, &.{ "agent", "show" }, &.{ "agent", "rm" }, &.{ "agent", "rm", "a", "b" }, &.{ "agent", "drop", "a" }, &.{ "agent", "show", "-x" } }) |line| if (badArgs(line) == null) {
        printLine("accepted:", line);
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{ "agent", "list" }, &.{ "agent", "show", "researcher" }, &.{ "agent", "rm", "researcher" } }) |line| if (badArgs(line)) |why| {
        printLine("refused:", line);
        std.debug.print("  {s}\n", .{why});
        return error.TestUnexpectedResult;
    };
    // the commands they send in chat
    try t.expectEqualStrings("/agents", (try agentCommandText(t.allocator, &.{"list"})).?);
    const show = (try agentCommandText(t.allocator, &.{ "show", "researcher" })).?;
    defer t.allocator.free(show);
    try t.expectEqualStrings("/agent show researcher", show);
    try t.expect(!App.Role.agent.usesTools());
    try t.expect(std.mem.indexOf(u8, usage, "agent list | show NAME | rm NAME") != null);
}

test "init_asks_whether_this_is_a_home_butler" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // the answer
    try t.expect(isYes("y") and isYes("Yes") and isYes(" yes ") and !isYes("") and !isYes("n") and !isYes("no"));
    // a butler: quiet hours on in config.ini; the token and /setup in the steps
    const on = try butlerConfig(a, config.defaults_ini);
    try t.expectEqual(22 * 60, (try config.parse(a, on)).butler.quiet.?.start);
    try t.expectEqualStrings(on, try butlerConfig(a, on));
    const omni = try modelSteps(a, try config.parse(a, config.defaults_ini), "");
    const said = try initText(a, "/data", true, true, omni);
    for ([_][]const u8{ "A home butler: quiet hours are on, 22:00-07:00 (config.ini, [butler]).", "harness secret add ha ", "In the chat: /setup home, then /setup car", "harness doctor says what is still missing." }) |w| try t.expect(std.mem.indexOf(u8, said, w) != null);
    // not a butler: as before, and how to say yes later
    const plain = try initText(a, "/data", false, false, omni);
    try t.expect(std.mem.indexOf(u8, plain, "secret add ha") == null);
    try t.expect(std.mem.indexOf(u8, plain, "harness init --butler") != null);
    try t.expect(std.mem.indexOf(u8, try initText(a, "/data", false, true, omni), "harness init --butler") == null);
    // the desk first: the provider and its key, harness run, harness open;
    // Telegram after it, optional, for the phone
    for ([_][]const u8{ said, plain }) |text| {
        const key = std.mem.indexOf(u8, text, "harness secret add omnigate").?;
        const run = std.mem.indexOf(u8, text, ". harness run ").?;
        const open = std.mem.indexOf(u8, text, ". harness open ").?;
        const phone = std.mem.indexOf(u8, text, "Telegram, for your phone (optional)").?;
        try t.expect(key < run and run < open and open < phone);
        try t.expect(std.mem.indexOf(u8, text[phone..], "harness secret add telegram") != null);
        try t.expect(std.mem.indexOf(u8, text[0..phone], "telegram") == null);
    }
    // the butler's manner: persona.md; the errands skill
    try t.expectEqualStrings("---\npersonality: alfie\n---\n", butler_persona);
    try t.expect(std.mem.indexOf(u8, said, "persona.md: the butler's manner (/persona changes it).") != null);
    try t.expect(std.mem.indexOf(u8, said, "skills/errands/: the errands skill (find, compare and book; it asks before contacting anyone).") != null);
    try t.expect(std.mem.indexOf(u8, plain, "skills/errands/") == null);
    // --butler, and nothing else
    try t.expect(badArgs(&.{ "init", "--butler" }) == null);
    try t.expect(badArgs(&.{ "init", "x" }) != null);
    try t.expect(badArgs(&.{ "init", "--butler", "x" }) != null);
}

test "init_butler_writes_the_persona_and_the_errands_skill_once" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "home");
    const home = try tmp.dir.realPathFileAlloc(t.io, "home", a);
    try core_mod.initHome(t.io, a, home);
    const p = try core_mod.Paths.init(a, home);
    try butlerFiles(t.io, a, p);
    const skill = try std.fs.path.join(a, &.{ p.skills, "errands", "SKILL.md" });
    try t.expectEqualStrings(butler_persona, try Io.Dir.cwd().readFileAlloc(t.io, p.persona, a, .unlimited));
    try t.expectEqualStrings(@import("butler.zig").errands_skill, try Io.Dir.cwd().readFileAlloc(t.io, skill, a, .unlimited));
    // owner-only, as harness's other skills
    if (builtin.os.tag != .windows) {
        const st = try Io.Dir.cwd().statFile(t.io, skill, .{});
        try t.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }
    // a second init, after the owner changed both: neither is written over
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p.persona, .data = "mine" });
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = skill, .data = "my errands" });
    try butlerFiles(t.io, a, p);
    try t.expectEqualStrings("mine", try Io.Dir.cwd().readFileAlloc(t.io, p.persona, a, .unlimited));
    try t.expectEqualStrings("my errands", try Io.Dir.cwd().readFileAlloc(t.io, skill, a, .unlimited));
}

test "init_names_the_provider_its_models_and_where_the_key_comes_from" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // --provider with a provider init offers, with --butler or not
    try t.expectEqualStrings("anthropic", initArgs(&.{ "--provider", "anthropic" }).?.provider);
    try t.expect(initArgs(&.{ "--butler", "--provider", "local" }).?.butler);
    for ([_][]const []const u8{ &.{"--provider"}, &.{ "--provider", "nope" }, &.{ "--provider", "openai", "--provider", "openai" }, &.{ "--butler", "--butler" } }) |args| try t.expect(initArgs(args) == null);
    try t.expect(badArgs(&.{ "init", "--provider", "openrouter" }) == null);
    try t.expectEqualStrings("venice", initArgs(&.{ "--provider", "venice" }).?.provider);
    // Anthropic: its models, the key stored or from the environment (its name only)
    const an = (try config_cmd.withStarter(a, config.defaults_ini, config.starterFor("anthropic").?, "")).text.?;
    const cfg = try config.parse(a, an);
    const stored = try std.mem.join(a, "\n", try modelSteps(a, cfg, ""));
    try t.expect(std.mem.indexOf(u8, stored, "The model: claude-haiku-5-5 at anthropic; helpers claude-haiku-4-5, memory claude-haiku-4-5.") != null);
    try t.expect(std.mem.indexOf(u8, stored, "harness secret add anthropic    (your anthropic key; or set ANTHROPIC_API_KEY)") != null);
    try t.expect(std.mem.indexOf(u8, stored, "A key is made at https://platform.claude.com/settings/keys (an API account: a chat subscription is not one).") != null);
    const env = try std.mem.join(a, "\n", try modelSteps(a, cfg, "ANTHROPIC_API_KEY"));
    try t.expect(std.mem.indexOf(u8, env, "The key: read from ANTHROPIC_API_KEY") != null);
    try t.expect(std.mem.indexOf(u8, env, "secret add anthropic)") != null);
    try t.expect(std.mem.indexOf(u8, env, "A key is made at") == null);
    // Ollama: no key, the model pulled
    const lo = try config.parse(a, (try config_cmd.withStarter(a, config.defaults_ini, config.starterFor("local").?, "")).text.?);
    const local = try std.mem.join(a, "\n", try modelSteps(a, lo, ""));
    try t.expect(std.mem.indexOf(u8, local, "ollama pull llama3.1:8b") != null);
    try t.expect(std.mem.indexOf(u8, local, "secret add") == null);
}

test "names_start_with_a_letter_or_digit" {
    try t.expect(validName("omnigate"));
    try t.expect(validName("login-bot-password"));
    try t.expect(validName("2fa_seed"));
    try t.expect(!validName("--stdin"));
    try t.expect(!validName("-x"));
    try t.expect(!validName("_x"));
    try t.expect(!validName(""));
    try t.expect(!validName("Upper"));
    // `secret add --stdin foo` stores foo
    const sa = secretArgs(&.{ "add", "--stdin", "foo" }).?;
    try t.expectEqualStrings("foo", sa.name);
    try t.expect(sa.stdin);
}

test "sigterm_is_caught_and_noted_not_the_end_of_the_process" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    got_signal.store(0, .release);
    catchSignals();
    defer {
        const dfl: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.INT, &dfl, null);
        std.posix.sigaction(.TERM, &dfl, null);
        got_signal.store(0, .release);
    }
    try std.posix.raise(.TERM);
    try t.expectEqualStrings("SIGTERM", signalName(got_signal.load(.acquire)));
}

test "mcp_servers_and_the_browser_only_for_commands_that_use_tools" {
    // a brief is one model call without tools; memory commands make none
    try t.expect(!App.Role.memory.usesTools());
    try t.expect(!App.Role.brief.usesTools());
    try t.expect(App.Role.task.usesTools());
    try t.expect(App.Role.chat.usesTools());
    try t.expect(App.Role.run.usesTools());
}

test "a_value_too_long_for_the_store_is_refused_with_its_limit" {
    var buf: [200]u8 = undefined;
    const why = valueProblem(&buf, .{ .wincred = store_mod.legacy_namespace }, 3000) orelse return error.TestUnexpectedResult;
    try t.expect(std.mem.indexOf(u8, why, "Credential Manager") != null);
    try t.expect(std.mem.indexOf(u8, why, "2560") != null);
    try t.expect(valueProblem(&buf, .{ .wincred = store_mod.legacy_namespace }, 2560) == null);
    try t.expect(valueProblem(&buf, .{ .wincred = store_mod.legacy_namespace }, 7) != null);
}

test "same_path_sees_one_folder_however_it_is_written" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "data/harness");
    const real = try tmp.dir.realPathFileAlloc(t.io, "data/harness", a);
    try t.expect(samePath(t.io, a, real, try std.fmt.allocPrint(a, "{s}/", .{real})));
    try t.expect(samePath(t.io, a, real, try std.fs.path.join(a, &.{ real, "..", "harness" })));
    try t.expect(!samePath(t.io, a, real, try std.fs.path.join(a, &.{ real, "..", "other" })));
    // not made yet: compared as written
    try t.expect(samePath(t.io, a, "/no/such/place", "/no/such/./place"));
}

fn printLine(what: []const u8, line: []const []const u8) void {
    std.debug.print("{s}", .{what});
    for (line) |w| std.debug.print(" {s}", .{w});
    std.debug.print("\n", .{});
}

fn outAll(io: Io, s: []const u8) !void {
    try Io.File.stdout().writeStreamingAll(io, s);
}

fn outPrint(io: Io, comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(std.heap.smp_allocator, fmt, args);
    defer std.heap.smp_allocator.free(s);
    try outAll(io, s);
}

fn errAll(io: Io, s: []const u8) !void {
    try Io.File.stderr().writeStreamingAll(io, s);
}

fn errPrint(io: Io, comptime fmt: []const u8, args: anytype) !void {
    var buf: [1024]u8 = undefined;
    try errAll(io, std.fmt.bufPrint(&buf, fmt, args) catch return);
}

/// Tests: what `complain` would print, kept here instead.
var complain_to: ?*std.ArrayList(u8) = null;

fn complain(comptime fmt: []const u8, args: anytype) void {
    if (builtin.is_test) if (complain_to) |out| {
        out.print(std.heap.page_allocator, "harness: " ++ fmt ++ "\n", args) catch {};
        return;
    };
    std.debug.print("harness: " ++ fmt ++ "\n", args);
}

// ---- tests ----

/// Frees nothing until `deinit` and fills what is freed with 0xaa first: a
/// pointer kept into freed memory reads garbage, every time.
const Quarantine = struct {
    child: std.mem.Allocator,
    mutex: Io.Mutex = .init,
    freed: std.ArrayList(Block) = .empty,

    const Block = struct { mem: []u8, alignment: std.mem.Alignment };

    fn allocator(q: *Quarantine) std.mem.Allocator {
        return .{ .ptr = q, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn deinit(q: *Quarantine) void {
        for (q.freed.items) |b| q.child.rawFree(b.mem, b.alignment, @returnAddress());
        q.freed.deinit(q.child);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const q: *Quarantine = @ptrCast(@alignCast(ctx));
        return q.child.rawAlloc(len, alignment, ret);
    }

    // never in place: growing goes through alloc, copy and free
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const q: *Quarantine = @ptrCast(@alignCast(ctx));
        @memset(mem, 0xaa);
        q.mutex.lockUncancelable(t.io);
        defer q.mutex.unlock(t.io);
        q.freed.append(q.child, .{ .mem = mem, .alignment = alignment }) catch q.child.rawFree(mem, alignment, ret);
    }
};

/// A data folder whose config.ini points the model, search and Telegram at
/// the fake server.
fn testHome(e: *model.TestEnv) ![]const u8 {
    const a = e.arena.allocator();
    const home = try std.fs.path.join(a, &.{ e.dir, "home" });
    try core_mod.initHome(t.io, a, home);
    const p = try core_mod.Paths.init(a, home);
    const url = try e.url();
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p.config, .data = try std.fmt.allocPrint(a, "[model]\nurl = {s}\n[search]\nurl = {s}\n[chat]\napi = {s}\n", .{ url, url, url }) });
    return home;
}

test "a_telegram_bot_keeps_its_server_after_reload" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var q: Quarantine = .{ .child = t.allocator };
    defer q.deinit();
    const c = try Core.open(q.allocator(), t.io, try testHome(&e), .{ .telegram = "123:abc" });
    defer c.close();
    // made from the settings, as `harness run` makes its bots
    var bot = try telegram.Bot.init(t.allocator, t.io, c.cfg.chat.api, "123:abc");
    defer bot.deinit();
    // /reload frees the settings the bot was made from
    try t.expectEqualStrings("Settings reloaded.", try c.reload());
    try t.expectEqualStrings("127.0.0.1", bot.http.target.host);
    try bot.send(42, "after the reload");
    try t.expect(std.mem.indexOf(u8, try telegram.outbox(&e), "after the reload") != null);
}

test "telegram_send_before_pairing_is_an_error" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const c = try Core.open(t.allocator, t.io, try testHome(&e), .{ .telegram = "123:abc" });
    var tc: TgChan = undefined;
    tc.init(t.allocator, t.io, c, c.cfg.chat.api, "123:abc") catch |err| {
        c.close();
        return err;
    };
    defer {
        c.close();
        tc.deinit();
    }
    const ch = tc.channel();
    try t.expectError(error.NotPaired, ch.send(ch.ctx, .{}, "hello, anyone?"));
    try t.expectEqual(0, std.mem.count(u8, try telegram.outbox(&e), "hello, anyone?"));
}

test "telegram_bots_follow_a_changed_api_after_reload" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    var moved: model.TestEnv = undefined;
    try moved.init();
    defer moved.deinit();
    const a = e.arena.allocator();
    const c = try Core.open(t.allocator, t.io, try testHome(&e), .{ .telegram = "123:abc" });
    var tc: TgChan = undefined;
    tc.init(t.allocator, t.io, c, c.cfg.chat.api, "123:abc") catch |err| {
        c.close();
        return err;
    };
    defer {
        c.close();
        tc.deinit();
    }
    c.attach(tc.channel());
    try c.setOwner(42);
    try t.expect(!try tc.refresh());
    const url = try e.url();
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = c.paths.config, .data = try std.fmt.allocPrint(a, "[model]\nurl = {s}\n[chat]\napi = {s}\n", .{ url, try moved.url() }) });
    try t.expectEqualStrings("Settings reloaded.", try c.reload());
    try t.expect(try tc.refresh());
    try t.expectEqualStrings(try moved.url(), tc.poll.api);
    c.say("sent after the move");
    try t.expect(std.mem.indexOf(u8, try telegram.outbox(&moved), "sent after the move") != null);
    try t.expect(std.mem.indexOf(u8, try telegram.outbox(&e), "sent after the move") == null);
}

test "a_voice_note_from_telegram_is_transcribed_end_to_end" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const home = try testHome(&e);
    const url = try e.url();
    // a local whisper.cpp server at the stand-in: no key
    const p = try core_mod.Paths.init(a, home);
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = p.config, .data = try std.fmt.allocPrint(a, "[model]\nurl = {s}\n[search]\nurl = {s}\n[chat]\napi = {s}\n[provider whisper]\napi = openai\nurl = {s}/v1\nauth = none\n[voice]\nprovider = whisper\nmodel = large-v3-turbo\nlanguage = pl\n", .{ url, url, url, url }) });
    const c = try Core.open(t.allocator, t.io, home, .{ .telegram = "123:abc", .omnigate = "og-key-for-tests" });
    var tc: TgChan = undefined;
    tc.init(t.allocator, t.io, c, c.cfg.chat.api, "123:abc") catch |err| {
        c.close();
        return err;
    };
    defer {
        c.close();
        tc.deinit();
    }
    c.attach(tc.channel());
    try c.setOwner(42);
    try c.startWorker();
    try e.tmp.dir.writeFile(t.io, .{ .sub_path = "telegram/files/AwACAgIAAxk", .data = "OggS-e2e-audio" });
    try e.tmp.dir.writeFile(t.io, .{ .sub_path = "transcribe/001.json", .data = "{\"text\":\"włącz światło w kuchni\"}" });
    try e.script(1, model.textReply("Światło w kuchni jest włączone."));
    try telegram.inbox(&e, 1, "{\"message\":{\"message_id\":5,\"from\":{\"id\":42},\"chat\":{\"id\":42,\"type\":\"private\"},\"voice\":{\"file_id\":\"AwACAgIAAxk\",\"duration\":3,\"mime_type\":\"audio/ogg\",\"file_size\":14}}}");
    // as the poll loop takes them
    for (try tc.poll.getUpdates(a, 0, 0)) |u| takeUpdate(c, &tc, u);
    var waited: u32 = 0;
    while (std.mem.indexOf(u8, try telegram.outbox(&e), "jest włączone") == null and waited < 8000) : (waited += 20) t.io.sleep(.fromMilliseconds(20), .awake) catch {};
    const out = try telegram.outbox(&e);
    if (std.mem.indexOf(u8, out, "jest włączone") == null) std.debug.print("out.jsonl:\n{s}\n", .{out});
    // fetched from Telegram, then the quoted words without a sound, then the reply
    try t.expect(std.mem.indexOf(u8, out, "\"method\":\"getFile\"") != null);
    try t.expect(std.mem.indexOf(u8, out, "{\"method\":\"download\",\"path\":\"voice/AwACAgIAAxk.oga\"}") != null);
    const heard = std.mem.indexOf(u8, out, "\"text\":\"\\\"włącz światło w kuchni\\\"\",\"link_preview_options\":{\"is_disabled\":true},\"disable_notification\":true") orelse {
        std.debug.print("out.jsonl:\n{s}\n", .{out});
        return error.TestUnexpectedResult;
    };
    try t.expect(heard < std.mem.indexOf(u8, out, "jest włączone").?);
    // the model got the words; the stand-in got the audio, with no key
    try t.expect(std.mem.indexOf(u8, try e.request(1), "włącz światło w kuchni") != null);
    const sreq = try e.tmp.dir.readFileAlloc(t.io, "transcribe-requests/001.json", a, .unlimited);
    try t.expect(std.mem.indexOf(u8, sreq, "OggS-e2e-audio") != null);
    try t.expect(std.mem.indexOf(u8, sreq, "Authorization") == null);
    // the token went nowhere but the request paths
    try t.expect(std.mem.indexOf(u8, out, "123:abc") == null);
}

test "login_add_and_rm_say_exactly_what_they_stored_and_removed" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kc = "the macOS Keychain";
    try t.expectEqualStrings("Added bot to logins.ini (site github.com). Stored its password and TOTP secret in the macOS Keychain.", try addedText(a, "bot", "github.com", true, true, kc));
    try t.expectEqualStrings("Added bot to logins.ini (site github.com). Stored its password in the macOS Keychain; no TOTP secret.", try addedText(a, "bot", "github.com", true, false, kc));
    try t.expectEqualStrings("Added bot to logins.ini (site github.com). Stored its TOTP secret in the macOS Keychain; no password: the agent makes one when it signs up.", try addedText(a, "bot", "github.com", false, true, kc));
    try t.expectEqualStrings("Added bot to logins.ini (site github.com). Nothing stored: no password (the agent makes one when it signs up), no TOTP secret.", try addedText(a, "bot", "github.com", false, false, kc));
    try t.expectEqualStrings("Removed bot: its entry in logins.ini, its password, its TOTP secret, its passkeys and its browser profile.", (try removedText(a, "bot", true, .{ true, true, true }, true)).?);
    try t.expectEqualStrings("Removed bot: its entry in logins.ini.", (try removedText(a, "bot", true, .{ false, false, false }, false)).?);
    try t.expectEqualStrings("Removed bot: its entry in logins.ini and its passkeys.", (try removedText(a, "bot", true, .{ false, false, true }, false)).?);
    try t.expectEqualStrings("Removed what was left of bot (it had no entry in logins.ini): its password and its browser profile.", (try removedText(a, "bot", false, .{ true, false, false }, true)).?);
    try t.expectEqual(null, try removedText(a, "bot", false, .{ false, false, false }, false));
}

test {
    _ = @import("ws.zig");
    _ = @import("relay.zig");
    _ = @import("phone.zig");
    _ = @import("twilio.zig");
    _ = @import("ring.zig");
    _ = @import("config.zig");
    _ = @import("ini.zig");
    _ = @import("config_cmd.zig");
    _ = @import("mcp_add.zig");
    _ = @import("rules.zig");
    _ = @import("gate.zig");
    _ = @import("audit.zig");
    _ = @import("route.zig");
    _ = @import("notices.zig");
    _ = @import("changes.zig");
    _ = @import("hide.zig");
    _ = @import("receipt.zig");
    _ = @import("util.zig");
    _ = @import("log.zig");
    _ = @import("memory.zig");
    _ = @import("model.zig");
    _ = @import("tools.zig");
    _ = @import("agent.zig");
    _ = @import("feeds.zig");
    _ = @import("brief.zig");
    _ = @import("research.zig");
    _ = @import("research_run.zig");
    _ = @import("telegram.zig");
    _ = @import("whatsapp.zig");
    _ = @import("imessage.zig");
    _ = @import("markdown.zig");
    _ = @import("core.zig");
    _ = @import("progress.zig");
    _ = @import("pick.zig");
    _ = @import("http.zig");
    _ = @import("httpguard.zig");
    _ = @import("jv.zig");
    _ = @import("who.zig");
    _ = @import("conversations.zig");
    _ = @import("inbox.zig");
    _ = @import("live.zig");
    _ = @import("talkkey.zig");
    _ = @import("deskwin.zig");
    _ = @import("autostart.zig");
    _ = @import("session.zig");
    _ = @import("folders.zig");
    _ = @import("environments.zig");
    _ = @import("sandbox.zig");
    _ = @import("commands.zig");
    _ = @import("remote.zig");
    _ = @import("snapshots.zig");
    _ = @import("snapmodel.zig");
    _ = @import("undo.zig");
    _ = @import("sock.zig");
    _ = @import("acpserve.zig");
    _ = @import("netproxy.zig");
    _ = @import("store.zig");
    _ = @import("scrub.zig");
    _ = @import("masks.zig");
    _ = @import("skills.zig");
    _ = @import("owntools.zig");
    _ = @import("agents.zig");
    _ = @import("persona.zig");
    _ = @import("topics.zig");
    _ = @import("card.zig");
    _ = @import("work.zig");
    _ = @import("mcp.zig");
    _ = @import("mcp_http.zig");
    _ = @import("oauth.zig");
    _ = @import("connectors.zig");
    _ = @import("page.zig");
    _ = @import("totp.zig");
    _ = @import("logins.zig");
    _ = @import("cdp.zig");
    _ = @import("web.zig");
    _ = @import("url.zig");
    _ = @import("proc.zig");
    _ = @import("triggers.zig");
    _ = @import("goals.zig");
    _ = @import("standing.zig");
    _ = @import("tstate.zig");
    _ = @import("sources.zig");
    _ = @import("apps.zig");
    _ = @import("appserver.zig");
    _ = @import("clone.zig");
    _ = @import("fileattrs.zig");
    _ = @import("errwords.zig");
    _ = @import("copies.zig");
    _ = @import("workflows.zig");
    _ = @import("wstate.zig");
    _ = @import("jobs.zig");
    _ = @import("acp.zig");
    _ = @import("voice.zig");
    _ = @import("quiet.zig");
    _ = @import("diary.zig");
    _ = @import("warmcar.zig");
    _ = @import("household.zig");
    _ = @import("butler.zig");
    _ = @import("mail.zig");
    _ = @import("doctor.zig");
    _ = @import("computer.zig");
    _ = @import("awake.zig");
    _ = @import("avatar.zig");
    _ = @import("people.zig");
    _ = @import("outside.zig");
    _ = @import("inject.zig");
    _ = @import("lists.zig");
    _ = @import("housetool.zig");
    _ = @import("reminders.zig");
    _ = @import("deliveries.zig");
    _ = @import("cases.zig");
    _ = @import("upkeep.zig");
    _ = @import("taskfiles.zig");
    _ = @import("yaml.zig");
    _ = @import("zones.zig");
    _ = @import("hermes.zig");
    _ = @import("skillsrc.zig");
    _ = @import("hermes_import.zig");
    _ = @import("targz.zig");
    _ = @import("skill_cmd.zig");
    _ = @import("setupfile.zig");
    _ = @import("pdf.zig");
    _ = @import("documents.zig");
    _ = @import("ocr.zig");
    _ = @import("spend.zig");
}

test "harness_people_takes_list_show_and_import" {
    for ([_][]const []const u8{ &.{ "people", "list" }, &.{ "people", "show", "Ola" }, &.{ "people", "show", "Ola", "Kowalska" } }) |ok| try std.testing.expect(badArgs(ok) == null);
    for ([_][]const []const u8{ &.{"people"}, &.{ "people", "list", "x" }, &.{ "people", "show" }, &.{ "people", "rm", "Ola" } }) |bad| try std.testing.expectEqualStrings(people_usage, badArgs(bad).?);
    // import of before reaches the line that says it is gone, whatever follows
    for ([_][]const []const u8{ &.{ "people", "import", "contacts.vcf" }, &.{ "people", "import" }, &.{ "people", "import", "a.vcf", "b.vcf" } }) |old| try std.testing.expect(badArgs(old) == null);
    try std.testing.expect(std.mem.indexOf(u8, people_usage, "import") == null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "import FILE.vcf") == null);
    try std.testing.expectEqualStrings("vCard import is no longer built in: tell me a birthday, or /person NAME.", people_import_gone);
}

test "a_line_of_ctrl_d_leaves_the_chat_in_a_windows_console" {
    try std.testing.expectEqual(builtin.os.tag == .windows, leaves("\x04"));
    try std.testing.expect(!leaves("hello"));
    try std.testing.expect(!leaves(""));
    try std.testing.expect(!leaves("\x04 more"));
}

test "msys_and_cygwin_terminals_are_known_by_their_pipe_names" {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expect(Echo.msysPtyName(L("\\msys-1888ae32e00d56aa-pty0-from-master")));
    try std.testing.expect(Echo.msysPtyName(L("\\cygwin-1888ae32e00d56aa-pty3-to-master")));
    // a pipe of bash's (`a | b`) is not a terminal, nor is anyone else's
    try std.testing.expect(!Echo.msysPtyName(L("\\msys-1888ae32e00d56aa-pipe-0x15")));
    try std.testing.expect(!Echo.msysPtyName(L("\\zig-childprocess-1234-pty")));
    try std.testing.expect(!Echo.msysPtyName(L("")));
}

test "a_pipe_named_like_a_git_bash_terminal_is_one_and_a_plain_pipe_is_not" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const k = struct {
        extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open_mode: u32, pipe_mode: u32, max: u32, out_size: u32, in_size: u32, timeout: u32, sa: ?*anyopaque) callconv(.winapi) std.os.windows.HANDLE;
    };
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const invalid: std.os.windows.HANDLE = @ptrFromInt(std.math.maxInt(usize));
    // the end a program reads typed input from: the pipe's server end
    const pty = k.CreateNamedPipeW(L("\\\\.\\pipe\\msys-harnesstest01-pty0-from-master"), 1, 0, 1, 4096, 4096, 0, null);
    try std.testing.expect(pty != invalid);
    defer std.os.windows.CloseHandle(pty);
    try std.testing.expect(Echo.msysTerminal(.{ .handle = pty, .flags = .{ .nonblocking = false } }));
    const plain = k.CreateNamedPipeW(L("\\\\.\\pipe\\harnesstest01-plain"), 1, 0, 1, 4096, 4096, 0, null);
    try std.testing.expect(plain != invalid);
    defer std.os.windows.CloseHandle(plain);
    try std.testing.expect(!Echo.msysTerminal(.{ .handle = plain, .flags = .{ .nonblocking = false } }));
}

test "log_runs_and_log_session_read_runs_back" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ dir, "actions.jsonl" });
    var l = try log_mod.Log.open(t.allocator, t.io, path);
    const hs = "house-search";
    const rid = try l.writeRun(.turn, false, .{ .run = "chat", .by = "owner", .agent = "main", .conversation = hs }, .{ .text = "find flats" });
    _ = try l.writeRun(.model, false, .{ .rid = rid, .run = "chat", .conversation = hs }, .{ .result = "ok", .input_tokens = 1520, .output_tokens = 85 });
    _ = try l.writeRun(.gate, false, .{ .rid = rid, .run = "chat", .agent = "main", .conversation = hs }, .{ .tool = "shell", .decision = "allow", .why = "rule on line 1", .arg = "ls -l" });
    _ = try l.writeRun(.tool, false, .{ .rid = rid, .run = "chat", .agent = "main", .conversation = hs }, .{ .tool = "shell", .arg = "ls -l", .is_error = false, .output = "a\nb", .bytes = 3 });
    _ = try l.writeRun(.gate, false, .{ .rid = rid, .run = "chat", .agent = "main", .conversation = hs }, .{ .tool = "fetch", .decision = "deny", .why = "denied by the owner", .arg = "https://x.example/" });
    const h = try l.writeRun(.turn, false, .{ .run = "chat/h1", .by = "owner", .agent = "helper", .parent = rid, .conversation = hs }, .{ .text = "look at site a" });
    _ = try l.writeRun(.model, false, .{ .rid = h, .run = "chat/h1", .conversation = hs }, .{ .result = "ok", .input_tokens = 7, .output_tokens = 3 });
    _ = try l.writeRun(.turn, false, .{ .rid = h, .run = "chat/h1", .conversation = hs }, .{ .answer = "site a: 2 flats", .steps = 1, .ended_by = @as(?[]const u8, null) });
    _ = try l.writeRun(.send, false, .{ .rid = rid, .run = "chat", .conversation = hs }, .{ .to = hs, .event = "sent", .bytes = 18, .text = "Three flats match.", .final = true, .implicit = false, .delivered = true });
    _ = try l.writeRun(.send, false, .{ .rid = rid, .run = "chat", .conversation = hs }, .{ .to = hs, .event = "sent", .bytes = 80, .after = "Stopped at the step limit (2). Say continue to go on.\n\nChanged 1 file in notes/.", .delivered = true });
    _ = try l.writeRun(.turn, false, .{ .rid = rid, .run = "chat", .conversation = hs }, .{ .answer = "", .steps = 2, .ended_by = @as(?[]const u8, null) });
    try l.write(.config, false, .{ .event = "not a run's" });
    try l.write(.files, false, .{ .event = "undo", .run = rid + 100, .folders = "notes", .undone = 2, .left = 0 });
    try l.write(.files, false, .{ .event = "undo", .run = h, .folders = "notes, /", .undone = 1, .left = 2 });
    const task = try l.writeRun(.turn, false, .{ .run = "task check", .by = "schedule:check", .agent = "main", .conversation = "main" }, .{ .text = "Check the price." });
    _ = try l.writeRun(.turn, false, .{ .rid = task, .run = "task check", .conversation = "main" }, .{ .answer = "", .steps = 20, .ended_by = "Step limit reached for this turn." });
    l.close();
    const text = try Io.Dir.cwd().readFileAlloc(t.io, path, a, .unlimited);
    // harness log runs: a line per run
    const runs = try session.runsText(a, text, 20, .{});
    for ([_][]const u8{
        try std.fmt.allocPrint(a, "{d}  ", .{rid}),
        "  “find flats”  by owner  in house-search  2 steps  answered\n",
        "  Helper 1: look at site a  by owner  in house-search  1 step  answered\n",
        "  Schedule: check  by schedule:check  in main  20 steps  Step limit reached for this turn.\n",
    }) |want| {
        if (std.mem.indexOf(u8, runs, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, runs });
        try t.expect(std.mem.indexOf(u8, runs, want) != null);
    }
    try t.expectEqual(1, std.mem.count(u8, try session.runsText(a, text, 1, .{}), "\n"));
    // harness log session RID: the run and its helpers, readable
    const shown = (try session.render(a, text, rid, 0, .{})).?;
    for ([_][]const u8{
        "Owner: find flats\n",
        "Model: 1520 in, 85 out\n",
        "shell ls -l: allow (rule on line 1), ok, 3 bytes\n",
        "fetch https://x.example/: deny (denied by the owner)\n",
        "Helper chat/h1: look at site a (1 model calls, 0 tool calls; answered)\n",
        "Posted to house-search: Three flats match. (final)\n",
        "Posted to house-search: Stopped at the step limit (2). Say continue to go on. Changed 1 file in notes/. (harness's own line)\n",
        "Ended: answered in 2 steps\n",
        "Undone: 1 file in notes, the workspace; 2 changed since, left as they are\n",
    }) |want| {
        if (std.mem.indexOf(u8, shown, want) == null) std.debug.print("missing {s} in:\n{s}\n", .{ want, shown });
        try t.expect(std.mem.indexOf(u8, shown, want) != null);
    }
    try t.expect(std.mem.indexOf(u8, shown, "Check the price") == null);
    // cut to a size: whole lines, then where the rest is
    const short = (try session.render(a, text, rid, 120, .{})).?;
    try t.expect(short.len <= 120);
    try t.expect(std.mem.endsWith(u8, short, try std.fmt.allocPrint(a, "harness log session {d} shows all", .{rid})));
    // --json: the lines as they are, the helper's too, and the undo of what they changed
    const raw = try session.raw(a, text, rid);
    try t.expectEqual(12, std.mem.count(u8, raw, "\n"));
    try t.expectEqual(1, std.mem.count(u8, raw, "\"event\":\"undo\""));
    try t.expectEqual(0, (try session.raw(a, text, rid + 100)).len);
    try t.expect(std.mem.indexOf(u8, raw, "not a run's") == null);
    try t.expectEqual(null, try session.render(a, text, 9999, 0, .{}));
    // the session view's choice of run
    try t.expectEqual(rid, (try session.lastRunIn(a, text, "house-search", 1)).?);
    try t.expectEqual(task, (try session.lastRunIn(a, text, "main", 1)).?);
    try t.expectEqual(null, try session.lastRunIn(a, text, "house-search", 2));
    // the arguments
    try t.expect(badArgs(&.{ "log", "runs" }) == null);
    try t.expect(badArgs(&.{ "log", "runs", "5" }) == null);
    try t.expect(badArgs(&.{ "log", "session", "12" }) == null);
    try t.expect(badArgs(&.{ "log", "session", "12", "--json" }) == null);
    try t.expect(badArgs(&.{ "log", "session" }) != null);
    try t.expect(badArgs(&.{ "log", "session", "x" }) != null);
    try t.expect(badArgs(&.{ "log", "runs", "x" }) != null);
}

test "log_search_takes_words" {
    try t.expect(badArgs(&.{ "log", "search", "flats" }) == null);
    try t.expect(badArgs(&.{ "log", "search", "flight to oslo", "2026" }) == null);
    try t.expect(badArgs(&.{ "log", "search" }) != null);
}

test "the_terminal_shows_a_runs_undo_as_its_command" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("/undo 41", termButton(&buf, .{ "Undo", "u41-0123456789abcdef" }));
    try std.testing.expectEqualStrings("  > Yes", termButton(&buf, .{ "Yes", "r3-abc:1" }));
}

test "the_terminal_offers_only_the_answers_the_question_has" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("[o] allow once  [n] deny", keysLine(&buf, &.{ .{ "Allow once", "a3:once" }, .{ "Deny", "a3:deny" } }));
    try std.testing.expectEqualStrings("[o] allow once  [d] allow 24 h  [n] deny", keysLine(&buf, &.{ .{ "Allow once", "a4:once" }, .{ "Allow 24 h", "a4:day" }, .{ "Deny", "a4:deny" } }));
    try std.testing.expectEqualStrings("[o] allow once  [d] allow 24 h  [a] always  [n] deny", keysLine(&buf, &.{ .{ "Allow once", "a5:once" }, .{ "Allow 24 h", "a5:day" }, .{ "Always", "a5:always" }, .{ "Deny", "a5:deny" } }));
}

test "changes_takes_no_arguments_and_lists_the_record_newest_first" {
    try std.testing.expect(badArgs(&.{"changes"}) == null);
    // the tools the agent wrote: list, show NAME, rm NAME, a tool's name only
    for ([_][]const []const u8{ &.{ "tool", "list" }, &.{ "tool", "show", "csv-sum" }, &.{ "tool", "check", "csv-sum" }, &.{ "tool", "rm", "csv-sum" } }) |line| try std.testing.expect(badArgs(line) == null);
    for ([_][]const []const u8{ &.{"tool"}, &.{ "tool", "list", "x" }, &.{ "tool", "show" }, &.{ "tool", "rm", "../x" }, &.{ "tool", "add", "x" } }) |line| try std.testing.expectEqualStrings(tool_usage, badArgs(line).?);
    try std.testing.expectEqualStrings("usage: harness changes (it takes no arguments)", badArgs(&.{ "changes", "undo", "1" }).?);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    _ = try changes_mod.add(std.testing.io, a, state, .{ .kind = .trigger, .name = "btc", .action = .add, .by = "agent:main", .item = 41, .text = "[btc]", .sha = &changes_mod.shaHex("[btc]") });
    _ = try changes_mod.add(std.testing.io, a, state, .{ .kind = .env, .name = "box", .action = .add, .by = "agent:main", .item = 42 });
    const shown = try changes_mod.listText(a, try changes_mod.list(std.testing.io, a, state, 0), .{ .fixed = 0 });
    var lines = std.mem.splitScalar(u8, shown, '\n');
    const first = lines.next().?;
    const second = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, first, "2  "));
    try std.testing.expect(std.mem.endsWith(u8, first, "  main added environment box (you allowed it)."));
    try std.testing.expect(std.mem.startsWith(u8, second, "1  "));
    try std.testing.expect(std.mem.endsWith(u8, second, "  main added trigger btc (you allowed it). /change undo 1 undoes it."));
}

test "snapshot_arguments_are_checked" {
    for ([_][]const []const u8{
        &.{"snapshot"},                          &.{ "snapshot", "list" },              &.{ "snapshot", "take" },
        &.{ "snapshot", "changes", "n" },        &.{ "snapshot", "restore", "n", "1", "x" }, &.{ "snapshot", "drop", "n" },
        &.{ "snapshot", "restore", "my", "notes" },
        &.{ "snapshot", "list", "n", "m" },
    }) |line| if (badArgs(line) == null) {
        printLine("accepted:", line);
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{
        &.{ "snapshot", "list", "n" },       &.{ "snapshot", "take", "n" }, &.{ "snapshot", "take", "n", "a", "label" },
        &.{ "snapshot", "changes", "n", "2" }, &.{ "snapshot", "restore", "n", "1" },
        &.{ "snapshot", "changes", "my", "notes", "2" }, &.{ "snapshot", "restore", "my notes", "1" },
    }) |line| if (badArgs(line)) |why| {
        printLine("refused:", line);
        std.debug.print("  {s}\n", .{why});
        return error.TestUnexpectedResult;
    };
}

test "snapshot_take_takes_its_first_argument_for_the_folder_when_it_is_one" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const c = try Core.open(t.allocator, t.io, try testHome(&e), .{ .omnigate = "og-key-for-tests" });
    defer c.close();
    for ([_][]const u8{ "my", "my notes", "trip plans" }) |name| try Io.Dir.cwd().createDirPath(t.io, try std.fs.path.join(a, &.{ c.workspace, name }));
    for ([_]struct { []const []const u8, []const u8 }{
        // the shell says where each argument ends: "my" and a label
        .{ &.{ "take", "my", "notes" }, "Snapshot 1 of my: 0 files, 0 changed." },
        .{ &.{ "take", "my notes", "of", "today" }, "Snapshot 1 of my notes: 0 files, 0 changed." },
        // the first argument is no folder: as many words as name one
        .{ &.{ "take", "trip", "plans", "old" }, "Snapshot 1 of trip plans: 0 files, 0 changed." },
        .{ &.{ "take", "/", "all of it" }, "Snapshot 1 of /: 0 files, 0 changed." },
    }) |x| try t.expectEqualStrings(x[1], try c.command(a, try snapshotLine(c, a, x[0])));
    try t.expect(std.mem.indexOf(u8, try c.command(a, try snapshotLine(c, a, &.{ "list", "my" })), "\"notes\"") != null);
    try t.expect(std.mem.indexOf(u8, try c.command(a, try snapshotLine(c, a, &.{ "list", "my notes" })), "\"of today\"") != null);
}

test "undo_arguments_are_checked" {
    for ([_][]const []const u8{
        &.{"undo"}, &.{ "undo", "x" }, &.{ "undo", "1", "2" }, &.{ "undo", "-1" },
    }) |line| if (badArgs(line) == null) {
        printLine("accepted:", line);
        return error.TestUnexpectedResult;
    };
    try t.expect(badArgs(&.{ "undo", "41" }) == null);
}

test "the_terminal_answers_by_id_when_several_are_open" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const c = try Core.open(t.allocator, t.io, try testHome(&e), .{});
    defer c.close();
    const a = e.arena.allocator();
    const two: inbox_mod.New = .{ .kind = "question", .title = "Which one?", .body = "Which one?", .choices = &.{ .{ .key = "1", .label = "Personal" }, .{ .key = "2", .label = "Work" } } };
    _ = try c.addItem(two);
    _ = try c.addItem(two);
    // a key alone: several take it, so the id is needed
    try t.expectEqualStrings("Several are waiting: 1, 2. Add the id, as in 1 1.", c.terminalAnswer(a, "1").?);
    // with the id, that item
    try t.expect(std.mem.startsWith(u8, c.terminalAnswer(a, "2 2").?, "[2] Answered: Work, "));
    const text = try Io.Dir.cwd().readFileAlloc(t.io, c.paths.inbox, a, .unlimited);
    try t.expect(std.mem.indexOf(u8, text, "\"answer\":{\"key\":\"2\",\"text\":null,") != null);
    try t.expect(std.mem.indexOf(u8, text, "\"via\":\"terminal\"") != null);
    // one left: a key alone answers it, and the terminal says what became of it
    try t.expect(std.mem.startsWith(u8, c.terminalAnswer(a, "1").?, "[1] Answered: Personal, "));
    try t.expectEqualStrings("No item 2 is waiting.", c.terminalAnswer(a, "1 2").?);
    // with no approval waiting, o is a message for the agent
    try t.expectEqual(null, c.terminalAnswer(a, "o"));
    try t.expectEqual(null, c.terminalAnswer(a, "ok then"));
    // the keys the terminal shows for a question
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("[1] personal  [2] work", keysLine(&buf, &.{ .{ "Personal", "i44-0123456789abcdef:1" }, .{ "Work", "i44-0123456789abcdef:2" } }));
}

test "harness_inbox_json_prints_v1_without_the_kept_fields" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(t.io, ".", a), "inbox" });
    const at: i64 = 1795356180;
    {
        var box: inbox_mod.Box = .init(t.allocator, t.io, path);
        defer box.deinit();
        const it = try box.add(.{
            .kind = "delivery",
            .title = "Three flats match.",
            .body = "Three flats match.",
            .choices = &.{ .{ .key = "again", .label = "Send again" }, .{ .key = "drop", .label = "Drop" } },
            .post = .{ .conversation = "main", .text = "Three flats match.", .next = at + 300 },
            .grant = .{ .tool = "shell@host", .key = "ls", .who = "schedule:x" },
            .skip = "schedule:x\tshell@host\tls",
        }, at, "0123456789abcdef".*);
        try it.shown.append(it.arena.allocator(), .{ .chat = 42, .thread = 0, .message = 7 });
        const done = try box.add(.{ .kind = "approval", .title = "shell: ls", .body = "shell: ls" }, at, "fedcba9876543210".*);
        box.close(done, .answered, .{ .key = "once", .at = at + 20, .via = .telegram });
        try box.save(at + 120);
    }
    var read: inbox_mod.Box = .init(t.allocator, t.io, path);
    defer read.deinit();
    try read.load("");
    const json = try inboxText(a, &read, true, at + 120);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, json, "\n"), '\n');
    var n: usize = 0;
    while (lines.next()) |l| {
        n += 1;
        try t.expect(std.mem.startsWith(u8, l, "{\"v\":1,"));
        for ([_][]const u8{ "\"token\"", "\"shown\"", "\"post\"", "\"grant\"", "\"skip\"", "\"private\"", "0123456789abcdef" }) |k| try t.expect(std.mem.indexOf(u8, l, k) == null);
    }
    try t.expectEqual(2, n);
    // without --json: what waits, a line each
    try t.expectEqualStrings("[1] delivery, main, 2 min: Three flats match.\n", try inboxText(a, &read, false, at + 120));
    try t.expect(badArgs(&.{"inbox"}) == null);
    try t.expect(badArgs(&.{ "inbox", "--json" }) == null);
    try t.expect(badArgs(&.{ "inbox", "x" }) != null);
    try t.expect(badArgs(&.{"audit"}) == null);
    try t.expect(badArgs(&.{ "audit", "--json", "--all" }) == null);
    try t.expect(badArgs(&.{ "audit", "--all", "--all" }) != null);
    try t.expect(badArgs(&.{ "audit", "x" }) != null);
    try t.expect(badArgs(&.{ "receipt", "12" }) == null);
    try t.expect(badArgs(&.{ "receipt", "12", "--out", "r.json" }) == null);
    try t.expect(badArgs(&.{ "receipt", "key" }) == null);
    try t.expect(badArgs(&.{ "receipt", "verify", "r.json" }) == null);
    try t.expect(badArgs(&.{ "receipt", "verify", "r.json", "--key", "abababababababababababababababababababababababababababababababab" }) == null);
    try t.expect(badArgs(&.{"receipt"}) != null);
    try t.expect(badArgs(&.{ "receipt", "x" }) != null);
    try t.expect(badArgs(&.{ "receipt", "12", "--out" }) != null);
    try t.expect(badArgs(&.{ "receipt", "key", "x" }) != null);
    try t.expect(badArgs(&.{ "case", "3", "record" }) == null);
    try t.expect(badArgs(&.{ "case", "3", "record", "--out", "c.json" }) == null);
    try t.expect(badArgs(&.{ "case", "verify", "c.json" }) == null);
    try t.expect(badArgs(&.{ "case", "3" }) != null);
    try t.expect(badArgs(&.{ "case", "0", "record" }) != null);
    try t.expect(badArgs(&.{ "case", "verify" }) != null);
    try t.expect(badArgs(&.{ "receipt", "verify" }) != null);
    try t.expect(badArgs(&.{ "receipt", "verify", "r.json", "--key", "abc" }) != null);
}

test "research_cli_args" {
    const ok = [_][]const []const u8{
        &.{ "research", "Why is the sky blue?" },
        &.{ "research", "Why is the sky blue?", "--minutes", "5" },
        &.{ "research", "--pages", "20", "q", "--minutes", "240" },
    };
    for (ok) |args| try t.expect(badArgs(args) == null);
    const bad = [_][]const []const u8{
        &.{"research"},
        &.{ "research", "" },
        &.{ "research", "  " },
        &.{ "research", "two", "words" },
        &.{ "research", "q", "--minutes" },
        &.{ "research", "q", "--minutes", "0" },
        &.{ "research", "q", "--minutes", "241" },
        &.{ "research", "q", "--pages", "1001" },
        &.{ "research", "q", "--pages", "x" },
        &.{ "research", "q", "--minutes", "5", "--minutes", "6" },
        &.{ "research", "q", "--engines", "x" },
    };
    for (bad) |args| try t.expectEqualStrings(research_usage, badArgs(args).?);
    const r = researchArgs(&.{ "q", "--pages", "7" }).?;
    try t.expectEqual(@as(?u32, 7), r.pages);
    try t.expectEqual(@as(?u32, null), r.minutes);
    try t.expectEqualStrings("q", r.question);
}

test "research_cli_runs_against_the_fake_server_and_writes_the_report" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const home = try testHome(&e);
    const c = try Core.open(t.allocator, t.io, home, .{ .omnigate = "og-key-for-tests", .search = "search-key-123" });
    defer c.close();
    c.research_loopback = true;
    try e.tmp.dir.writeFile(t.io, .{ .sub_path = "pages/sky.txt", .data = "Rayleigh scattering makes the daytime sky look blue to us. Sunsets look red because the light crosses much more air." });
    const sky = try std.fmt.allocPrint(a, "{s}/page/sky.txt", .{try e.url()});
    try e.tmp.dir.writeFile(t.io, .{ .sub_path = "search.json", .data = try std.fmt.allocPrint(a, "{{\"web\":{{\"results\":[{{\"title\":\"Sky\",\"url\":\"{s}\",\"description\":\"\"}}]}}}}", .{sky}) });
    const says = [_][]const u8{
        "{\"subs\":[{\"q\":\"Why is the sky blue?\",\"wordings\":[\"sky blue\"]}]}",
        "{\"claims\":[{\"sub\":1,\"text\":\"Scattering makes the sky blue.\",\"quote\":\"Rayleigh scattering makes the daytime sky look blue\"}],\"follow\":[]}",
        "{\"answer\":\"Scattering of sunlight makes the sky blue [1].\",\"findings\":[{\"sub\":1,\"text\":\"- Rayleigh scattering makes it blue [1].\"}],\"disagreements\":\"None found.\",\"gaps\":\"None.\"}",
    };
    for (says, 1..) |s, n| try e.script(@intCast(n), try std.fmt.allocPrint(a, "{{\"content\":[{{\"type\":\"text\",\"text\":{f}}}],\"stop_reason\":\"end_turn\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":3}}}}", .{std.json.fmt(s, .{})}));
    var app: App = .{ .gpa = t.allocator, .arena = a, .io = t.io, .env = undefined, .home = home };
    var stop: std.atomic.Value(bool) = .init(false);
    // what it says on stderr, kept instead
    var said: std.ArrayList(u8) = .empty;
    complain_to = &said;
    defer complain_to = null;
    const res = try researchOn(&app, c, researchArgs(&.{ "Why is the sky blue?", "--pages", "1", "--minutes", "3" }).?, &stop, null);
    try t.expectEqual(Exit.ok, res.exit);
    // the whole path, as stdout gives it
    try t.expect(std.fs.path.isAbsolute(res.path));
    try t.expect(std.mem.indexOf(u8, res.path, "documents/research/") != null and std.mem.endsWith(u8, res.path, ".md"));
    try t.expect(std.mem.indexOf(u8, said.items, "1 found, 1 read, 1 cited, 1 claims kept.") != null);
    try t.expectEqual(@as(u32, 1), c.cfg.research.pages);
    try t.expectEqual(@as(u32, 3), c.cfg.research.minutes);
    const report = try Io.Dir.cwd().readFileAlloc(t.io, res.path, a, .limited(1 << 20));
    try t.expect(std.mem.indexOf(u8, report, "# Research: Why is the sky blue?") != null);
    try t.expect(std.mem.indexOf(u8, report, "Scattering of sunlight makes the sky blue [1].") != null);
    try t.expect(std.mem.indexOf(u8, report, sky) != null);
}

test "research_cli_without_a_search_key_or_engine_fails" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const home = try testHome(&e);
    const c = try Core.open(t.allocator, t.io, home, .{ .omnigate = "og-key-for-tests" });
    defer c.close();
    var app: App = .{ .gpa = t.allocator, .arena = a, .io = t.io, .env = undefined, .home = home };
    var stop: std.atomic.Value(bool) = .init(false);
    var said: std.ArrayList(u8) = .empty;
    complain_to = &said;
    defer complain_to = null;
    const res = try researchOn(&app, c, researchArgs(&.{"q"}).?, &stop, null);
    try t.expectEqual(Exit.failed, res.exit);
    try t.expectEqualStrings("", res.path);
    try t.expect(std.mem.indexOf(u8, said.items, "research needs a web search") != null);
}

test "research_cli_a_model_error_with_a_report_written_exits_0" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const home = try testHome(&e);
    const c = try Core.open(t.allocator, t.io, home, .{ .omnigate = "og-key-for-tests", .search = "search-key-123" });
    defer c.close();
    c.research_loopback = true;
    try e.tmp.dir.writeFile(t.io, .{ .sub_path = "search.json", .data = "{\"web\":{\"results\":[]}}" });
    // no model answer is scripted: the stand-in answers 500, every time
    var app: App = .{ .gpa = t.allocator, .arena = a, .io = t.io, .env = undefined, .home = home };
    var stop: std.atomic.Value(bool) = .init(false);
    var said: std.ArrayList(u8) = .empty;
    complain_to = &said;
    defer complain_to = null;
    const res = try researchOn(&app, c, researchArgs(&.{ "Why is the sky blue?", "--minutes", "1" }).?, &stop, null);
    try t.expectEqual(Exit.ok, res.exit);
    try t.expect(std.fs.path.isAbsolute(res.path));
    const report = try Io.Dir.cwd().readFileAlloc(t.io, res.path, a, .limited(1 << 20));
    try t.expect(std.mem.indexOf(u8, report, "Stopped: a model request failed") != null);
    try t.expect(std.mem.indexOf(u8, said.items, "Stopped: a model request failed") != null);
}

test "research_first_signal_stops_the_run_a_second_cuts_the_write_and_a_third_is_left_to_end_it" {
    var stop: std.atomic.Value(bool) = .init(false);
    var hard: std.atomic.Value(bool) = .init(false);
    got_signal.store(0, .release);
    research_stop = &stop;
    research_hard = &hard;
    defer {
        research_stop = null;
        research_hard = null;
        got_signal.store(0, .release);
    }
    try t.expectEqual(@as(?ResearchSignal, null), researchTakesSignal());
    got_signal.store(2, .release);
    try t.expectEqual(@as(?ResearchSignal, .stop), researchTakesSignal());
    try t.expect(stop.load(.acquire) and !hard.load(.acquire));
    try t.expectEqual(@as(u32, 0), got_signal.load(.acquire));
    // the second: the write is cut, the plain report still written
    got_signal.store(2, .release);
    try t.expectEqual(@as(?ResearchSignal, .hard), researchTakesSignal());
    try t.expect(hard.load(.acquire));
    try t.expectEqual(@as(u32, 0), got_signal.load(.acquire));
    got_signal.store(2, .release);
    try t.expectEqual(@as(?ResearchSignal, null), researchTakesSignal());
    try t.expectEqual(@as(u32, 2), got_signal.load(.acquire));
}

test "research_cli_a_report_that_cannot_be_written_is_given_for_stdout" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const home = try testHome(&e);
    const c = try Core.open(t.allocator, t.io, home, .{ .omnigate = "og-key-for-tests", .search = "search-key-123" });
    defer c.close();
    c.research_loopback = true;
    try e.tmp.dir.writeFile(t.io, .{ .sub_path = "search.json", .data = "{\"web\":{\"results\":[]}}" });
    // documents/research is a file: nothing can be written under it
    try Io.Dir.cwd().createDirPath(t.io, try std.fs.path.join(a, &.{ c.workspace, "documents" }));
    try Io.Dir.cwd().writeFile(t.io, .{ .sub_path = try std.fs.path.join(a, &.{ c.workspace, "documents", "research" }), .data = "in the way" });
    var app: App = .{ .gpa = t.allocator, .arena = a, .io = t.io, .env = undefined, .home = home };
    var stop: std.atomic.Value(bool) = .init(false);
    var said: std.ArrayList(u8) = .empty;
    complain_to = &said;
    defer complain_to = null;
    const res = try researchOn(&app, c, researchArgs(&.{ "Why is the sky blue?", "--minutes", "1" }).?, &stop, null);
    try t.expectEqual(Exit.failed, res.exit);
    try t.expectEqualStrings("", res.path);
    try t.expect(std.mem.startsWith(u8, res.report, "# Research: Why is the sky blue?"));
    try t.expect(std.mem.indexOf(u8, said.items, "the report could not be written to documents/research: ") != null);
    try t.expect(std.mem.indexOf(u8, said.items, "it follows on stdout") != null);
}

test "research_cli_a_hard_stop_still_writes_harnesss_own_report" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const home = try testHome(&e);
    const c = try Core.open(t.allocator, t.io, home, .{ .omnigate = "og-key-for-tests", .search = "search-key-123" });
    defer c.close();
    c.research_loopback = true;
    try e.tmp.dir.writeFile(t.io, .{ .sub_path = "pages/sky.txt", .data = "Rayleigh scattering makes the daytime sky look blue to us. Sunsets look red because the light crosses much more air." });
    const sky = try std.fmt.allocPrint(a, "{s}/page/sky.txt", .{try e.url()});
    try e.tmp.dir.writeFile(t.io, .{ .sub_path = "search.json", .data = try std.fmt.allocPrint(a, "{{\"web\":{{\"results\":[{{\"title\":\"Sky\",\"url\":\"{s}\",\"description\":\"\"}}]}}}}", .{sky}) });
    const says = [_][]const u8{
        "{\"subs\":[{\"q\":\"Why is the sky blue?\",\"wordings\":[\"sky blue\"]}]}",
        "{\"claims\":[{\"sub\":1,\"text\":\"Scattering makes the sky blue.\",\"quote\":\"Rayleigh scattering makes the daytime sky look blue\"}],\"follow\":[]}",
    };
    for (says, 1..) |s, n| try e.script(@intCast(n), try std.fmt.allocPrint(a, "{{\"content\":[{{\"type\":\"text\",\"text\":{f}}}],\"stop_reason\":\"end_turn\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":3}}}}", .{std.json.fmt(s, .{})}));
    var app: App = .{ .gpa = t.allocator, .arena = a, .io = t.io, .env = undefined, .home = home };
    // both signals came: the write isn't sent, harness writes the claims kept
    var stop: std.atomic.Value(bool) = .init(false);
    var hard: std.atomic.Value(bool) = .init(true);
    var said: std.ArrayList(u8) = .empty;
    complain_to = &said;
    defer complain_to = null;
    const res = try researchOn(&app, c, researchArgs(&.{ "Why is the sky blue?", "--pages", "1" }).?, &stop, &hard);
    try t.expectEqual(Exit.ok, res.exit);
    try t.expectEqual(@as(u32, 2), e.server.modelRequests());
    const report = try Io.Dir.cwd().readFileAlloc(t.io, res.path, a, .limited(1 << 20));
    try t.expect(std.mem.indexOf(u8, report, "No answer was written: it was stopped.") != null);
    try t.expect(std.mem.indexOf(u8, report, "- Scattering makes the sky blue. [1]") != null);
}

test "start_notes_name_each_provider_in_use_without_its_key" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // harness init's settings, nothing stored: 0.3's two notes
    const d = try config.parse(a, config.defaults_ini);
    const ds = try model.Providers.resolve(a, config.providerSettings(d), model.no_keys);
    const dn = try startNotes(a, &ds, &.{ d.model.model, d.model.worker_model, d.model.memory_model });
    try t.expectEqual(2, dn.len);
    try t.expectEqualStrings("note: No omnigate key is stored: model calls are refused. Add it with harness secret add omnigate.", dn[0]);
    try t.expectEqualStrings("note: No omnigate address is set: model calls are refused. Set it with harness config set model.url URL.", dn[1]);
    // everything on openrouter: only its key is said
    const o = try config.parse(a, "[model]\nprovider = openrouter\nmodel = openrouter:deepseek/deepseek-chat\n");
    const os = try model.Providers.resolve(a, config.providerSettings(o), model.no_keys);
    const on = try startNotes(a, &os, &.{ o.model.model, o.model.worker_model, o.model.memory_model });
    try t.expectEqual(1, on.len);
    try t.expectEqualStrings("note: No openrouter key is stored: model calls are refused. Add it with harness secret add openrouter.", on[0]);
}

test "the_desks_note_of_a_provider_says_where_another_is_chosen" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try config.parse(a, "[model]\nmodel = mine:m\n[provider mine]\napi = openai\nurl = http://127.0.0.1:9\nkey = k1\n");
    const os = try model.Providers.resolve(a, config.providerSettings(o), model.no_keys);
    const on = try startNotes(a, &os, &.{o.model.model});
    try t.expectEqual(1, on.len);
    try t.expectEqualStrings("note: No mine key is stored: model calls are refused. Add it with harness secret add k1.", on[0]);
    // said in the desk's chat with where Settings has the provider
    try t.expectEqualStrings("No a key is stored: model calls are refused. Add it.\nThe provider is chosen in Settings, System.", try deskNotes(a, &.{"No a key is stored: model calls are refused. Add it."}));
    try t.expectEqualStrings("mcp.ini: line 3", try deskNotes(a, &.{"mcp.ini: line 3"}));
}

test "start_notes_name_the_private_models_provider_without_its_key" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try config.parse(a, "[model]\nurl = http://127.0.0.1:9\nprivate_model = openrouter:x/y\n");
    const ps = try model.Providers.resolve(a, config.providerSettings(p), model.no_keys);
    var buf: [4][]const u8 = undefined;
    const pn = try startNotes(a, &ps, config.modelValues(p, &buf));
    try t.expectEqual(2, pn.len);
    try t.expectEqualStrings("note: No openrouter key is stored: model calls are refused. Add it with harness secret add openrouter.", pn[1]);
}

test "a_voice_service_without_its_key_is_named_at_start" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const g = try config.parse(a, "[voice]\nprovider = groq\nmodel = whisper-large-v3-turbo\n[provider groq]\napi = openai\nurl = https://api.groq.com/openai/v1\n");
    const gs = try model.Providers.resolve(a, config.providerSettings(g), model.no_keys);
    try t.expectEqualStrings("note: No groq key is stored: voice notes are refused. Add it with harness secret add groq.", (try voiceStartNote(a, &gs, g.voice.provider)).?);
    // a local server needs none; no [voice], nothing to say
    const l = try config.parse(a, "[voice]\nprovider = whisper\nmodel = m\n[provider whisper]\napi = openai\nurl = http://127.0.0.1:8090/v1\nauth = none\n");
    const ls = try model.Providers.resolve(a, config.providerSettings(l), model.no_keys);
    try t.expect((try voiceStartNote(a, &ls, l.voice.provider)) == null);
    const d = try config.parse(a, "");
    const ds = try model.Providers.resolve(a, config.providerSettings(d), model.no_keys);
    try t.expect((try voiceStartNote(a, &ds, d.voice.provider)) == null);
}

test "a_sign_in_link_opens_where_there_is_a_desktop" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const link = "https://auth.example/authorize?a=1&b=2";
    try t.expectEqualStrings("url.dll,FileProtocolHandler", openerArgv(a, .windows, .{}, link).?[1]);
    try t.expectEqualStrings(link, openerArgv(a, .windows, .{}, link).?[2]);
    try t.expectEqualStrings("open", openerArgv(a, .macos, .{}, link).?[0]);
    try t.expectEqualStrings("xdg-open", openerArgv(a, .linux, .{ .display = true }, link).?[0]);
    // no display, a login over SSH, the owner's say: printed only
    try t.expect(openerArgv(a, .linux, .{}, link) == null);
    try t.expect(openerArgv(a, .macos, .{ .ssh = true }, link) == null);
    try t.expect(openerArgv(a, .windows, .{ .off = true }, link) == null);
    try t.expect(openerArgv(a, .windows, .{}, "file:///etc/passwd") == null);
    try t.expect(openerArgv(a, .windows, .{}, "https://a.example/x\" & calc") == null);
}

test "mcp_commands_take_their_arguments" {
    for ([_][]const []const u8{ &.{ "mcp", "add", "notes", "--", "npx", "-y", "notes-mcp" }, &.{ "mcp", "add", "notes", "--env", "A=b", "--secret", "TOKEN:notes", "--", "notes-mcp" }, &.{ "mcp", "add", "mine", "--url", "https://a.example/mcp", "--sign-in", "token" }, &.{ "mcp", "import", "claude_desktop_config.json" }, &.{ "mcp", "import", "x.json", "--replace" } }) |line| if (badArgs(line)) |why| {
        std.debug.print("{s}: {s}\n", .{ line[2], why });
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{ "mcp", "add", "notes", "--" }, &.{ "mcp", "add", "Notes", "--", "x" }, &.{ "mcp", "add", "notes", "x" }, &.{ "mcp", "add", "notes", "--env", "=b", "--", "x" }, &.{ "mcp", "add", "notes", "--secret", "TOKEN:Bad", "--", "x" }, &.{ "mcp", "add", "mine", "--url", "u", "--", "x" }, &.{ "mcp", "add", "mine", "--url", "https://a.example/mcp", "--env", "A=b" }, &.{ "mcp", "import" }, &.{ "mcp", "import", "a", "b" } }) |line|
        try std.testing.expect(badArgs(line) != null);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const aa = addArgs(arena.allocator(), &.{ "add", "notes", "--env", "A=b=c", "--", "notes-mcp", "--flag" }) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings("A", aa.env[0].name);
    try t.expectEqualStrings("b=c", aa.env[0].value);
    try t.expectEqual(2, aa.argv.len);
    for ([_][]const []const u8{ &.{ "mcp", "list" }, &.{ "mcp", "login", "atlassian" }, &.{ "mcp", "logout", "my_server-2" } }) |line| if (badArgs(line)) |why| {
        std.debug.print("{s}: {s}\n", .{ line[1], why });
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{"mcp"}, &.{ "mcp", "list", "x" }, &.{ "mcp", "login" }, &.{ "mcp", "logout" }, &.{ "mcp", "login", "--x" }, &.{ "mcp", "login", "a", "b" }, &.{ "mcp", "login", "Bad" }, &.{ "mcp", "login", "a__b" }, &.{ "mcp", "add", "x" }, &.{ "mcp", "logout", "" } }) |line|
        try std.testing.expect(badArgs(line) != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "mcp list") != null);
}

test "connect_and_disconnect_take_their_arguments" {
    for ([_][]const []const u8{ &.{"connect"}, &.{ "connect", "notion" }, &.{ "connect", "mine", "--url", "https://a.example/mcp" }, &.{ "connect", "mine", "--url", "https://a.example/mcp", "--sign-in", "none" }, &.{ "connect", "mine", "--sign-in", "token", "--url", "https://a.example/mcp" }, &.{ "connect", "gmail", "--client-id", "1234-abc.apps.googleusercontent.com" }, &.{ "disconnect", "notion" } }) |line| if (badArgs(line)) |why| {
        std.debug.print("{s}: {s}\n", .{ line[0], why });
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{ "connect", "Notion" }, &.{ "connect", "a__b" }, &.{ "connect", "notion", "extra" }, &.{ "connect", "mine", "--url" }, &.{ "connect", "mine", "--sign-in", "none" }, &.{ "connect", "mine", "--url", "u", "--sign-in", "maybe" }, &.{ "connect", "mine", "--url", "u", "--url", "v" }, &.{"disconnect"}, &.{ "disconnect", "a", "b" }, &.{ "disconnect", "--x" }, &.{ "connect", "gmail", "--client-id", "a b" }, &.{ "connect", "gmail", "--client-id", "x\nmoney = y" }, &.{ "connect", "mine", "--url", "https://a.example/mcp", "--client-id", "c1" }, &.{ "connect", "mine", "--url", "https://a.example/mcp\nlogin = oauth" } }) |line|
        try std.testing.expect(badArgs(line) != null);
    const c = connectArgs(&.{ "mine", "--url", "https://a.example/mcp", "--sign-in", "token" }).?;
    try std.testing.expectEqualStrings("mine", c.name);
    try std.testing.expectEqualStrings("https://a.example/mcp", c.url);
    try std.testing.expectEqual(connectors.SignIn.token, c.sign_in);
    try std.testing.expect(std.mem.indexOf(u8, usage, "connect [NAME]") != null);
}

test "mcp_list_says_each_servers_kind_sign_in_and_tools" {
    var e: model.TestEnv = undefined;
    try e.init();
    defer e.deinit();
    const a = e.arena.allocator();
    const st: store_mod.Store = .{ .dir = try std.fs.path.join(a, &.{ e.dir, "secrets" }) };
    try st.put(t.io, "webtok", "mcp-test-token-1");
    const home = try std.fs.path.join(a, &.{ e.dir, "home" });
    const fake = try Io.Dir.cwd().realPathFileAlloc(t.io, build_options.fake_path, a);
    const text = try std.fmt.allocPrint(a,
        \\[prog]
        \\command = "{s}" --mcp
        \\[needs]
        \\command = "{s}" --mcp
        \\secret = KEY_ONE:webtok, KEY_TWO:nothere, KEY_THREE:webtok
        \\[web]
        \\url = {s}/mcp/token
        \\token = webtok
        \\[nokey]
        \\url = {s}/mcp/token
        \\token = missing
        \\[cloud]
        \\url = {s}/mcp/signin
        \\login = oauth
        \\[gone]
        \\url = http://127.0.0.1:1/mcp
        \\
    , .{ fake, fake, try e.url(), try e.url(), try e.url() });
    const out = try mcpListText(t.allocator, a, t.io, try mcp.parseConfig(a, text), .{
        .store = st,
        .home = home,
        .path_var = "/usr/bin:/bin",
        .home_var = "/tmp",
        .system_vars = &.{},
    });
    for ([_][]const u8{
        "prog (program): 3 tools\n  prog/echo  Echo text back.\n  prog/fail  Always fails.\n  prog/sleep  Wait ms milliseconds.\n",
        "web (token webtok, stored): 3 tools\n  web/echo  Echo text back.\n",
        "nokey (token missing, not stored): harness secret add missing\n",
        "needs (program): secret nothere is not stored: harness secret add nothere\n",
        "cloud (sign-in, not signed in): harness mcp login cloud\n",
        "gone (url): not reached: gone could not be reached (ConnectFailed)\n",
    }) |want| {
        if (std.mem.indexOf(u8, out, want) == null) std.debug.print("not in:\n{s}\nwanted:\n{s}\n", .{ out, want });
        try std.testing.expect(std.mem.indexOf(u8, out, want) != null);
    }
    // in mcp.ini's order, and nothing secret in it
    try std.testing.expect(std.mem.indexOf(u8, out, "prog").? < std.mem.indexOf(u8, out, "gone").?);
    try std.testing.expect(std.mem.indexOf(u8, out, "mcp-test-token-1") == null);
}

test "harness_goal_takes_list_and_run" {
    for ([_][]const []const u8{ &.{ "goal", "list" }, &.{ "goal", "run", "zig-018" } }) |line| if (badArgs(line)) |why| {
        std.debug.print("{s}: {s}\n", .{ line[1], why });
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{"goal"}, &.{ "goal", "list", "x" }, &.{ "goal", "run" }, &.{ "goal", "run", "-x" }, &.{ "goal", "run", "a", "b" }, &.{ "goal", "add", "x" }, &.{ "goal", "rm", "x" } }) |line|
        try std.testing.expectEqualStrings(goal_usage, badArgs(line).?);
}

test "harness_trigger_takes_list_test_and_run" {
    for ([_][]const []const u8{ &.{ "trigger", "list" }, &.{ "trigger", "test", "btc" }, &.{ "trigger", "run", "btc" }, &.{ "trigger", "add", "card.ini" }, &.{ "trigger", "add", "https://garage.example/c.ini", "--yes" } }) |line| if (badArgs(line)) |why| {
        std.debug.print("{s}: {s}\n", .{ line[1], why });
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{"trigger"}, &.{ "trigger", "list", "x" }, &.{ "trigger", "go", "x" }, &.{ "trigger", "test" }, &.{ "trigger", "run", "-x" }, &.{ "trigger", "run", "a", "b" }, &.{ "trigger", "add" }, &.{ "trigger", "add", "--yes" }, &.{ "trigger", "add", "a", "b" }, &.{ "trigger", "add", "a", "--yes", "x" } }) |line|
        try std.testing.expect(badArgs(line) != null);
}


test "harness_workflow_takes_list_check_start_stop" {
    for ([_][]const []const u8{ &.{ "workflow", "list" }, &.{ "workflow", "check", "x.wf" }, &.{ "workflow", "start", "hello" }, &.{ "workflow", "start", "hello", "some", "text" }, &.{ "workflow", "stop", "hello#1" }, &.{ "workflow", "stop", "hello" } }) |line| if (badArgs(line)) |why| {
        std.debug.print("{s}: {s}\n", .{ line[1], why });
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{"workflow"}, &.{ "workflow", "list", "x" }, &.{ "workflow", "go" }, &.{ "workflow", "check" }, &.{ "workflow", "start" }, &.{ "workflow", "stop" }, &.{ "workflow", "stop", "a", "b" }, &.{ "workflow", "start", "-x" } }) |line|
        try std.testing.expect(badArgs(line) != null);
}

test "import_takes_its_options" {
    for ([_][]const []const u8{
        &.{ "import", "hermes" },
        &.{ "import", "hermes", "--dry-run" },
        &.{ "import", "hermes", "--from", "/x", "--profile", "work", "--yes", "--bundled" },
    }) |line| if (badArgs(line)) |why| {
        std.debug.print("{s}: {s}\n", .{ line[1], why });
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{"import"}, &.{ "import", "openclaw" }, &.{ "import", "hermes", "--from" }, &.{ "import", "hermes", "--profile", "--yes" }, &.{ "import", "hermes", "--fast" }, &.{ "import", "hermes", "--from", "a", "--from", "b" } }) |line|
        try std.testing.expect(badArgs(line) != null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "import hermes [--from DIR] [--profile NAME] [--dry-run] [--yes] [--bundled]") != null);
}

test "harness_setup_takes_export_and_import" {
    for ([_][]const []const u8{ &.{ "setup", "export" }, &.{ "setup", "export", "mine.harness-setup.json" }, &.{ "setup", "import", "mine.harness-setup.json" }, &.{ "setup", "import", "mine.harness-setup.json", "--yes" }, &.{ "setup", "import", "--yes", "mine.harness-setup.json" } }) |line| if (badArgs(line)) |why| {
        std.debug.print("{s}: {s}\n", .{ line[1], why });
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{"setup"}, &.{ "setup", "home" }, &.{ "setup", "import" }, &.{ "setup", "import", "--yes" }, &.{ "setup", "import", "a", "b" }, &.{ "setup", "export", "a", "b" }, &.{ "setup", "export", "--yes" }, &.{ "setup", "import", "a", "--dry-run" } }) |line|
        try std.testing.expectEqualStrings(setup_usage, badArgs(line).?);
    try std.testing.expect(std.mem.indexOf(u8, usage, "setup export [FILE]") != null and std.mem.indexOf(u8, usage, "setup import FILE [--yes]") != null);
    // --home may come anywhere, as for every command
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const cli = try parseCli(arena.allocator(), &.{ "setup", "import", "x.json", "--home", "/h", "--yes" });
    try t.expectEqualStrings("/h", cli.home.?);
    try t.expect(badArgs(cli.args) == null);
}

test "init_notices_a_hermes_setup" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try tmp.dir.createDirPath(t.io, "h");
    try env.put("HERMES_HOME", try tmp.dir.realPathFileAlloc(t.io, "h", a));
    // an empty folder is no setup
    try t.expect(@import("hermes_import.zig").noticeFor(t.io, a, &env) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "h/config.yaml", .data = "model: x\n" });
    const said = @import("hermes_import.zig").noticeFor(t.io, a, &env).?;
    try t.expect(std.mem.indexOf(u8, said, "To see what would come over: harness import hermes --dry-run") != null);
    var none = std.process.Environ.Map.init(a);
    try none.put("HOME", try tmp.dir.realPathFileAlloc(t.io, ".", a));
    try t.expect(@import("hermes_import.zig").noticeFor(t.io, a, &none) == null);
}

test "skill_takes_its_commands" {
    for ([_][]const []const u8{ &.{ "skill", "list" }, &.{ "skill", "add", "o/r", "--yes" }, &.{ "skill", "show", "x" }, &.{ "skill", "update" }, &.{ "skill", "update", "x", "--force" }, &.{ "skill", "rm", "x" } }) |line| if (badArgs(line)) |why| {
        std.debug.print("{s}: {s}\n", .{ line[1], why });
        return error.TestUnexpectedResult;
    };
    for ([_][]const []const u8{ &.{"skill"}, &.{ "skill", "add" }, &.{ "skill", "remove", "x" }, &.{ "skill", "list", "--yes" } }) |line| try std.testing.expect(badArgs(line) != null);
    for ([_][]const u8{ "skill add SOURCE [--skill NAME] [--yes]", "skill list | show NAME | rm NAME", "skill update [NAME] [--force] [--yes]" }) |l| try std.testing.expect(std.mem.indexOf(u8, usage, l) != null);
}

test "run_says_why_the_desk_is_the_only_way_in" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("Telegram is off. The desk is the only way in.", (try deskAlone(a, false, "telegram", true, true)).start);
    try t.expectEqualStrings("No bot token is stored under \"bot\", so Telegram is off. The desk is the only way in.", (try deskAlone(a, true, "bot", true, true)).start);
    // no desk server either: one line, naming what to turn on
    const off = try deskAlone(a, false, "telegram", false, false);
    try t.expectEqualStrings("Telegram is off and so is the desk's server: turn on [apps] on in config.ini (or [chat] telegram, with a bot token)", off.fail.?);
    const none = try deskAlone(a, true, "telegram", false, false);
    try t.expectEqualStrings("no bot token is stored under \"telegram\" and the desk's server is off: turn on [apps] on in config.ini, or run: harness secret add telegram", none.fail.?);
    const broke = try deskAlone(a, true, "telegram", true, false);
    try t.expectEqualStrings("no bot token is stored under \"telegram\" and the desk's server didn't start (see above): fix that, or run: harness secret add telegram", broke.fail.?);
    try t.expect((try deskAlone(a, true, "telegram", true, true)).fail == null);
}

test "config_takes_set_and_get_with_their_keys" {
    try t.expect(configArgs(&.{ "set", "model.url", "https://a.example" }) != null);
    try t.expect(configArgs(&.{ "set", "provider", "local.url", "https://a.example" }) != null);
    try t.expect(configArgs(&.{ "set", "provider local.url", "https://a.example", "model.provider", "local" }) != null);
    try t.expect(configArgs(&.{ "get", "provider", "local.url" }) != null);
    try t.expect(configArgs(&.{ "get", "model.url" }) != null);
    try t.expect(configArgs(&.{ "set", "model.url" }) == null);
    try t.expect(configArgs(&.{ "get", "model.url", "x" }) == null);
    try t.expect(configArgs(&.{ "show", "model.url" }) == null);
    try t.expect(configArgs(&.{"set"}) == null);
    try t.expect(badArgs(&.{ "config", "get" }) != null);
    try t.expect(badArgs(&.{ "config", "get", "chat.utc_offset" }) == null);
}
