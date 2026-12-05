//! The instance's settings: config.ini (models and providers, chat,
//! limits, memory, voice notes, quiet hours), briefs.ini (topics and their sources) and tasks.ini
//! (scheduled instructions). All three are small INI files: `[section]`,
//! `key = value`, comments after `;` or `#`.
const std = @import("std");
const conversations = @import("conversations.zig");
const agents = @import("agents.zig");
const model = @import("model.zig");
const mcp = @import("mcp.zig");
const triggers = @import("triggers.zig");
const alerts = @import("alerts.zig");
const route = @import("route.zig");

pub const Error = error{ BadConfig, OutOfMemory };

/// What `parse` refuses besides a bad line: the `[provider NAME]`
/// sections' problems, which `reason` says.
pub const ParseError = Error || error{ BadProvider, BadHeader, ProviderNeedsApiAndUrl, UnknownProvider, BadVoice, BadVoiceAgent, BadDesk, SpeechOnlyModel, BadPrivateModel, BadProxy, BadClient, BadWorker, BadMedia, BadRoute, BadRoutePlace, BadKeeper };

pub const Config = struct {
    model: Model = .{},
    search: Search = .{},
    chat: Chat = .{},
    limits: Limits = .{},
    memory: Memory = .{},
    agents: Agents = .{},
    jobs: Jobs = .{},
    errands: Errands = .{},
    browser: Browser = .{},
    media: Media = .{},
    money: Money = .{},
    apps: Apps = .{},
    inbox: Inbox = .{},
    triggers: Triggers = .{},
    workflows: Workflows = .{},
    voice: Voice = .{},
    butler: Butler = .{},
    voice_agent: VoiceAgent = .{},
    mail: Mail = .{},
    desk: Desk = .{},
    proxy: Proxy = .{},
    /// The `[client NAME]` sections, in the order their names first
    /// appear (not a section of its own: `parse` reads them apart).
    clients: []const Client = &.{},
    /// The `[worker NAME]` sections: outside harnesses that do the runs
    /// of the definitions naming them.
    workers: []const Worker = &.{},
    /// The `[provider NAME]` sections, in the order their names first
    /// appear (not a section of its own: `parse` reads them apart).
    providers: []const model.Section = &.{},
    /// The `[route]` section: the places model calls go to and the rules
    /// that pick one (route.zig). No place: nothing is routed. Read apart
    /// by `parse`; edited in the file, not with `harness config set`.
    route: route.Table = .{},
    /// `[chat] utc_offset = auto`: the computer's zone at each use (the
    /// core sets `chat.utc_offset` from it: Core.refreshLocalTime). Not a
    /// section of its own.
    utc_auto: bool = false,

    pub const Model = struct {
        /// The provider of a model value that names none: a preset or a
        /// `[provider NAME]` section.
        provider: []const u8 = "omnigate",
        /// omnigate's address; empty until the owner sets it (no default,
        /// so the key never goes to whatever happens to listen there).
        url: []const u8 = "",
        model: []const u8 = "claude-sonnet",
        memory_model: []const u8 = "claude-haiku",
        /// Route for helpers started with `delegate`.
        worker_model: []const u8 = "claude-haiku",
        /// The model of private conversations (`/private on`), as
        /// PROVIDER:MODEL; "": the same models as elsewhere.
        private_model: []const u8 = "",
        key: []const u8 = "omnigate",
        max_tokens: u32 = 32000,
    };
    pub const Search = struct {
        url: []const u8 = "https://api.search.brave.com",
        key: []const u8 = "search",
    };
    pub const Chat = struct {
        telegram: bool = true,
        token: []const u8 = "telegram",
        api: []const u8 = "https://api.telegram.org",
        /// Minutes east of UTC.
        utc_offset: i32 = 0,
    };
    pub const Limits = struct {
        steps_per_turn: u32 = 100,
        turn_seconds: u32 = 600,
        tool_output_bytes: u32 = 16384,
        conversation_bytes: u32 = 600000,
        /// The model's context window (tokens): a conversation whose last
        /// request used over 70% of it is compacted after its turn, and a
        /// request estimated over it is cut down before it is sent.
        context_tokens: u32 = 200000,
        concurrent_runs: u32 = 2,
        approval_seconds: u32 = 600,
        /// Posts one run may make with `send`; the next is refused.
        sends_per_run: u32 = 10,
        /// Posts to one conversation in an hour, all runs and replies
        /// counted; past it they are logged, not sent.
        sends_per_hour: u32 = 60,
        /// Snapshots of folders, all together, at most (MiB).
        snapshot_mb: u32 = 5120,
        /// MCP tools sent whole with each request, at most; past it the
        /// model finds them with `find_tools` (and never more than 128
        /// tools in all go in one request).
        mcp_tools_inline: u32 = 40,
    };
    pub const Memory = struct {
        auto: bool = true,
        top_size: u32 = 20,
        /// Summaries by day, week and month (long memory): one small model
        /// call per active conversation a day.
        summaries: bool = true,
        /// Their model; "": `[model] memory_model`.
        summary_model: []const u8 = "",
        /// The model that reads memory and answers questions about it, as
        /// PROVIDER:MODEL at a provider with an own place in `[route]`;
        /// "": runs read memory themselves.
        keeper: []const u8 = "",
        /// The longest answer of the keeper's handed to a run's model.
        keeper_bytes: u32 = 600,
        /// Questions one run may put to the keeper.
        keeper_asks: u32 = 5,
    };
    /// Helpers started with `delegate`.
    pub const Agents = struct {
        /// Most helpers running at once, in the whole process.
        parallel: u32 = 4,
        steps: u32 = 40,
        /// Input tokens one helper may use, summed over its calls.
        tokens: u32 = 150000,
        answer_bytes: u32 = 4000,
    };
    /// A whole errand (errands.zig): how many people one may contact.
    pub const Errands = struct {
        /// Contacts one errand makes (`/errand N contacts K` raises one's).
        contacts: u32 = 8,
        /// Contacts all errands make in a day.
        contacts_per_day: u32 = 6,
    };
    /// Jobs: `delegate`'s tasks for later (jobs.zig).
    pub const Jobs = struct {
        /// Most jobs running at once (they also take the background slots
        /// tasks use).
        at_once: u32 = 3,
        /// Most jobs waiting or running; past it a new one is refused.
        waiting: u32 = 20,
        /// A job's time, model calls and input tokens, unless its
        /// definition says.
        seconds: u32 = 3600,
        steps: u32 = 40,
        tokens: u32 = 600000,
        answer_bytes: u32 = 8000,
        /// How long a worker's question waits for its answer.
        ask_seconds: u32 = 600,
        /// Days a finished job is kept.
        keep_days: u32 = 30,
    };
    pub const Browser = struct {
        /// Chrome or Chromium; empty: look in the usual places.
        path: []const u8 = "",
        seconds: u32 = 30,
    };
    /// What the `download` tool works with (README: Media).
    pub const Media = struct {
        /// yt-dlp; empty: next to harness, then on PATH.
        ytdlp: []const u8 = "",
        /// ffmpeg; empty: on PATH.
        ffmpeg: []const u8 = "",
        /// Where files land: a folder in the workspace.
        dir: []const u8 = "media",
        /// Most one file may be, in MiB.
        max_mb: u32 = 200,
        /// Tallest picture asked for.
        max_height: u32 = 1080,
        /// Longest one call may take.
        seconds: u32 = 900,
        /// A cookies.txt handed to yt-dlp; empty: none.
        cookies: []const u8 = "",
        /// A browser whose cookie store yt-dlp reads; empty: none.
        cookies_from_browser: []const u8 = "",
        /// gallery-dl, for photo posts and galleries; empty: next to
        /// harness, then on PATH.
        gallerydl: []const u8 = "",
        /// Most files one call may save.
        max_items: u32 = 10,
    };
    /// For MCP tools listed under `money =` in mcp.ini. Caps are in the
    /// units of the tool's amount field; 0 means no cap.
    pub const Money = struct {
        max_per_call: u32 = 0,
        max_per_day: u32 = 0,
        /// What automation (unattended runs) may spend without asking, in
        /// the tool's amount units, counted apart from the owner's own
        /// spending; 0: limits nothing on its own. Automation spends only
        /// while one of them is above 0.
        budget_per_day: u32 = 0,
        budget_per_month: u32 = 0,
        /// Money calls in scheduled runs, without asking, within the caps
        /// and the budget (on: with no budget nothing moves).
        scheduled: bool = true,
        /// Runs a trigger starts follow `scheduled` (on) or never move
        /// money (off).
        triggers: bool = true,
        /// Agent steps of workflows follow `scheduled` (on) or never move
        /// money (off); a tool step's money call is asked every time
        /// either way.
        workflows: bool = true,
        /// Runs an app starts follow `scheduled` (on) or never move money
        /// (off: the owner has not decided yet); an app's own acts never.
        apps: bool = false,
    };
    /// The app server (gap 8): apps shown in your browser.
    pub const Apps = struct {
        on: bool = true,
        /// The desk app finds harness here; 0: one is picked at the next
        /// start and written (a taken one moves to the next of ten).
        port: u32 = 0,
        /// How long one act an app asks for may take, its question included.
        act_seconds: u32 = 120,
        /// Runs an app may start in an hour.
        runs_per_hour: u32 = 20,
    };
    /// What waits for the owner (state/inbox).
    pub const Inbox = struct {
        /// Questions and approvals of runs open at once; one more waits
        /// for a place until its turn ends.
        questions: u32 = 20,
        /// Minutes after midnight (owner's time) of the daily reminder of
        /// items open over 12 hours; null: off.
        remind: ?u16 = 9 * 60,
    };
    /// Event triggers (triggers.ini).
    pub const Triggers = struct {
        /// The model of `check =` lines; "": `[model] worker_model`.
        check_model: []const u8 = "",
        /// Check questions a day, all triggers together.
        checks_per_day: u32 = 200,
        /// Runs triggers start, all of them together.
        runs_per_hour: u32 = 20,
        runs_per_day: u32 = 100,
        /// Events waiting per trigger; past it the trigger pauses.
        queue: u32 = 200,
    };
    /// Workflows (workflows/NAME.wf).
    pub const Workflows = struct {
        /// Instances going at once, all workflows together; past it a
        /// start is refused.
        instances: u32 = 50,
        /// Agent steps a day, all workflows together; past it they wait
        /// for the next day.
        agent_steps_per_day: u32 = 100,
    };
    /// Voice notes in Telegram: transcribed by an OpenAI-compatible
    /// `/audio/transcriptions` of a provider.
    pub const Voice = struct {
        /// A preset or a `[provider NAME]` whose api is openai; "": off.
        provider: []const u8 = "",
        /// The transcription model (`whisper-large-v3-turbo` at Groq).
        model: []const u8 = "",
        /// The language spoken, as its ISO 639-1 code; "": the service
        /// finds it.
        language: []const u8 = "",
        /// A speaker on this computer (`here`): lines are said on the
        /// system's current sound output, in `[desk] speak`'s voice
        /// (here.zig).
        here: bool = false,
        /// The program that plays the audio file, its words split as
        /// mcp.ini's `command`, the file added last; "": the system's own
        /// (afplay; pw-play, paplay or aplay; PowerShell).
        player: []const u8 = "",
    };
    /// MCP for other agents on this machine, through the gate (README:
    /// MCP, "For other agents").
    pub const Proxy = struct {
        /// 127.0.0.1 or [::1] and a port (`parseLoopback`); `off`: no
        /// proxy. It runs with `harness run` while a client's token is
        /// stored.
        listen: []const u8 = "127.0.0.1:8766",
    };
    /// An outside agent the proxy serves: a `[client NAME]` section.
    pub const Client = struct {
        name: []const u8,
        /// The stored secret its bearer token must be (`client-NAME`
        /// when the section names none).
        token: []const u8,
        /// mcp.ini's servers it may reach; none: it sees no tools.
        servers: []const []const u8 = &.{},
        /// Whether it may call tools that move money (asked every time).
        money: bool = false,
    };
    /// How harness talks to a worker.
    pub const WorkerKind = enum {
        /// The Agent Client Protocol on the program's stdin and stdout.
        acp,
        /// A member of an Epeaky den, already running somewhere: a job is
        /// a task given to it there, through the MCP server that is
        /// harness's own membership (epeaky-mcp).
        den,
    };
    /// An outside harness harness starts as a worker: a `[worker NAME]`
    /// section. It signs in itself, in a home of its own
    /// (`state/workers/NAME/home`); harness gives it no key.
    pub const Worker = struct {
        name: []const u8,
        kind: WorkerKind = .acp,
        /// The program and its arguments, as for an MCP server.
        command: []const u8 = "",
        /// The command that signs the program in (`grok login`), run by
        /// `harness worker login NAME` in the worker's own home; "": the
        /// owner starts the program there themselves.
        login: []const u8 = "",
        /// The worker's own sign-in method harness asks it to use when it
        /// wants one named (an id it lists: `/worker check NAME` shows
        /// them); "": none is asked for.
        auth: []const u8 = "",
        /// The worker's mode every session is put in (one of its own:
        /// for Claude Code `default`, which asks before it acts); "": as
        /// the worker starts.
        mode: []const u8 = "",
        /// Its program runs inside the sandbox of its definition's
        /// environment (which needs `network = on`, and `read =` for the
        /// program's own folder); off: it runs as harness does.
        sandbox: bool = false,
        /// The most one job may cost, in the worker's own count and
        /// currency (what it reports for its session); 0: no bound.
        max_cost: f64 = 0,
        /// `kind = den`: mcp.ini's server that is harness's membership of
        /// the den, the room tasks are given in, and the member they are for.
        server: []const u8 = "",
        room: []const u8 = "",
        to: []const u8 = "",
    };
    /// Home Assistant's conversation agent: speech in the house, answered
    /// by harness (README: Home Assistant's voice).
    pub const VoiceAgent = struct {
        /// An IP address of this machine and a port (`parseListen`); `off`:
        /// no listener. It runs with `harness run` while the token is stored.
        listen: []const u8 = "127.0.0.1:8765",
        /// The stored secret Home Assistant's API key must be.
        token: []const u8 = "ha-agent",
        /// A spoken answer's time, 5 to 60 s.
        seconds: u32 = 20,
        /// Its model (PROVIDER:MODEL as anywhere); "": the chat's.
        model: []const u8 = "",
        /// After a question asked back in a room, the answer's time, 5 to
        /// 120 s; 0: no question is asked back.
        ask_seconds: u32 = 30,
    };
    /// Mail (the email spec): the butler's own address is conversation
    /// `email`; `owner` says whose mail there is a message.
    pub const Mail = struct {
        /// The owner's addresses, comma-separated: only their mail to the
        /// butler's address starts a turn. "": the email conversation is off.
        owner: []const u8 = "",
        /// mailmcp's section in mcp.ini.
        server: []const u8 = "mail",
        /// The mail file's sections: the butler's own mailbox, the owner's.
        butler: []const u8 = "butler",
        mine: []const u8 = "mine",
        /// mailmcp's program for /setup mail; "": next to harness, else on PATH.
        mailmcp: []const u8 = "",
        /// When the day's line about others' mail to the butler comes
        /// (HH:MM, the owner's time).
        others_at: []const u8 = "18:00",
    };
    /// The desk (harness's own window): what it shows and says.
    pub const Desk = struct {
        /// Telegram gets a quiet echo of what you type on the desk.
        echo: bool = true,
        /// The avatar: a folder of `avatars/` (`butler` is built in).
        avatar: []const u8 = "butler",
        /// Replies read aloud: off, browser (the system's voice), or a
        /// provider that can speak (`speakApi`).
        speak: []const u8 = "off",
        /// The provider's speech model and voice; "": its kind's default
        /// (voice.speakDefaults).
        speak_model: []const u8 = "",
        speak_voice: []const u8 = "",
        /// The window's colours: the system's choice, bright or dark.
        theme: Theme = .system,
        /// The avatar: large above the chat, or small in the window's
        /// lower right corner, the chat taking the room.
        avatar_size: Size = .large,

        pub const Theme = enum { system, bright, dark };
        pub const Size = enum { large, small };
    };
    /// The butler's manners.
    pub const Butler = struct {
        /// Quiet hours, the owner's time: posts of runs nobody waits on
        /// are held for a digest at their end; null: off until set.
        quiet: ?Quiet = null,
        /// homemcp's and carcloud's programs for /setup; "": next to
        /// harness, else on PATH.
        homemcp: []const u8 = "",
        carcloud: []const u8 = "",
        /// `escalate = 5m anna, 15m piotr`: an urgent alert nobody
        /// acknowledged goes to these members in turn (a trigger's or a
        /// workflow's own `escalate` replaces it); none: to no one.
        escalate: []const alerts.Step = &.{},
        /// calmcp's, for /setup calendar; the same.
        calmcp: []const u8 = "",
        /// Minutes before an event with a place that the diary says it
        /// is time to leave ("30m", "1h", "1h30m").
        travel: u32 = 30,
        /// A maps MCP server's travel-time tool, SERVER/TOOL; "": none
        /// (`travel` for every event).
        maps: []const u8 = "",
        /// °C: below this at the car (its own reading), the warm-car
        /// routine asks to warm it before a morning leave-by.
        warm_below: f64 = 5,
        /// After it (the owner's time), the owner's first message of the
        /// night gets one gentle line; null: off.
        bedtime: ?u16 = null,
        /// The evening message's time (the owner's); null: off.
        evening: ?u16 = null,
        /// Away mode: everyone out this many minutes and it comes on.
        away_after: u32 = 12 * 60,
        /// The heating while away, and to come home to, °C (10 to 28).
        away_temp: u32 = 17,
        home_temp: u32 = 21,
        /// Minutes before a flight to be at the airport (the leave-by
        /// comes this much earlier, and the way there before it).
        airport: u32 = 120,
        /// A flight-status MCP server's tool, SERVER/TOOL; "": none (no
        /// status is ever claimed).
        flight_status: []const u8 = "",
    };
};

/// Quiet hours: minutes after midnight, the owner's time; `start` is in
/// them, `end` is not; they may go past midnight.
pub const Quiet = struct {
    start: u16,
    end: u16,

    /// Whether minute `m` of the day (the owner's time) is in them.
    pub fn inside(q: Quiet, m: u16) bool {
        if (q.start < q.end) return m >= q.start and m < q.end;
        return m >= q.start or m < q.end;
    }
};

/// "22:00-07:00" (spaces and an en dash too) → quiet hours.
pub fn parseQuiet(v: []const u8) error{BadQuiet}!Quiet {
    const dash = std.mem.indexOf(u8, v, "–") orelse std.mem.indexOfScalar(u8, v, '-') orelse return error.BadQuiet;
    const width: usize = if (std.mem.startsWith(u8, v[dash..], "–")) "–".len else 1;
    const start = parseClock(std.mem.trim(u8, v[0..dash], " \t")) catch return error.BadQuiet;
    const end = parseClock(std.mem.trim(u8, v[dash + width ..], " \t")) catch return error.BadQuiet;
    if (start == end) return error.BadQuiet;
    return .{ .start = start, .end = end };
}

/// "22:00-07:00", as /quiet and the files write quiet hours.
pub fn formatQuiet(buf: *[16]u8, q: Quiet) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}-{d:0>2}:{d:0>2}", .{ q.start / 60, q.start % 60, q.end / 60, q.end % 60 }) catch "";
}

/// One `key = value` line, with the section it is in.
pub const Line = struct { section: []const u8, key: []const u8, value: []const u8, n: usize };

/// Splits INI text into its lines; section headers become the `section` of
/// what follows. Lines that are neither are an error.
pub fn lines(arena: std.mem.Allocator, text: []const u8) Error![]Line {
    var out: std.ArrayList(Line) = .empty;
    var section: []const u8 = "";
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |raw| {
        n += 1;
        const line = std.mem.trim(u8, stripComment(raw), " \t\r");
        if (line.len == 0) continue;
        if (line[0] == '[') {
            if (line[line.len - 1] != ']') return error.BadConfig;
            section = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (section.len == 0) return error.BadConfig;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.BadConfig;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        if (key.len == 0) return error.BadConfig;
        try out.append(arena, .{ .section = section, .key = key, .value = std.mem.trim(u8, line[eq + 1 ..], " \t"), .n = n });
    }
    return out.items;
}

/// A comment starts at `;` or `#` at the start of a line or after a space,
/// so URLs with `#` fragments and values like `a;b` survive.
pub fn stripComment(raw: []const u8) []const u8 {
    for (raw, 0..) |c, i| {
        if ((c == ';' or c == '#') and (i == 0 or raw[i - 1] == ' ' or raw[i - 1] == '\t')) return raw[0..i];
    }
    return raw;
}

pub fn parse(arena: std.mem.Allocator, text: []const u8) ParseError!Config {
    var cfg: Config = .{};
    var provs: std.ArrayList(ProviderLines) = .empty;
    const all = try lines(arena, text);
    const clients = try clientSections(arena, text);
    var workers: std.ArrayList(Config.Worker) = .empty;
    var route_lines: route.Lines = .{};
    for (all) |l| {
        if (std.mem.eql(u8, l.section, "route")) {
            try route_lines.line(arena, l.key, l.value);
            continue;
        }
        if (namedSection(l.section, "worker")) |name| {
            try workerLine(arena, &workers, name, l);
            continue;
        }
        if (providerSection(l.section)) |name| {
            try providerLine(arena, &provs, name, l);
            continue;
        }
        if (clientSection(l.section)) |name| {
            try clientLine(arena, clients, name, l);
            continue;
        }
        // the computer's own zone: the offset is the core's to fill in
        if (std.mem.eql(u8, l.section, "chat") and std.mem.eql(u8, l.key, "utc_offset")) {
            cfg.utc_auto = std.ascii.eqlIgnoreCase(l.value, "auto");
            if (cfg.utc_auto) {
                cfg.chat.utc_offset = 0;
                continue;
            }
        }
        // the household's order for urgent alerts: read whole here
        if (std.mem.eql(u8, l.section, "butler") and std.mem.eql(u8, l.key, "escalate")) {
            var why: []const u8 = "";
            cfg.butler.escalate = alerts.parseEscalate(arena, l.value, &why) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.BadEscalate => error.BadConfig,
            };
            continue;
        }
        var found = false;
        inline for (@typeInfo(Config).@"struct".field_names) |sname| {
            if (comptime !std.mem.eql(u8, sname, "providers") and !std.mem.eql(u8, sname, "clients") and !std.mem.eql(u8, sname, "workers") and !std.mem.eql(u8, sname, "utc_auto") and !std.mem.eql(u8, sname, "route")) {
                if (std.mem.eql(u8, l.section, sname)) {
                    found = true;
                    try setField(&@field(cfg, sname), l);
                }
            }
        }
        if (!found) return error.BadConfig;
    }
    if (cfg.inbox.questions == 0 or cfg.triggers.queue == 0 or cfg.workflows.instances == 0) return error.BadConfig;
    cfg.providers = try providerSections(arena, text, provs.items);
    if (!model.isPreset(cfg.model.provider)) {
        for (cfg.providers) |p| {
            if (std.mem.eql(u8, p.name, cfg.model.provider)) break;
        } else return error.UnknownProvider;
    }
    // a provider of Gemini's format is for speech only: no model is called on it
    if (providerApi(cfg, cfg.model.provider) == .gemini) return error.SpeechOnlyModel;
    for ([_][]const u8{ cfg.model.model, cfg.model.worker_model, cfg.model.memory_model, cfg.memory.summary_model, cfg.triggers.check_model, cfg.voice_agent.model }) |value| {
        const colon = std.mem.indexOfScalar(u8, value, ':') orelse continue;
        if (providerApi(cfg, value[0..colon]) == .gemini) return error.SpeechOnlyModel;
    }
    // private conversations' model names its provider: a mistyped name is
    // never read as a model of the default provider
    if (cfg.model.private_model.len > 0) {
        const value = cfg.model.private_model;
        const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.BadPrivateModel;
        const api = providerApi(cfg, value[0..colon]) orelse return error.BadPrivateModel;
        if (api == .gemini) return error.SpeechOnlyModel;
        if (colon + 1 == value.len) return error.BadPrivateModel;
    }
    // the places: each at a provider that exists and answers chat calls;
    // rules and hiding need a place
    cfg.route = route_lines.finish() catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadRoute => error.BadRoutePlace,
    };
    for (cfg.route.places) |p| {
        const api = providerApi(cfg, p.provider) orelse return error.BadRoutePlace;
        if (api == .gemini) return error.SpeechOnlyModel;
    }
    // the keeper reads all of memory: its provider is named, and is one
    // the owner marked as their own
    if (cfg.memory.keeper.len > 0) {
        const value = cfg.memory.keeper;
        const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.BadKeeper;
        const api = providerApi(cfg, value[0..colon]) orelse return error.BadKeeper;
        if (api == .gemini) return error.SpeechOnlyModel;
        if (colon + 1 == value.len or !cfg.route.ownProvider(value[0..colon])) return error.BadKeeper;
    }
    if (cfg.memory.keeper_bytes < 100 or cfg.memory.keeper_bytes > 4000 or cfg.memory.keeper_asks < 1 or cfg.memory.keeper_asks > 50) return error.BadKeeper;
    cfg.clients = clients;
    for (workers.items) |w| switch (w.kind) {
        .acp => if (w.command.len == 0 or w.server.len > 0 or w.room.len > 0 or w.to.len > 0) return error.BadWorker,
        .den => if (w.server.len == 0 or w.room.len == 0 or w.to.len == 0 or w.command.len > 0 or w.login.len > 0 or w.auth.len > 0 or w.mode.len > 0 or w.sandbox or w.max_cost != 0) return error.BadWorker,
    };
    cfg.workers = workers.items;
    if (!std.mem.eql(u8, cfg.proxy.listen, "off") and parseLoopback(cfg.proxy.listen) == null) return error.BadProxy;
    const va = cfg.voice_agent;
    if (!std.mem.eql(u8, va.listen, "off") and parseListen(va.listen) == null) return error.BadVoiceAgent;
    if (va.seconds < 5 or va.seconds > 60 or !secretName(va.token)) return error.BadVoiceAgent;
    if (va.ask_seconds != 0 and (va.ask_seconds < 5 or va.ask_seconds > 120)) return error.BadVoiceAgent;
    if (cfg.voice.provider.len > 0) {
        if (providerApi(cfg, cfg.voice.provider) != .openai) return error.BadVoice;
        if (cfg.voice.model.len == 0) return error.BadVoice;
        const l = cfg.voice.language;
        if (l.len > 0) {
            if (l.len < 2 or l.len > 3) return error.BadVoice;
            for (l) |ch| if (!std.ascii.isLower(ch)) return error.BadVoice;
        }
    }
    // the player is started, never read by a shell: its words must split,
    // and the first is no option
    if (cfg.voice.player.len > 0) {
        var bad = cfg.voice.player[0] == '-';
        var quotes: usize = 0;
        for (cfg.voice.player) |ch| {
            if (ch == '"') quotes += 1;
            if (ch < 0x20) bad = true;
        }
        if (bad or quotes % 2 == 1) return error.BadVoice;
    }
    const md = cfg.media;
    if (md.max_mb < 1 or md.max_mb > 4096 or md.max_height < 144 or md.max_height > 4320 or md.seconds < 10 or md.seconds > 7200) return error.BadMedia;
    if (md.max_items < 1 or md.max_items > 100) return error.BadMedia;
    if (!mediaDir(md.dir) or !mediaBrowser(md.cookies_from_browser)) return error.BadMedia;
    // handed to yt-dlp and gallery-dl as arguments, or started: none of
    // them may read as an option
    for ([_][]const u8{ md.ytdlp, md.gallerydl, md.ffmpeg, md.cookies }) |p| if (p.len > 0 and p[0] == '-') return error.BadMedia;
    const dk = cfg.desk;
    if (!avatarName(dk.avatar)) return error.BadDesk;
    if (!std.mem.eql(u8, dk.speak, "off") and !std.mem.eql(u8, dk.speak, "browser")) {
        const kind = speakApi(cfg, dk.speak) orelse return error.BadDesk;
        // OpenAI's names, as harness init wrote them until 2026-11-25:
        // never sent to a Gemini-format voice
        if (kind == .gemini) {
            if (std.mem.eql(u8, dk.speak_model, "tts-1")) cfg.desk.speak_model = "";
            if (std.mem.eql(u8, dk.speak_voice, "alloy")) cfg.desk.speak_voice = "";
        }
    }
    return cfg;
}

/// `[media] dir`: one or more plain names (a-z, A-Z, 0-9, `.`, `-`, `_`)
/// with `/` between them; no `.` or `..` part, not absolute.
pub fn mediaDir(dir: []const u8) bool {
    if (dir.len == 0 or dir.len > 200) return false;
    var parts = std.mem.splitScalar(u8, dir, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        for (part) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == '_')) return false;
    }
    return true;
}

/// The browsers yt-dlp reads cookies from (`--cookies-from-browser`).
pub const media_browsers = [_][]const u8{ "brave", "chrome", "chromium", "edge", "firefox", "opera", "safari", "vivaldi", "whale" };

fn mediaBrowser(name: []const u8) bool {
    if (name.len == 0) return true;
    for (media_browsers) |b| if (std.mem.eql(u8, name, b)) return true;
    return false;
}

/// An avatar's folder name in `avatars/`: a-z, 0-9 and -, 1 to 32.
pub fn avatarName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-')) return false;
    return true;
}

/// `[voice_agent] listen`: an IP address of this machine and its port
/// (`192.168.1.20:8765`, `[::1]:8765` for IPv6); null for a name, a
/// missing port, every address at once (`0.0.0.0`, `::`), or an IPv4
/// address written as IPv6 (`[::ffff:0.0.0.0]` could be every IPv4
/// address): the voice agent listens on the house's network, never on
/// every network the machine is on.
pub fn parseListen(text: []const u8) ?std.Io.net.IpAddress {
    // the port is always written
    const port_at = if (text.len > 0 and text[0] == '[') std.mem.indexOf(u8, text, "]:") else std.mem.indexOfScalar(u8, text, ':');
    if (port_at == null) return null;
    const ip = std.Io.net.IpAddress.parseLiteral(text) catch return null;
    switch (ip) {
        .ip4 => |x| if (std.mem.allEqual(u8, &x.bytes, 0)) return null,
        .ip6 => |x| {
            if (std.mem.allEqual(u8, &x.bytes, 0)) return null;
            if (std.mem.allEqual(u8, x.bytes[0..10], 0) and x.bytes[10] == 0xff and x.bytes[11] == 0xff) return null;
        },
    }
    return ip;
}

/// `[proxy] listen`: this machine's own address and a port
/// (`127.0.0.1:8766`, `[::1]:8766`); null for any other. The proxy's
/// requests are plain HTTP with a bearer token: they stay on the machine.
pub fn parseLoopback(text: []const u8) ?std.Io.net.IpAddress {
    const ip = parseListen(text) orelse return null;
    switch (ip) {
        .ip4 => |x| if (!std.mem.eql(u8, &x.bytes, &.{ 127, 0, 0, 1 })) return null,
        .ip6 => |x| if (!std.mem.allEqual(u8, x.bytes[0..15], 0) or x.bytes[15] != 1) return null,
    }
    return ip;
}

/// A stored secret's name: a-z, 0-9, `-` and `_`, starting with a letter
/// or digit, at most 64 (as `harness secret add` takes it).
fn secretName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (!(std.ascii.isLower(name[0]) or std.ascii.isDigit(name[0]))) return false;
    for (name) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-' or ch == '_')) return false;
    return true;
}

/// The format provider `name` speaks: its section's api, else its
/// preset's; null when there is no such provider.
pub fn providerApi(cfg: Config, name: []const u8) ?model.Api {
    for (cfg.providers) |p| if (std.mem.eql(u8, p.name, name)) if (p.api) |api| return api;
    for (model.presets) |pr| if (std.mem.eql(u8, pr.name, name)) return pr.api;
    return null;
}

/// The format provider `name` reads aloud in, when it can: the `openai`
/// and `gemini` presets (their section's api if it sets one), or a
/// `[provider NAME]` whose own api line says openai or gemini. A chat
/// preset with no such line has no speech of its own.
pub fn speakApi(cfg: Config, name: []const u8) ?model.Api {
    var api: ?model.Api = null;
    for (cfg.providers) |p| if (std.mem.eql(u8, p.name, name)) {
        api = p.api;
    };
    if (api == null and (std.mem.eql(u8, name, "openai") or std.mem.eql(u8, name, "gemini"))) api = providerApi(cfg, name);
    const got = api orelse return null;
    return if (got == .openai or got == .gemini) got else null;
}

/// The providers the desk can read aloud through: the two presets, then
/// the sections that can, in the file's order.
pub fn speakers(a: std.mem.Allocator, cfg: Config) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    // a preset's section may make it speak another format
    for ([_][]const u8{ "openai", "gemini" }) |name| if (speakApi(cfg, name) != null) try out.append(a, name);
    for (cfg.providers) |p| {
        if (std.mem.eql(u8, p.name, "openai") or std.mem.eql(u8, p.name, "gemini")) continue;
        if (speakApi(cfg, p.name) != null) try out.append(a, p.name);
    }
    return out.items;
}

/// What the providers are made from (`model.Providers.resolve`).
/// The model values in use, for the lists of their providers (/status,
/// the notes at start, `harness secret`): `private_model` only when set,
/// since an empty value would read as a model of the default provider.
pub fn modelValues(cfg: Config, buf: *[4][]const u8) []const []const u8 {
    buf.* = .{ cfg.model.model, cfg.model.worker_model, cfg.model.memory_model, cfg.model.private_model };
    return buf[0..if (cfg.model.private_model.len > 0) 4 else 3];
}

pub fn providerSettings(cfg: Config) model.Settings {
    return .{ .default = cfg.model.provider, .omnigate_url = cfg.model.url, .omnigate_key = cfg.model.key, .sections = cfg.providers };
}

/// A provider `harness init` offers, and the models it writes for it.
pub const Starter = struct {
    /// What init's question calls it.
    label: []const u8,
    /// `[model] provider`: a preset, or `local` (a section init writes).
    provider: []const u8,
    model: []const u8,
    worker_model: []const u8,
    memory_model: []const u8,
    /// The variable its key is read from when none is stored; "": none.
    env_key: []const u8 = "",
    /// Whether it takes a key at all.
    keyed: bool = true,
};

/// init's choices, in its order. omnigate's are its route names.
pub const starters = [_]Starter{
    .{ .label = "Anthropic", .provider = "anthropic", .model = "claude-opus-5-5", .worker_model = "claude-sonnet-5-5", .memory_model = "claude-haiku-5-5", .env_key = "ANTHROPIC_API_KEY" },
    .{ .label = "OpenAI", .provider = "openai", .model = "gpt-5", .worker_model = "gpt-5-mini", .memory_model = "gpt-5-mini", .env_key = "OPENAI_API_KEY" },
    .{ .label = "OpenRouter", .provider = "openrouter", .model = "anthropic/claude-opus-5.5", .worker_model = "anthropic/claude-sonnet-5.5", .memory_model = "anthropic/claude-haiku-5.5" },
    .{ .label = "Ollama, on this computer", .provider = "local", .model = "llama3.1:8b", .worker_model = "llama3.1:8b", .memory_model = "llama3.1:8b", .keyed = false },
    .{ .label = "omnigate", .provider = "omnigate", .model = "claude-sonnet", .worker_model = "claude-haiku", .memory_model = "claude-haiku" },
};

/// The `[provider local]` init writes for Ollama.
pub const local_url = "http://127.0.0.1:11434/v1";

pub fn starterFor(provider: []const u8) ?Starter {
    for (starters) |s| if (std.mem.eql(u8, s.provider, provider)) return s;
    return null;
}

/// The keys at hand when no provider is set up: stored, or in the
/// environment (ANTHROPIC_API_KEY, OPENAI_API_KEY).
pub const KeysAt = struct { anthropic: bool = false, openai: bool = false };

/// No provider set up (omnigate, the default, with no url anywhere) and a
/// key for Anthropic or OpenAI at hand: that provider is used, with its
/// models in place of omnigate's route names. Returns its name, or null
/// when nothing changed.
pub fn autoProvider(cfg: *Config, keys: KeysAt) ?[]const u8 {
    if (!std.mem.eql(u8, cfg.model.provider, "omnigate") or cfg.model.url.len > 0) return null;
    for (cfg.providers) |p| if (std.mem.eql(u8, p.name, "omnigate") and p.url != null) return null;
    const s = starterFor(if (keys.anthropic) "anthropic" else if (keys.openai) "openai" else return null).?;
    const omni = starterFor("omnigate").?;
    cfg.model.provider = s.provider;
    if (std.mem.eql(u8, cfg.model.model, omni.model)) cfg.model.model = s.model;
    if (std.mem.eql(u8, cfg.model.worker_model, omni.worker_model)) cfg.model.worker_model = s.worker_model;
    if (std.mem.eql(u8, cfg.model.memory_model, omni.memory_model)) cfg.model.memory_model = s.memory_model;
    if (std.mem.eql(u8, cfg.memory.summary_model, omni.memory_model)) cfg.memory.summary_model = s.memory_model;
    return s.provider;
}

/// A definition that names a model, for `routeView`.
pub const DefModel = struct { name: []const u8, model: []const u8 };

/// What `harness route` and the audit describe: the places, the models
/// named outside them, and the calls the places do not cover.
pub fn routeView(arena: std.mem.Allocator, cfg: *const Config, defs: []const DefModel) !route.View {
    const provs = try model.Providers.resolve(arena, providerSettings(cfg.*), model.no_keys);
    const named = struct {
        fn of(a: std.mem.Allocator, p: *const model.Providers, what: []const u8, value: []const u8) !route.NamedModel {
            return .{ .what = what, .value = value, .provider = try a.dupe(u8, p.pick(value).provider.name) };
        }
    };
    const main = provs.pick(cfg.model.model);
    var def_list: std.ArrayList(route.NamedModel) = .empty;
    for (defs) |d| if (d.model.len > 0) try def_list.append(arena, try named.of(arena, &provs, try std.fmt.allocPrint(arena, "definition {s}", .{d.name}), d.model));
    var settings: std.ArrayList(route.NamedModel) = .empty;
    try settings.append(arena, try named.of(arena, &provs, "worker_model, for helpers", cfg.model.worker_model));
    try settings.append(arena, try named.of(arena, &provs, "memory_model, for the summary of a long conversation", cfg.model.memory_model));
    var apart: std.ArrayList(route.NamedModel) = .empty;
    try apart.append(arena, try named.of(arena, &provs, "the memory writer and the people's notes", cfg.model.memory_model));
    if (cfg.memory.summaries) try apart.append(arena, try named.of(arena, &provs, "the summaries by day, week and month", if (cfg.memory.summary_model.len > 0) cfg.memory.summary_model else cfg.model.memory_model));
    try apart.append(arena, try named.of(arena, &provs, "a trigger's check", if (cfg.triggers.check_model.len > 0) cfg.triggers.check_model else cfg.model.worker_model));
    try apart.append(arena, try named.of(arena, &provs, "briefs, outside private conversations", cfg.model.model));
    var not_private: std.ArrayList([]const u8) = .empty;
    for (cfg.route.places) |p| if (p.kind == .own) {
        const url = if (provs.find(p.provider)) |x| x.url else "";
        if (!route.privateAddress(url)) try not_private.append(arena, try std.fmt.allocPrint(arena, "{s} ({s})", .{ p.value, if (url.len > 0) url else "no url set" }));
    };
    return .{
        .table = &cfg.route,
        .main = try std.fmt.allocPrint(arena, "{s}:{s}", .{ main.provider.name, main.model }),
        .private_model = cfg.model.private_model,
        .defs = def_list.items,
        .settings = settings.items,
        .apart = apart.items,
        .not_private = not_private.items,
        .keeper = cfg.memory.keeper,
    };
}

/// What config.ini's errors beyond a bad line mean.
pub fn reason(e: anyerror) ?[]const u8 {
    return switch (e) {
        error.BadProvider => "a [provider NAME] section takes api = anthropic, openai or gemini (speech only), url = http(s)://..., auth = x-api-key, x-goog-api-key, bearer or none, key = a stored secret's name, cache = on or off, and header = Name: value; NAME uses a-z, 0-9, - and _",
        error.BadHeader => "header = Name: value, at most 8 a provider; not Authorization, x-api-key or x-goog-api-key (the key is the stored secret key = names), nor Host, Connection, Content-Length, Content-Type, Transfer-Encoding or anthropic-version",
        error.ProviderNeedsApiAndUrl => "a provider that is not a preset needs api = (anthropic, openai or gemini) and url =",
        error.UnknownProvider => "no provider has that name: use a preset (omnigate, anthropic, openrouter, opencode, openai) or a [provider NAME] section with api and url",
        error.BadVoice => "[voice] provider = openai or a [provider NAME] section with api = openai (Groq, a whisper.cpp server), model = its transcription model (whisper-large-v3-turbo at Groq, gpt-4o-mini-transcribe at OpenAI), language = a two-letter code (pl) or nothing; here = on or off; player = a program and its words (\"double quotes\" group), not starting with -",
        error.BadVoiceAgent => "[voice_agent] listen = an IP address of this machine and a port, like 127.0.0.1:8765 or 192.168.1.20:8765 (not a name, not 0.0.0.0 or ::), or off; seconds = 5 to 60; ask_seconds = 5 to 120, or 0; token = a stored secret's name (a-z, 0-9, - and _)",
        error.BadProxy => "[proxy] listen = 127.0.0.1 or [::1] and a port, like 127.0.0.1:8766, or off (the proxy answers on this machine only; from another one, use an SSH tunnel)",
        error.BadWorker => "[worker NAME]: NAME is a-z, 0-9, - and _ (at most 32, at most 16 workers); its keys are kind (acp or den); for acp: command (the program and its arguments, required), login (the command that signs it in), auth (the id of its own sign-in method to use) , mode (the mode of its own to put sessions in) and sandbox (on or off); for den: server (mcp.ini's server that is harness's membership of the den), room and to (the member tasks are for), all three required",
        error.BadClient => "[client NAME]: NAME is a-z, 0-9, - and _ (at most 32, at most 16 clients); its keys are servers (names from mcp.ini, separated by commas), token (a stored secret's name) and money (on or off)",
        error.SpeechOnlyModel => "api = gemini is for speech only for now ([desk] speak); a model needs a provider with api = anthropic or openai",
        error.BadPrivateModel => "[model] private_model = PROVIDER:MODEL, where PROVIDER is a preset or a [provider NAME] section with api = anthropic or openai (the provider's name is required here, so that a mistyped one is never read as a model of the default provider)",
        error.BadRoute, error.BadRoutePlace => route.reason,
        error.BadKeeper => "[memory] keeper = PROVIDER:MODEL, where PROVIDER has an own place in [route]: the keeper reads all of memory, so a provider with a hosted place, or with no place, is refused (the provider's name is required); keeper_bytes = 100 to 4000; keeper_asks = 1 to 50",
        error.BadMedia => "[media] dir = a folder in the workspace, by plain names (a-z, A-Z, 0-9, . - _) with / between them; max_mb = 1 to 4096; max_height = 144 to 4320; seconds = 10 to 7200; max_items = 1 to 100; cookies_from_browser = brave, chrome, chromium, edge, firefox, opera, safari, vivaldi or whale; ytdlp, gallerydl, ffmpeg and cookies are paths (not starting with -)",
        error.BadDesk => "[desk] avatar = a folder name in avatars/ (a-z, 0-9, -); speak = off, browser, openai, gemini, or a [provider NAME] with api = openai or gemini; speak_model and speak_voice are that provider's (unset: its default)",
        else => null,
    };
}

/// One `[provider NAME]` section's lines so far.
const ProviderLines = struct {
    section: model.Section,
    headers: std.ArrayList(model.Header) = .empty,
};

/// "provider NAME" → NAME as written (the caller checks it).
fn providerSection(section: []const u8) ?[]const u8 {
    return namedSection(section, "provider");
}

/// "WORD NAME" → NAME as written.
fn namedSection(section: []const u8, word: []const u8) ?[]const u8 {
    if (section.len <= word.len or !std.mem.startsWith(u8, section, word)) return null;
    if (section[word.len] != ' ' and section[word.len] != '\t') return null;
    return std.mem.trim(u8, section[word.len..], " \t");
}

/// The most `[client NAME]` sections config.ini holds.
pub const max_clients = 16;

/// A client's name: a-z, 0-9, `-` and `_`, starting with a letter or
/// digit, at most 32 (its who is `client:NAME`, its token `client-NAME`).
pub fn validClientName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    if (!(std.ascii.isLower(name[0]) or std.ascii.isDigit(name[0]))) return false;
    for (name) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '-' or ch == '_')) return false;
    return true;
}

/// "client NAME" → NAME as written (the caller checks it).
fn clientSection(section: []const u8) ?[]const u8 {
    return namedSection(section, "client");
}

/// The `[client NAME]` sections in the order their headers first appear,
/// a header with no keys under it too (a client that sees no tools), each
/// with its default token's name.
fn clientSections(arena: std.mem.Allocator, text: []const u8) ParseError![]Config.Client {
    var out: std.ArrayList(Config.Client) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, stripComment(raw), " \t\r");
        if (line.len < 2 or line[0] != '[' or line[line.len - 1] != ']') continue;
        const name = clientSection(std.mem.trim(u8, line[1 .. line.len - 1], " \t")) orelse continue;
        if (!validClientName(name)) return error.BadClient;
        for (out.items) |o| {
            if (std.mem.eql(u8, o.name, name)) break;
        } else {
            if (out.items.len >= max_clients) return error.BadClient;
            try out.append(arena, .{ .name = name, .token = try std.fmt.allocPrint(arena, "client-{s}", .{name}) });
        }
    }
    return out.items;
}

fn clientLine(arena: std.mem.Allocator, clients: []Config.Client, name: []const u8, l: Line) ParseError!void {
    const c = for (clients) |*x| {
        if (std.mem.eql(u8, x.name, name)) break x;
    } else return error.BadClient;
    const v = l.value;
    if (std.mem.eql(u8, l.key, "servers")) {
        // nothing is offered unless named: no pattern, no "all"
        var out: std.ArrayList([]const u8) = .empty;
        if (v.len > 0) {
            var it = std.mem.splitScalar(u8, v, ',');
            while (it.next()) |raw| {
                const s = std.mem.trim(u8, raw, " \t");
                if (!mcp.validName(s)) return error.BadClient;
                for (out.items) |o| {
                    if (std.mem.eql(u8, o, s)) break;
                } else try out.append(arena, s);
            }
        }
        c.servers = out.items;
    } else if (std.mem.eql(u8, l.key, "token")) {
        if (!secretName(v)) return error.BadClient;
        c.token = v;
    } else if (std.mem.eql(u8, l.key, "money")) {
        c.money = parseBool(v) orelse return error.BadClient;
    } else return error.BadClient;
}

/// The most `[worker NAME]` sections config.ini holds.
pub const max_workers = 16;

fn workerLine(arena: std.mem.Allocator, workers: *std.ArrayList(Config.Worker), name: []const u8, l: Line) ParseError!void {
    if (!validClientName(name)) return error.BadWorker;
    const w = for (workers.items) |*x| {
        if (std.mem.eql(u8, x.name, name)) break x;
    } else blk: {
        if (workers.items.len >= max_workers) return error.BadWorker;
        try workers.append(arena, .{ .name = name });
        break :blk &workers.items[workers.items.len - 1];
    };
    if (std.mem.eql(u8, l.key, "kind")) {
        w.kind = std.meta.stringToEnum(Config.WorkerKind, l.value) orelse return error.BadWorker;
    } else if (std.mem.eql(u8, l.key, "command")) {
        // read as an MCP server's command is; one that does not split is refused
        const parts = mcp.splitCommand(arena, l.value) catch return error.BadWorker;
        if (parts.len == 0) return error.BadWorker;
        w.command = l.value;
    } else if (std.mem.eql(u8, l.key, "login")) {
        const parts = mcp.splitCommand(arena, l.value) catch return error.BadWorker;
        if (parts.len == 0) return error.BadWorker;
        w.login = l.value;
    } else if (std.mem.eql(u8, l.key, "auth") or std.mem.eql(u8, l.key, "mode")) {
        if (l.value.len == 0 or l.value.len > 64) return error.BadWorker;
        for (l.value) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return error.BadWorker;
        if (std.mem.eql(u8, l.key, "auth")) w.auth = l.value else w.mode = l.value;
    } else if (std.mem.eql(u8, l.key, "sandbox")) {
        w.sandbox = parseBool(l.value) orelse return error.BadWorker;
    } else if (std.mem.eql(u8, l.key, "max_cost")) {
        w.max_cost = std.fmt.parseFloat(f64, l.value) catch return error.BadWorker;
        if (!(w.max_cost > 0) or w.max_cost > 1e9) return error.BadWorker;
    } else if (std.mem.eql(u8, l.key, "server")) {
        if (!mcp.validName(l.value)) return error.BadWorker;
        w.server = l.value;
    } else if (std.mem.eql(u8, l.key, "room") or std.mem.eql(u8, l.key, "to")) {
        // a room's or a member's name in the den: one line, and no option
        if (l.value.len == 0 or l.value.len > 64 or l.value[0] == '-') return error.BadWorker;
        for (l.value) |ch| if (ch < 0x20 or ch == 0x7f) return error.BadWorker;
        if (std.mem.eql(u8, l.key, "room")) w.room = l.value else w.to = l.value;
    } else return error.BadWorker;
}

/// The worker `name`, or null.
pub fn worker(cfg: *const Config, name: []const u8) ?Config.Worker {
    for (cfg.workers) |w| if (std.mem.eql(u8, w.name, name)) return w;
    return null;
}

fn providerLine(arena: std.mem.Allocator, provs: *std.ArrayList(ProviderLines), name: []const u8, l: Line) ParseError!void {
    if (!model.validName(name)) return error.BadProvider;
    const p = for (provs.items) |*x| {
        if (std.mem.eql(u8, x.section.name, name)) break x;
    } else blk: {
        try provs.append(arena, .{ .section = .{ .name = name } });
        break :blk &provs.items[provs.items.len - 1];
    };
    const v = l.value;
    if (std.mem.eql(u8, l.key, "api")) {
        p.section.api = model.parseApi(v) orelse return error.BadProvider;
    } else if (std.mem.eql(u8, l.key, "url")) {
        if (!model.validUrl(v)) return error.BadProvider;
        p.section.url = v;
    } else if (std.mem.eql(u8, l.key, "auth")) {
        p.section.auth = model.parseAuth(v) orelse return error.BadProvider;
    } else if (std.mem.eql(u8, l.key, "key")) {
        if (!mcp.validSecretName(v)) return error.BadProvider;
        p.section.key = v;
    } else if (std.mem.eql(u8, l.key, "cache")) {
        p.section.cache = parseBool(v) orelse return error.BadProvider;
    } else if (std.mem.eql(u8, l.key, "header")) {
        if (p.headers.items.len >= model.max_headers) return error.BadHeader;
        try p.headers.append(arena, try parseHeader(v));
    } else return error.BadProvider;
}

/// "Name: value". Not a header harness sets itself, nor one that carries a
/// key: keys are stored secrets (`key =`), masked, never config.ini text.
fn parseHeader(v: []const u8) error{BadHeader}!model.Header {
    const colon = std.mem.indexOfScalar(u8, v, ':') orelse return error.BadHeader;
    const name = std.mem.trim(u8, v[0..colon], " \t");
    const value = std.mem.trim(u8, v[colon + 1 ..], " \t");
    if (name.len == 0 or value.len == 0) return error.BadHeader;
    for (name) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_')) return error.BadHeader;
    for (value) |ch| if ((ch < 0x20 and ch != '\t') or ch == 0x7f) return error.BadHeader;
    const refused = [_][]const u8{ "authorization", "x-api-key", "x-goog-api-key", "host", "connection", "content-length", "content-type", "transfer-encoding", "anthropic-version" };
    for (refused) |r| if (std.ascii.eqlIgnoreCase(name, r)) return error.BadHeader;
    return .{ .name = name, .value = value };
}

/// The `[provider NAME]` sections in the order their headers first
/// appear, a header with no keys under it too, so that a new provider
/// missing api or url is named at its header.
fn providerSections(arena: std.mem.Allocator, text: []const u8, provs: []const ProviderLines) ParseError![]const model.Section {
    var out: std.ArrayList(model.Section) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, stripComment(raw), " \t\r");
        if (line.len < 2 or line[0] != '[' or line[line.len - 1] != ']') continue;
        const name = providerSection(std.mem.trim(u8, line[1 .. line.len - 1], " \t")) orelse continue;
        if (!model.validName(name)) return error.BadProvider;
        for (out.items) |o| {
            if (std.mem.eql(u8, o.name, name)) break;
        } else {
            var sec: model.Section = .{ .name = name };
            for (provs) |p| if (std.mem.eql(u8, p.section.name, name)) {
                sec = p.section;
                sec.headers = p.headers.items;
            };
            if (!model.isPreset(name) and (sec.api == null or sec.url == null)) return error.ProviderNeedsApiAndUrl;
            try out.append(arena, sec);
        }
    }
    return out.items;
}

fn setField(sec: anytype, l: Line) Error!void {
    const T = @TypeOf(sec.*);
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |fname, ftype| {
        if (std.mem.eql(u8, l.key, fname)) {
            if (comptime std.mem.eql(u8, fname, "utc_offset")) {
                @field(sec.*, fname) = parseOffset(l.value) catch return error.BadConfig;
            } else if (comptime std.mem.eql(u8, fname, "remind") or std.mem.eql(u8, fname, "bedtime") or std.mem.eql(u8, fname, "evening")) {
                @field(sec.*, fname) = if (std.ascii.eqlIgnoreCase(l.value, "off")) null else parseClock(l.value) catch return error.BadConfig;
            } else if (comptime std.mem.eql(u8, fname, "quiet")) {
                @field(sec.*, fname) = if (std.ascii.eqlIgnoreCase(l.value, "off")) null else parseQuiet(l.value) catch return error.BadConfig;
            } else if (comptime std.mem.eql(u8, fname, "escalate")) {
                // `parse` reads it (it needs the arena)
                return error.BadConfig;
            } else if (comptime T == Config.Butler and (std.mem.eql(u8, fname, "travel") or std.mem.eql(u8, fname, "away_after") or std.mem.eql(u8, fname, "airport"))) {
                @field(sec.*, fname) = parseMinutes(l.value) orelse return error.BadConfig;
            } else if (comptime T == Config.Butler and std.mem.eql(u8, fname, "warm_below")) {
                // °C, from -40 to 25: "3", "-2.5", "3 °C"
                var v = std.mem.trim(u8, l.value, " \t");
                if (std.mem.endsWith(u8, v, "°C")) v = std.mem.trim(u8, v[0 .. v.len - "°C".len], " \t");
                const x = std.fmt.parseFloat(f64, v) catch return error.BadConfig;
                if (!(x >= -40 and x <= 25)) return error.BadConfig;
                @field(sec.*, fname) = x;
            } else if (comptime T == Config.Butler and (std.mem.eql(u8, fname, "away_temp") or std.mem.eql(u8, fname, "home_temp"))) {
                const x = std.fmt.parseInt(u32, l.value, 10) catch return error.BadConfig;
                if (x < 10 or x > 28) return error.BadConfig;
                @field(sec.*, fname) = x;
            } else if (comptime T == Config.Butler and (std.mem.eql(u8, fname, "maps") or std.mem.eql(u8, fname, "flight_status"))) {
                // SERVER/TOOL
                const slash = std.mem.indexOfScalar(u8, l.value, '/') orelse return error.BadConfig;
                if (slash == 0 or slash + 1 == l.value.len or std.mem.indexOfAny(u8, l.value, " \t") != null) return error.BadConfig;
                @field(sec.*, fname) = l.value;
            } else switch (ftype) {
                []const u8 => {
                    // only omnigate's address (not set yet) and the model of
                    // private conversations (switched off again) may be left empty
                    const may_be_empty = comptime ((T == Config.Model and (std.mem.eql(u8, fname, "url") or std.mem.eql(u8, fname, "private_model"))) or (T == Config.Memory and std.mem.eql(u8, fname, "keeper")));
                    if (l.value.len == 0 and !may_be_empty) return error.BadConfig;
                    @field(sec.*, fname) = l.value;
                },
                u32 => @field(sec.*, fname) = std.fmt.parseInt(u32, l.value, 10) catch return error.BadConfig,
                bool => @field(sec.*, fname) = parseBool(l.value) orelse return error.BadConfig,
                Config.Desk.Theme, Config.Desk.Size => @field(sec.*, fname) = std.meta.stringToEnum(ftype, l.value) orelse return error.BadConfig,
                else => @compileError("no parser for " ++ @typeName(ftype)),
            }
            return;
        }
    }
    return error.BadConfig;
}

pub fn parseBool(v: []const u8) ?bool {
    const yes = [_][]const u8{ "on", "yes", "true", "1" };
    const no = [_][]const u8{ "off", "no", "false", "0" };
    for (yes) |y| if (std.ascii.eqlIgnoreCase(v, y)) return true;
    for (no) |n| if (std.ascii.eqlIgnoreCase(v, n)) return false;
    return null;
}

/// "+01:00", "-05:30", "+00:00" → minutes east of UTC.
pub fn parseOffset(v: []const u8) error{BadOffset}!i32 {
    if (v.len != 6 or (v[0] != '+' and v[0] != '-') or v[3] != ':') return error.BadOffset;
    const h = std.fmt.parseInt(u8, v[1..3], 10) catch return error.BadOffset;
    const m = std.fmt.parseInt(u8, v[4..6], 10) catch return error.BadOffset;
    if (h > 14 or m > 59) return error.BadOffset;
    const total: i32 = @as(i32, h) * 60 + m;
    return if (v[0] == '-') -total else total;
}

/// "30m", "45 min", "1h", "1h30m", "1 h 30 min", "20" → minutes (1 to
/// 24 hours); null for anything else.
pub fn parseMinutes(v: []const u8) ?u32 {
    var total: u32 = 0;
    var num: ?u32 = null;
    var any = false;
    var i: usize = 0;
    while (i < v.len) {
        const ch = v[i];
        if (ch == ' ' or ch == '\t') {
            i += 1;
            continue;
        }
        if (std.ascii.isDigit(ch)) {
            if (num != null) return null;
            var j = i;
            while (j < v.len and std.ascii.isDigit(v[j])) j += 1;
            num = std.fmt.parseInt(u32, v[i..j], 10) catch return null;
            i = j;
            continue;
        }
        if (!std.ascii.isAlphabetic(ch)) return null;
        var j = i;
        while (j < v.len and std.ascii.isAlphabetic(v[j])) j += 1;
        const w = v[i..j];
        i = j;
        const n = num orelse return null;
        num = null;
        if (std.ascii.eqlIgnoreCase(w, "h") or std.ascii.eqlIgnoreCase(w, "hour") or std.ascii.eqlIgnoreCase(w, "hours")) {
            total += n * 60;
        } else if (std.ascii.eqlIgnoreCase(w, "m") or std.ascii.eqlIgnoreCase(w, "min") or std.ascii.eqlIgnoreCase(w, "minutes")) {
            total += n;
        } else return null;
        any = true;
    }
    if (num) |n| {
        // a number alone is minutes
        if (any) return null;
        total = n;
        any = true;
    }
    if (!any or total == 0 or total > 24 * 60) return null;
    return total;
}

/// "07:00" → minutes after midnight.
pub fn parseClock(v: []const u8) error{BadClock}!u16 {
    if (v.len != 5 or v[2] != ':') return error.BadClock;
    const h = std.fmt.parseInt(u8, v[0..2], 10) catch return error.BadClock;
    const m = std.fmt.parseInt(u8, v[3..5], 10) catch return error.BadClock;
    if (h > 23 or m > 59) return error.BadClock;
    return @as(u16, h) * 60 + m;
}

pub const Topic = struct {
    name: []const u8,
    feeds: []const []const u8,
    searches: []const []const u8,
};

pub const Brief = struct {
    name: []const u8,
    at_minutes: u16,
    topics: []const Topic,
    /// The conversation it posts to (`to =`).
    to: []const u8 = "main",

    /// A copy whose every slice is in `a` (a background run's own).
    pub fn clone(b: Brief, a: std.mem.Allocator) !Brief {
        const topics = try a.alloc(Topic, b.topics.len);
        for (b.topics, topics) |tp, *o| o.* = .{ .name = try a.dupe(u8, tp.name), .feeds = try dupeList(a, tp.feeds), .searches = try dupeList(a, tp.searches) };
        return .{ .name = try a.dupe(u8, b.name), .at_minutes = b.at_minutes, .topics = topics, .to = try a.dupe(u8, b.to) };
    }
};

fn dupeList(a: std.mem.Allocator, list: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |x, *o| o.* = try a.dupe(u8, x);
    return out;
}

/// briefs.ini, read by the one parser of tasks.ini, briefs.ini and
/// triggers.ini (triggers.zig): at, to, topic lines.
pub fn parseBriefs(arena: std.mem.Allocator, text: []const u8) Error![]Brief {
    var d: triggers.Diag = .{};
    const list = triggers.parse(arena, text, .briefs, &d) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadTrigger => error.BadConfig,
    };
    return triggers.briefsOf(arena, list);
}

/// "Name | https://feed | search: words" → a topic.
pub fn parseTopic(arena: std.mem.Allocator, v: []const u8) Error!Topic {
    var feeds: std.ArrayList([]const u8) = .empty;
    var searches: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, v, '|');
    const name = std.mem.trim(u8, it.next() orelse "", " \t");
    if (name.len == 0) return error.BadConfig;
    while (it.next()) |part| {
        const p = std.mem.trim(u8, part, " \t");
        if (p.len == 0) continue;
        if (std.mem.startsWith(u8, p, "search:")) {
            const q = std.mem.trim(u8, p["search:".len..], " \t");
            if (q.len == 0) return error.BadConfig;
            try searches.append(arena, q);
        } else if (std.mem.startsWith(u8, p, "https://") or std.mem.startsWith(u8, p, "http://")) {
            try feeds.append(arena, p);
        } else return error.BadConfig;
    }
    if (feeds.items.len + searches.items.len == 0) return error.BadConfig;
    return .{ .name = name, .feeds = feeds.items, .searches = searches.items };
}

/// The line `/topic add` appends to a brief section.
pub fn formatTopic(arena: std.mem.Allocator, topic: Topic) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "topic = {s}", .{topic.name});
    for (topic.feeds) |f| try out.print(arena, " | {s}", .{f});
    for (topic.searches) |s| try out.print(arena, " | search: {s}", .{s});
    return out.items;
}

pub const Task = struct {
    name: []const u8,
    at_minutes: ?u16 = null,
    every_minutes: ?u32 = null,
    /// Bit 0 = Monday … bit 6 = Sunday.
    days: u7 = 0x7f,
    /// A schedule of triggers.ini for one day (`on = 2026-11-28`, days
    /// since 1970, the owner's time): it runs once, at `at_minutes` or the
    /// first moment after it harness is up, and its section is removed.
    on_day: ?i64 = null,
    do: []const u8 = "",
    /// The conversation it posts to (`to =`).
    to: []const u8 = "main",
    /// The definition that runs it (`agent =`).
    agent: []const u8 = "main",
    /// A schedule of triggers.ini may say a fixed text instead of `do`
    /// (no model call), or start a workflow (its name).
    say: []const u8 = "",
    start: []const u8 = "",
    /// The text a schedule's workflow starts with (`start = workflow NAME TEXT`).
    start_input: []const u8 = "",
    /// It is a schedule of triggers.ini, not a task of tasks.ini.
    in_triggers: bool = false,
    /// `do_file = NAME.md`: `do` is read from tasks/NAME.md (taskfiles.zig).
    do_file: []const u8 = "",

    /// A copy whose every slice is in `a` (a background run's own).
    pub fn clone(tk: Task, a: std.mem.Allocator) !Task {
        var o = tk;
        inline for (.{ "name", "do", "to", "agent", "say", "start", "start_input", "do_file" }) |f| @field(o, f) = try a.dupe(u8, @field(tk, f));
        return o;
    }
};

pub const day_names = [_][]const u8{ "mon", "tue", "wed", "thu", "fri", "sat", "sun" };

/// tasks.ini, read by the one parser of tasks.ini, briefs.ini and
/// triggers.ini (triggers.zig): at, every, days, do, to, agent.
pub fn parseTasks(arena: std.mem.Allocator, text: []const u8) Error![]Task {
    var d: triggers.Diag = .{};
    const list = triggers.parse(arena, text, .tasks, &d) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadTrigger => error.BadConfig,
    };
    return triggers.tasksOf(arena, list);
}

/// "15m", "2h" → minutes; at least 5.
pub fn parseEvery(v: []const u8) error{BadEvery}!u32 {
    if (v.len < 2) return error.BadEvery;
    const n = std.fmt.parseInt(u32, v[0 .. v.len - 1], 10) catch return error.BadEvery;
    const minutes = switch (v[v.len - 1]) {
        'm' => n,
        'h' => std.math.mul(u32, n, 60) catch return error.BadEvery,
        else => return error.BadEvery,
    };
    if (minutes < 5) return error.BadEvery;
    return minutes;
}

pub fn parseDays(v: []const u8) error{BadDays}!u7 {
    var mask: u7 = 0;
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |raw| {
        const d = std.mem.trim(u8, raw, " \t");
        const i = for (day_names, 0..) |name, i| {
            if (std.ascii.eqlIgnoreCase(d, name)) break i;
        } else return error.BadDays;
        mask |= @as(u7, 1) << @intCast(i);
    }
    if (mask == 0) return error.BadDays;
    return mask;
}

/// Written by `harness init`.
pub const defaults_ini =
    \\; harness settings. Lines starting with ; are comments.
    \\[model]
    \\provider = omnigate                 ; the default provider: omnigate, anthropic, openrouter, opencode, openai or a [provider NAME] section
    \\                                    ; omnigate with no url, and ANTHROPIC_API_KEY or OPENAI_API_KEY set: that provider and its models
    \\url =                               ; omnigate's address (required for omnigate), like https://omnigate.example.com
    \\model = claude-sonnet               ; the agent's model (PROVIDER:MODEL picks another provider)
    \\memory_model = claude-haiku         ; for writing memories
    \\worker_model = claude-haiku         ; for helpers (delegate)
    \\; private_model = local:llama3.1:8b  ; the model of private conversations (/private on): PROVIDER:MODEL; unset: the same models as elsewhere
    \\key = omnigate                      ; secret holding the omnigate key
    \\max_tokens = 32000                  ; most a reply may be (a long file written in one call needs room)
    \\; Other gateways: a [provider NAME] section each (README: Models and providers),
    \\; their keys stored with harness secret add NAME.
    \\; Where each model call goes, by rules: a [route] section (README: The router).
    \\
    \\[search]
    \\url = https://api.search.brave.com
    \\key = search                        ; secret holding the search API key
    \\
    \\[chat]
    \\telegram = on
    \\token = telegram                    ; secret holding the bot token
    \\api = https://api.telegram.org
    \\utc_offset = auto                   ; times: this computer's zone, or +HH:MM
    \\
    \\[limits]
    \\steps_per_turn = 100
    \\turn_seconds = 600
    \\tool_output_bytes = 16384
    \\conversation_bytes = 600000
    \\context_tokens = 200000             ; the model's window: compacted past 70% of it
    \\concurrent_runs = 2
    \\approval_seconds = 600
    \\sends_per_run = 10                  ; posts one run may make with send
    \\sends_per_hour = 60                 ; posts to one conversation an hour; past it: logged, not sent
    \\snapshot_mb = 5120                  ; snapshots of folders, all together, at most (MiB)
    \\mcp_tools_inline = 40               ; MCP tools sent whole; past it the model finds them (find_tools)
    \\
    \\[memory]
    \\auto = on
    \\top_size = 20
    \\summaries = on                      ; by day, week and month, in the prompt: a small model call per active conversation a day
    \\; summary_model = claude-haiku       ; their model; default memory_model
    \\; keeper = local:phi3.5             ; memory asked, not read: a model at an own place of [route] answers questions about memory (README: Memory)
    \\
    \\[agents]                            ; helpers started with delegate
    \\parallel = 4                        ; most running at once
    \\steps = 40                          ; model calls per helper
    \\tokens = 150000                     ; input tokens per helper
    \\answer_bytes = 4000
    \\
    \\[browser]
    \\; path = /Applications/Google Chrome.app/Contents/MacOS/Google Chrome
    \\seconds = 30
    \\
    \\[media]                             ; the download tool (README: Media)
    \\; ytdlp = /opt/homebrew/bin/yt-dlp   ; for pages with a video on them; default: next to harness, then on PATH
    \\; gallerydl = /opt/homebrew/bin/gallery-dl ; for photo posts and galleries; default: next to harness, then on PATH
    \\; ffmpeg = /opt/homebrew/bin/ffmpeg  ; joins picture and sound, records a live stream; default: on PATH
    \\dir = media                         ; a folder in the workspace
    \\max_mb = 200                        ; per file, 1 to 4096
    \\max_height = 1080                   ; lines of picture at most, 144 to 4320
    \\seconds = 900                       ; per call, 10 to 7200
    \\max_items = 10                      ; files per call at most, 1 to 100
    \\; cookies = /path/to/cookies.txt    ; hands yt-dlp and gallery-dl these sign-ins
    \\; cookies_from_browser = firefox    ; they read that browser's cookie store: brave, chrome, chromium, edge, firefox, opera, safari, vivaldi, whale
    \\
    \\[money]                             ; MCP tools listed under money = in mcp.ini
    \\max_per_call = 0                    ; in the tool's amount units; 0 = no cap
    \\max_per_day = 0                     ; everything spent in a day, yours and routines'
    \\budget_per_day = 0                  ; what routines may spend without asking you; 0 = none set
    \\budget_per_month = 0                ; routines spend only while a budget is above 0
    \\scheduled = on                      ; on: scheduled runs may move money, within the caps and the budget
    \\triggers = on                       ; on: runs a trigger starts move money as scheduled = says; off: never
    \\workflows = on                      ; on: agent steps of workflows move money as scheduled = says; off: never (tool steps are asked every time)
    \\apps = off                          ; on: runs an app starts move money as scheduled = says; off: never (an app's own acts never do)
    \\
    \\[apps]                              ; apps in your browser, on this machine only
    \\on = on
    \\port = 0                            ; the desk finds harness here; 0: harness picks a free one and writes it here
    \\act_seconds = 120                   ; the longest one act an app asks for may take
    \\runs_per_hour = 20                  ; runs an app may start in an hour
    \\
    \\[inbox]                             ; what waits for you (/inbox)
    \\questions = 20                      ; questions and approvals waiting at once
    \\remind = 09:00                      ; once a day, if something waited over 12 hours; off: never
    \\
    \\[triggers]                          ; event triggers (triggers.ini)
    \\; check_model = claude-haiku         ; the model of check = lines; default worker_model
    \\checks_per_day = 200                ; check questions a day, all triggers together
    \\runs_per_hour = 20                  ; runs triggers start, all together
    \\runs_per_day = 100
    \\queue = 200                         ; events waiting per trigger; past it the trigger pauses
    \\
    \\[workflows]                         ; workflows (workflows/NAME.wf)
    \\instances = 50                      ; instances going at once, all workflows; past it a start is refused
    \\agent_steps_per_day = 100           ; agent steps a day, all workflows; past it they wait for the next day
    \\
    \\[voice]                             ; voice notes in Telegram (README: Voice notes)
    \\; provider = groq                    ; openai, or a [provider NAME] with api = openai (Groq, a local whisper.cpp)
    \\; model = whisper-large-v3-turbo
    \\; language = pl                      ; the language you speak; empty: found by the service
    \\here = off                           ; on: lines are said on this computer's sound output, in [desk] speak's voice (README: A voice on this computer)
    \\; player = aplay -q                  ; the program that plays the audio file (the file is added last); default: the system's own
    \\
    \\[desk]                              ; the desk, harness's own window (README: Desk)
    \\echo = on                           ; Telegram gets a quiet echo of what you type on the desk
    \\avatar = butler                     ; a folder in avatars/
    \\speak = off                         ; replies read aloud: off, browser, openai, gemini, or a [provider NAME] with api = openai or gemini
    \\; speak_model = tts-1               ; the provider's speech model; default tts-1 (openai), gemini-3.8-flash-lite-tts (gemini)
    \\; speak_voice = alloy               ; its voice; default alloy (openai), Schedar (gemini)
    \\; theme = system                    ; the window's colours: system, bright or dark
    \\; avatar_size = large               ; large above the chat, or small in the lower right corner
    \\
    \\[butler]
    \\; quiet = 22:00-07:00                ; quiet hours, your time: posts of schedules, triggers and workflows wait for a digest
    \\; homemcp = /usr/local/bin/homemcp   ; /setup home runs it; default: next to harness, else on PATH
    \\; carcloud = /usr/local/bin/carcloud ; /setup car runs it; the same
    \\; escalate = 5m anna, 15m piotr      ; an urgent alert you don't answer goes to these members in turn
    \\; calmcp = /usr/local/bin/calmcp     ; /setup calendar runs it; the same
    \\; travel = 30m                      ; how long before an event with a place the diary says it's time to leave
    \\; maps = maps/travel_time           ; a maps MCP server's tool that gives the travel time instead
    \\; warm_below = 5                    ; °C at the car: below it, the warm-car routine asks to warm it before a morning leave-by
    \\; bedtime = 23:30                   ; after it, your first message of the night gets one gentle line (/bedtime)
    \\; evening = 21:00                   ; one message about tomorrow (/evening): the first event, the weather, the car, bills, the inbox
    \\; away_after = 12h                  ; everyone out this long and away mode comes on (README: Away and travel)
    \\; away_temp = 17                    ; the heating while you're away (asked once), °C
    \\; home_temp = 21                    ; the heating to come home to, °C
    \\; airport = 2h                      ; how long before a flight to be at the airport
    \\; flight_status = flights/flight_status ; a flight-status MCP server's tool; none: no status is claimed
    \\
    \\[voice_agent]                       ; Home Assistant's voice assistant answered by harness (README: Home Assistant's voice)
    \\; listen = 192.168.1.20:8765         ; for Home Assistant on another machine: this one's LAN address (default: this machine only)
    \\; token = ha-agent                   ; the secret Home Assistant's API key must be: harness secret add ha-agent
    \\; seconds = 20                       ; a spoken answer's time
    \\; ask_seconds = 30                   ; after a question asked back in a room, how long the answer may take (0: never ask back)
    \\
    \\[proxy]                             ; MCP for other agents on this machine, through the gate (README: MCP)
    \\; listen = off                       ; no proxy (default: this machine only, port 8766, while a client's token is stored)
    \\
    \\; [client claude-code]               ; an outside agent; its token: harness secret add client-claude-code
    \\; servers = github, notes            ; mcp.ini's servers it may reach (none named: none)
    \\; money = off                        ; on: it may call tools that move money (asked every time)
    \\
    \\[mail]                              ; mail (README: Mail); /setup mail writes it
    \\; owner = me@example.com             ; your addresses: only your mail to the butler's address is a message
    \\; mailmcp = /usr/local/bin/mailmcp   ; /setup mail runs it; default: next to harness, else on PATH
    \\; others_at = 18:00                  ; when the day's line about others' mail to the butler comes
    \\
;

pub const rules_example =
    \\# Gate rules: allow | ask | deny, a tool, a pattern (* matches anything).
    \\# A matching deny always wins; otherwise the first matching line decides;
    \\# otherwise the tool's default: shell asks, but runs unasked in a sandbox
    \\# without the network (where your own runs' commands run when a sandbox
    \\# can run here, and routines' always); web, login, download, skill_save,
    \\# mcp (MCP tools, matched as "mcp SERVER/TOOL INPUT"; a server's reads =
    \\# run unasked) and write_file to a path with a part starting with "."
    \\# (.git/config, .npmrc: programs read those as settings) ask; read_file
    \\# outside the workspace asks (allow read_file ~/Downloads/* lets those
    \\# through); fetch and browse read unasked, but once the run read outside
    \\# text an address with a path or query asks; money tools are asked every
    \\# time, whatever the rules; household asks for a medicine's reminders
    \\# (meds_add, meds_remove); the others are allowed.
    \\# send (a post) to a conversation others read is asked every time
    \\# unless an allow rule names it (allow send family).
    \\# agent_save (a new agent definition, or a change to the agent's own),
    \\# trigger add (a trigger the agent proposes) and workflow save (a
    \\# workflow it proposes) are asked every time, whatever the rules; a deny
    \\# rule stops them; trigger rm, workflow start and workflow stop ask.
    \\# app_save (an app the agent built) and env_save (an environment it
    \\# proposes) are asked every time, whatever the rules; a deny rule stops
    \\# them. Not used yet (its tool comes later): mail asks.
    \\# A line [agent:NAME], [owner], [schedule:NAME], [trigger:NAME] or
    \\# [workflow:NAME] starts rules for those calls only (a workflow's tool
    \\# steps are [workflow:NAME]'s, not a definition's); [all] goes back to
    \\# rules for every call. shell@NAME is for commands in environment NAME
    \\# (host, sandbox, or one environments.ini names).
    \\# A * in a shell allow line never stands for ; & | ` $ < > (a command
    \\# joined to another); "git status *" covers "git status" too.
    \\# [member] and [member:NAME] are for household members (README:
    \\# Household); for a member, lines outside them only deny or ask.
    \\# [room] and [room:NAME] are for speech in the house through Home
    \\# Assistant's voice assistant (README: Home Assistant's voice), the
    \\# same way: [room:living_room] for one room.
    \\# [harness:NAME] is for harness's own jobs ([harness:away]: away
    \\# mode's lights); no task, brief or schedule of yours is ever one.
    \\# In a run that read outside text, after the agent writes a file in the
    \\# workspace, a shell command that a rule or a 24 h grant allows is asked
    \\# first, naming the files, until you allow one.
    \\# "Always" on a question adds its allow line at the end of this file.
    \\#
    \\# deny  shell rm -rf *
    \\# allow fetch https://news.ycombinator.com/*
    \\# allow shell git status
    \\
;

pub const briefs_example =
    \\; Briefs: when to send, and topics with their sources.
    \\; topic = Name | feed URL | search: words
    \\; to = NAME posts it to that conversation (default main, the private chat).
    \\;
    \\; [morning]
    \\; at = 07:00
    \\; topic = Zig | https://ziglang.org/news/index.xml | search: zig release
    \\
;

pub const triggers_example =
    \\; Triggers: an event source with a filter; a match starts a run (do),
    \\; says a line without the model (say), or starts a workflow (start).
    \\; A section's keys give its kind: feed = URL, search = WORDS,
    \\; page = URL (json = PATH for a value), file = FOLDER/PATTERN,
    \\; mcp = SERVER resource URI or SERVER/TOOL {"json": "input"} (key = FIELD);
    \\; every or at alone is a schedule (at with days, or with
    \\; on = 2026-11-28 for that one day, once), topic lines a brief.
    \\; Then: every (feed 1h, search 6h, page 1h, file 1m, mcp 15m) or at
    \\; (+ days); match = FIELD OP VALUE (each must hold), skip = FIELD OP
    \\; VALUE; check = a yes/no question for the model; one of do, say
    \\; ({field} filled in) and start = workflow NAME; agent, tools, to,
    \\; max_runs (6 an hour), max_events (20 a run), checks_per_day (50).
    \\; A first poll only marks what is there. README: Triggers.
    \\;
    \\; [btc]
    \\; page = https://api.coinbase.com/v2/prices/BTC-USD/spot
    \\; json = data.amount
    \\; every = 5m
    \\; match = move > 3
    \\; say = BTC {value} ({change}% since the last message)
    \\
;

pub const tasks_example =
    \\; Scheduled tasks: the agent runs `do` at a time (`at`, optional `days`)
    \\; or every N minutes (`every = 15m`, at least 5m). Its answer is sent to
    \\; you unless it is NOTHING; to = NAME posts it to that conversation
    \\; (default main, the private chat; a new name opens that topic);
    \\; agent = NAME runs it as that definition (default main, agents/).
    \\; do_file = NAME.md instead of do: the instructions are the file
    \\; tasks/NAME.md, read whole (several lines, ; and # kept).
    \\;
    \\; [weekly-review]
    \\; at = 18:00
    \\; days = fri
    \\; do = Summarise what you did for me this week.
    \\
;

const t = std.testing;

test "config_defaults_when_empty" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const c = try parse(arena.allocator(), "");
    // no omnigate address until the owner sets one: a default could hand the key to whatever listens there
    try t.expectEqualStrings("", c.model.url);
    try t.expectEqualStrings("", (try parse(arena.allocator(), "[model]\nurl =\n")).model.url);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "127.0.0.1") == null);
    try t.expectError(error.BadConfig, parse(arena.allocator(), "[model]\nmodel =\n"));
    try t.expectError(error.BadConfig, parse(arena.allocator(), "[search]\nurl =\n"));
    try t.expectEqual(100, c.limits.steps_per_turn);
    try t.expectEqual(600, c.limits.turn_seconds);
    try t.expectEqual(16384, c.limits.tool_output_bytes);
    try t.expectEqual(600000, c.limits.conversation_bytes);
    try t.expectEqual(200000, c.limits.context_tokens);
    try t.expectEqual(2, c.limits.concurrent_runs);
    try t.expectEqual(600, c.limits.approval_seconds);
    try t.expectEqual(20, c.memory.top_size);
    try t.expect(c.memory.auto);
    try t.expectEqual(32000, c.model.max_tokens);
    // the written defaults read back as the defaults, but for the time:
    // a new folder's follows the computer's zone (a file without the line: UTC)
    try t.expect(!c.utc_auto);
    var d = try parse(arena.allocator(), defaults_ini);
    try t.expect(d.utc_auto);
    d.utc_auto = false;
    try t.expectEqualDeep(c, d);
}

test "a_key_at_hand_with_no_provider_set_up_picks_that_provider" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // init's settings and ANTHROPIC_API_KEY: Anthropic, with its own models
    var d = try parse(a, defaults_ini);
    try t.expectEqualStrings("anthropic", autoProvider(&d, .{ .anthropic = true, .openai = true }).?);
    try t.expectEqualStrings("anthropic", d.model.provider);
    try t.expectEqualStrings("claude-opus-5-5", d.model.model);
    try t.expectEqualStrings("claude-sonnet-5-5", d.model.worker_model);
    try t.expectEqualStrings("claude-haiku-5-5", d.model.memory_model);
    var o = try parse(a, "");
    try t.expectEqualStrings("openai", autoProvider(&o, .{ .openai = true }).?);
    try t.expectEqualStrings("gpt-5", o.model.model);
    // no key: as it was
    var n = try parse(a, "");
    try t.expect(autoProvider(&n, .{}) == null);
    try t.expectEqualStrings("omnigate", n.model.provider);
    // a provider set up, or omnigate with an address: never changed
    for ([_][]const u8{ "[model]\nprovider = openrouter\n", "[model]\nurl = https://omnigate.example.com\n", "[provider omnigate]\nurl = https://omnigate.example.com\n" }) |text| {
        var x = try parse(a, text);
        try t.expect(autoProvider(&x, .{ .anthropic = true }) == null);
    }
    // a model the owner named stays
    var m = try parse(a, "[model]\nmodel = claude-sonnet-5-5\n");
    _ = autoProvider(&m, .{ .anthropic = true });
    try t.expectEqualStrings("claude-sonnet-5-5", m.model.model);
    try t.expectEqualStrings("claude-haiku-5-5", m.model.memory_model);
    // every choice init offers is a provider harness has (a preset, or init's local section)
    for (starters) |s| try t.expect(model.chatPreset(s.provider) or std.mem.eql(u8, s.provider, "local"));
}

test "utc_offset_auto_is_the_computers_zone" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect((try parse(a, "[chat]\nutc_offset = auto\n")).utc_auto);
    try t.expect((try parse(a, "[chat]\nutc_offset = Auto\n")).utc_auto);
    // the last line is the one in use
    const later = try parse(a, "[chat]\nutc_offset = auto\nutc_offset = +01:00\n");
    try t.expect(!later.utc_auto);
    try t.expectEqual(60, later.chat.utc_offset);
    try t.expect((try parse(a, "[chat]\nutc_offset = +01:00\nutc_offset = auto\n")).utc_auto);
    // not a section of its own
    try t.expectError(error.BadConfig, parse(a, "[utc_auto]\nx = 1\n"));
    try t.expectError(error.BadConfig, parse(a, "[chat]\nutc_auto = on\n"));
    try t.expect(std.mem.indexOf(u8, defaults_ini, "\nutc_offset = auto ") != null);
}

test "config_reads_every_section" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const c = try parse(arena.allocator(),
        \\[model]
        \\url = http://10.0.0.2:9000   ; gateway
        \\model = big
        \\memory_model = small
        \\key = og
        \\max_tokens = 1000
        \\[search]
        \\url = http://127.0.0.1:5000
        \\key = brave
        \\[chat]
        \\telegram = off
        \\token = bot
        \\api = http://127.0.0.1:5001
        \\utc_offset = +01:00
        \\[limits]
        \\steps_per_turn = 3
        \\turn_seconds = 30
        \\tool_output_bytes = 100
        \\conversation_bytes = 5000
        \\concurrent_runs = 1
        \\approval_seconds = 5
        \\[memory]
        \\auto = off
        \\top_size = 4
    );
    try t.expectEqualStrings("http://10.0.0.2:9000", c.model.url);
    try t.expectEqualStrings("big", c.model.model);
    try t.expectEqualStrings("small", c.model.memory_model);
    try t.expectEqualStrings("og", c.model.key);
    try t.expectEqual(1000, c.model.max_tokens);
    try t.expectEqualStrings("brave", c.search.key);
    try t.expect(!c.chat.telegram);
    try t.expectEqualStrings("bot", c.chat.token);
    try t.expectEqualStrings("http://127.0.0.1:5001", c.chat.api);
    try t.expectEqual(60, c.chat.utc_offset);
    try t.expectEqual(3, c.limits.steps_per_turn);
    try t.expectEqual(30, c.limits.turn_seconds);
    try t.expectEqual(100, c.limits.tool_output_bytes);
    try t.expectEqual(5000, c.limits.conversation_bytes);
    try t.expectEqual(1, c.limits.concurrent_runs);
    try t.expectEqual(5, c.limits.approval_seconds);
    try t.expect(!c.memory.auto);
    try t.expectEqual(4, c.memory.top_size);
}

test "memory_reads_summaries_and_their_model" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // on, with the memory model, unless config.ini says otherwise
    const d = try parse(a, "");
    try t.expect(d.memory.summaries);
    try t.expectEqualStrings("", d.memory.summary_model);
    const c = try parse(a, "[memory]\nsummaries = off\nsummary_model = anthropic:claude-haiku-4-5\n");
    try t.expect(!c.memory.summaries);
    try t.expectEqualStrings("anthropic:claude-haiku-4-5", c.memory.summary_model);
    try t.expectError(error.BadConfig, parse(a, "[memory]\nsummaries = sometimes\n"));
    try t.expect(std.mem.indexOf(u8, defaults_ini, "summaries = on") != null);
}

test "config_rejects_unknown_section_and_bad_numbers" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.BadConfig, parse(a, "[nope]\nx = 1"));
    try t.expectError(error.BadConfig, parse(a, "[limits]\nsteps_per_turn = many"));
    try t.expectError(error.BadConfig, parse(a, "[limits]\nunknown = 1"));
    try t.expectError(error.BadConfig, parse(a, "[memory]\nauto = maybe"));
    try t.expectError(error.BadConfig, parse(a, "[model]\njust words"));
    try t.expectError(error.BadConfig, parse(a, "[chat]\nutc_offset = 1"));
}

test "briefs_parse_topics_with_feeds_and_searches" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const b = try parseBriefs(arena.allocator(),
        \\[morning]
        \\at = 07:00
        \\topic = Zig | https://ziglang.org/news/index.xml | search: zig 0.18 release
        \\topic = AI agents | https://news.ycombinator.com/rss | search: agent harness
    );
    try t.expectEqual(1, b.len);
    try t.expectEqualStrings("morning", b[0].name);
    try t.expectEqual(420, b[0].at_minutes);
    try t.expectEqual(2, b[0].topics.len);
    try t.expectEqualStrings("Zig", b[0].topics[0].name);
    try t.expectEqualStrings("https://ziglang.org/news/index.xml", b[0].topics[0].feeds[0]);
    try t.expectEqualStrings("zig 0.18 release", b[0].topics[0].searches[0]);
    try t.expectEqualStrings("AI agents", b[0].topics[1].name);
    const line = try formatTopic(arena.allocator(), b[0].topics[0]);
    try t.expectEqualStrings("topic = Zig | https://ziglang.org/news/index.xml | search: zig 0.18 release", line);
    try t.expectError(error.BadConfig, parseBriefs(arena.allocator(), "[m]\ntopic = X | ftp://x"));
    try t.expectError(error.BadConfig, parseBriefs(arena.allocator(), "[m]\ntopic = X"));
    try t.expectError(error.BadConfig, parseBriefs(arena.allocator(), "[m]\nat = 25:00"));
}

test "offset_parses_signs_and_rejects_garbage" {
    try t.expectEqual(60, try parseOffset("+01:00"));
    try t.expectEqual(-330, try parseOffset("-05:30"));
    try t.expectEqual(0, try parseOffset("+00:00"));
    try t.expectError(error.BadOffset, parseOffset("01:00"));
    try t.expectError(error.BadOffset, parseOffset("+1:00"));
    try t.expectError(error.BadOffset, parseOffset("+15:00"));
    try t.expectError(error.BadOffset, parseOffset("+01:60"));
}

test "tasks_parse_at_every_days_and_refuse_every_under_5m" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ts = try parseTasks(a,
        \\[btc-watch]
        \\every = 15m
        \\do = Check the BTC price and tell me if it moved more than 3% since the last check.
        \\[weekly-review]
        \\at = 18:00
        \\days = fri, sat
        \\do = Summarise the week.
    );
    try t.expectEqual(2, ts.len);
    try t.expectEqual(15, ts[0].every_minutes.?);
    try t.expectEqual(null, ts[0].at_minutes);
    try t.expectEqual(0x7f, ts[0].days);
    try t.expectEqual(18 * 60, ts[1].at_minutes.?);
    try t.expectEqual(0b0110000, ts[1].days);
    try t.expectEqual(120, try parseEvery("2h"));
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\nevery = 4m\ndo = y"));
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\nevery = 5m"));
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\nat = 07:00\nevery = 5m\ndo = y"));
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\ndo = y"));
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\nat = 07:00\ndays = someday\ndo = y"));
}

test "tasks_and_briefs_name_their_conversation" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ts = try parseTasks(a, "[watch]\nevery = 5m\nto = house-search\ndo = Look for flats.\n[plain]\nevery = 5m\ndo = x\n");
    try t.expectEqualStrings("house-search", ts[0].to);
    // no `to`: the private chat
    try t.expectEqualStrings("main", ts[1].to);
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\nevery = 5m\nto = House Search\ndo = y"));
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\nevery = 5m\nto = a/b\ndo = y"));
    const bs = try parseBriefs(a, "[morning]\nat = 07:00\nto = news\ntopic = Zig | https://ziglang.org/news/index.xml\n");
    try t.expectEqualStrings("news", bs[0].to);
    try t.expectEqualStrings("main", (try parseBriefs(a, "[m]\ntopic = Z | https://z.org/f\n"))[0].to);
    try t.expectError(error.BadConfig, parseBriefs(a, "[m]\nto = rm\ntopic = Z | https://z.org/f\n"));
    const c = try parse(a, "");
    try t.expectEqual(10, c.limits.sends_per_run);
    try t.expectEqual(60, c.limits.sends_per_hour);
    try t.expectEqual(3, (try parse(a, "[limits]\nsends_per_hour = 3\n")).limits.sends_per_hour);
}

test "tasks_name_their_agent" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ts = try parseTasks(a, "[watch]\nevery = 5m\nagent = researcher\ndo = Look.\n[plain]\nevery = 5m\ndo = x\n");
    try t.expectEqualStrings("researcher", ts[0].agent);
    // no agent: main
    try t.expectEqualStrings("main", ts[1].agent);
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\nevery = 5m\nagent = Research\ndo = y"));
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\nevery = 5m\nagent = rm\ndo = y"));
}

test "agents_browser_and_money_sections" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const d = try parse(arena.allocator(), "");
    try t.expectEqualStrings("claude-haiku", d.model.worker_model);
    try t.expectEqual(4, d.agents.parallel);
    try t.expectEqual(40, d.agents.steps);
    try t.expectEqual(150000, d.agents.tokens);
    try t.expectEqual(4000, d.agents.answer_bytes);
    try t.expectEqual(0, d.money.max_per_call);
    // on by default: with no budget nothing moves unattended
    try t.expect(d.money.scheduled);
    try t.expectEqual(0, d.money.budget_per_day);
    try t.expectEqual(0, d.money.budget_per_month);
    const c = try parse(arena.allocator(), "[model]\nworker_model = tiny\n[agents]\nparallel = 2\n[browser]\npath = /opt/chrome\n[money]\nmax_per_call = 100\nmax_per_day = 500\nscheduled = on\n");
    try t.expectEqualStrings("tiny", c.model.worker_model);
    try t.expectEqual(2, c.agents.parallel);
    try t.expectEqualStrings("/opt/chrome", c.browser.path);
    try t.expectEqual(100, c.money.max_per_call);
    try t.expectEqual(500, c.money.max_per_day);
    try t.expect(c.money.scheduled);
    _ = try parse(arena.allocator(), defaults_ini);
}

test "media_section_reads_its_limits_and_refuses_what_is_out_of_range" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a, "");
    try t.expectEqualStrings("", d.media.ytdlp);
    try t.expectEqualStrings("", d.media.ffmpeg);
    try t.expectEqualStrings("media", d.media.dir);
    try t.expectEqual(200, d.media.max_mb);
    try t.expectEqual(1080, d.media.max_height);
    try t.expectEqual(900, d.media.seconds);
    try t.expectEqualStrings("", d.media.cookies);
    try t.expectEqualStrings("", d.media.cookies_from_browser);
    try t.expectEqualStrings("", d.media.gallerydl);
    try t.expectEqual(10, d.media.max_items);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "\nmax_items = 10 ") != null);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "\n; gallerydl = ") != null);
    // the file harness writes says the same, and shows the section
    try t.expectEqualDeep(d.media, (try parse(a, defaults_ini)).media);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "\n[media]") != null);

    const c = try parse(a, "[media]\nytdlp = /opt/bin/yt-dlp\nffmpeg = /opt/bin/ffmpeg\ndir = in/media.d\nmax_mb = 4096\nmax_height = 144\nseconds = 7200\ncookies = /home/me/My Cookies/cookies.txt\ncookies_from_browser = firefox\n");
    try t.expectEqualStrings("/opt/bin/yt-dlp", c.media.ytdlp);
    try t.expectEqualStrings("/opt/bin/ffmpeg", c.media.ffmpeg);
    try t.expectEqualStrings("in/media.d", c.media.dir);
    try t.expectEqual(4096, c.media.max_mb);
    try t.expectEqual(144, c.media.max_height);
    try t.expectEqual(7200, c.media.seconds);
    try t.expectEqualStrings("/home/me/My Cookies/cookies.txt", c.media.cookies);
    try t.expectEqualStrings("firefox", c.media.cookies_from_browser);
    _ = try parse(a, "[media]\nmax_mb = 1\nmax_height = 4320\nseconds = 10\ncookies_from_browser = safari\n");
    const g = try parse(a, "[media]\ngallerydl = /opt/bin/gallery-dl\nmax_items = 100\n");
    try t.expectEqualStrings("/opt/bin/gallery-dl", g.media.gallerydl);
    try t.expectEqual(100, g.media.max_items);
    try t.expectEqual(1, (try parse(a, "[media]\nmax_items = 1\n")).media.max_items);

    for ([_][]const u8{
        "[media]\nmax_mb = 0\n",
        "[media]\nmax_mb = 4097\n",
        "[media]\nmax_height = 143\n",
        "[media]\nmax_height = 4321\n",
        "[media]\nseconds = 9\n",
        "[media]\nseconds = 7201\n",
        // a folder in the workspace, by plain names
        "[media]\ndir = /srv/media\n",
        "[media]\ndir = ../media\n",
        "[media]\ndir = a/../b\n",
        "[media]\ndir = a//b\n",
        "[media]\ndir = media/\n",
        "[media]\ndir = my media\n",
        "[media]\ndir = C:\\media\n",
        "[media]\ndir = .\n",
        // a browser yt-dlp reads cookies from, by its name alone
        "[media]\ncookies_from_browser = netscape\n",
        "[media]\ncookies_from_browser = Firefox\n",
        "[media]\ncookies_from_browser = firefox:Profile 1\n",
        // a program is a path or a name, never an option
        "[media]\nytdlp = --exec\n",
        "[media]\nffmpeg = -i\n",
        "[media]\ncookies = --cookies\n",
        "[media]\ngallerydl = --exec\n",
        "[media]\nmax_items = 0\n",
        "[media]\nmax_items = 101\n",
    }) |text| {
        t.expectError(error.BadMedia, parse(a, text)) catch |e| {
            std.debug.print("not refused: {s}\n", .{text});
            return e;
        };
    }
    try t.expect(reason(error.BadMedia) != null);
    try t.expectError(error.BadConfig, parse(a, "[media]\nheight = 720\n"));
}

test "budgets_are_read_from_money" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try parse(a, "[money]\nbudget_per_day = 30\nbudget_per_month = 200\n");
    try t.expectEqual(30, c.money.budget_per_day);
    try t.expectEqual(200, c.money.budget_per_month);
    // 0: limits nothing on its own
    try t.expectEqual(0, (try parse(a, "[money]\nbudget_per_day = 0\n")).money.budget_per_day);
    try t.expectError(error.BadConfig, parse(a, "[money]\nbudget_per_day = lots\n"));
    // the shipped file says each key, so an upgrade can tell it from an old one
    try t.expect(std.mem.indexOf(u8, defaults_ini, "\nbudget_per_day = 0") != null);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "\nscheduled = on") != null);
}

test "inbox_settings_read_questions_and_remind" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a, "");
    try t.expectEqual(20, d.inbox.questions);
    try t.expectEqual(9 * 60, d.inbox.remind.?);
    const c = try parse(a, "[inbox]\nquestions = 3\nremind = 18:30\n");
    try t.expectEqual(3, c.inbox.questions);
    try t.expectEqual(18 * 60 + 30, c.inbox.remind.?);
    try t.expectEqual(null, (try parse(a, "[inbox]\nremind = off\n")).inbox.remind);
    try t.expectError(error.BadConfig, parse(a, "[inbox]\nremind = 25:00\n"));
    try t.expectError(error.BadConfig, parse(a, "[inbox]\nquestions = 0\n"));
    try t.expectEqualDeep(d.inbox, (try parse(a, defaults_ini)).inbox);
}

test "inits_rules_comment_names_each_tool_that_asks_by_default" {
    const gate = @import("gate.zig");
    // the comment is what an owner reads to learn the defaults: every tool
    // that asks must be named there, and none that is always allowed; one
    // that asks only for some arguments (write_file to a dot path, which
    // programs read as settings) is named with when
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var grants: gate.Grants = .init(t.allocator);
    defer grants.deinit();
    const g: gate.Gate = .{ .io = t.io, .rules = &.{}, .grants = &grants, .workspace = try tmp.dir.realPathFileAlloc(t.io, ".", a) };
    const comment = rules_example[0 .. std.mem.indexOf(u8, rules_example, "#\n") orelse rules_example.len];
    inline for (@typeInfo(gate.Tool).@"enum".field_names) |name| {
        const tool = @field(gate.Tool, name);
        // a page read asks once the run read outside text, when its address
        // could carry what was read
        const page = (tool == .fetch or tool == .browse) and g.decide(a, tool, "https://example.com/a?q=1", 1000, .{ .outside = true }).action == .ask;
        // a file outside the workspace asks
        const outside = tool == .read_file and g.decide(a, tool, "/elsewhere/a", 1000, .{}).action == .ask;
        // the household tool asks for a medicine's reminders
        const meds = tool == .household and g.decide(a, tool, "meds_add", 1000, .{}).action == .ask;
        const asks = tool.default() == .ask or page or outside or meds or g.decide(a, tool, ".npmrc", 1000, .{}).action == .ask;
        const named = hasWord(comment, name);
        if (asks != named) {
            std.debug.print("{s} (asks by default: {}) is {s} in:\n{s}\n", .{ name, asks, if (named) "named" else "not named", comment });
            return error.TestUnexpectedResult;
        }
    }
    try t.expect(std.mem.indexOf(u8, comment, "write_file to a path with a part starting with \".\"") != null);
}

/// `word` as a whole word in `text` ("skill" is not in "skill_save").
fn hasWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |i| {
        const end = i + word.len;
        const before_ok = i == 0 or !(std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '_');
        const after_ok = end == text.len or !(std.ascii.isAlphanumeric(text[end]) or text[end] == '_');
        if (before_ok and after_ok) return true;
        from = i + 1;
    }
    return false;
}

test "a_provider_section_overrides_a_preset" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try parse(a,
        \\[provider openrouter]
        \\key = or-key
        \\url = http://127.0.0.1:9/api/v1
        \\header = HTTP-Referer: https://example.org
        \\header = X-Title: harness
        \\cache = off
    );
    const set = try model.Providers.resolve(a, providerSettings(c), model.no_keys);
    const orp = set.find("openrouter").?;
    // what the section says, and the preset's for the rest
    try t.expectEqual(model.Api.openai, orp.api);
    try t.expectEqual(model.Auth.bearer, orp.auth);
    try t.expectEqualStrings("http://127.0.0.1:9/api/v1", orp.url);
    try t.expectEqualStrings("or-key", orp.key_name);
    try t.expect(!orp.cache);
    try t.expectEqual(2, orp.headers.len);
    try t.expectEqualStrings("HTTP-Referer", orp.headers[0].name);
    try t.expectEqualStrings("https://example.org", orp.headers[0].value);
    try t.expectEqualStrings("X-Title", orp.headers[1].name);
    try t.expectEqualStrings("harness", orp.headers[1].value);
    // the other presets as they are
    const an = set.find("anthropic").?;
    try t.expectEqual(model.Api.anthropic, an.api);
    try t.expectEqualStrings("https://api.anthropic.com/v1", an.url);
    try t.expectEqual(model.Auth.x_api_key, an.auth);
    try t.expect(an.cache);
    try t.expectEqualStrings("anthropic", an.key_name);
    try t.expectEqual(0, an.headers.len);
    // harness init's settings: no section, omnigate the default
    const d = try parse(a, defaults_ini);
    try t.expectEqual(0, d.providers.len);
    try t.expectEqualStrings("omnigate", d.model.provider);
}

test "a_new_provider_needs_api_and_url" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.ProviderNeedsApiAndUrl, parse(a, "[provider local]\n"));
    try t.expectError(error.ProviderNeedsApiAndUrl, parse(a, "[provider local]\nurl = http://127.0.0.1:11434/v1\n"));
    try t.expectError(error.ProviderNeedsApiAndUrl, parse(a, "[provider local]\napi = openai\n"));
    const c = try parse(a, "[provider local]\napi = openai\nurl = http://127.0.0.1:11434/v1\n[provider proxy]\napi = anthropic\nurl = https://proxy.example.com/v1\n");
    const set = try model.Providers.resolve(a, providerSettings(c), model.no_keys);
    // the defaults of a new provider follow its format
    const local = set.find("local").?;
    try t.expectEqual(model.Api.openai, local.api);
    try t.expectEqual(model.Auth.bearer, local.auth);
    try t.expect(!local.cache);
    try t.expectEqualStrings("local", local.key_name);
    try t.expectEqualStrings("http://127.0.0.1:11434/v1", local.url);
    const proxy = set.find("proxy").?;
    try t.expectEqual(model.Api.anthropic, proxy.api);
    try t.expectEqual(model.Auth.x_api_key, proxy.auth);
    try t.expect(proxy.cache);
    // the default provider must be one
    try t.expectError(error.UnknownProvider, parse(a, "[model]\nprovider = nowhere\n"));
    const lc = try parse(a, "[model]\nprovider = local\n[provider local]\napi = openai\nurl = http://127.0.0.1:11434/v1\n");
    const ls = try model.Providers.resolve(a, providerSettings(lc), model.no_keys);
    try t.expectEqualStrings("local", ls.list[ls.default].name);
    // a section missing a key is named at its header
    const why = (try @import("core.zig").parseProblem(a, "config.ini", "[model]\nurl = http://127.0.0.1:1\n[provider local]\nurl = http://127.0.0.1:11434/v1\n", parse)).?;
    if (!std.mem.startsWith(u8, why, "config.ini line 3 has an error: [provider local] (a provider that is not a preset needs api")) {
        std.debug.print("got: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
}

test "provider_sections_refuse_bad_values" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "api = grpc", "auth = basic", "cache = maybe", "url = ftp://x", "url = http://h/a b", "key = Bad Key", "colour = red" }) |line| {
        try t.expectError(error.BadProvider, parse(a, try std.fmt.allocPrint(a, "[provider openrouter]\n{s}\n", .{line})));
    }
    try t.expectError(error.BadProvider, parse(a, "[provider Bad:Name]\napi = openai\nurl = http://h\n"));
    try t.expectError(error.BadProvider, parse(a, "[provider a/b]\napi = openai\nurl = http://h\n"));
    for ([_][]const u8{ "NoColon", "Authorization: Bearer x", "x-api-key: y", "Host: h", ": v", "X-A:", "anthropic-version: 2024-01-01" }) |h| {
        try t.expectError(error.BadHeader, parse(a, try std.fmt.allocPrint(a, "[provider openrouter]\nheader = {s}\n", .{h})));
    }
    var nine: std.ArrayList(u8) = .empty;
    try nine.appendSlice(a, "[provider openrouter]\n");
    for (0..9) |i| try nine.print(a, "header = X-H{d}: v\n", .{i});
    try t.expectError(error.BadHeader, parse(a, nine.items));
    for ([_]anyerror{ error.BadProvider, error.BadHeader, error.ProviderNeedsApiAndUrl, error.UnknownProvider }) |e| try t.expect(reason(e) != null);
}

test "providers_take_api_gemini_and_its_key_header" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try parse(a, "[provider gem]\napi = gemini\nurl = https://proxy.example.com/v1beta\nauth = x-goog-api-key\n");
    try t.expectEqual(model.Api.gemini, c.providers[0].api.?);
    try t.expectEqual(model.Auth.x_goog_api_key, c.providers[0].auth.?);
    try t.expectEqual(model.Api.gemini, providerApi(c, "gem").?);
    try t.expectEqual(model.Api.gemini, providerApi(c, "gemini").?);
    try t.expect(providerApi(c, "nowhere") == null);
    // the key is a stored secret, never a header line
    try t.expectError(error.BadHeader, parse(a, "[provider gem]\napi = gemini\nurl = https://p.example.com\nheader = x-goog-api-key: k\n"));
    try t.expectError(error.BadHeader, parse(a, "[provider gem]\napi = gemini\nurl = https://p.example.com\nheader = X-Goog-Api-Key: k\n"));
    try t.expect(std.mem.indexOf(u8, reason(error.BadProvider).?, "gemini") != null);
    try t.expect(std.mem.indexOf(u8, reason(error.BadProvider).?, "x-goog-api-key") != null);
    try t.expect(std.mem.indexOf(u8, reason(error.ProviderNeedsApiAndUrl).?, "gemini") != null);
}

test "a_chat_model_on_gemini_is_refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "[model]\nprovider = gemini\n",
        "[model]\nmodel = gemini:gemini-3.8-flash\n",
        "[model]\nworker_model = gemini:x\n",
        "[model]\nmemory_model = gemini:x\n",
        "[memory]\nsummary_model = gemini:x\n",
        "[triggers]\ncheck_model = gemini:x\n",
        "[voice_agent]\nmodel = gemini:x\n",
        "[provider g]\napi = gemini\nurl = https://p.example.com/v1beta\n[model]\nmodel = g:x\n",
        "[provider g]\napi = gemini\nurl = https://p.example.com/v1beta\n[model]\nprovider = g\n",
    }) |text| try t.expectError(error.SpeechOnlyModel, parse(a, text));
    // a model whose name only looks like it: the default provider's
    _ = try parse(a, "[model]\nmodel = gemini-3.8-flash\n");
    // named at its line, with why
    const why = (try @import("core.zig").parseProblem(a, "config.ini", "[model]\nurl = https://o.example.com\nmodel = gemini:x\n", parse)).?;
    if (!std.mem.startsWith(u8, why, "config.ini line 3 has an error: model = gemini:x (api = gemini is for speech only for now ([desk] speak); a model needs a provider with api = anthropic or openai)")) {
        std.debug.print("got: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
}

test "the_model_values_in_use_include_a_private_model" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [4][]const u8 = undefined;
    const d = try parse(a, defaults_ini);
    const dv = modelValues(d, &buf);
    try t.expectEqual(3, dv.len);
    try t.expectEqualStrings(d.model.model, dv[0]);
    const p = try parse(a, "[model]\nprivate_model = openrouter:x/y\n");
    const pv = modelValues(p, &buf);
    try t.expectEqual(4, pv.len);
    try t.expectEqualStrings("openrouter:x/y", pv[3]);
}

test "private_model_names_its_provider" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const local = "[provider local]\napi = openai\nurl = http://127.0.0.1:11434/v1\nauth = none\n";
    const c = try parse(a, local ++ "[model]\nprivate_model = local:llama3.1:8b\n");
    try t.expectEqualStrings("local:llama3.1:8b", c.model.private_model);
    try t.expectEqualStrings("", (try parse(a, local)).model.private_model);
    // a preset is a provider too
    _ = try parse(a, "[model]\nprivate_model = anthropic:claude-x\n");
    // set and cleared again
    try t.expectEqualStrings("", (try parse(a, local ++ "[model]\nprivate_model =\n")).model.private_model);
    for ([_][]const u8{
        // no provider's name: never a model of the default provider
        local ++ "[model]\nprivate_model = llama3.1:8b\n",
        local ++ "[model]\nprivate_model = llama3\n",
        local ++ "[model]\nprivate_model = nowhere:x\n",
        local ++ "[model]\nprivate_model = local:\n",
    }) |text| try t.expectError(error.BadPrivateModel, parse(a, text));
    try t.expectError(error.SpeechOnlyModel, parse(a, "[model]\nprivate_model = gemini:x\n"));
    try t.expect(std.mem.indexOf(u8, reason(error.BadPrivateModel).?, "PROVIDER:MODEL") != null);
    // the starting file names it, commented out
    try t.expect(std.mem.indexOf(u8, defaults_ini, "; private_model = ") != null);
    _ = try parse(a, defaults_ini);
}

test "old_task_and_brief_files_run_as_before" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // read by the one parser of the three files, the same tasks and briefs
    const ts = try parseTasks(a, "; a comment\n[btc-watch]\nevery = 15m\ndo = Check the price.\nto = house-search\n[weekly review]\nat = 18:00\ndays = fri\nagent = researcher\ndo = Summarise.\n");
    try t.expectEqual(2, ts.len);
    try t.expectEqualStrings("btc-watch", ts[0].name);
    try t.expectEqual(15, ts[0].every_minutes.?);
    try t.expectEqual(null, ts[0].at_minutes);
    try t.expectEqualStrings("Check the price.", ts[0].do);
    try t.expectEqualStrings("house-search", ts[0].to);
    try t.expectEqualStrings("main", ts[0].agent);
    try t.expectEqualStrings("", ts[0].say);
    try t.expect(!ts[0].in_triggers);
    // a name 0.3 allowed still reads
    try t.expectEqualStrings("weekly review", ts[1].name);
    try t.expectEqual(18 * 60, ts[1].at_minutes.?);
    try t.expectEqual(0b0010000, ts[1].days);
    try t.expectEqualStrings("researcher", ts[1].agent);
    // the keys tasks.ini takes, and no others
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\nevery = 5m\nsay = hi\n"));
    try t.expectError(error.BadConfig, parseTasks(a, "[x]\nevery = 5m\nfeed = https://z.org/f\ndo = y\n"));
    try t.expectError(error.BadConfig, parseTasks(a, "every = 5m\n[x]\ndo = y\n"));
    try t.expectError(error.BadConfig, parseTasks(a, "[a]\nevery = 5m\ndo = y\n[b]\nevery = 5m\ndo = y\n[a]\ndo = z\n"));
    const bs = try parseBriefs(a, "[morning]\ntopic = Zig | https://ziglang.org/news/index.xml\n[Evening News]\nat = 19:30\nto = news\n");
    try t.expectEqual(2, bs.len);
    try t.expectEqual(7 * 60, bs[0].at_minutes);
    try t.expectEqual(1, bs[0].topics.len);
    try t.expectEqualStrings("Evening News", bs[1].name);
    try t.expectEqual(0, bs[1].topics.len);
    try t.expectEqualStrings("news", bs[1].to);
    try t.expectError(error.BadConfig, parseBriefs(a, "[m]\nevery = 5m\n"));
    // a clone shares nothing with the settings it came from
    var other: std.heap.ArenaAllocator = .init(t.allocator);
    const tk = try ts[0].clone(other.allocator());
    const br = try bs[0].clone(other.allocator());
    arena.deinit();
    arena = .init(t.allocator);
    try t.expectEqualStrings("btc-watch", tk.name);
    try t.expectEqualStrings("Check the price.", tk.do);
    try t.expectEqualStrings("https://ziglang.org/news/index.xml", br.topics[0].feeds[0]);
    other.deinit();
}

test "trigger_and_money_settings_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a, "");
    try t.expectEqualStrings("", d.triggers.check_model);
    try t.expectEqual(200, d.triggers.checks_per_day);
    try t.expectEqual(20, d.triggers.runs_per_hour);
    try t.expectEqual(100, d.triggers.runs_per_day);
    try t.expectEqual(200, d.triggers.queue);
    try t.expect(d.money.triggers);
    const c = try parse(a, "[triggers]\ncheck_model = tiny\nqueue = 5\n[money]\ntriggers = off\n");
    try t.expectEqualStrings("tiny", c.triggers.check_model);
    try t.expectEqual(5, c.triggers.queue);
    try t.expect(!c.money.triggers);
    try t.expectError(error.BadConfig, parse(a, "[triggers]\nqueue = 0\n"));
    try t.expectEqualDeep(d.triggers, (try parse(a, defaults_ini)).triggers);
    try t.expectEqualDeep(d.money, (try parse(a, defaults_ini)).money);
}


test "workflow_settings_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a, "");
    try t.expectEqual(50, d.workflows.instances);
    try t.expectEqual(100, d.workflows.agent_steps_per_day);
    try t.expect(d.money.workflows);
    const j = try parse(a, "[jobs]\nat_once = 1\nseconds = 120\nkeep_days = 3\n");
    try t.expectEqual(@as(u32, 1), j.jobs.at_once);
    try t.expectEqual(@as(u32, 120), j.jobs.seconds);
    try t.expectEqual(@as(u32, 3), j.jobs.keep_days);
    try t.expectEqual(@as(u32, 40), j.jobs.steps);
    try t.expectEqual(@as(u32, 20), (try parse(a, "")).jobs.waiting);
    const c = try parse(a, "[workflows]\ninstances = 5\nagent_steps_per_day = 7\n[money]\nworkflows = off\n");
    try t.expectEqual(5, c.workflows.instances);
    try t.expectEqual(7, c.workflows.agent_steps_per_day);
    try t.expect(!c.money.workflows);
    try t.expectError(error.BadConfig, parse(a, "[workflows]\ninstances = 0\n"));
    try t.expectEqualDeep(d.workflows, (try parse(a, defaults_ini)).workflows);
    try t.expectEqualDeep(d.money, (try parse(a, defaults_ini)).money);
}

test "voice_settings_read_and_checked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // off until set; harness init's file says the same
    const d = try parse(a, "");
    try t.expectEqualStrings("", d.voice.provider);
    try t.expectEqualDeep(d.voice, (try parse(a, defaults_ini)).voice);
    // Groq as a section of its own, or OpenAI's preset
    const g = try parse(a, "[voice]\nprovider = groq\nmodel = whisper-large-v3-turbo\nlanguage = pl\n[provider groq]\napi = openai\nurl = https://api.groq.com/openai/v1\n");
    try t.expectEqualStrings("groq", g.voice.provider);
    try t.expectEqualStrings("whisper-large-v3-turbo", g.voice.model);
    try t.expectEqualStrings("pl", g.voice.language);
    const o = try parse(a, "[voice]\nprovider = openai\nmodel = gpt-4o-mini-transcribe\n");
    try t.expectEqualStrings("", o.voice.language);
    // a preset made to speak OpenAI's format may be one
    _ = try parse(a, "[provider omnigate]\napi = openai\n[voice]\nprovider = omnigate\nmodel = whisper-1\n");
    // refused: no such provider, one that speaks only Anthropic's format,
    // no model, a language that is not a code
    for ([_][]const u8{
        "[voice]\nprovider = nowhere\nmodel = m\n",
        "[voice]\nprovider = anthropic\nmodel = m\n",
        "[voice]\nprovider = omnigate\nmodel = m\n",
        "[provider proxy]\napi = anthropic\nurl = https://p.example.com/v1\n[voice]\nprovider = proxy\nmodel = m\n",
        "[voice]\nprovider = openai\n",
        "[voice]\nprovider = openai\nmodel = m\nlanguage = Polish\n",
    }) |text| try t.expectError(error.BadVoice, parse(a, text));
    try t.expect(reason(error.BadVoice) != null);
    // the speaker on this computer: off until set; a player of the owner's
    try t.expect(!d.voice.here);
    try t.expectEqualStrings("", d.voice.player);
    const h = try parse(a, "[voice]\nhere = on\nplayer = \"/opt/my player/play\" -q\n");
    try t.expect(h.voice.here);
    try t.expectEqualStrings("\"/opt/my player/play\" -q", h.voice.player);
    try t.expectError(error.BadVoice, parse(a, "[voice]\nplayer = -rf\n"));
    try t.expectError(error.BadVoice, parse(a, "[voice]\nplayer = \"unclosed\n"));
    try t.expectError(error.BadConfig, parse(a, "[voice]\nhere = loud\n"));
    // named at its line, with why
    const why = (try @import("core.zig").parseProblem(a, "config.ini", "[voice]\nprovider = anthropic\nmodel = m\n", parse)).?;
    if (!std.mem.startsWith(u8, why, "config.ini line 2 has an error: provider = anthropic ([voice] provider = ")) {
        std.debug.print("got: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
}

test "desk_section_reads_and_checks" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a, "");
    try t.expect(d.desk.echo);
    try t.expectEqualStrings("butler", d.desk.avatar);
    try t.expectEqualStrings("off", d.desk.speak);
    // model and voice unset: the chosen provider's kind's defaults
    try t.expectEqualStrings("", d.desk.speak_model);
    try t.expectEqualStrings("", d.desk.speak_voice);
    try t.expectEqual(Config.Desk.Theme.system, d.desk.theme);
    try t.expectEqual(Config.Desk.Theme.bright, (try parse(a, "[desk]\ntheme = bright\n")).desk.theme);
    try t.expectEqual(Config.Desk.Theme.dark, (try parse(a, "[desk]\ntheme = dark\n")).desk.theme);
    try t.expectError(error.BadConfig, parse(a, "[desk]\ntheme = pink\n"));
    try t.expectEqual(Config.Desk.Size.large, d.desk.avatar_size);
    try t.expectEqual(Config.Desk.Size.small, (try parse(a, "[desk]\navatar_size = small\n")).desk.avatar_size);
    try t.expectError(error.BadConfig, parse(a, "[desk]\navatar_size = huge\n"));
    try t.expectEqualDeep(d.desk, (try parse(a, defaults_ini)).desk);
    const b = try parse(a, "[desk]\necho = off\navatar = my-face\nspeak = browser\n");
    try t.expect(!b.desk.echo);
    try t.expectEqualStrings("my-face", b.desk.avatar);
    try t.expectEqualStrings("browser", b.desk.speak);
    _ = try parse(a, "[desk]\nspeak = openai\n");
    _ = try parse(a, "[desk]\nspeak = gemini\n");
    _ = try parse(a, "[provider tts]\napi = openai\nurl = https://tts.example.com/v1\n[desk]\nspeak = tts\nspeak_voice = onyx\n");
    _ = try parse(a, "[provider gem]\napi = gemini\nurl = https://p.example.com/v1beta\n[desk]\nspeak = gem\nspeak_model = gemini-3.8-flash-tts\n");
    // an old init's lines still read
    const old = try parse(a, "[desk]\nspeak = off\nspeak_model = tts-1\nspeak_voice = alloy\n");
    try t.expectEqualStrings("tts-1", old.desk.speak_model);
    for ([_][]const u8{
        "[desk]\nspeak = anthropic\n",
        "[desk]\nspeak = nowhere\n",
        // a chat preset has no speech of its own
        "[desk]\nspeak = openrouter\n",
        "[provider proxy]\napi = anthropic\nurl = https://p.example.com/v1\n[desk]\nspeak = proxy\n",
        "[desk]\navatar = Bad Name\n",
        "[desk]\navatar = ../x\n",
    }) |text| try t.expectError(error.BadDesk, parse(a, text));
    // an empty value is any section's error
    try t.expectError(error.BadConfig, parse(a, "[desk]\navatar = \n"));
    try t.expect(reason(error.BadDesk) != null);
}

test "speakers_are_the_two_presets_and_speaking_sections" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none = try parse(a, "");
    try t.expectEqualDeep(@as([]const []const u8, &.{ "openai", "gemini" }), try speakers(a, none));
    const c = try parse(a, "[provider kokoro]\napi = openai\nurl = http://127.0.0.1:8880/v1\nauth = none\n[provider chat]\napi = anthropic\nurl = https://p.example.com/v1\n[provider openrouter]\napi = openai\n[provider opencode]\nheader = X-A: b\n[provider gem]\napi = gemini\nurl = https://p.example.com/v1beta\n[provider gemini]\nurl = https://eu.example.com/v1beta\n");
    try t.expectEqualDeep(@as([]const []const u8, &.{ "openai", "gemini", "kokoro", "openrouter", "gem" }), try speakers(a, c));
    try t.expectEqual(model.Api.openai, speakApi(c, "kokoro").?);
    try t.expectEqual(model.Api.gemini, speakApi(c, "gem").?);
    try t.expectEqual(model.Api.gemini, speakApi(c, "gemini").?);
    try t.expect(speakApi(c, "chat") == null);
    try t.expect(speakApi(c, "opencode") == null);
    try t.expect(speakApi(c, "anthropic") == null);
    try t.expect(speakApi(c, "off") == null);
}

test "an_old_inits_openai_lines_never_reach_gemini" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // what harness init wrote until 2026-11-25, with speak turned to a Gemini-format voice
    for ([_][]const u8{ "", "[provider gem]\napi = gemini\nurl = https://p.example.com/v1beta\n" }, [_][]const u8{ "gemini", "gem" }) |extra, name| {
        const c = try parse(a, try std.fmt.allocPrint(a, "{s}[desk]\nspeak = {s}\nspeak_model = tts-1\nspeak_voice = alloy\n", .{ extra, name }));
        try t.expectEqualStrings("", c.desk.speak_model);
        try t.expectEqualStrings("", c.desk.speak_voice);
    }
    // OpenAI's format keeps them; Gemini keeps its own
    const o = try parse(a, "[desk]\nspeak = openai\nspeak_model = tts-1\nspeak_voice = alloy\n");
    try t.expectEqualStrings("tts-1", o.desk.speak_model);
    try t.expectEqualStrings("alloy", o.desk.speak_voice);
    const g = try parse(a, "[desk]\nspeak = gemini\nspeak_model = gemini-3.8-flash-tts\nspeak_voice = Charon\n");
    try t.expectEqualStrings("gemini-3.8-flash-tts", g.desk.speak_model);
    try t.expectEqualStrings("Charon", g.desk.speak_voice);
}

test "a_preset_made_to_speak_another_format_is_no_voice" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try parse(a, "[provider openai]\napi = anthropic\nurl = https://p.example.com/v1\n");
    try t.expectEqualDeep(@as([]const []const u8, &.{"gemini"}), try speakers(a, c));
}

test "butler_escalate_reads" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // none until set; harness init's file has the line as a comment
    try t.expectEqual(0, (try parse(a, "")).butler.escalate.len);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "; escalate = 5m anna, 15m piotr") != null);
    const c = try parse(a, "[butler]\nescalate = 5m anna, 15m piotr\n");
    try t.expectEqual(2, c.butler.escalate.len);
    try t.expectEqual(900, c.butler.escalate[1].after_s);
    try t.expectEqualStrings("piotr", c.butler.escalate[1].member);
    try t.expectEqual(0, (try parse(a, "[butler]\nescalate = no\n")).butler.escalate.len);
    for ([_][]const u8{ "5m", "anna", "15m piotr, 5m anna", "" }) |v| {
        try t.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[butler]\nescalate = {s}\n", .{v})));
    }
}

test "butler_quiet_reads_hours_or_off" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // off until set; harness init's file has the line as a comment
    const d = try parse(a, "");
    try t.expect(d.butler.quiet == null);
    try t.expectEqualDeep(d.butler, (try parse(a, defaults_ini)).butler);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "; quiet = 22:00-07:00") != null);
    const c = try parse(a, "[butler]\nquiet = 22:00-07:00\n");
    try t.expectEqual(22 * 60, c.butler.quiet.?.start);
    try t.expectEqual(7 * 60, c.butler.quiet.?.end);
    // as the README writes it, with spaces or an en dash
    try t.expectEqual(13 * 60 + 30, (try parse(a, "[butler]\nquiet = 13:30 – 15:00\n")).butler.quiet.?.start);
    try t.expect((try parse(a, "[butler]\nquiet = off\n")).butler.quiet == null);
    for ([_][]const u8{ "22:00", "22:00-22:00", "25:00-07:00", "22-07", "22:00-07:00-08:00", "" }) |v| {
        try t.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[butler]\nquiet = {s}\n", .{v})));
    }
}

test "butler_travel_maps_and_calmcp_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 30 minutes unless set; the lines are comments in harness init's file
    try t.expectEqual(@as(u32, 30), (try parse(a, "")).butler.travel);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "; travel = 30m") != null);
    for ([_]struct { []const u8, u32 }{ .{ "45m", 45 }, .{ "45 min", 45 }, .{ "1h", 60 }, .{ "1h30m", 90 }, .{ "1 h 30 min", 90 }, .{ "20", 20 } }) |c| {
        try t.expectEqual(c[1], (try parse(a, try std.fmt.allocPrint(a, "[butler]\ntravel = {s}\n", .{c[0]}))).butler.travel);
    }
    for ([_][]const u8{ "fast", "0m", "25h", "-5m" }) |v| {
        try t.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[butler]\ntravel = {s}\n", .{v})));
    }
    const c = try parse(a, "[butler]\nmaps = maps/travel_time\ncalmcp = /opt/calmcp\n");
    try t.expectEqualStrings("maps/travel_time", c.butler.maps);
    try t.expectEqualStrings("/opt/calmcp", c.butler.calmcp);
    try t.expectError(error.BadConfig, parse(a, "[butler]\nmaps = travel_time\n"));
}

test "butler_warm_below_reads" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 5 °C unless set; the line is a comment in harness init's file
    try t.expectEqual(@as(f64, 5), (try parse(a, "")).butler.warm_below);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "; warm_below = 5") != null);
    for ([_]struct { []const u8, f64 }{ .{ "2", 2 }, .{ "-2.5", -2.5 }, .{ "3 °C", 3 }, .{ "0", 0 } }) |c| {
        try t.expectEqual(c[1], (try parse(a, try std.fmt.allocPrint(a, "[butler]\nwarm_below = {s}\n", .{c[0]}))).butler.warm_below);
    }
    for ([_][]const u8{ "cold", "30", "-41", "5 F" }) |v| {
        try t.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[butler]\nwarm_below = {s}\n", .{v})));
    }
}

test "butler_bedtime_and_evening_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // both off until set; harness init's file has them as comments
    const d = try parse(a, "");
    try t.expect(d.butler.bedtime == null);
    try t.expect(d.butler.evening == null);
    try t.expectEqualDeep(d.butler, (try parse(a, defaults_ini)).butler);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "; bedtime = 23:30") != null);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "; evening = 21:00") != null);
    const c = try parse(a, "[butler]\nbedtime = 23:30\nevening = 21:00\n");
    try t.expectEqual(@as(?u16, 23 * 60 + 30), c.butler.bedtime);
    try t.expectEqual(@as(?u16, 21 * 60), c.butler.evening);
    const off = try parse(a, "[butler]\nbedtime = off\nevening = off\n");
    try t.expect(off.butler.bedtime == null and off.butler.evening == null);
    for ([_][]const u8{ "24:00", "23.30", "11pm", "" }) |v| {
        try t.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[butler]\nbedtime = {s}\n", .{v})));
        try t.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[butler]\nevening = {s}\n", .{v})));
    }
}

test "workers_parse_and_one_without_a_command_is_refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqual(0, (try parse(a, "")).workers.len);
    const c = try parse(a, "[worker grok]\nkind = acp\ncommand = grok agent stdio\n\n[worker hermes]\ncommand = \"C:/Program Files/hermes/hermes.exe\" acp\n");
    try t.expectEqual(2, c.workers.len);
    try t.expectEqualStrings("grok", c.workers[0].name);
    try t.expectEqualStrings("grok agent stdio", c.workers[0].command);
    try t.expectEqualStrings("grok login", (try parse(a, "[worker grok]\ncommand = grok agent stdio\nlogin = grok login\n")).workers[0].login);
    const more = try parse(a, "[worker cc]\ncommand = claude-agent-acp\nauth = grok.com\nmode = default\n");
    try t.expectEqualStrings("grok.com", more.workers[0].auth);
    try t.expectEqualStrings("default", more.workers[0].mode);
    try t.expectError(error.BadWorker, parse(a, "[worker cc]\ncommand = x\nmode = two words\n"));
    try t.expect((try parse(a, "[worker g]\ncommand = x\nsandbox = on\n")).workers[0].sandbox);
    try t.expect(!(try parse(a, "[worker g]\ncommand = x\n")).workers[0].sandbox);
    const den = try parse(a, "[worker hermes]\nkind = den\nserver = den\nroom = work\nto = hermes\n");
    try t.expectEqual(Config.WorkerKind.den, den.workers[0].kind);
    try t.expectEqualStrings("work", den.workers[0].room);
    try t.expectEqualStrings("hermes", den.workers[0].to);
    inline for (.{
        "[worker h]\nkind = den\nserver = den\nroom = work\n",
        "[worker h]\nkind = den\nserver = den\nroom = work\nto = hermes\ncommand = x\n",
        "[worker h]\nkind = den\nserver = den\nroom = work\nto = --agent\n",
        "[worker h]\ncommand = x\nroom = work\n",
    }) |text| try t.expectError(error.BadWorker, parse(a, text));
    try t.expectEqual(Config.WorkerKind.acp, c.workers[1].kind);
    try t.expectEqualStrings("hermes", worker(&c, "hermes").?.name);
    try t.expect(worker(&c, "none") == null);
    inline for (.{
        "[worker grok]\nkind = acp\n",
        "[worker grok]\nkind = telepathy\ncommand = x\n",
        "[worker Grok!]\ncommand = x\n",
        "[worker grok]\ncommand = x\nkey = sk-123\n",
        "[worker grok]\ncommand = \n",
    }) |text| try t.expectError(error.BadWorker, parse(a, text));
}

test "the_proxy_and_its_clients_parse" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // nothing listed: the address is there, no client is
    const d = try parse(a, "");
    try t.expectEqualStrings("127.0.0.1:8766", d.proxy.listen);
    try t.expectEqual(0, d.clients.len);
    try t.expectEqual(0, (try parse(a, defaults_ini)).clients.len);
    const one = try parse(a, "[proxy]\nlisten = 127.0.0.1:8766     ; off: no proxy\n\n[client claude-code]\nservers = github, notes     ; mcp.ini's servers\n");
    try t.expectEqualStrings("127.0.0.1:8766", one.proxy.listen);
    try t.expectEqual(1, one.clients.len);
    try t.expectEqualStrings("claude-code", one.clients[0].name);
    try t.expectEqualStrings("client-claude-code", one.clients[0].token);
    try t.expectEqual(2, one.clients[0].servers.len);
    try t.expectEqualStrings("github", one.clients[0].servers[0]);
    try t.expectEqualStrings("notes", one.clients[0].servers[1]);
    try t.expect(!one.clients[0].money);
    try t.expect(@import("who.zig").isValue("client:claude-code"));
    // a token's name and money of its own; a section with no lines is a
    // client with no servers; sections of one name are one client; a
    // server named twice is there once
    const more = try parse(a, "[client codex]\ntoken = my-token\nmoney = on\nservers = notes\n[client empty]\n[model]\nmax_tokens = 9000\n[client codex]\nservers = github,github , pay_1\n[client blank]\nservers =\n");
    try t.expectEqual(3, more.clients.len);
    try t.expectEqualStrings("codex", more.clients[0].name);
    try t.expectEqualStrings("my-token", more.clients[0].token);
    try t.expect(more.clients[0].money);
    try t.expectEqual(2, more.clients[0].servers.len);
    try t.expectEqualStrings("github", more.clients[0].servers[0]);
    try t.expectEqualStrings("pay_1", more.clients[0].servers[1]);
    try t.expectEqualStrings("empty", more.clients[1].name);
    try t.expectEqualStrings("client-empty", more.clients[1].token);
    try t.expectEqual(0, more.clients[1].servers.len);
    try t.expectEqual(0, more.clients[2].servers.len);
    // this machine only
    try t.expectEqualStrings("off", (try parse(a, "[proxy]\nlisten = off\n")).proxy.listen);
    try t.expectEqualStrings("[::1]:9000", (try parse(a, "[proxy]\nlisten = [::1]:9000\n")).proxy.listen);
    for ([_][]const u8{ "192.168.1.5:8766", "0.0.0.0:1", "localhost:8766", "127.0.0.1", "127.0.0.2:8766", "[::ffff:127.0.0.1]:8766", "on" }) |v| {
        const text = try std.fmt.allocPrint(a, "[proxy]\nlisten = {s}\n", .{v});
        t.expectError(error.BadProxy, parse(a, text)) catch |e| {
            std.debug.print("read: {s}\n", .{v});
            return e;
        };
    }
    try t.expectError(error.BadConfig, parse(a, "[proxy]\nport = 1\n"));
    const long: [33]u8 = @splat('a');
    var seventeen: std.ArrayList(u8) = .empty;
    for (0..17) |i| try seventeen.print(a, "[client c{d}]\n", .{i});
    try t.expectEqual(16, (try parse(a, seventeen.items["[client c0]\n".len..])).clients.len);
    for ([_][]const u8{
        "[client Bad Name]\n",                 "[client -x]\nservers = a\n",
        try std.fmt.allocPrint(a, "[client {s}]\n", .{&long}), "[client cc]\ncolour = red\n",
        "[client cc]\nservers = a__b\n",       "[client cc]\nservers = *\n",
        "[client cc]\nservers = a,,b\n",       "[client cc]\nservers = a b\n",
        "[client cc]\ntoken = -x\n",           "[client cc]\ntoken =\n",
        "[client cc]\nmoney = maybe\n",        "[client a:b]\n",
        seventeen.items,
    }) |text| {
        t.expectError(error.BadClient, parse(a, text)) catch |e| {
            std.debug.print("read: {s}\n", .{text});
            return e;
        };
    }
    try t.expect(validClientName(long[0..32]));
    try t.expect(!validClientName(&long));
    try t.expect(validClientName("9_x-y"));
    try t.expect(!validClientName(""));
    try t.expect(!validClientName("_x"));
    // not a section of their own
    try t.expectError(error.BadConfig, parse(a, "[client]\nservers = a\n"));
    try t.expectError(error.BadConfig, parse(a, "[clients]\nx = 1\n"));
    try t.expectError(error.BadConfig, parse(a, "[clientcc]\nservers = a\n"));
    const core = @import("core.zig");
    const why = (try core.parseProblem(a, "config.ini", "[proxy]\nlisten = 192.168.1.5:8766\n", parse)).?;
    try t.expect(std.mem.indexOf(u8, why, "the proxy answers on this machine only") != null);
    const why2 = (try core.parseProblem(a, "config.ini", "[client cc]\ncolour = red\n", parse)).?;
    try t.expect(std.mem.indexOf(u8, why2, "its keys are servers") != null);
}

test "voice_agent_settings_read_and_checked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // on this machine alone until the owner names a LAN address
    const d = try parse(a, "");
    try t.expectEqualStrings("127.0.0.1:8765", d.voice_agent.listen);
    try t.expectEqualStrings("ha-agent", d.voice_agent.token);
    try t.expectEqual(20, d.voice_agent.seconds);
    try t.expectEqual(30, d.voice_agent.ask_seconds);
    try t.expectEqual(0, (try parse(a, "[voice_agent]\nask_seconds = 0\n")).voice_agent.ask_seconds);
    try t.expectEqual(120, (try parse(a, "[voice_agent]\nask_seconds = 120\n")).voice_agent.ask_seconds);
    try t.expectEqualStrings("", d.voice_agent.model);
    try t.expectEqualDeep(d.voice_agent, (try parse(a, defaults_ini)).voice_agent);
    const lan = try parse(a, "[voice_agent]\nlisten = 192.168.1.20:8765\nseconds = 30\nmodel = anthropic:claude-haiku-4-5\n");
    try t.expectEqualStrings("192.168.1.20:8765", lan.voice_agent.listen);
    try t.expectEqual(30, lan.voice_agent.seconds);
    try t.expectEqual(8765, parseListen(lan.voice_agent.listen).?.ip4.port);
    try t.expectEqual(8765, parseListen("[::1]:8765").?.ip6.port);
    try t.expectEqualStrings("off", (try parse(a, "[voice_agent]\nlisten = off\n")).voice_agent.listen);
    // a name, every address, no port, a time out of range: refused
    for ([_][]const u8{
        "listen = homeassistant.local:8765", "listen = 0.0.0.0:8765", "listen = [::]:8765",
        "listen = 192.168.1.20",             "listen = ::1:8765",     "listen = 192.168.1.20:99999",
        "seconds = 3",                       "seconds = 90",          "token = Bad Name",
        "ask_seconds = 3",                   "ask_seconds = 121",
        // an IPv4 address in IPv6's clothes: every IPv4 address, maybe
        "listen = [::ffff:0.0.0.0]:8765",    "listen = [::ffff:192.168.1.20]:8765",
    }) |line| {
        const text = try std.fmt.allocPrint(a, "[voice_agent]\n{s}\n", .{line});
        if (parse(a, text)) |_| {
            std.debug.print("read: {s}\n", .{line});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    const why = (try @import("core.zig").parseProblem(a, "config.ini", "[voice_agent]\nlisten = 0.0.0.0:8765\n", parse)).?;
    try t.expect(std.mem.indexOf(u8, why, "an IP address of this machine and a port") != null);
}

test "butler_away_and_travel_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // away after 12 hours out, 17 °C while away, 21 °C to come home to, at
    // the airport 2 hours before a flight; no flight status unless set
    const d = (try parse(a, "")).butler;
    try t.expectEqual(@as(u32, 12 * 60), d.away_after);
    try t.expectEqual(@as(u32, 17), d.away_temp);
    try t.expectEqual(@as(u32, 21), d.home_temp);
    try t.expectEqual(@as(u32, 120), d.airport);
    try t.expectEqualStrings("", d.flight_status);
    for ([_][]const u8{ "; away_after = 12h", "; away_temp = 17", "; home_temp = 21", "; airport = 2h", "; flight_status = flights/flight_status" }) |line| try t.expect(std.mem.indexOf(u8, defaults_ini, line) != null);
    const c = (try parse(a, "[butler]\naway_after = 8h\naway_temp = 16\nhome_temp = 22\nairport = 1h30m\nflight_status = flights/status\n")).butler;
    try t.expectEqual(@as(u32, 8 * 60), c.away_after);
    try t.expectEqual(@as(u32, 16), c.away_temp);
    try t.expectEqual(@as(u32, 22), c.home_temp);
    try t.expectEqual(@as(u32, 90), c.airport);
    try t.expectEqualStrings("flights/status", c.flight_status);
    for ([_][]const u8{ "away_after = soon", "away_temp = 40", "home_temp = 3", "airport = 0m", "flight_status = status" }) |v| {
        try t.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[butler]\n{s}\n", .{v})));
    }
}

test "the_route_section_reads_and_its_mistakes_are_refused_with_the_reason" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const local = "[provider local]\napi = openai\nurl = http://127.0.0.1:11434/v1\nauth = none\n";
    // no section: nothing is routed
    try t.expect(!(try parse(a, defaults_ini)).route.on());
    const c = try parse(a, local ++ "[route]\nplace = local:llama3.1:8b own context=8000\nplace = anthropic:claude-x hosted\nunattended = own\nowner = hosted\nhide = Jan Kowalski, Lipowa 7\nhide_people = on\n");
    try t.expectEqual(2, c.route.places.len);
    try t.expectEqualStrings("llama3.1:8b", c.route.places[0].model);
    try t.expectEqual(route.Kind.hosted, c.route.places[1].kind);
    try t.expectEqual(route.Pick.own, c.route.unattended);
    try t.expectEqual(route.Pick.hosted, c.route.owner);
    try t.expectEqual(route.Pick.listed, c.route.outside);
    try t.expectEqual(2, c.route.hide.len);
    try t.expect(c.route.hide_people);
    // the section may come before the provider's
    _ = try parse(a, "[route]\nplace = local:x own\n" ++ local);
    // a provider no one has; a speech-only one; hiding or a rule with no place
    try t.expectError(error.BadRoutePlace, parse(a, "[route]\nplace = nowhere:x own\n"));
    try t.expectError(error.SpeechOnlyModel, parse(a, "[route]\nplace = gemini:x hosted\n"));
    try t.expectError(error.BadRoutePlace, parse(a, "[route]\nhide = Jan Kowalski\n"));
    try t.expectError(error.BadRoutePlace, parse(a, "[route]\nmember = own\n"));
    // a line that doesn't read
    try t.expectError(error.BadRoute, parse(a, local ++ "[route]\nplace = local:x mine\n"));
    try t.expectError(error.BadRoute, parse(a, local ++ "[route]\nplace = local:x own\nprivate = hosted\n"));
    const why = (try @import("core.zig").parseProblem(a, "config.ini", local ++ "[route]\nplace = local:x own\nplace = local:y hosted\n", parse)).?;
    try t.expect(std.mem.startsWith(u8, why, "config.ini line 7 has an error: place = local:y hosted ([route]: place = PROVIDER:MODEL own|hosted"));
    const why2 = (try @import("core.zig").parseProblem(a, "config.ini", "[route]\nplace = nowhere:x own\n", parse)).?;
    try t.expect(std.mem.startsWith(u8, why2, "config.ini line 2 has an error: place = nowhere:x own ([route]"));
    // config.ini as init writes it points at the section
    try t.expect(std.mem.indexOf(u8, defaults_ini, "a [route] section") != null);
}

test "a_keeper_is_at_a_provider_of_the_owners_own" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "[provider local]\napi = openai\nurl = http://127.0.0.1:11434/v1\nauth = none\n[route]\nplace = anthropic:claude-x hosted\nplace = local:llama3.1:8b own\n";
    try t.expectEqualStrings("", (try parse(a, base)).memory.keeper);
    // another model than the place's, at the same provider
    const c = try parse(a, base ++ "[memory]\nkeeper = local:phi3.5\nkeeper_bytes = 300\nkeeper_asks = 3\n");
    try t.expectEqualStrings("local:phi3.5", c.memory.keeper);
    try t.expectEqual(300, c.memory.keeper_bytes);
    try t.expectEqual(3, c.memory.keeper_asks);
    try t.expectEqual(600, (try parse(a, base)).memory.keeper_bytes);
    // set and cleared again
    try t.expectEqualStrings("", (try parse(a, base ++ "[memory]\nkeeper =\n")).memory.keeper);
    for ([_][]const u8{
        // a hosted provider; one with no place; no [route] at all; no provider's name
        base ++ "[memory]\nkeeper = anthropic:claude-haiku\n",
        base ++ "[memory]\nkeeper = openrouter:x/y\n",
        "[provider local]\napi = openai\nurl = http://127.0.0.1:11434/v1\n[memory]\nkeeper = local:phi3.5\n",
        base ++ "[memory]\nkeeper = phi3.5\n",
        base ++ "[memory]\nkeeper = local:\n",
        base ++ "[memory]\nkeeper = nowhere:x\n",
        base ++ "[memory]\nkeeper_bytes = 50\n",
        base ++ "[memory]\nkeeper_asks = 0\n",
    }) |text| try t.expectError(error.BadKeeper, parse(a, text));
    const why = (try @import("core.zig").parseProblem(a, "config.ini", base ++ "[memory]\nkeeper = anthropic:claude-haiku\n", parse)).?;
    if (!std.mem.startsWith(u8, why, "config.ini line 9 has an error: keeper = anthropic:claude-haiku ([memory] keeper = PROVIDER:MODEL, where PROVIDER has an own place in [route]: the keeper reads all of memory")) {
        std.debug.print("got: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
    // the section may come before [route]
    _ = try parse(a, "[memory]\nkeeper = local:phi3.5\n" ++ base);
}
