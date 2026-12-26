//! The instance's settings: config.ini (models and providers, chat,
//! limits, memory, voice notes, quiet hours), and the old briefs.ini and
//! tasks.ini, read once to be moved into triggers.ini. Small INI files:
//! `[section]`, `key = value`, comments after `;` or `#`.
const std = @import("std");
const builtin = @import("builtin");
const conversations = @import("conversations.zig");
const agents = @import("agents.zig");
const model = @import("model.zig");
const mcp = @import("mcp.zig");
const triggers = @import("triggers.zig");
const alerts = @import("alerts.zig");
const route = @import("route.zig");
const ini = @import("ini.zig");
const talkkey = @import("talkkey.zig");

pub const Error = error{ BadConfig, OutOfMemory };

/// What `parse` refuses besides a bad line: the `[provider NAME]`
/// sections' problems, which `reason` says.
pub const ParseError = Error || error{ BadProvider, BadHeader, ProviderNeedsApiAndUrl, UnknownProvider, BadVoice, BadVoiceAgent, BadDesk, SpeechOnlyModel, BadPrivateModel, PrivateForWithoutModel, BadProxy, BadClient, BadWorker, BadMedia, BadDocuments, BadResearch, BadWhatsApp, BadIMessage, IMessageNotMac, BadPhone };

pub const Config = struct {
    model: Model = .{},
    search: Search = .{},
    chat: Chat = .{},
    limits: Limits = .{},
    memory: Memory = .{},
    agents: Agents = .{},
    jobs: Jobs = .{},
    browser: Browser = .{},
    media: Media = .{},
    documents: Documents = .{},
    research: Research = .{},
    apps: Apps = .{},
    inbox: Inbox = .{},
    triggers: Triggers = .{},
    workflows: Workflows = .{},
    goals: Goals = .{},
    voice: Voice = .{},
    butler: Butler = .{},
    voice_agent: VoiceAgent = .{},
    mail: Mail = .{},
    whatsapp: WhatsApp = .{},
    imessage: IMessage = .{},
    phone: Phone = .{},
    desk: Desk = .{},
    computer: Computer = .{},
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
    /// Settings harness no longer reads that config.ini still has (an old
    /// `[route]` section, removed `[memory]` keys, `[butler] evening`):
    /// said at start and at `/reload`, never refused. Not a section of
    /// its own.
    unused: []const []const u8 = &.{},
    /// What config.ini has that harness doesn't read, by line: an unknown
    /// section, a key a plain section doesn't take, a key set again
    /// further down (the last counts). Skipped, and said at start and at
    /// `/reload` (`unknownNote`). Not a section of its own.
    unknown: []const Unknown = &.{},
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
        /// The runs besides private conversations whose turns go to
        /// `private_model` and to no other model (`PrivateFor`).
        private_for: PrivateFor = .{},
        /// Values (names, addresses) replaced by `[hidden-N]` in every call
        /// to a model other than `private_model`, and put back in its
        /// answer; separated by commas, each 3 bytes or more, at most 64.
        hide: []const u8 = "",
        /// The people file's names, mail addresses and phone numbers too.
        hide_people: bool = false,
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
        /// One conversation for every subject: the agent keeps the
        /// subjects apart as matters, and a request carries the turns of
        /// the one in front (where only the owner reads). Off: one line
        /// of turns, summed up as it grows.
        matters: bool = true,
        /// Talking back, for an owner who wants it: where they talk with
        /// the agent themselves, it is told to object, once, before it
        /// does what it thinks is a mistake; what it objected to is kept
        /// (/objections). Off: no such instructions, no record.
        objections: bool = false,
        /// Where the owner talks with the agent themselves, it may take
        /// the next step unasked when that follows from what was done or
        /// is on record, never from a guess at what the owner thinks; the
        /// gate decides as for any action. Off: it does what it is asked.
        initiative: bool = true,
        /// Where the owner talks with the agent themselves, what it says
        /// it will do later is kept as a promise (/promises): in front of
        /// it until it is kept, moved or dropped, and said to the owner
        /// when it passes its time. Off: no such record.
        promises: bool = true,
        /// The regular review of what is open (/order does one now):
        /// every so many days, in `main`, by day. 0: only when asked.
        order_days: u32 = 0,
        /// Harness counts how the owner answers the agent's questions for
        /// approval; a call allowed often and not refused since is said
        /// so in its next question (/record). Off: no count, no line.
        earned: bool = true,
        /// The agent is told to mark what it did not check: checked now,
        /// on record, or its belief. Off: no such instructions.
        confidence: bool = true,
        /// The agent is told how to write to the owner: the result first,
        /// plain sentences, no longer than the question needs, no agreeing
        /// to please. Off: only the definition's and the persona's words.
        voice: bool = true,
        /// Harness counts the shape of the agent's replies (length, how
        /// they open and end, formatting): numbers only (/record).
        reply_counts: bool = true,
        /// Harness takes filler off a reply before it is posted: a stock
        /// opener, a stock sign-off, heading marks. It only deletes.
        tidy: bool = true,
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
        /// The memory items in every prompt, at most this many bytes; past
        /// it the least recently touched are left out (and kept on disk).
        /// Lessons are outside it (memory.max_lessons of max_lesson bytes).
        max_bytes: u32 = 8000,
        /// "URL MODEL": an OpenAI-compatible /v1/embeddings service whose
        /// vectors help rank the items; "" (or off): none is called.
        embeddings: []const u8 = "",
        /// A fact the agent replaces as changed (true then, no longer)
        /// keeps what it said before, with the day, in its item.
        history: bool = false,
        /// The model is told to read its memory, and to recall, before it
        /// answers about the owner: for models that don't by themselves.
        read_first: bool = false,
        /// Whether memory follows the conversation's matters: off (every
        /// item counts whatever is talked about); prefer (with a matter
        /// in front, items saved on other matters are not in the prompt,
        /// and recall finds them); apart (recall does not find them
        /// either).
        by_matter: ByMatter = .off,
        /// Every so many days the agent goes over its memory and proposes
        /// changes for the owner to accept (memreview.zig); 0: only on
        /// /memory review.
        review_days: u32 = 0,
        pub const ByMatter = enum { off, prefer, apart };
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
        /// yt-dlp and gallery-dl run in a sandbox (README: Media); off:
        /// as harness runs.
        sandbox: bool = true,
    };
    /// PDFs and images read, files received, forms filled (README:
    /// Documents).
    pub const Documents = struct {
        /// Where received, filled and packed files go: a folder in the
        /// workspace.
        dir: []const u8 = "documents",
        /// Most one PDF shown to the model may be, in MiB.
        max_mb: u32 = 10,
        /// Most the files one turn shows the model may be, in MiB.
        turn_mb: u32 = 20,
        /// pdftotext, for a PDF's text; empty: harness's own reader.
        pdftotext: []const u8 = "",
        /// The program that reads the text in pictures (ocr.zig): empty:
        /// headsight on macOS or tesseract, where found; a path: that
        /// program; `off`: none.
        ocr: []const u8 = "",
        /// tesseract's language (`eng`, `pol+eng`), or for Windows's own
        /// recognition a language tag (`pl`); empty: the program's default.
        ocr_lang: []const u8 = "",
        /// pdftoppm, for a scanned page whose picture is not a JPEG;
        /// empty: such pages are not read.
        pdftoppm: []const u8 = "",
    };
    /// Deep research (`/deep`): what a run may spend, and how it reads.
    pub const Research = struct {
        /// PROVIDER:MODEL for a run's reading and writing; empty: the
        /// conversation's model.
        model: []const u8 = "",
        /// Longest a run may take, in minutes.
        minutes: u32 = 30,
        /// Most pages a run reads.
        pages: u32 = 150,
        /// Most model requests a run makes, in all.
        requests: u32 = 400,
        /// Most pages read in one round.
        per_round: u32 = 24,
        /// Most pages of one domain a run reads, in all.
        per_domain: u32 = 4,
        /// Pages read at the same time.
        parallel: u32 = 6,
        /// Brave result pages per wording (20 results each).
        engine_pages: u32 = 3,
        /// SERVER/TOOL, SERVER/TOOL: search tools of MCP servers used besides
        /// the search of [search]; empty: none.
        engines: []const u8 = "",
        /// Most of one page's text kept, in bytes.
        page_bytes: u32 = 60000,
        /// A round with fewer new claims than this for a sub-question is a
        /// dry round for it; two dry rounds in a row for every sub-question
        /// end the gathering.
        dry: u32 = 2,
        /// Seconds between the progress notes of a run.
        progress_s: u32 = 120,
        /// Most search calls a run makes, in all: a Brave result page or
        /// an MCP search call each.
        searches: u32 = 300,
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
    /// Goals (goals.ini).
    pub const Goals = struct {
        /// Runs a day, all goals together; past it they wait for the
        /// next day.
        runs_per_day: u32 = 24,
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
    /// An outside harness harness starts as a worker: a `[worker NAME]`
    /// section, spoken to over the Agent Client Protocol on its stdin and
    /// stdout. It signs in itself, in a home of its own
    /// (`state/workers/NAME/home`); harness gives it no key.
    pub const Worker = struct {
        name: []const u8,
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
    /// WhatsApp, through Meta's WhatsApp Business Cloud API (README:
    /// WhatsApp). The three secrets are stored with `harness secret add`.
    pub const WhatsApp = struct {
        /// The business phone number's id in Meta's app; "": WhatsApp is off.
        phone_number_id: []const u8 = "",
        /// The owner's own numbers (+ and digits), comma-separated: no other
        /// number is answered.
        owner: []const u8 = "",
        /// Numbers household members may write from; each joins with /join
        /// CODE, as in Telegram. "": none.
        members: []const u8 = "",
        /// Where the webhook listens (`parseListen`'s rules): behind the
        /// owner's own tunnel or reverse proxy, which gives it its https.
        listen: []const u8 = "127.0.0.1:8771",
        /// The webhook's path.
        path: []const u8 = "/whatsapp",
        /// The Graph API's version, as `v27.0`.
        version: []const u8 = "v27.0",
        /// The Graph API's address.
        api: []const u8 = "https://graph.facebook.com",
        /// The stored secrets' names: the access token, the app secret
        /// (webhook signatures) and the webhook's verify token.
        token: []const u8 = "whatsapp",
        app_secret: []const u8 = "whatsapp-app-secret",
        verify_token: []const u8 = "whatsapp-verify",
    };
    /// The owner's phone, rung through Twilio when an urgent alert's
    /// `escalate` comes to its `call` step (docs/phone.md). The auth token
    /// is stored with `harness secret add`.
    pub const Phone = struct {
        /// The Twilio account's id (AC and 32 hex digits); "": no calls.
        account: []const u8 = "",
        /// The stored secret's name: the account's auth token.
        token: []const u8 = "twilio",
        /// The Twilio number calls come from, and the owner's own number
        /// they go to: + and digits. No other number is ever called,
        /// unless `try_calls` is on.
        from: []const u8 = "",
        owner: []const u8 = "",
        /// The public address Twilio dials for a call's WebSocket:
        /// wss://HOST/PATH, the owner's tunnel or reverse proxy in front
        /// of `listen`.
        url: []const u8 = "",
        /// Where the call's WebSocket listens (`parseListen`'s rules).
        listen: []const u8 = "127.0.0.1:8772",
        /// The language spoken and heard, as Twilio takes it (en-US, pl-PL).
        language: []const u8 = "en-US",
        /// How long the phone rings, 10 to 60 s, and how long a call may
        /// last, 30 to 600 s.
        ring_seconds: u32 = 30,
        max_seconds: u32 = 120,
        /// Twilio's API.
        api: []const u8 = "https://api.twilio.com",
        /// Calls to the Twilio number are answered: a caller leaves a
        /// message, and one who keys the PIN talks to the agent as a voice
        /// in the house does. Off: only calls harness placed are served.
        dial_in: bool = false,
        /// The stored secrets' names: the key the number's TwiML carries,
        /// and the PIN (6 to 8 digits; not stored: messages only).
        dial_key: []const u8 = "twilio-dial-in",
        pin: []const u8 = "phone-pin",
        /// The longest a call to harness may last, 30 to 900 s.
        dial_seconds: u32 = 300,
        /// Try calls: a page at the calls' address with /try added rings
        /// the number typed there, for whoever gives the code. For a home
        /// made up for showing harness, never the owner's own: whoever is
        /// rung talks to the agent as a guest. Off: only `owner` is rung.
        try_calls: bool = false,
        /// The stored secret's name: the code the page asks for.
        try_code: []const u8 = "phone-try",
        /// The numbers that may be rung begin with one of these (`+1, +48`).
        try_prefixes: []const u8 = "+1",
        /// Try calls placed a day at most, 1 to 200, and the longest one
        /// may last, 30 to 600 s.
        try_per_day: u32 = 20,
        try_seconds: u32 = 180,
        /// The practice alert a try call opens with.
        try_alert: []const u8 = "Water under the kitchen sink.",
    };
    /// iMessage, through this Mac's own Messages app (docs/imessage.md):
    /// its database is read, and Messages is told to send. macOS only.
    pub const IMessage = struct {
        on: bool = false,
        /// The owner's handles: phone numbers in E.164 (+ and digits) or
        /// Apple ID addresses, comma-separated: no other is answered.
        owner: []const u8 = "",
        /// Handles household members write from; each joins with /join
        /// CODE, as in Telegram. "": none.
        members: []const u8 = "",
        /// How often the database is read, in seconds (1 to 60; `2s` reads too).
        poll: u32 = 2,
        /// Messages' database; `~/` is the home folder.
        db: []const u8 = "~/Library/Messages/chat.db",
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
        /// The avatar: a folder of `avatars/` (`butler` is built in), or
        /// `none`.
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
        /// A small window on top of the others (the Windows desk app): the
        /// avatar, what harness is doing and what needs you.
        float: bool = false,
        /// The key held to talk in a live session, for the whole system
        /// (the Mac desk app; talkkey.zig).
        hold_to_talk: []const u8 = talkkey.default,

        pub const Theme = enum { system, bright, dark };
        pub const Size = enum { large, small };
    };
    /// The butler's manners.
    pub const Butler = struct {
        /// Quiet hours, the owner's time: posts of runs nobody waits on
        /// come without a sound (urgent ones ring); null: off until set.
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
        /// Away mode: everyone out this many minutes and it comes on.
        away_after: u32 = 12 * 60,
        /// The heating while away, and to come home to, °C (10 to 28).
        away_temp: u32 = 17,
        home_temp: u32 = 21,
        /// Minutes before a flight to be at the airport (the leave-by
        /// comes this much earlier, and the way there before it).
        airport: u32 = 120,
    };
    /// The computer harness runs on (docs/computer.md): kept awake while
    /// the agent works, woken for a set time.
    pub const Computer = struct {
        /// `harness run` asks the system not to go to sleep by itself
        /// while a run of the agent is going (awake.zig).
        awake: bool = true,
        /// It is woken a minute before the next set time (`at =`) of a
        /// trigger. Off unless asked for: a computer that wakes in the
        /// night is not what everyone wants.
        wake: bool = false,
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

/// `[model] private_for`: which runs besides private conversations go to
/// `private_model` ("private, unattended, members"). Private conversations
/// always do; `unattended` is a schedule's, a trigger's, a workflow's or
/// harness's own run; `members` a household member's message; `rooms`
/// speech in a room of the house; `owner` every run the owner starts;
/// `outside` a turn from its first step after it read outside text.
pub const PrivateFor = struct {
    unattended: bool = false,
    members: bool = false,
    rooms: bool = false,
    owner: bool = false,
    outside: bool = false,

    pub const words = [_][]const u8{ "unattended", "members", "rooms", "owner", "outside" };

    pub fn any(p: PrivateFor) bool {
        return p.unattended or p.members or p.rooms or p.owner or p.outside;
    }

    /// Both together: what either sends to private_model.
    pub fn with(p: PrivateFor, o: PrivateFor) PrivateFor {
        var out = p;
        inline for (words) |w| @field(out, w) = @field(p, w) or @field(o, w);
        return out;
    }

    /// As config.ini writes it: "private, unattended, members".
    pub fn text(p: PrivateFor, buf: *[64]u8) []const u8 {
        var n: usize = 0;
        const head = "private";
        @memcpy(buf[0..head.len], head);
        n = head.len;
        inline for (words) |w| if (@field(p, w)) {
            const add = ", " ++ w;
            @memcpy(buf[n..][0..add.len], add);
            n += add.len;
        };
        return buf[0..n];
    }
};

/// "private, unattended, members" → which runs go to private_model; null
/// for a word it doesn't take, or none.
pub fn parsePrivateFor(v: []const u8) ?PrivateFor {
    var p: PrivateFor = .{};
    var seen = false;
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |raw| {
        const w = std.mem.trim(u8, raw, " \t");
        if (w.len == 0) continue;
        seen = true;
        if (std.ascii.eqlIgnoreCase(w, "private")) continue;
        const known = blk: {
            inline for (PrivateFor.words) |name| if (std.ascii.eqlIgnoreCase(w, name)) {
                @field(p, name) = true;
                break :blk true;
            };
            break :blk false;
        };
        if (!known) return null;
    }
    return if (seen) p else null;
}

/// The most `[model] hide` values, and the shortest one (a shorter value
/// is too likely to be ordinary text).
pub const max_hide = 64;
pub const min_hide = 3;

/// `[model] hide`'s values, in the order written.
pub fn hideValues(arena: std.mem.Allocator, v: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |raw| {
        const x = std.mem.trim(u8, raw, " \t");
        if (x.len > 0) try out.append(arena, x);
    }
    return out.items;
}

fn hideOk(v: []const u8) bool {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, v, ',');
    while (it.next()) |raw| {
        const x = std.mem.trim(u8, raw, " \t");
        if (x.len == 0) continue;
        if (x.len < min_hide) return false;
        n += 1;
    }
    return n <= max_hide;
}

/// What a `[route]` section of before still means, carried over once
/// (harness reads it no longer as such): its first place of the owner's own
/// is the model of private conversations, the rules that kept runs on own
/// places (`unattended = own`, `member = own` …) name those runs in
/// `private_for`, and its `hide` values (and `hide_people`) are hidden
/// still. Until config.ini says so itself (`Core.carryRoute` writes it),
/// `parse` reads it so from `[route]`.
pub const RouteCarry = struct {
    /// The first `place = PROVIDER:MODEL own`; "": none.
    own: []const u8 = "",
    /// The first place written was an own one: the runs no rule sent
    /// elsewhere went to it first (and are in `private_for`).
    own_first: bool = false,
    private_for: PrivateFor = .{},
    hide: []const []const u8 = &.{},
    hide_people: bool = false,

    pub fn any(r: RouteCarry) bool {
        return r.own.len > 0 or r.hide.len > 0 or r.hide_people;
    }
};

/// The carry of config.ini `text`'s `[route]` lines (the last section's
/// value counts, as everywhere); nothing when it has none.
pub fn routeCarry(arena: std.mem.Allocator, text: []const u8) !RouteCarry {
    const all = lines(arena, text) catch return .{};
    return routeCarryOf(arena, all);
}

/// A `[route]` rule's key and the `private_for` word for the same runs:
/// every kind of run a rule could pick places for has one.
const route_kinds = [_][2][]const u8{ .{ "unattended", "unattended" }, .{ "member", "members" }, .{ "room", "rooms" }, .{ "owner", "owner" }, .{ "outside", "outside" } };

fn routeCarryOf(arena: std.mem.Allocator, all: []const Line) !RouteCarry {
    var r: RouteCarry = .{};
    var hide: std.ArrayList([]const u8) = .empty;
    // each kind's value: `listed` (the default) is the places in the order
    // written, `own` own places only, `hosted` hosted ones first
    var picks: [route_kinds.len][]const u8 = @splat("listed");
    // the kind of the first place written: with an own place first, every
    // run on `listed` went to it first
    var first_own: ?bool = null;
    for (all) |l| {
        if (!std.mem.eql(u8, l.section, "route")) continue;
        if (std.mem.eql(u8, l.key, "place")) {
            var it = std.mem.tokenizeAny(u8, l.value, " \t");
            const value = it.next() orelse continue;
            const kind = it.next() orelse continue;
            if (first_own == null) first_own = std.mem.eql(u8, kind, "own");
            if (std.mem.eql(u8, kind, "own") and r.own.len == 0) r.own = value;
        } else if (std.mem.eql(u8, l.key, "hide")) {
            for (try hideValues(arena, l.value)) |v| if (v.len >= min_hide) try hide.append(arena, v);
        } else if (std.mem.eql(u8, l.key, "hide_people")) {
            r.hide_people = parseBool(l.value) orelse false;
        } else {
            for (route_kinds, 0..) |n, i| if (std.mem.eql(u8, l.key, n[0])) {
                picks[i] = l.value;
            };
        }
    }
    // private conversations went to an own place when one was listed; the
    // rules sent runs to own places that were there: `own` always, `listed`
    // when an own place came first
    var rules: PrivateFor = .{};
    inline for (route_kinds, 0..) |n, i| {
        @field(rules, n[1]) = std.mem.eql(u8, picks[i], "own") or (std.mem.eql(u8, picks[i], "listed") and first_own == true);
    }
    if (r.own.len > 0) r.private_for = rules;
    r.own_first = first_own == true;
    r.hide = hide.items[0..@min(hide.items.len, max_hide)];
    return r;
}

/// What is said of quiet hours that start when they end.
pub const same_times = "The two times are the same.";

/// "22:00-07:00" (spaces and an en dash too) → quiet hours.
pub fn parseQuiet(v: []const u8) error{ BadQuiet, SameTimes }!Quiet {
    const dash = std.mem.indexOf(u8, v, "–") orelse std.mem.indexOfScalar(u8, v, '-') orelse return error.BadQuiet;
    const width: usize = if (std.mem.startsWith(u8, v[dash..], "–")) "–".len else 1;
    const start = parseClock(std.mem.trim(u8, v[0..dash], " \t")) catch return error.BadQuiet;
    const end = parseClock(std.mem.trim(u8, v[dash + width ..], " \t")) catch return error.BadQuiet;
    if (start == end) return error.SameTimes;
    return .{ .start = start, .end = end };
}

/// "22:00-07:00", as /quiet and the files write quiet hours.
pub fn formatQuiet(buf: *[16]u8, q: Quiet) []const u8 {
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}-{d:0>2}:{d:0>2}", .{ q.start / 60, q.start % 60, q.end / 60, q.end % 60 }) catch "";
}

/// One `key = value` line, with the section it is in.
pub const Line = struct { section: []const u8, key: []const u8, value: []const u8, n: usize };

/// Splits INI text into its lines (ini.zig reads them); section headers
/// become the `section` of what follows. Lines that are neither are an
/// error. config.ini, mcp.ini, logins.ini and connectors.ini read so.
pub fn lines(arena: std.mem.Allocator, text: []const u8) Error![]Line {
    var out: std.ArrayList(Line) = .empty;
    var r: ini.Reader = .init(text, .{});
    while (r.next() catch return error.BadConfig) |item| switch (item) {
        .header => {},
        .entry => |e| try out.append(arena, .{ .section = e.section, .key = e.key, .value = e.value, .n = e.line }),
    };
    return out.items;
}

/// A comment starts at `;` or `#` at the start of a line or after a space,
/// so URLs with `#` fragments and values like `a;b` survive (ini.zig).
pub const stripComment = ini.stripComment;

/// A setting harness no longer reads: how it is named, and why.
pub const Retired = struct { name: []const u8, why: []const u8 };

const memory_why = "private conversations go to [model] private_model; README: Memory";
const den_why = "den workers are no longer used: den can be added as an MCP server in mcp.ini";

/// The settings of before, read past and named: a whole section (`key`
/// "") or one key of it, and why it is no longer read. The `[memory]`
/// keys: memory is now one capped set of items in every prompt (README:
/// Memory).
const retired = [_]struct { section: []const u8, key: []const u8, why: []const u8 }{
    .{ .section = "route", .key = "", .why = memory_why },
    .{ .section = "money", .key = "", .why = "money tools are asked every time, with no caps or budgets" },
    .{ .section = "memory", .key = "auto", .why = memory_why },
    .{ .section = "memory", .key = "top_size", .why = memory_why },
    .{ .section = "memory", .key = "summaries", .why = memory_why },
    .{ .section = "memory", .key = "summary_model", .why = memory_why },
    .{ .section = "memory", .key = "keeper", .why = memory_why },
    .{ .section = "memory", .key = "keeper_bytes", .why = memory_why },
    .{ .section = "memory", .key = "keeper_asks", .why = memory_why },
    .{ .section = "butler", .key = "evening", .why = "the evening is a workflow now: triggers.ini [evening-at]" },
    .{ .section = "butler", .key = "flight_status", .why = "no flight-status server exists; ask me and I'll read the airline's page" },
    .{ .section = "errands", .key = "", .why = "whole errands are no longer built in; the errands skill carries one" },
};

/// What a line names when it is a setting harness no longer reads, and
/// why; null otherwise.
fn removedSetting(section: []const u8, key: []const u8) ?Retired {
    inline for (retired) |r| {
        if (std.mem.eql(u8, section, r.section) and (r.key.len == 0 or std.mem.eql(u8, key, r.key))) return .{ .name = comptime retiredName(r.section, r.key), .why = r.why };
    }
    return null;
}

/// "[route]", "[memory] auto": how a setting of before is named.
fn retiredName(comptime section: []const u8, comptime key: []const u8) []const u8 {
    return if (key.len == 0) "[" ++ section ++ "]" else "[" ++ section ++ "] " ++ key;
}

/// Why setting `name` (as `removedSetting` names it) is no longer read.
fn retiredWhy(name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, name, den_mark)) return den_why;
    inline for (retired) |r| if (std.mem.eql(u8, name, comptime retiredName(r.section, r.key))) return r.why;
    return memory_why;
}

/// The value config.ini's `text` gives a setting harness no longer reads
/// (its last line); null when it has none. For moving it elsewhere once.
pub fn retiredValue(arena: std.mem.Allocator, text: []const u8, section: []const u8, key: []const u8) ?[]const u8 {
    const all = lines(arena, text) catch return null;
    var found: ?[]const u8 = null;
    for (all) |l| if (std.mem.eql(u8, l.section, section) and std.mem.eql(u8, l.key, key)) {
        found = l.value;
    };
    return found;
}

/// The line said at start and at `/reload` when config.ini has settings
/// harness no longer reads, each reason once; "" when it has none.
pub fn unusedNote(arena: std.mem.Allocator, cfg: *const Config) []const u8 {
    if (cfg.unused.len == 0) return "";
    const list = std.mem.join(arena, ", ", cfg.unused) catch return "";
    var whys: std.ArrayList([]const u8) = .empty;
    for (cfg.unused) |u| {
        const why = retiredWhy(u);
        for (whys.items) |w| {
            if (std.mem.eql(u8, w, why)) break;
        } else whys.append(arena, why) catch return "";
    }
    const why = std.mem.join(arena, "; ", whys.items) catch return "";
    return std.fmt.allocPrint(arena, "config.ini: {s} {s} no longer used and can be removed ({s}).", .{ list, if (cfg.unused.len == 1) "is" else "are", why }) catch "";
}

/// The line said at start and at `/reload` when config.ini has lines
/// harness doesn't read ("config.ini: [nope] (line 3) and [limits] steps
/// (line 9) are not settings harness reads; they are skipped."), and keys
/// set more than once; "" when it has none.
pub fn unknownNote(arena: std.mem.Allocator, cfg: *const Config) []const u8 {
    return unknownNoteOr(arena, cfg) catch "";
}

fn unknownNoteOr(arena: std.mem.Allocator, cfg: *const Config) ![]const u8 {
    if (cfg.unknown.len == 0) return "";
    var skipped: std.ArrayList([]const u8) = .empty;
    var again: std.ArrayList([]const u8) = .empty;
    for (cfg.unknown) |u| {
        if (u.again.len == 0) {
            try skipped.append(arena, try std.fmt.allocPrint(arena, "{s} (line {d})", .{ u.name, u.line }));
            continue;
        }
        var nums: std.ArrayList([]const u8) = .empty;
        try nums.append(arena, try std.fmt.allocPrint(arena, "{d}", .{u.line}));
        for (u.again) |n| try nums.append(arena, try std.fmt.allocPrint(arena, "{d}", .{n}));
        try again.append(arena, try std.fmt.allocPrint(arena, "{s} (lines {s})", .{ u.name, try andList(arena, nums.items) }));
    }
    var out: std.ArrayList(u8) = .empty;
    if (skipped.items.len > 0) {
        const one = skipped.items.len == 1;
        try out.print(arena, "config.ini: {s} {s} harness reads; {s} skipped.", .{ try andList(arena, skipped.items), if (one) "is not a setting" else "are not settings", if (one) "it is" else "they are" });
    }
    if (again.items.len > 0) {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.print(arena, "config.ini: {s} {s} set more than once; the last line counts.", .{ try andList(arena, again.items), if (again.items.len == 1) "is" else "are" });
    }
    return out.items;
}

/// "a", "a and b", "a, b and c".
pub fn andList(arena: std.mem.Allocator, items: []const []const u8) ![]const u8 {
    if (items.len == 1) return items[0];
    return std.fmt.allocPrint(arena, "{s} and {s}", .{ try std.mem.join(arena, ", ", items[0 .. items.len - 1]), items[items.len - 1] });
}

/// What a config.ini line that doesn't read takes, said with its error:
/// the line `n` of `text` (a line that is no INI line, or a value its
/// setting doesn't take); null when there is nothing to add.
pub fn lineWhy(text: []const u8, n: usize) ?[]const u8 {
    var r: ini.Reader = .init(text, .{});
    while (true) {
        const item = (r.next() catch {
            if (r.line == n) return r.problem.why();
            if (r.line > n) return null;
            continue;
        }) orelse return null;
        switch (item) {
            .header => |h| if (h.line >= n) return null,
            .entry => |e| {
                if (e.line > n) return null;
                if (e.line != n) continue;
                if (keyWhy(e.section, e.key)) |why| return why;
                // a key that stops the file though harness doesn't read it
                if (plainSection(e.section) or !knownSection(e.section)) return refusedKey(e.section, e.key);
                return null;
            },
        }
    }
}

/// What the plain setting `[section] key` takes; null for another.
fn keyWhy(section: []const u8, key: []const u8) ?[]const u8 {
    inline for (@typeInfo(Config).@"struct".field_names, @typeInfo(Config).@"struct".field_types) |sname, ST| {
        if (comptime @typeInfo(ST) == .@"struct") if (std.mem.eql(u8, section, sname)) {
            inline for (@typeInfo(ST).@"struct".field_names, @typeInfo(ST).@"struct".field_types) |fname, FT| {
                if (std.mem.eql(u8, key, fname)) return comptime "[" ++ sname ++ "] " ++ fname ++ " takes " ++ takes(ST, fname, FT);
            }
        };
    }
    return null;
}

/// What a plain setting takes, as `keyWhy` says it.
fn takes(comptime S: type, comptime name: []const u8, comptime T: type) []const u8 {
    @setEvalBranchQuota(10_000);
    const eql = std.mem.eql;
    if (eql(u8, name, "utc_offset")) return "+HH:MM or -HH:MM (like +02:00), or auto";
    if (eql(u8, name, "remind") or eql(u8, name, "bedtime")) return "a time of day like 07:30, or off";
    if (eql(u8, name, "quiet")) return "hours like 22:00-07:00, or off";
    if (eql(u8, name, "escalate")) return "who is called for an urgent alert, in order (README: Emergencies)";
    if (S == Config.Butler and (eql(u8, name, "travel") or eql(u8, name, "away_after") or eql(u8, name, "airport"))) return "a time like 45m, 2h or 1h30m";
    if (S == Config.Butler and eql(u8, name, "warm_below")) return "°C from -40 to 25, like 3 or -2.5";
    if (S == Config.Butler and (eql(u8, name, "away_temp") or eql(u8, name, "home_temp"))) return "whole °C from 10 to 28";
    if (S == Config.Butler and eql(u8, name, "maps")) return "SERVER/TOOL, with no spaces";
    if (S == Config.Memory and eql(u8, name, "max_bytes")) return "a whole number from 500 to 200000";
    if (S == Config.Memory and eql(u8, name, "embeddings")) return "an embeddings service's address and a model, like http://127.0.0.1:11434/v1 nomic-embed-text, or off";
    if (S == Config.Model and eql(u8, name, "private_for")) return "private and any of unattended, members, rooms, owner and outside, separated by commas";
    if (S == Config.Model and eql(u8, name, "hide")) return "values separated by commas, each 3 bytes or more, at most 64";
    if ((S == Config.Inbox and eql(u8, name, "questions")) or (S == Config.Triggers and eql(u8, name, "queue")) or (S == Config.Workflows and eql(u8, name, "instances"))) return "a whole number, 1 or more";
    return switch (T) {
        u32 => "a whole number",
        bool => "on or off",
        []const u8 => "a value; it can't be empty",
        else => switch (@typeInfo(T)) {
            .@"enum" => |e| blk: {
                var list: []const u8 = "";
                for (e.field_names, 0..) |f, i| list = list ++ (if (i == 0) "" else if (i + 1 == e.field_names.len) " or " else ", ") ++ f;
                break :blk list;
            },
            else => "a value of its own (README)",
        },
    };
}

/// How a `[worker NAME]` section of before with `kind = den` is named
/// among the settings no longer read.
const den_mark = " (kind = den)";

/// Whether `[worker name]` says `kind = den`.
fn denWorker(all: []const Line, name: []const u8) bool {
    for (all) |l| {
        const n = namedSection(l.section, "worker") orelse continue;
        if (std.mem.eql(u8, n, name) and std.mem.eql(u8, l.key, "kind") and std.mem.eql(u8, l.value, "den")) return true;
    }
    return false;
}

/// A line of config.ini harness doesn't read: `[nope]`, `[limits] steps`,
/// a top line's key; `again`: the lines that set the key again (the last
/// counts; none: not set again).
pub const Unknown = struct { name: []const u8, line: usize, again: []const usize = &.{} };

/// Whether `section` is one of config.ini's plain sections (`[limits]`).
fn plainSection(section: []const u8) bool {
    inline for (@typeInfo(Config).@"struct".field_names, @typeInfo(Config).@"struct".field_types) |sname, ST| {
        if (comptime @typeInfo(ST) == .@"struct") if (std.mem.eql(u8, section, sname)) return true;
    }
    return false;
}

/// Whether plain section `section` has the setting `key`.
fn plainKey(section: []const u8, key: []const u8) bool {
    inline for (@typeInfo(Config).@"struct".field_names, @typeInfo(Config).@"struct".field_types) |sname, ST| {
        if (comptime @typeInfo(ST) == .@"struct") if (std.mem.eql(u8, section, sname)) {
            inline for (@typeInfo(ST).@"struct".field_names) |fname| if (std.mem.eql(u8, key, fname)) return true;
            return false;
        };
    }
    return false;
}

/// `word` in lower case without `_` and `-`, for comparing names; null
/// when it is longer than `buf`.
fn squash(buf: []u8, word: []const u8) ?[]const u8 {
    var n: usize = 0;
    for (word) |c| {
        if (c == '_' or c == '-') continue;
        if (n == buf.len) return null;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    return buf[0..n];
}

/// Whether `typed` is a near miss of `name`: the same but for case, `_`
/// and `-`, or one letter added, dropped or changed, or two side by side
/// swapped.
fn nearMiss(typed: []const u8, name: []const u8) bool {
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    const x = squash(&b1, typed) orelse return false;
    const y = squash(&b2, name) orelse return false;
    if (x.len == 0) return false;
    if (std.mem.eql(u8, x, y)) return true;
    if (x.len == y.len) {
        var i: usize = 0;
        while (x[i] == y[i]) i += 1;
        if (std.mem.eql(u8, x[i + 1 ..], y[i + 1 ..])) return true;
        return i + 1 < x.len and x[i] == y[i + 1] and x[i + 1] == y[i] and std.mem.eql(u8, x[i + 2 ..], y[i + 2 ..]);
    }
    const long, const short = if (x.len > y.len) .{ x, y } else .{ y, x };
    if (long.len != short.len + 1) return false;
    var i: usize = 0;
    while (i < short.len and long[i] == short[i]) i += 1;
    return std.mem.eql(u8, long[i + 1 ..], short[i..]);
}

/// "did you mean [butler] escalate?" when `key` is a near miss of a key
/// plain section `section` takes; null otherwise.
fn nearKey(section: []const u8, key: []const u8) ?[]const u8 {
    inline for (@typeInfo(Config).@"struct".field_names, @typeInfo(Config).@"struct".field_types) |sname, ST| {
        if (comptime @typeInfo(ST) == .@"struct") if (std.mem.eql(u8, section, sname)) {
            inline for (@typeInfo(ST).@"struct".field_names) |fname| if (nearMiss(key, fname)) return comptime "did you mean [" ++ sname ++ "] " ++ fname ++ "?";
            return null;
        };
    }
    return null;
}

/// "did you mean [model]?" when `section` is a near miss of a plain
/// section (`[Model]`, `[modle]`) and `key` is one of its keys or a near
/// miss of one; null otherwise.
fn nearSection(section: []const u8, key: []const u8) ?[]const u8 {
    inline for (@typeInfo(Config).@"struct".field_names, @typeInfo(Config).@"struct".field_types) |sname, ST| {
        if (comptime @typeInfo(ST) == .@"struct") if (nearMiss(section, sname)) {
            inline for (@typeInfo(ST).@"struct".field_names) |fname| if (nearMiss(key, fname)) return comptime "did you mean [" ++ sname ++ "]?";
        };
    }
    return null;
}

/// "[model] takes provider, url, …": the keys of [model].
const model_takes = blk: {
    const names = @typeInfo(Config.Model).@"struct".field_names;
    var list: []const u8 = "[model] takes ";
    for (names, 0..) |f, i| list = list ++ (if (i == 0) "" else if (i + 1 == names.len) " and " else ", ") ++ f;
    break :blk list;
};

/// "[model] provider is read only under [model]" for a key of [model];
/// null for another.
fn modelOnly(key: []const u8) ?[]const u8 {
    inline for (@typeInfo(Config.Model).@"struct".field_names) |fname| if (std.mem.eql(u8, key, fname)) return comptime "[model] " ++ fname ++ " is read only under [model]";
    return null;
}

/// Why a key harness doesn't read stops config.ini rather than being
/// skipped; null when it is skipped. Where conversations go is never
/// guessed ([model]'s keys are read only under [model], and a key [model]
/// doesn't take is a typo of one), and a near miss of a setting is a typo
/// of it ([butler] escalte, [desk] ehco, [Butler]).
fn refusedKey(section: []const u8, key: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, section, "model")) return nearKey(section, key) orelse model_takes;
    if (plainSection(section)) return nearKey(section, key) orelse modelOnly(key);
    return nearSection(section, key) orelse modelOnly(key);
}

/// Whether a section of config.ini is one harness reads: a plain one, a
/// `[worker NAME]`, `[provider NAME]` or `[client NAME]`, or one of
/// before (read past and said as no longer used).
fn knownSection(section: []const u8) bool {
    if (plainSection(section)) return true;
    for ([_][]const u8{ "worker", "provider", "client" }) |word| if (namedSection(section, word) != null) return true;
    return removedSetting(section, "") != null;
}

pub fn parse(arena: std.mem.Allocator, text: []const u8) ParseError!Config {
    var cfg: Config = .{};
    var provs: std.ArrayList(ProviderLines) = .empty;
    const all = try lines(arena, text);
    const clients = try clientSections(arena, text);
    var workers: std.ArrayList(Config.Worker) = .empty;
    var unused: std.ArrayList([]const u8) = .empty;
    // what harness doesn't read: skipped and said, never refused (a value
    // that doesn't read still is)
    var unknown: std.ArrayList(Unknown) = .empty;
    for (try ini.headers(arena, text, .{})) |h| {
        if (knownSection(h.section)) continue;
        // a name that is no plain word (a pasted credential) is not said back
        const name = if (ini.sayable(h.section, true)) try std.fmt.allocPrint(arena, "[{s}]", .{h.section}) else "a [section] line";
        for (unknown.items) |u| {
            if (std.mem.eql(u8, u.name, name)) break;
        } else try unknown.append(arena, .{ .name = name, .line = h.line });
    }
    // the lines each plain setting is set on, for one set again
    const SetAt = struct { name: []const u8, lines: std.ArrayList(usize) };
    var set_at: std.ArrayList(SetAt) = .empty;
    for (all) |l| {
        // settings of before: read past, and said ([route]: carried below)
        if (removedSetting(l.section, l.key)) |r| {
            for (unused.items) |u| {
                if (std.mem.eql(u8, u, r.name)) break;
            } else try unused.append(arena, r.name);
            continue;
        }
        if (namedSection(l.section, "worker")) |name| {
            // a den's member of before: den is an MCP server now (mcp.ini)
            if (denWorker(all, name)) {
                const said = try std.fmt.allocPrint(arena, "[worker {s}]" ++ den_mark, .{name});
                for (unused.items) |u| {
                    if (std.mem.eql(u8, u, said)) break;
                } else try unused.append(arena, said);
                continue;
            }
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
        // a section harness doesn't read: named once above, at its header
        if (!plainSection(l.section)) {
            // a key of [model] or of a misspelt header ([Model]): never skipped
            if (refusedKey(l.section, l.key) != null) return error.BadConfig;
            // a key before any section
            if (l.section.len == 0) try unknown.append(arena, .{ .name = if (ini.sayable(l.key, false)) l.key else "a line", .line = l.n });
            continue;
        }
        if (!plainKey(l.section, l.key)) {
            // a key [model] doesn't take, or a near miss of a setting: never skipped
            if (refusedKey(l.section, l.key) != null) return error.BadConfig;
            // a key that is no plain word (a pasted credential) is not said back
            const said = if (ini.sayable(l.key, false)) try std.fmt.allocPrint(arena, "[{s}] {s}", .{ l.section, l.key }) else try std.fmt.allocPrint(arena, "a line under [{s}]", .{l.section});
            try unknown.append(arena, .{ .name = said, .line = l.n });
            continue;
        }
        const name = try std.fmt.allocPrint(arena, "[{s}] {s}", .{ l.section, l.key });
        // set again: the last line counts, all are named
        for (set_at.items) |*s| {
            if (!std.mem.eql(u8, s.name, name)) continue;
            try s.lines.append(arena, l.n);
            break;
        } else {
            var at: std.ArrayList(usize) = .empty;
            try at.append(arena, l.n);
            try set_at.append(arena, .{ .name = name, .lines = at });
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
        inline for (@typeInfo(Config).@"struct".field_names, @typeInfo(Config).@"struct".field_types) |sname, ST| {
            if (comptime @typeInfo(ST) == .@"struct") {
                if (std.mem.eql(u8, l.section, sname)) try setField(&@field(cfg, sname), l);
            }
        }
    }
    for (set_at.items) |s| if (s.lines.items.len > 1) try unknown.append(arena, .{ .name = s.name, .line = s.lines.items[0], .again = s.lines.items[1..] });
    std.mem.sort(Unknown, unknown.items, {}, struct {
        fn lt(_: void, x: Unknown, y: Unknown) bool {
            return x.line < y.line;
        }
    }.lt);
    cfg.unknown = unknown.items;
    if (cfg.inbox.questions == 0 or cfg.triggers.queue == 0 or cfg.workflows.instances == 0) return error.BadConfig;
    cfg.providers = try providerSections(arena, text, provs.items);
    if (!model.isPreset(cfg.model.provider)) {
        for (cfg.providers) |p| {
            if (std.mem.eql(u8, p.name, cfg.model.provider)) break;
        } else return error.UnknownProvider;
    }
    // a provider of Gemini's format is for speech only: no model is called on it
    if (providerApi(cfg, cfg.model.provider) == .gemini) return error.SpeechOnlyModel;
    for ([_][]const u8{ cfg.model.model, cfg.model.worker_model, cfg.model.memory_model, cfg.triggers.check_model, cfg.voice_agent.model }) |value| {
        const colon = std.mem.indexOfScalar(u8, value, ':') orelse continue;
        if (providerApi(cfg, value[0..colon]) == .gemini) return error.SpeechOnlyModel;
    }
    // a [route] of before, until config.ini says it itself: its own place
    // is the model of private conversations (unless one is set), and the
    // runs it kept there go there still; its values are hidden still
    var carry = try routeCarryOf(arena, all);
    // an own place at a provider config.ini doesn't have could never be
    // reached (harness of before refused it too): nothing to carry there
    if (carry.own.len > 0) {
        const colon = std.mem.indexOfScalar(u8, carry.own, ':').?;
        const api = providerApi(cfg, carry.own[0..colon]);
        if (api == null or api.? == .gemini) {
            carry.own = "";
            carry.private_for = .{};
        }
    }
    if (carry.own.len > 0) {
        if (cfg.model.private_model.len == 0) cfg.model.private_model = carry.own;
        cfg.model.private_for = cfg.model.private_for.with(carry.private_for);
    }
    if (carry.hide.len > 0) {
        const joined = try std.mem.join(arena, ", ", carry.hide);
        cfg.model.hide = if (cfg.model.hide.len > 0) try std.fmt.allocPrint(arena, "{s}, {s}", .{ cfg.model.hide, joined }) else joined;
    }
    if (carry.hide_people) cfg.model.hide_people = true;
    // runs sent to private_model need one
    if (cfg.model.private_for.any() and cfg.model.private_model.len == 0) return error.PrivateForWithoutModel;
    // private conversations' model names its provider: a mistyped name is
    // never read as a model of the default provider
    if (cfg.model.private_model.len > 0) {
        const value = cfg.model.private_model;
        const colon = std.mem.indexOfScalar(u8, value, ':') orelse return error.BadPrivateModel;
        const api = providerApi(cfg, value[0..colon]) orelse return error.BadPrivateModel;
        if (api == .gemini) return error.SpeechOnlyModel;
        if (colon + 1 == value.len) return error.BadPrivateModel;
    }
    if (cfg.memory.max_bytes < 500 or cfg.memory.max_bytes > 200_000) return error.BadConfig;
    cfg.unused = unused.items;
    cfg.clients = clients;
    for (workers.items) |w| if (w.command.len == 0) return error.BadWorker;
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
    const dc = cfg.documents;
    if (!mediaDir(dc.dir) or dc.max_mb < 1 or dc.max_mb > 20 or dc.turn_mb < 1 or dc.turn_mb > 24) return error.BadDocuments;
    for ([_][]const u8{ dc.pdftotext, dc.pdftoppm, dc.ocr }) |p| if (p.len > 0 and p[0] == '-') return error.BadDocuments;
    if (dc.ocr_lang.len > 32) return error.BadDocuments;
    for (dc.ocr_lang, 0..) |ch, i| if (!std.ascii.isAlphanumeric(ch) and ch != '+' and ch != '_' and !(ch == '-' and i > 0)) return error.BadDocuments;
    if (!validResearch(cfg.research)) return error.BadResearch;
    if (!validWhatsApp(cfg.whatsapp)) return error.BadWhatsApp;
    if (!validIMessage(cfg.imessage)) return error.BadIMessage;
    if (!validPhone(cfg.phone)) return error.BadPhone;
    // Messages and its database are on a Mac only
    if (cfg.imessage.on and builtin.os.tag != .macos) return error.IMessageNotMac;
    const dk = cfg.desk;
    if (!avatarName(dk.avatar)) return error.BadDesk;
    if (talkkey.parse(dk.hold_to_talk) == null) return error.BadDesk;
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

/// The most numbers `[whatsapp] owner` and `members` each name.
pub const max_whatsapp_numbers = 16;

/// A WhatsApp number as written (`+1 555 0100`, `+1-555-0100`,
/// `15550100`): its digits, 7 to 15 of them; null for anything else.
pub fn parsePhone(text: []const u8) ?u64 {
    const v = std.mem.trim(u8, text, " \t");
    var n: u64 = 0;
    var digits: usize = 0;
    for (v, 0..) |ch, i| {
        if (ch == '+' and i == 0) continue;
        if (ch == ' ' or ch == '-') continue;
        if (!std.ascii.isDigit(ch)) return null;
        digits += 1;
        if (digits > 15) return null;
        n = n * 10 + (ch - '0');
    }
    if (digits < 7 or v[v.len - 1] == ' ' or v[v.len - 1] == '-') return null;
    return n;
}

/// The numbers of a comma-separated list (in `out`); null when one doesn't
/// read, one is named twice, or there are more than `out` holds.
pub fn parsePhones(list: []const u8, out: []u64) ?[]const u64 {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |part| {
        if (std.mem.trim(u8, part, " \t").len == 0 and std.mem.trim(u8, list, " \t").len == 0) break;
        const x = parsePhone(part) orelse return null;
        if (std.mem.indexOfScalar(u64, out[0..n], x) != null or n == out.len) return null;
        out[n] = x;
        n += 1;
    }
    return out[0..n];
}

/// The ranges of [research], and `engines` as SERVER/TOOL parts separated by commas.
fn validResearch(r: Config.Research) bool {
    const ranges = [_]struct { v: u32, lo: u32, hi: u32 }{
        .{ .v = r.minutes, .lo = 1, .hi = 240 },
        .{ .v = r.pages, .lo = 1, .hi = 1000 },
        .{ .v = r.requests, .lo = 10, .hi = 5000 },
        .{ .v = r.per_round, .lo = 1, .hi = 100 },
        .{ .v = r.per_domain, .lo = 1, .hi = 50 },
        .{ .v = r.parallel, .lo = 1, .hi = 16 },
        .{ .v = r.engine_pages, .lo = 1, .hi = 10 },
        .{ .v = r.page_bytes, .lo = 2000, .hi = 1000000 },
        .{ .v = r.dry, .lo = 1, .hi = 20 },
        .{ .v = r.progress_s, .lo = 10, .hi = 3600 },
        .{ .v = r.searches, .lo = 10, .hi = 2000 },
    };
    for (ranges) |x| if (x.v < x.lo or x.v > x.hi) return false;
    if (r.model.len > 0 and (r.model[0] == '-' or std.mem.indexOfAny(u8, r.model, " \t") != null)) return false;
    if (r.engines.len == 0) return true;
    var parts = std.mem.splitScalar(u8, r.engines, ',');
    while (parts.next()) |raw| {
        const p = std.mem.trim(u8, raw, " \t");
        const slash = std.mem.indexOfScalar(u8, p, '/') orelse return false;
        if (slash == 0 or slash + 1 == p.len or std.mem.indexOfAny(u8, p, " \t") != null or std.mem.indexOfScalar(u8, p[slash + 1 ..], '/') != null) return false;
    }
    return true;
}

/// `[whatsapp]`: off (no phone_number_id) with its other lines well
/// formed, or on with at least one owner's number, no number both the
/// owner's and a member's, a listen address, a path, a version like v27.0,
/// an http(s) api and the secrets' names.
fn validWhatsApp(w: Config.WhatsApp) bool {
    for (w.phone_number_id) |ch| if (!std.ascii.isDigit(ch)) return false;
    if (w.phone_number_id.len > 32) return false;
    var ob: [max_whatsapp_numbers]u64 = undefined;
    var mb: [max_whatsapp_numbers]u64 = undefined;
    const owners = parsePhones(w.owner, &ob) orelse return false;
    const members = parsePhones(w.members, &mb) orelse return false;
    if (w.phone_number_id.len > 0 and owners.len == 0) return false;
    for (members) |m| if (std.mem.indexOfScalar(u64, owners, m) != null) return false;
    if (parseListen(w.listen) == null) return false;
    if (w.path.len < 2 or w.path.len > 64 or w.path[0] != '/' or std.mem.indexOf(u8, w.path, "..") != null) return false;
    for (w.path) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '/' or ch == '-' or ch == '_' or ch == '.')) return false;
    if (w.version.len < 4 or w.version.len > 8 or w.version[0] != 'v') return false;
    const dot = std.mem.indexOfScalar(u8, w.version, '.') orelse return false;
    if (dot < 2 or dot + 1 == w.version.len) return false;
    for (w.version[1..], 1..) |ch, i| if (i != dot and !std.ascii.isDigit(ch)) return false;
    if (!std.mem.startsWith(u8, w.api, "https://") and !std.mem.startsWith(u8, w.api, "http://")) return false;
    if (std.mem.indexOfAny(u8, w.api, " ?#@\r\n") != null) return false;
    return secretName(w.token) and secretName(w.app_secret) and secretName(w.verify_token);
}

/// A phone number as Twilio takes it: + and 8 to 15 digits, no spaces.
pub fn e164(text: []const u8) bool {
    if (text.len < 9 or text.len > 16 or text[0] != '+' or text[1] == '0') return false;
    for (text[1..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// The path of a `wss://HOST/PATH` address; null when it isn't one.
pub fn wssPath(url: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, url, "wss://") or url.len > 200) return null;
    const rest = url["wss://".len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash == 0) return null;
    for (rest[0..slash]) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '-' or ch == ':')) return null;
    const path = rest[slash..];
    if (path.len < 2 or path.len > 64 or std.mem.indexOf(u8, path, "..") != null) return null;
    for (path) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '/' or ch == '-' or ch == '_' or ch == '.')) return null;
    return path;
}

/// `[phone]`: off (no account) with its other lines well formed, or on
/// with the account's id, both numbers (two different ones) and the
/// public address.
fn validPhone(p: Config.Phone) bool {
    if (p.account.len > 0) {
        if (p.account.len != 34 or !std.mem.startsWith(u8, p.account, "AC")) return false;
        for (p.account[2..]) |ch| if (!std.ascii.isHex(ch)) return false;
        if (!e164(p.from) or !e164(p.owner) or std.mem.eql(u8, p.from, p.owner)) return false;
        if (wssPath(p.url) == null) return false;
    }
    if (p.from.len > 0 and !e164(p.from)) return false;
    if (p.owner.len > 0 and !e164(p.owner)) return false;
    if (p.url.len > 0 and wssPath(p.url) == null) return false;
    if (parseListen(p.listen) == null) return false;
    if (p.language.len < 2 or p.language.len > 12) return false;
    for (p.language) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-')) return false;
    if (p.ring_seconds < 10 or p.ring_seconds > 60 or p.max_seconds < 30 or p.max_seconds > 600) return false;
    if (p.dial_seconds < 30 or p.dial_seconds > 900 or !secretName(p.dial_key) or !secretName(p.pin)) return false;
    // calls are answered where calls are served: the account's settings
    if (p.dial_in and p.account.len == 0) return false;
    if (p.try_calls and p.account.len == 0) return false;
    if (!secretName(p.try_code) or !@import("ring.zig").validPrefixes(p.try_prefixes)) return false;
    if (p.try_per_day < 1 or p.try_per_day > 200 or p.try_seconds < 30 or p.try_seconds > 600) return false;
    if (p.try_alert.len == 0 or p.try_alert.len > 200 or std.mem.indexOfAny(u8, p.try_alert, "\r\n<>") != null) return false;
    if (!std.mem.startsWith(u8, p.api, "https://") and !std.mem.startsWith(u8, p.api, "http://")) return false;
    if (std.mem.indexOfAny(u8, p.api, " ?#@\r\n") != null) return false;
    return secretName(p.token);
}

/// The most handles `[imessage] owner` and `members` each name.
pub const max_imessage_handles = 16;
/// The longest handle (an address's limit).
pub const max_handle = 254;

/// An iMessage handle as Messages keeps it: a phone number in E.164
/// (`+48 600 100 200`, `+1-555-0100101`) as `+` and its digits, 7 to 15
/// of them; or an Apple ID's address in lower case. Written into `buf`
/// (at least `max_handle` long); null for anything else.
pub fn parseHandle(text: []const u8, buf: []u8) ?[]const u8 {
    const v = std.mem.trim(u8, text, " \t");
    if (v.len == 0 or v.len > max_handle or buf.len < v.len) return null;
    if (v[0] == '+') {
        var n: usize = 1;
        buf[0] = '+';
        for (v[1..]) |ch| {
            if (ch == ' ' or ch == '-') continue;
            if (!std.ascii.isDigit(ch)) return null;
            buf[n] = ch;
            n += 1;
        }
        if (n - 1 < 7 or n - 1 > 15 or v[v.len - 1] == ' ' or v[v.len - 1] == '-') return null;
        return buf[0..n];
    }
    const at = std.mem.indexOfScalar(u8, v, '@') orelse return null;
    if (at == 0 or at + 1 == v.len or std.mem.indexOfScalar(u8, v[at + 1 ..], '@') != null) return null;
    const domain = v[at + 1 ..];
    const dot = std.mem.lastIndexOfScalar(u8, domain, '.') orelse return null;
    if (dot == 0 or dot + 1 == domain.len) return null;
    for (v, 0..) |ch, i| {
        if (ch <= ' ' or ch >= 0x7f or std.mem.indexOfScalar(u8, "\",;:<>()[]\\", ch) != null) return null;
        buf[i] = std.ascii.toLower(ch);
    }
    return buf[0..v.len];
}

/// The handles of a comma-separated list, each as `parseHandle` writes it
/// (in `a`); null when one doesn't read, one is named twice, or there are
/// more than `max_imessage_handles`.
pub fn parseHandles(a: std.mem.Allocator, list: []const u8) ?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (std.mem.trim(u8, list, " \t").len == 0) return out.items;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |part| {
        var buf: [max_handle]u8 = undefined;
        const h = parseHandle(part, &buf) orelse return null;
        for (out.items) |x| if (std.mem.eql(u8, x, h)) return null;
        if (out.items.len == max_imessage_handles) return null;
        out.append(a, a.dupe(u8, h) catch return null) catch return null;
    }
    return out.items;
}

/// `[imessage]`: owner and members read (at least one owner's handle when
/// it is on), none in both; poll 1 to 60 s; db a path that isn't an option.
fn validIMessage(m: Config.IMessage) bool {
    var mem: [2 * max_imessage_handles * (max_handle + 16) + 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&mem);
    const a = fba.allocator();
    const owners = parseHandles(a, m.owner) orelse return false;
    const members = parseHandles(a, m.members) orelse return false;
    if (m.on and owners.len == 0) return false;
    for (members) |x| for (owners) |y| if (std.mem.eql(u8, x, y)) return false;
    if (m.poll < 1 or m.poll > 60) return false;
    if (m.db.len == 0 or m.db.len > 1024 or m.db[0] == '-') return false;
    for (m.db) |ch| if (ch < 0x20) return false;
    return true;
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
    /// The page where its key is made; "": none init names.
    key_page: []const u8 = "",
};

/// init's choices, in its order. omnigate's are its route names.
pub const starters = [_]Starter{
    // claude-haiku-5-5: the owner's choice, as in the desk app's setup (desk-app/src/setup.zig)
    .{ .label = "Anthropic", .provider = "anthropic", .model = "claude-haiku-5-5", .worker_model = "claude-haiku-4-5", .memory_model = "claude-haiku-4-5", .env_key = "ANTHROPIC_API_KEY", .key_page = "https://platform.claude.com/settings/keys" },
    .{ .label = "OpenAI", .provider = "openai", .model = "gpt-5", .worker_model = "gpt-5", .memory_model = "gpt-5", .env_key = "OPENAI_API_KEY", .key_page = "https://platform.openai.com/api-keys" },
    .{ .label = "OpenRouter", .provider = "openrouter", .model = "anthropic/claude-sonnet-4", .worker_model = "anthropic/claude-sonnet-4", .memory_model = "anthropic/claude-sonnet-4", .key_page = "https://openrouter.ai/settings/keys" },
    .{ .label = "Ollama, on this computer", .provider = "local", .model = "llama3.1:8b", .worker_model = "llama3.1:8b", .memory_model = "llama3.1:8b", .keyed = false },
    .{ .label = "omnigate", .provider = "omnigate", .model = "claude-sonnet", .worker_model = "claude-haiku", .memory_model = "claude-haiku" },
    // Venice's own "private" models, which keep no prompt by Venice's
    // word; its other models are third parties' (docs/models.md)
    .{ .label = "Venice", .provider = "venice", .model = "deepseek-v4-1-flash-1017", .worker_model = "mistral-small-3-2-24b-instruct", .memory_model = "mistral-small-3-2-24b-instruct", .env_key = "VENICE_API_KEY", .key_page = "https://venice.ai/settings/api" },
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
    return s.provider;
}

/// A definition that names a model, for `routeView`.
pub const DefModel = struct { name: []const u8, model: []const u8 };

/// What the audit's section "Where model calls go" describes.
pub fn routeView(arena: std.mem.Allocator, cfg: *const Config, defs: []const DefModel) !route.View {
    const provs = try model.Providers.resolve(arena, providerSettings(cfg.*), model.no_keys);
    const main = provs.pick(cfg.model.model);
    var def_list: std.ArrayList(route.NamedModel) = .empty;
    for (defs) |d| if (d.model.len > 0) try def_list.append(arena, .{ .what = try std.fmt.allocPrint(arena, "definition {s}", .{d.name}), .value = d.model, .provider = try arena.dupe(u8, provs.pick(d.model).provider.name) });
    return .{
        .main = try std.fmt.allocPrint(arena, "{s}:{s}", .{ main.provider.name, main.model }),
        .private_model = cfg.model.private_model,
        .also = also: {
            var buf: [64]u8 = undefined;
            const words = cfg.model.private_for.text(&buf);
            break :also if (cfg.model.private_for.any()) try arena.dupe(u8, words["private, ".len..]) else "";
        },
        .hidden = (try hideValues(arena, cfg.model.hide)).len,
        .hide_people = cfg.model.hide_people,
        .defs = def_list.items,
    };
}

/// What config.ini's errors beyond a bad line mean.
pub fn reason(e: anyerror) ?[]const u8 {
    return switch (e) {
        error.BadProvider => "a [provider NAME] section takes api = anthropic, openai or gemini (speech only), url = http(s)://..., auth = x-api-key, x-goog-api-key, bearer or none, key = a stored secret's name, cache = on or off, files = images, pdf (or images, pdf, none), small = on or off, and header = Name: value; NAME uses a-z, 0-9, - and _",
        error.BadHeader => "header = Name: value, at most 8 a provider; not Authorization, x-api-key or x-goog-api-key (the key is the stored secret key = names), nor Host, Connection, Content-Length, Content-Type, Transfer-Encoding or anthropic-version",
        error.ProviderNeedsApiAndUrl => "a provider that is not a preset needs api = (anthropic, openai or gemini) and url =",
        error.UnknownProvider => "no provider has that name: use a preset (omnigate, anthropic, openrouter, opencode, openai, venice) or a [provider NAME] section with api and url",
        error.BadVoice => "[voice] provider = openai or a [provider NAME] section with api = openai (Groq, a whisper.cpp server), model = its transcription model (whisper-large-v3-turbo at Groq, gpt-4o-mini-transcribe at OpenAI), language = a two-letter code (pl) or nothing; here = on or off; player = a program and its words (\"double quotes\" group), not starting with -",
        error.BadVoiceAgent => "[voice_agent] listen = an IP address of this machine and a port, like 127.0.0.1:8765 or 192.168.1.20:8765 (not a name, not 0.0.0.0 or ::), or off; seconds = 5 to 60; ask_seconds = 5 to 120, or 0; token = a stored secret's name (a-z, 0-9, - and _)",
        error.BadProxy => "[proxy] listen = 127.0.0.1 or [::1] and a port, like 127.0.0.1:8766, or off (the proxy answers on this machine only; from another one, use an SSH tunnel)",
        error.BadWorker => "[worker NAME]: NAME is a-z, 0-9, - and _ (at most 32, at most 16 workers); its keys are kind (acp, the only one), command (the program and its arguments, required), login (the command that signs it in), auth (the id of its own sign-in method to use), mode (the mode of its own to put sessions in), sandbox (on or off) and max_cost",
        error.BadClient => "[client NAME]: NAME is a-z, 0-9, - and _ (at most 32, at most 16 clients); its keys are servers (names from mcp.ini, separated by commas), token (a stored secret's name) and money (on or off)",
        error.SpeechOnlyModel => "api = gemini is for speech only for now ([desk] speak); a model needs a provider with api = anthropic or openai",
        error.BadPrivateModel => "[model] private_model = PROVIDER:MODEL, where PROVIDER is a preset or a [provider NAME] section with api = anthropic or openai (the provider's name is required here, so that a mistyped one is never read as a model of the default provider)",
        error.PrivateForWithoutModel => "[model] private_for sends runs to private_model: set private_model = PROVIDER:MODEL too",
        error.BadDocuments => "[documents] dir = a folder in the workspace, by plain names (a-z, A-Z, 0-9, . - _) with / between them; max_mb = 1 to 20; turn_mb = 1 to 24; pdftotext, pdftoppm and ocr are paths (not starting with -; ocr may be off); ocr_lang = tesseract's language names with + between them (eng, pol+eng), or for Windows's own recognition a language tag (pl, en-US)",
        error.BadResearch => "[research] model = PROVIDER:MODEL (empty: the conversation's model); minutes = 1 to 240; pages = 1 to 1000; requests = 10 to 5000; per_round = 1 to 100; per_domain = 1 to 50; parallel = 1 to 16; engine_pages = 1 to 10; engines = SERVER/TOOL, SERVER/TOOL (MCP servers' search tools; empty: none); page_bytes = 2000 to 1000000; dry = 1 to 20; progress_s = 10 to 3600; searches = 10 to 2000",
        error.BadMedia => "[media] dir = a folder in the workspace, by plain names (a-z, A-Z, 0-9, . - _) with / between them; max_mb = 1 to 4096; max_height = 144 to 4320; seconds = 10 to 7200; max_items = 1 to 100; cookies_from_browser = brave, chrome, chromium, edge, firefox, opera, safari, vivaldi or whale; ytdlp, gallerydl, ffmpeg and cookies are paths (not starting with -)",
        error.BadWhatsApp => "[whatsapp] phone_number_id = the number's id in Meta's app (digits), or not set (off); owner = your own numbers, like +15550100001, comma-separated (at least one when it is on, at most 16); members = numbers household members write from (none of yours); listen = an IP address of this machine and a port, like 127.0.0.1:8771; path = like /whatsapp; version = like v27.0; api = http(s)://...; token, app_secret and verify_token = stored secrets' names (a-z, 0-9, - and _)",
        error.BadIMessage => "[imessage] on = yes or no; owner = your own handles, comma-separated: phone numbers in E.164 like +15550100001, or Apple ID addresses (at least one when it is on, at most 16); members = handles household members write from (none of yours); poll = 1 to 60 seconds, like 2s; db = the path of Messages' database",
        error.BadPhone => "[phone] account = the Twilio account's id (AC and 32 hex digits), or not set (off); from = your Twilio number and owner = your own number, each like +15550100001 with no spaces (both, and not the same, when it is on); url = the public address Twilio dials, like wss://calls.example.com/phone; listen = an IP address of this machine and a port, like 127.0.0.1:8772; language = like en-US or pl-PL; ring_seconds = 10 to 60; max_seconds = 30 to 600; api = http(s)://...; dial_in = on or off (on needs the account's lines); dial_seconds = 30 to 900; try_calls = on or off (on needs the account's lines); try_prefixes = like +1, +48 (one to eight); try_per_day = 1 to 200; try_seconds = 30 to 600; try_alert = one line of up to 200 letters, no < or >; token, dial_key, pin and try_code = stored secrets' names (a-z, 0-9, - and _)",
        error.IMessageNotMac => "[imessage] on works only on macOS: harness reads this Mac's Messages app. Set on = no here",
        error.BadDesk => "[desk] avatar = a folder name in avatars/ (a-z, 0-9, -) or none; speak = off, browser, openai, gemini, or a [provider NAME] with api = openai or gemini; speak_model and speak_voice are that provider's (unset: its default); hold_to_talk = modifiers (control, option, shift, command) and one key (space, or f1 to f19) with + between them, like control+option+space",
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
const namedSection = ini.named;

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
    for (try ini.headers(arena, text, .{})) |h| {
        const name = clientSection(h.section) orelse continue;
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
        if (!std.mem.eql(u8, l.value, "acp")) return error.BadWorker;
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
    } else if (std.mem.eql(u8, l.key, "files")) {
        p.section.files = model.parseFiles(v) orelse return error.BadProvider;
    } else if (std.mem.eql(u8, l.key, "small")) {
        p.section.small = parseBool(v) orelse return error.BadProvider;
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
    for (try ini.headers(arena, text, .{})) |h| {
        const name = providerSection(h.section) orelse continue;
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
            } else if (comptime std.mem.eql(u8, fname, "remind") or std.mem.eql(u8, fname, "bedtime")) {
                @field(sec.*, fname) = if (std.ascii.eqlIgnoreCase(l.value, "off")) null else parseClock(l.value) catch return error.BadConfig;
            } else if (comptime std.mem.eql(u8, fname, "quiet")) {
                @field(sec.*, fname) = if (std.ascii.eqlIgnoreCase(l.value, "off")) null else parseQuiet(l.value) catch return error.BadConfig;
            } else if (comptime std.mem.eql(u8, fname, "escalate")) {
                // `parse` reads it (it needs the arena)
                return error.BadConfig;
            } else if (comptime T == Config.IMessage and std.mem.eql(u8, fname, "poll")) {
                // seconds: "2" or "2s"
                const v = std.mem.trim(u8, l.value, " \t");
                const digits = if (std.mem.endsWith(u8, v, "s")) v[0 .. v.len - 1] else v;
                @field(sec.*, fname) = std.fmt.parseInt(u32, digits, 10) catch return error.BadConfig;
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
            } else if (comptime T == Config.Memory and std.mem.eql(u8, fname, "embeddings")) {
                if (!@import("recall.zig").validSetting(l.value)) return error.BadConfig;
                @field(sec.*, fname) = if (std.ascii.eqlIgnoreCase(l.value, "off")) "" else l.value;
            } else if (comptime T == Config.Butler and std.mem.eql(u8, fname, "maps")) {
                // SERVER/TOOL
                const slash = std.mem.indexOfScalar(u8, l.value, '/') orelse return error.BadConfig;
                if (slash == 0 or slash + 1 == l.value.len or std.mem.indexOfAny(u8, l.value, " \t") != null) return error.BadConfig;
                @field(sec.*, fname) = l.value;
            } else if (comptime T == Config.Model and std.mem.eql(u8, fname, "private_for")) {
                @field(sec.*, fname) = parsePrivateFor(l.value) orelse return error.BadConfig;
            } else if (comptime T == Config.Model and std.mem.eql(u8, fname, "hide")) {
                if (!hideOk(l.value)) return error.BadConfig;
                @field(sec.*, fname) = l.value;
            } else switch (ftype) {
                []const u8 => {
                    // only omnigate's address (not set yet) and the model of
                    // private conversations (switched off again) may be left empty
                    const may_be_empty = comptime ((T == Config.Model and (std.mem.eql(u8, fname, "url") or std.mem.eql(u8, fname, "private_model"))) or
                        (T == Config.Research and (std.mem.eql(u8, fname, "model") or std.mem.eql(u8, fname, "engines"))));
                    if (l.value.len == 0 and !may_be_empty) return error.BadConfig;
                    @field(sec.*, fname) = l.value;
                },
                u32 => @field(sec.*, fname) = std.fmt.parseInt(u32, l.value, 10) catch return error.BadConfig,
                bool => @field(sec.*, fname) = parseBool(l.value) orelse return error.BadConfig,
                Config.Desk.Theme, Config.Desk.Size, Config.Memory.ByMatter => @field(sec.*, fname) = std.meta.stringToEnum(ftype, l.value) orelse return error.BadConfig,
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

/// An old briefs.ini (read to be moved into triggers.ini), by the one
/// parser of triggers.zig: at, to, topic lines.
pub fn parseBriefs(arena: std.mem.Allocator, text: []const u8) Error![]Brief {
    var d: triggers.Diag = .{};
    const list = triggers.parse(arena, text, .briefs, &d) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadTrigger => error.BadConfig,
    };
    return triggers.briefsOf(arena, list);
}

/// "Name | https://feed | search: words" → a topic. The word "feed" may
/// stand before the address, as the usage lines write it.
pub fn parseTopic(arena: std.mem.Allocator, v: []const u8) Error!Topic {
    var feeds: std.ArrayList([]const u8) = .empty;
    var searches: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, v, '|');
    const name = std.mem.trim(u8, it.next() orelse "", " \t");
    if (name.len == 0) return error.BadConfig;
    while (it.next()) |part| {
        const p = topicPart(part);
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

/// A topic's part without the word "feed" in front.
fn topicPart(part: []const u8) []const u8 {
    const p = std.mem.trim(u8, part, " \t");
    if (p.len < 5 or !std.ascii.eqlIgnoreCase(p[0..4], "feed") or std.mem.indexOfScalar(u8, " \t:", p[4]) == null) return p;
    return std.mem.trim(u8, p[5..], " \t");
}

/// The part of `v` that is neither a feed's address nor a search, as
/// typed; null: none (its name or its parts are missing).
pub fn topicOdd(v: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, v, '|');
    _ = it.next();
    while (it.next()) |part| {
        const p = topicPart(part);
        if (p.len == 0 or std.mem.startsWith(u8, p, "https://") or std.mem.startsWith(u8, p, "http://")) continue;
        if (std.mem.startsWith(u8, p, "search:") and std.mem.trim(u8, p["search:".len..], " \t").len > 0) continue;
        return std.mem.trim(u8, part, " \t");
    }
    return null;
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
    /// `late = 3h`: more than this many minutes past `at_minutes`, that
    /// day's run is skipped (marked run, logged); null: never skipped.
    late_minutes: ?u32 = null,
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
    /// `do_file = NAME.md`: `do` is read from tasks/NAME.md (taskfiles.zig).
    do_file: []const u8 = "",
    /// `tools = search, fetch`: what a `do` run may use, within its
    /// definition's tools; null: all of them.
    tools: ?[]const []const u8 = null,

    /// A copy whose every slice is in `a` (a background run's own).
    pub fn clone(tk: Task, a: std.mem.Allocator) !Task {
        var o = tk;
        inline for (.{ "name", "do", "to", "agent", "say", "start", "start_input", "do_file" }) |f| @field(o, f) = try a.dupe(u8, @field(tk, f));
        if (tk.tools) |tl| {
            const list = try a.alloc([]const u8, tl.len);
            for (tl, list) |x, *l| l.* = try a.dupe(u8, x);
            o.tools = list;
        }
        return o;
    }
};

pub const day_names = [_][]const u8{ "mon", "tue", "wed", "thu", "fri", "sat", "sun" };

/// An old tasks.ini (read to be moved into triggers.ini), by the one
/// parser of triggers.zig: at, every, days, do, to, agent.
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
    \\; harness settings. A comment starts at ; or # at the start of a line or after a space.
    \\; A section or key harness doesn't read is skipped and named at start and at /reload.
    \\[model]
    \\provider = omnigate                 ; the default provider: omnigate, anthropic, openrouter, opencode, openai, venice or a [provider NAME] section
    \\                                    ; omnigate with no url, and ANTHROPIC_API_KEY or OPENAI_API_KEY set: that provider and its models
    \\url =                               ; omnigate's address (required for omnigate), like https://omnigate.example.com
    \\model = claude-sonnet               ; the agent's model (PROVIDER:MODEL picks another provider)
    \\memory_model = claude-haiku         ; for the summary of a long conversation
    \\worker_model = claude-haiku         ; for helpers (delegate)
    \\; private_model = local:llama3.1:8b  ; the model of private conversations (/private on): PROVIDER:MODEL; unset: the same models as elsewhere
    \\key = omnigate                      ; secret holding the omnigate key
    \\max_tokens = 32000                  ; most a reply may be (a long file written in one call needs room)
    \\; Other gateways: a [provider NAME] section each (README: Models and providers),
    \\; their keys stored with harness secret add NAME.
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
    \\matters = on                        ; one conversation for every subject, kept apart by the agent (/matters); off: one line of turns
    \\objections = off                    ; on: the agent talks back: it says so, once, before doing what it thinks is a mistake (/objections)
    \\promises = on                       ; what the agent says it will do later is kept until it is done, moved or dropped (/promises); you are told when one passes its time
    \\earned = on                         ; harness counts your answers to the agent's questions; a call you allowed often and never refused is said so in its next question (/record). It adds no rule itself
    \\voice = on                          ; the agent is told how to write to you: the result first, plain sentences, as long as the question needs, no agreeing to please
    \\tidy = on                           ; harness takes filler off a reply before posting: a stock opener ("Great question!"), a stock sign-off ("Let me know if you need anything else."), heading marks. It only deletes, and never a question about what to do
    \\reply_counts = on                   ; harness counts the shape of the agent's replies (length, openings, endings, formatting), numbers only (/record)
    \\confidence = on                     ; the agent is told to mark what it did not check (checked now, on record, or its belief)
    \\order_days = 0                      ; N: every N days the agent puts things in order in main and reports (/order does it now); 0: only when you ask
    \\initiative = on                     ; the agent may take the next step unasked when it follows from what was done or is on record (the gate decides as ever); off: only what it is asked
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
    \\max_bytes = 8000                   ; memory items in every prompt, at most: those the message is about first, then the most recently touched (lessons come on top)
    \\; embeddings = URL MODEL            ; an OpenAI-compatible /v1/embeddings service whose vectors help rank the items (off unless set)
    \\; by_matter = prefer                ; with a matter in front, items saved on other matters stay out of the prompt (recall finds them); apart: recall does not either
    \\; review_days = 14                  ; every 14 days the agent goes over its memory against the log and proposes changes; you accept each (/memory proposals)
    \\; read_first = on                   ; tell the model to read its memory and recall before answering about you (for smaller models; the large ones do)
    \\; history = on                      ; a fact that changed keeps what it said before, with the day, in its item (off: the old text is gone; /forget drops both)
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
    \\; sandbox = on                       ; yt-dlp and gallery-dl run in a sandbox: the media folder, outside hosts only; off: as you
    \\
    \\[documents]                         ; PDFs and images read, files received, forms filled (README: Documents)
    \\dir = documents                     ; a folder in the workspace
    \\max_mb = 10                         ; per PDF shown to the model, 1 to 20
    \\turn_mb = 20                        ; files shown in one turn, 1 to 24
    \\; pdftotext = /opt/homebrew/bin/pdftotext ; a PDF's text for a model that takes no PDFs; default: harness's own reader
    \\; ocr = off                         ; the program that reads text in pictures: default headsight (macOS), tesseract where found, else Windows's own; a path; off
    \\; ocr_lang = pol+eng                ; tesseract's language (default: its own, eng); for Windows's own a tag such as pl (default: your languages)
    \\; pdftoppm = /opt/homebrew/bin/pdftoppm ; renders a scanned page whose picture is not a JPEG; default: such pages are not read
    \\
    \\[research]                          ; deep research (/deep)
    \\; model = openrouter:google/gemini-3-pro ; PROVIDER:MODEL for a run; default: the conversation's model
    \\minutes = 30                       ; longest a run, 1 to 240
    \\pages = 150                        ; pages read in a run, 1 to 1000
    \\requests = 400                     ; model requests in a run, 10 to 5000
    \\per_round = 24                     ; pages read in a round, 1 to 100
    \\per_domain = 4                     ; pages of one domain read in a run, 1 to 50
    \\parallel = 6                       ; pages read at the same time, 1 to 16
    \\engine_pages = 3                   ; Brave result pages per wording (20 results each), 1 to 10
    \\; engines = exa/web_search_exa, brave/brave_web_search ; MCP servers' search tools used besides [search], SERVER/TOOL
    \\page_bytes = 60000                 ; text kept of one page, 2000 to 1000000
    \\dry = 2                            ; fewer new claims than this in a round is a dry round; two in a row for every sub-question end it, 1 to 20
    \\progress_s = 120                   ; seconds between progress notes, 10 to 3600
    \\searches = 300                     ; search calls in a run (a Brave result page or an MCP search each), 10 to 2000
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
    \\[goals]                             ; goals (goals.ini)
    \\runs_per_day = 24                   ; runs a day, all goals; past it they wait for the next day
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
    \\avatar = butler                     ; a folder in avatars/, or none
    \\speak = off                         ; replies read aloud: off, browser, openai, gemini, or a [provider NAME] with api = openai or gemini
    \\; speak_model = tts-1               ; the provider's speech model; default tts-1 (openai), gemini-3.8-flash-lite-tts (gemini)
    \\; speak_voice = alloy               ; its voice; default alloy (openai), Schedar (gemini)
    \\; theme = system                    ; the window's colours: system, bright or dark
    \\; avatar_size = large               ; large above the chat, or small in the lower right corner
    \\; float = off                       ; the Windows desk app: a small window on top of the others, the avatar and what needs you
    \\; hold_to_talk = control+option+space ; the Mac desk app: held to talk in a live session; modifiers and space or f1 to f19
    \\
    \\[computer]                          ; the computer harness runs on (docs/computer.md)
    \\awake = on                          ; harness run keeps it from going to sleep by itself while the agent works
    \\wake = off                          ; on: it is woken a minute before a trigger's set time (at = ...); Windows only
    \\
    \\[butler]
    \\; quiet = 22:00-07:00                ; quiet hours, your time: posts of schedules, triggers and workflows come without a sound
    \\; homemcp = /usr/local/bin/homemcp   ; /setup home runs it; default: next to harness, else on PATH
    \\; carcloud = /usr/local/bin/carcloud ; /setup car runs it; the same
    \\; escalate = 5m anna, 15m piotr      ; an urgent alert you don't answer goes to these members in turn
    \\; calmcp = /usr/local/bin/calmcp     ; /setup calendar runs it; the same
    \\; travel = 30m                      ; how long before an event with a place the diary says it's time to leave
    \\; maps = maps/travel_time           ; a maps MCP server's tool that gives the travel time instead
    \\; warm_below = 5                    ; °C at the car: below it, the warm-car routine asks to warm it before a morning leave-by
    \\; bedtime = 23:30                   ; after it, your first message of the night gets one gentle line (/bedtime)
    \\; away_after = 12h                  ; everyone out this long and away mode comes on (README: Away and travel)
    \\; away_temp = 17                    ; the heating while you're away (asked once), °C
    \\; home_temp = 21                    ; the heating to come home to, °C
    \\; airport = 2h                      ; how long before a flight to be at the airport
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
    \\[whatsapp]                          ; WhatsApp through Meta's Business Cloud API (README: WhatsApp)
    \\; phone_number_id = 123456789012345  ; the number's id in Meta's app; not set: off
    \\; owner = +15550100001                ; your own numbers: no other is answered
    \\; members = +15550100002              ; numbers household members write from (they /join as in Telegram)
    \\; listen = 127.0.0.1:8771            ; the webhook, behind your own tunnel or reverse proxy (default: this machine only, port 8771)
    \\; path = /whatsapp
    \\; version = v27.0                     ; the Graph API's
    \\
    \\[phone]                             ; your phone rung for an urgent alert nobody answers, through Twilio (docs/phone.md)
    \\; account = AC...                     ; the Twilio account's id (AC and 32 hex digits); not set: off. Its auth token: harness secret add twilio
    \\; from = +15550100002                 ; your Twilio number
    \\; owner = +15550100001                ; your own number: no other is ever called (unless try_calls is on)
    \\; url = wss://calls.example.com/phone ; the public address Twilio dials: your tunnel or reverse proxy, in front of listen
    \\; listen = 127.0.0.1:8772            ; where a call's WebSocket listens (default: this machine only, port 8772)
    \\; language = en-US                    ; spoken and heard (pl-PL)
    \\; ring_seconds = 30                   ; how long it rings
    \\; max_seconds = 120                   ; a call's longest
    \\; dial_in = on                        ; calls to your Twilio number are answered: a message is taken; with the PIN (harness secret add phone-pin) the agent answers
    \\; dial_seconds = 300                  ; the longest a call to harness may last
    \\; try_calls = on                      ; for a made-up home only: a page at url's address with /try rings the number typed there, for whoever has the code (harness secret add phone-try)
    \\; try_prefixes = +1                   ; the numbers that may be rung begin with one of these
    \\; try_per_day = 20                    ; try calls a day at most
    \\; try_seconds = 180                   ; a try call's longest
    \\; try_alert = Water under the kitchen sink. ; the practice alert a try call opens with
    \\
    \\[imessage]                          ; iMessage through this Mac's Messages app, macOS only (docs/imessage.md)
    \\; on = yes                           ; needs an Apple ID of harness's own signed in to Messages, Full Disk Access and Automation
    \\; owner = +15550100001, owner@example.com ; your own handles: no other is answered
    \\; members = +15550100002              ; handles household members write from (they /join as in Telegram)
    \\; poll = 2s                          ; how often Messages' database is read (1 to 60 s)
    \\; db = ~/Library/Messages/chat.db    ; for tests and unusual setups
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
    \\# text, or any text you did not type, every page read asks (its address
    \\# could carry what was read); money tools are asked every time,
    \\# whatever the rules; household asks for a medicine's reminders
    \\# every time, whatever the rules (meds_add, meds_remove: they write a
    \\# workflow and its schedules); the others are allowed.
    \\# send (a post) to a conversation others read is asked every time
    \\# unless an allow rule names it (allow send family).
    \\# agent_save (a new agent definition, or a change to the agent's own),
    \\# trigger add (a trigger the agent proposes) and workflow save (a
    \\# workflow it proposes) are asked every time, whatever the rules; a deny
    \\# rule stops them; trigger rm, workflow start and workflow stop ask.
    \\# app_save (an app the agent built) and env_save (an environment it
    \\# proposes) are asked every time, whatever the rules; a deny rule stops
    \\# them. Not used yet (its tool comes later): mail asks.
    \\# tool_save (a tool the agent wrote, after its check passed in a
    \\# sandbox) is asked every time, whatever the rules; a call of such a
    \\# tool (own NAME) runs unasked in its sandbox, and is asked every time
    \\# where no sandbox can run; deny own NAME stops one.
    \\# A line [agent:NAME], [owner], [schedule:NAME], [trigger:NAME],
    \\# [app:NAME] (an approved app's reads and acts) or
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

pub const triggers_example =
    \\; Triggers: what runs at a time or when something happens. An event
    \\; source with a filter: a match starts a run (do), says a line
    \\; without the model (say), or starts a workflow (start).
    \\; A section's keys give its kind: feed = URL, search = WORDS,
    \\; page = URL (json = PATH for a value), file = FOLDER/PATTERN,
    \\; mcp = SERVER resource URI or SERVER/TOOL {"json": "input"} (key = FIELD);
    \\; every or at alone is a schedule (at with days, or with
    \\; on = 2026-11-28 for that one day, once), topic lines a brief
    \\; (topic = Name | feed URL | search: words, at = 07:00).
    \\; Then: every (feed 1h, search 6h, page 1h, file 1m, mcp 15m) or at
    \\; (+ days); match = FIELD OP VALUE (each must hold), skip = FIELD OP
    \\; VALUE; check = a yes/no question for the model; one of do, say
    \\; ({field} filled in) and start = workflow NAME (a schedule: do_file =
    \\; NAME.md, the instructions in tasks/NAME.md); agent, tools, to,
    \\; max_runs (6 an hour), max_events (20 a run), checks_per_day (50).
    \\; A first poll only marks what is there. README: Triggers.
    \\;
    \\; [btc]
    \\; page = https://api.coinbase.com/v2/prices/BTC-USD/spot
    \\; json = data.amount
    \\; every = 5m
    \\; match = move > 3
    \\; say = BTC {value} ({change}% since the last message)
    \\;
    \\; [weekly-review]
    \\; at = 18:00
    \\; days = fri
    \\; do = Summarise what you did for me this week.
    \\;
    \\; [morning]
    \\; at = 07:00
    \\; topic = Zig | https://ziglang.org/news/index.xml | search: zig release
    \\
;

const t = std.testing;

test "venice_is_an_init_choice_with_its_key_page_and_variable_and_private_models" {
    const s = starterFor("venice").?;
    try t.expectEqualStrings("Venice", s.label);
    try t.expectEqualStrings("VENICE_API_KEY", s.env_key);
    try t.expectEqualStrings("https://venice.ai/settings/api", s.key_page);
    // Venice's own models (no prompt kept), with tools; none of the
    // third-party ones Venice passes on
    try t.expectEqualStrings("deepseek-v4-1-flash-1017", s.model);
    // the smaller one for helpers and memory, as the desk app's Set up
    // writes (desk-app/src/setup.zig) and docs/models.md says
    try t.expectEqualStrings("mistral-small-3-2-24b-instruct", s.worker_model);
    try t.expectEqualStrings("mistral-small-3-2-24b-instruct", s.memory_model);
    // after the earlier choices, so their numbers in init's question stay
    try t.expectEqualStrings("venice", starters[starters.len - 1].provider);
    // a preset: it needs no section
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const c = try parse(arena.allocator(), "[model]\nprovider = venice\nmodel = deepseek-v4-1-flash-1017\n");
    try t.expectEqualStrings("venice", c.model.provider);
}

test "a_route_of_before_is_read_as_private_model_private_for_and_hide" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const old = "[provider local]\napi = openai\nurl = http://127.0.0.1:11434/v1\nauth = none\n[route]\nplace = omnigate:claude-sonnet hosted\nplace = local:llama3.1:8b own context=8000\nunattended = own\nmember = own\nowner = hosted\nhide = Jan Kowalski, Ola\nhide = ab\n";
    const c = try parse(a, old);
    try t.expectEqualStrings("local:llama3.1:8b", c.model.private_model);
    try t.expect(c.model.private_for.unattended and c.model.private_for.members);
    try t.expect(!c.model.private_for.owner and !c.model.private_for.rooms and !c.model.private_for.outside);
    try t.expectEqualStrings("Jan Kowalski, Ola", c.model.hide);
    // a private_model set already is kept
    const both = try parse(a, try std.fmt.allocPrint(a, "[model]\nprivate_model = local:other\n{s}", .{old}));
    try t.expectEqualStrings("local:other", both.model.private_model);
    try t.expect(both.model.private_for.unattended);
    // only hosted places: nothing goes to a private model, the values are hidden still
    const hosted = try parse(a, "[route]\nplace = omnigate:claude-sonnet hosted\nunattended = hosted\nhide = Jan Kowalski\n");
    try t.expectEqualStrings("", hosted.model.private_model);
    try t.expect(!hosted.model.private_for.any());
    try t.expectEqualStrings("Jan Kowalski", hosted.model.hide);
    // an own place first: every rule left on `listed` (the default) went
    // to it first, so those runs are private_for too; `hosted` is not
    const own_first = try parse(a, "[provider local]\napi = openai\nurl = http://127.0.0.1:11434/v1\nauth = none\n[route]\nplace = local:llama3.1:8b own\nplace = omnigate:claude-sonnet hosted\nroom = hosted\n");
    try t.expectEqualStrings("local:llama3.1:8b", own_first.model.private_model);
    const pf = own_first.model.private_for;
    try t.expect(pf.owner and pf.unattended and pf.members and pf.outside and !pf.rooms);
    // every kind a rule could name has a private_for word
    inline for (route_kinds) |n| try t.expect(@hasField(PrivateFor, n[1]));
    // as config.ini writes it now
    const now = try parse(a, "[provider local]\napi = openai\nurl = http://127.0.0.1:11434/v1\nauth = none\n[model]\nprivate_model = local:x\nprivate_for = private, unattended, outside\nhide = Jan Kowalski\nhide_people = on\n");
    try t.expect(now.model.private_for.unattended and now.model.private_for.outside and !now.model.private_for.members);
    try t.expect(now.model.hide_people);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("private, unattended, outside", now.model.private_for.text(&buf));
    try t.expectEqual(null, parsePrivateFor("private, everyone"));
    try t.expectError(error.PrivateForWithoutModel, parse(a, "[model]\nprivate_for = unattended\n"));
    try t.expectError(error.BadConfig, parse(a, "[model]\nhide = Jan, ab\n"));
}

test "config_defaults_when_empty" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const c = try parse(arena.allocator(), "");
    // no omnigate address until the owner sets one: a default could hand the key to whatever listens there
    try t.expectEqualStrings("", c.model.url);
    try t.expectEqualStrings("", (try parse(arena.allocator(), "[model]\nurl =\n")).model.url);
    // (the two 127.0.0.1 are where WhatsApp's webhook and a phone call's socket listen by default)
    try t.expectEqual(2, std.mem.count(u8, defaults_ini, "127.0.0.1"));
    try t.expect(std.mem.indexOf(u8, defaults_ini, "; listen = 127.0.0.1:8772 ") != null);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "; listen = 127.0.0.1:8771 ") != null);
    try t.expectError(error.BadConfig, parse(arena.allocator(), "[model]\nmodel =\n"));
    try t.expectError(error.BadConfig, parse(arena.allocator(), "[search]\nurl =\n"));
    try t.expectEqual(100, c.limits.steps_per_turn);
    try t.expectEqual(600, c.limits.turn_seconds);
    try t.expectEqual(16384, c.limits.tool_output_bytes);
    try t.expectEqual(600000, c.limits.conversation_bytes);
    try t.expectEqual(200000, c.limits.context_tokens);
    try t.expectEqual(2, c.limits.concurrent_runs);
    try t.expectEqual(600, c.limits.approval_seconds);
    try t.expectEqual(8000, c.memory.max_bytes);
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
    try t.expectEqualStrings("claude-haiku-5-5", d.model.model);
    try t.expectEqualStrings("claude-haiku-4-5", d.model.worker_model);
    try t.expectEqualStrings("claude-haiku-4-5", d.model.memory_model);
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
    try t.expectEqualStrings("claude-haiku-4-5", m.model.memory_model);
    // every choice init offers is a provider harness has (a preset, or init's local section)
    for (starters) |s| try t.expect(model.chatPreset(s.provider) or std.mem.eql(u8, s.provider, "local"));
}

test "matters_are_on_unless_switched_off" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expect((try parse(a, "")).chat.matters);
    try t.expect((try parse(a, defaults_ini)).chat.matters);
    try t.expect(!(try parse(a, "[chat]\nmatters = off\n")).chat.matters);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "\nmatters = on ") != null);
    // talking back is for those who ask for it; acting unasked is on
    try t.expect(!(try parse(a, "")).chat.objections);
    try t.expect(!(try parse(a, defaults_ini)).chat.objections);
    try t.expect((try parse(a, "[chat]\nobjections = on\n")).chat.objections);
    try t.expect((try parse(a, "")).chat.initiative);
    try t.expect((try parse(a, defaults_ini)).chat.initiative);
    try t.expect(!(try parse(a, "[chat]\ninitiative = off\n")).chat.initiative);
    try t.expect((try parse(a, "")).chat.promises);
    try t.expect((try parse(a, defaults_ini)).chat.promises);
    try t.expect(!(try parse(a, "[chat]\npromises = off\n")).chat.promises);
    // the count of answers and the marking of what is not checked: on unless switched off
    try t.expect((try parse(a, "")).chat.earned and (try parse(a, defaults_ini)).chat.earned);
    try t.expect(!(try parse(a, "[chat]\nearned = off\n")).chat.earned);
    try t.expect((try parse(a, "")).chat.confidence and (try parse(a, defaults_ini)).chat.confidence);
    try t.expect(!(try parse(a, "[chat]\nconfidence = off\n")).chat.confidence);
    // how it writes, and the count of how it did: on unless switched off
    try t.expect((try parse(a, "")).chat.voice and (try parse(a, defaults_ini)).chat.voice);
    try t.expect(!(try parse(a, "[chat]\nvoice = off\n")).chat.voice);
    try t.expect((try parse(a, "")).chat.reply_counts and (try parse(a, defaults_ini)).chat.reply_counts);
    try t.expect(!(try parse(a, "[chat]\nreply_counts = off\n")).chat.reply_counts);
    try t.expect((try parse(a, "")).chat.tidy and (try parse(a, defaults_ini)).chat.tidy);
    try t.expect(!(try parse(a, "[chat]\ntidy = off\n")).chat.tidy);
    // the regular review is for those who set it
    try t.expectEqual(0, (try parse(a, "")).chat.order_days);
    try t.expectEqual(0, (try parse(a, defaults_ini)).chat.order_days);
    try t.expectEqual(7, (try parse(a, "[chat]\norder_days = 7\n")).chat.order_days);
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
    // not a section of its own, nor a key: skipped and named
    for ([_][]const u8{ "[utc_auto]\nx = 1\n", "[chat]\nutc_auto = on\n" }) |text| {
        const c = try parse(a, text);
        try t.expect(!c.utc_auto);
        try t.expectEqual(1, c.unknown.len);
    }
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
        \\max_bytes = 4000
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
    try t.expectEqual(4000, c.memory.max_bytes);
}

test "recall_memory_embeddings_setting_is_an_address_and_a_model_or_off" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("", (try parse(a, "")).memory.embeddings);
    try t.expectEqualStrings("http://127.0.0.1:11434/v1 nomic-embed-text", (try parse(a, "[memory]\nembeddings = http://127.0.0.1:11434/v1 nomic-embed-text\n")).memory.embeddings);
    try t.expectEqualStrings("", (try parse(a, "[memory]\nembeddings = off\n")).memory.embeddings);
    for ([_][]const u8{ "nomic-embed-text", "http://127.0.0.1:11434/v1", "127.0.0.1:11434 m", "http://127.0.0.1:11434/v1 a b" }) |bad|
        try t.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[memory]\nembeddings = {s}\n", .{bad})));
}

test "settings_of_before_are_read_past_and_said" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("", unusedNote(a, &(try parse(a, defaults_ini))));
    // an old [route] section and removed [memory] keys never stop loading
    const c = try parse(a, "[memory]\nauto = off\ntop_size = 4\nsummaries = off\nsummary_model = anthropic:x\nkeeper = local:phi3.5\nkeeper_bytes = 300\nkeeper_asks = 3\nmax_bytes = 9000\n[route]\nplace = local:llama3.1:8b own context=8000\nunattended = own\nhide = Jan Kowalski\nhide_people = on\n");
    try t.expectEqual(9000, c.memory.max_bytes);
    try t.expectEqual(8, c.unused.len);
    try t.expectEqualStrings("[memory] auto", c.unused[0]);
    try t.expectEqualStrings("[route]", c.unused[7]);
    // its own place names no provider config.ini has: not carried; its
    // hidden value is
    try t.expectEqualStrings("", c.model.private_model);
    try t.expectEqualStrings("Jan Kowalski", c.model.hide);
    const note = unusedNote(a, &c);
    try t.expect(std.mem.startsWith(u8, note, "config.ini: [memory] auto, [memory] top_size, "));
    try t.expect(std.mem.indexOf(u8, note, "[memory] keeper_asks, [route] are no longer used and can be removed") != null);
    // the money section of before, whatever its keys
    const m = try parse(a, "[money]\nmax_per_call = 100\nbudget_per_day = 30\nscheduled = on\nwhatever = 1\n");
    try t.expectEqualStrings("config.ini: [money] is no longer used and can be removed (money tools are asked every time, with no caps or budgets).", unusedNote(a, &m));
    // a bad value of the section is still refused; a key it doesn't take
    // is skipped and named, not as one of before
    try t.expectError(error.BadConfig, parse(a, "[memory]\nmax_bytes = 10\n"));
    const w = try parse(a, "[memory]\nwhatever = 1\n");
    try t.expectEqual(0, w.unused.len);
    try t.expectEqualStrings("[memory] whatever", w.unknown[0].name);
}

test "config_names_unknown_sections_and_keys_and_rejects_bad_values" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // a section or key harness doesn't read: skipped, the rest read, each named with its line
    const c = try parse(a, "[limits]\nsteps_per_turn = 7\n[nope]\nx = 1\ny = 2\n[limit]\n[limits]\nsteps = 5\nturn_seconds = 30\ntop = 1\n");
    try t.expectEqual(7, c.limits.steps_per_turn);
    try t.expectEqual(30, c.limits.turn_seconds);
    try t.expectEqual(4, c.unknown.len);
    try t.expectEqualStrings("[nope]", c.unknown[0].name);
    try t.expectEqual(3, c.unknown[0].line);
    // a header with no keys under it counts too
    try t.expectEqualStrings("[limit]", c.unknown[1].name);
    try t.expectEqualStrings("[limits] steps", c.unknown[2].name);
    try t.expectEqual(8, c.unknown[2].line);
    try t.expectEqualStrings("[limits] top", c.unknown[3].name);
    try t.expectEqualStrings("config.ini: [nope] (line 3), [limit] (line 6), [limits] steps (line 8) and [limits] top (line 10) are not settings harness reads; they are skipped.", unknownNote(a, &c));
    try t.expectEqualStrings("config.ini: [nope] (line 1) is not a setting harness reads; it is skipped.", unknownNote(a, &(try parse(a, "[nope]\nx = 1"))));
    // a key before any section
    try t.expectEqualStrings("config.ini: top (line 1) is not a setting harness reads; it is skipped.", unknownNote(a, &(try parse(a, "top = 1\n[limits]\nsteps_per_turn = 3\n"))));
    // set again: the last line counts, and both are named
    const twice = try parse(a, "[limits]\nsteps_per_turn = 7\n\n[limits]\nsteps_per_turn = 9\n");
    try t.expectEqual(9, twice.limits.steps_per_turn);
    try t.expectEqualStrings("config.ini: [limits] steps_per_turn (lines 2 and 5) is set more than once; the last line counts.", unknownNote(a, &twice));
    const more = try parse(a, "[chat]\nutc_offset = +01:00\n[limits]\nsteps_per_turn = 7\nsteps_per_turn = 8\n[chat]\nutc_offset = auto\n[limits]\nsteps_per_turn = 9\nnope = 1\n");
    try t.expectEqual(9, more.limits.steps_per_turn);
    try t.expect(more.utc_auto);
    try t.expectEqualStrings("config.ini: [limits] nope (line 10) is not a setting harness reads; it is skipped. config.ini: [chat] utc_offset (lines 2 and 7) and [limits] steps_per_turn (lines 4, 5 and 9) are set more than once; the last line counts.", unknownNote(a, &more));
    try t.expectEqualStrings("", unknownNote(a, &(try parse(a, defaults_ini))));
    // a value that doesn't read still stops the file, and the line says what the setting takes
    try t.expectError(error.BadConfig, parse(a, "[limits]\nsteps_per_turn = many"));
    try t.expectError(error.BadConfig, parse(a, "[limits]\nsteps = 3\nsteps_per_turn = many"));
    try t.expectError(error.BadConfig, parse(a, "[memory]\nmax_bytes = maybe"));
    try t.expectError(error.BadConfig, parse(a, "[model]\njust words"));
    try t.expectError(error.BadConfig, parse(a, "[chat]\nutc_offset = 1"));
    try t.expectEqualStrings("[limits] steps_per_turn takes a whole number", lineWhy("[limits]\nsteps_per_turn = many", 2).?);
    try t.expectEqualStrings("[chat] utc_offset takes +HH:MM or -HH:MM (like +02:00), or auto", lineWhy("[chat]\nutc_offset = 1", 2).?);
    try t.expectEqualStrings("[desk] theme takes system, bright or dark", lineWhy("[desk]\ntheme = pink\n", 2).?);
    try t.expectEqualStrings("not a [section] or key = value line", lineWhy("[model]\njust words", 2).?);
    try t.expect(lineWhy("[limits]\nsteps = 3\n", 1) == null);
    // where conversations go is never guessed: a key [model] doesn't take,
    // a [model] key under another section or none, and a misspelt [model]
    // stop the file (a skipped one would send them to another provider)
    for ([_][]const u8{
        "[model]\nprivat_model = local:x\n",
        "[model]\nprovider = local\ncolour = red\n",
        "[Model]\nprovider = local\n",
        "[modle]\nprivate_model = local:x\n",
        "[llm]\nprovider = local\n",
        "private_model = local:x\n[limits]\nsteps_per_turn = 3\n",
        "[limits]\nprivate_model = local:x\n",
    }) |text| try t.expectError(error.BadConfig, parse(a, text));
    try t.expectEqualStrings("did you mean [model] private_model?", lineWhy("[model]\nprivat_model = local:x\n", 2).?);
    try t.expectEqualStrings("[model] takes provider, url, model, memory_model, worker_model, private_model, private_for, hide, hide_people, key and max_tokens", lineWhy("[model]\ncolour = red\n", 2).?);
    try t.expectEqualStrings("did you mean [model]?", lineWhy("[Model]\nprovider = local\n", 2).?);
    try t.expectEqualStrings("[model] private_model is read only under [model]", lineWhy("[limits]\nprivate_model = local:x\n", 2).?);
    try t.expectEqualStrings("[model] provider is read only under [model]", lineWhy("provider = local\n", 1).?);
    // a near miss of a setting is a typo of it: refused, and said
    for ([_][]const u8{
        "[butler]\nescalte = 5m anna\n",
        "[proxy]\nlisen = off\n",
        "[voice_agent]\nlisen = off\n",
        "[desk]\nehco = off\n",
        "[apps]\nonn = off\n",
        "[chat]\nTelegram = off\n",
        "[Butler]\nescalate = 5m anna\n",
        "[desks]\necho = off\n",
    }) |text| try t.expectError(error.BadConfig, parse(a, text));
    try t.expectEqualStrings("did you mean [butler] escalate?", lineWhy("[butler]\nescalte = 5m anna\n", 2).?);
    try t.expectEqualStrings("did you mean [desk]?", lineWhy("[desks]\necho = off\n", 2).?);
    // what is no near miss is still skipped
    _ = try parse(a, "[nope]\nx = 1\n");
    _ = try parse(a, "[media]\nheight = 3\n[proxy]\nport = 1\n[chat]\nutc_auto = 1\n");
    // a name that is no plain word (a pasted credential) is not said back
    const pasted = unknownNote(a, &(try parse(a, "[limits]\nAuthorization: Basic dXNlcjpwYXNzd29yZA==\n[Bearer dXNlcjpw==]\n")));
    try t.expect(std.mem.indexOf(u8, pasted, "dXNl") == null);
    try t.expectEqualStrings("config.ini: a line under [limits] (line 2) and a [section] line (line 3) are not settings harness reads; they are skipped.", pasted);
    // comments and quotes as before: quotes stay for the value's reader,
    // and a comment after a space ends a value (mcp.ini reads so too)
    const w = try parse(a, "[worker w]\r\ncommand = \"C:/Program Files/w.exe\" acp ; ours\r\n[model]\r\nurl = https://gw.example/#part # mine\r\n");
    try t.expectEqualStrings("\"C:/Program Files/w.exe\" acp", w.workers[0].command);
    try t.expectEqualStrings("https://gw.example/#part", w.model.url);
    try t.expectEqualStrings("shop --tag", (try lines(a, "[shop]\ncommand = shop --tag #x\n"))[0].value);
    try t.expectEqual(0, w.unknown.len);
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

test "agents_and_browser_sections" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const d = try parse(arena.allocator(), "");
    try t.expectEqualStrings("claude-haiku", d.model.worker_model);
    try t.expectEqual(4, d.agents.parallel);
    try t.expectEqual(40, d.agents.steps);
    try t.expectEqual(150000, d.agents.tokens);
    try t.expectEqual(4000, d.agents.answer_bytes);
    const c = try parse(arena.allocator(), "[model]\nworker_model = tiny\n[agents]\nparallel = 2\n[browser]\npath = /opt/chrome\n");
    try t.expectEqualStrings("tiny", c.model.worker_model);
    try t.expectEqual(2, c.agents.parallel);
    try t.expectEqualStrings("/opt/chrome", c.browser.path);
    _ = try parse(arena.allocator(), defaults_ini);
}

test "documents_section_and_a_providers_files_are_read_and_checked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a, "");
    try t.expectEqualStrings("documents", d.documents.dir);
    try t.expectEqual(10, d.documents.max_mb);
    try t.expectEqual(20, d.documents.turn_mb);
    try t.expectEqualDeep(d.documents, (try parse(a, defaults_ini)).documents);
    const c = try parse(a, "[documents]\ndir = case/papers\nmax_mb = 20\nturn_mb = 1\npdftotext = /opt/bin/pdftotext\n");
    try t.expectEqualStrings("case/papers", c.documents.dir);
    try t.expectEqualStrings("/opt/bin/pdftotext", c.documents.pdftotext);
    // the program that reads pictures: found unless set or off
    try t.expectEqualStrings("", d.documents.ocr);
    const o = try parse(a, "[documents]\nocr = off\nocr_lang = pol+eng\npdftoppm = /opt/bin/pdftoppm\n");
    try t.expectEqualStrings("off", o.documents.ocr);
    try t.expectEqualStrings("pol+eng", o.documents.ocr_lang);
    try t.expectEqualStrings("/opt/bin/pdftoppm", o.documents.pdftoppm);
    try t.expectEqualStrings("en-US", (try parse(a, "[documents]\nocr_lang = en-US\n")).documents.ocr_lang);
    for ([_][]const u8{ "[documents]\nocr = -x\n", "[documents]\npdftoppm = -r\n", "[documents]\nocr_lang = eng -c x\n", "[documents]\nocr_lang = ../x\n", "[documents]\nocr_lang = -l\n" }) |bad|
        try t.expectError(error.BadDocuments, parse(a, bad));
    for ([_][]const u8{ "[documents]\nmax_mb = 21\n", "[documents]\nturn_mb = 0\n", "[documents]\ndir = ../x\n", "[documents]\npdftotext = -x\n" }) |bad|
        try t.expectError(error.BadDocuments, parse(a, bad));
    const p = try parse(a, "[provider local]\napi = openai\nurl = http://127.0.0.1:1/v1\nauth = none\nfiles = none\n");
    try t.expectEqualDeep(model.Files{ .images = false, .pdf = false }, p.providers[0].files.?);
    try t.expectError(error.BadProvider, parse(a, "[provider local]\napi = openai\nurl = http://127.0.0.1:1/v1\nfiles = video\n"));
    // small models: only said, and only yes or no
    try t.expect(p.providers[0].small == null);
    try t.expectEqual(true, (try parse(a, "[provider local]\napi = openai\nurl = http://127.0.0.1:1/v1\nsmall = on\n")).providers[0].small.?);
    try t.expectError(error.BadProvider, parse(a, "[provider local]\napi = openai\nurl = http://127.0.0.1:1/v1\nsmall = very\n"));
}

test "research_settings_parse_with_defaults_and_ranges" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a, "");
    try t.expectEqualDeep(Config.Research{}, d.research);
    try t.expectEqual(30, d.research.minutes);
    try t.expectEqual(60000, d.research.page_bytes);
    try t.expectEqual(300, d.research.searches);
    try t.expectEqualDeep(d.research, (try parse(a, defaults_ini)).research);
    const c = try parse(a, "[research]\nmodel = openrouter:x/y\nminutes = 240\nengines = exa/web_search_exa, brave/x\nprogress_s = 10\ndry = 1\n");
    try t.expectEqualStrings("openrouter:x/y", c.research.model);
    try t.expectEqual(240, c.research.minutes);
    try t.expectEqualStrings("exa/web_search_exa, brave/x", c.research.engines);
    try t.expectEqual(1, c.research.dry);
    const edges = [_]struct { key: []const u8, lo: u32, hi: u32 }{
        .{ .key = "minutes", .lo = 1, .hi = 240 },
        .{ .key = "pages", .lo = 1, .hi = 1000 },
        .{ .key = "requests", .lo = 10, .hi = 5000 },
        .{ .key = "per_round", .lo = 1, .hi = 100 },
        .{ .key = "per_domain", .lo = 1, .hi = 50 },
        .{ .key = "parallel", .lo = 1, .hi = 16 },
        .{ .key = "engine_pages", .lo = 1, .hi = 10 },
        .{ .key = "page_bytes", .lo = 2000, .hi = 1000000 },
        .{ .key = "dry", .lo = 1, .hi = 20 },
        .{ .key = "progress_s", .lo = 10, .hi = 3600 },
        .{ .key = "searches", .lo = 10, .hi = 2000 },
    };
    for (edges) |e| {
        _ = try parse(a, try std.fmt.allocPrint(a, "[research]\n{s} = {d}\n", .{ e.key, e.lo }));
        _ = try parse(a, try std.fmt.allocPrint(a, "[research]\n{s} = {d}\n", .{ e.key, e.hi }));
        if (e.lo > 0) try t.expectError(error.BadResearch, parse(a, try std.fmt.allocPrint(a, "[research]\n{s} = {d}\n", .{ e.key, e.lo - 1 })));
        try t.expectError(error.BadResearch, parse(a, try std.fmt.allocPrint(a, "[research]\n{s} = {d}\n", .{ e.key, e.hi + 1 })));
    }
    for ([_][]const u8{ "exa", "exa/", "/x", "exa/x,", "exa/x brave/y", "a/b, ,c/d", "a b/c" }) |bad|
        try t.expectError(error.BadResearch, parse(a, try std.fmt.allocPrint(a, "[research]\nengines = {s}\n", .{bad})));
    try t.expect(reason(error.BadResearch) != null);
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
    // max_height is the key: another is skipped and named
    try t.expectEqualStrings("[media] height", (try parse(a, "[media]\nheight = 720\n")).unknown[0].name);
}

test "trigger_settings_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a, "");
    try t.expectEqualStrings("", d.triggers.check_model);
    try t.expectEqual(200, d.triggers.checks_per_day);
    try t.expectEqual(20, d.triggers.runs_per_hour);
    try t.expectEqual(100, d.triggers.runs_per_day);
    try t.expectEqual(200, d.triggers.queue);
    const c = try parse(a, "[triggers]\ncheck_model = tiny\nqueue = 5\n");
    try t.expectEqualStrings("tiny", c.triggers.check_model);
    try t.expectEqual(5, c.triggers.queue);
    try t.expectError(error.BadConfig, parse(a, "[triggers]\nqueue = 0\n"));
    try t.expectEqualDeep(d.triggers, (try parse(a, defaults_ini)).triggers);
}

test "workflow_settings_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a, "");
    try t.expectEqual(50, d.workflows.instances);
    try t.expectEqual(100, d.workflows.agent_steps_per_day);
    const j = try parse(a, "[jobs]\nat_once = 1\nseconds = 120\nkeep_days = 3\n");
    try t.expectEqual(@as(u32, 1), j.jobs.at_once);
    try t.expectEqual(@as(u32, 120), j.jobs.seconds);
    try t.expectEqual(@as(u32, 3), j.jobs.keep_days);
    try t.expectEqual(@as(u32, 40), j.jobs.steps);
    try t.expectEqual(@as(u32, 20), (try parse(a, "")).jobs.waiting);
    const c = try parse(a, "[workflows]\ninstances = 5\nagent_steps_per_day = 7\n");
    try t.expectEqual(5, c.workflows.instances);
    try t.expectEqual(7, c.workflows.agent_steps_per_day);
    try t.expectError(error.BadConfig, parse(a, "[workflows]\ninstances = 0\n"));
    try t.expectEqualDeep(d.workflows, (try parse(a, defaults_ini)).workflows);
}

test "goal_settings_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parse(a, "");
    try t.expectEqual(24, d.goals.runs_per_day);
    try t.expectEqual(3, (try parse(a, "[goals]\nruns_per_day = 3\n")).goals.runs_per_day);
    try t.expectEqualDeep(d.goals, (try parse(a, defaults_ini)).goals);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "\n[goals]") != null);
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
    try t.expect(!d.desk.float);
    try t.expect((try parse(a, "[desk]\nfloat = on\n")).desk.float);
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
        // the talk key: a modifier and a key that sits the same on every keyboard
        "[desk]\nhold_to_talk = space\n",
        "[desk]\nhold_to_talk = control+a\n",
        "[desk]\nhold_to_talk = control+option\n",
    }) |text| try t.expectError(error.BadDesk, parse(a, text));
    try t.expectEqualStrings("control+option+space", d.desk.hold_to_talk);
    // its name is not one harness takes for the place of a secret (a
    // setup file would leave it out)
    try t.expect(!ini.secretKey("hold_to_talk"));
    try t.expectEqualStrings("cmd+shift+f5", (try parse(a, "[desk]\nhold_to_talk = cmd+shift+f5\n")).desk.hold_to_talk);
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

test "computer_section_keeps_awake_and_does_not_wake_unless_asked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // awake while the agent works; waking stays off until switched on
    const none = try parse(a, "");
    try t.expect(none.computer.awake);
    try t.expect(!none.computer.wake);
    const from_template = try parse(a, defaults_ini);
    try t.expect(from_template.computer.awake);
    try t.expect(!from_template.computer.wake);
    const set = try parse(a, "[computer]\nawake = off\nwake = on\n");
    try t.expect(!set.computer.awake);
    try t.expect(set.computer.wake);
    try t.expectError(error.BadConfig, parse(a, "[computer]\nwake = at night\n"));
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
    // bedtime off until set; harness init's file has it as a comment
    const d = try parse(a, "");
    try t.expect(d.butler.bedtime == null);
    try t.expectEqualDeep(d.butler, (try parse(a, defaults_ini)).butler);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "; bedtime = 23:30") != null);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "evening") == null);
    const c = try parse(a, "[butler]\nbedtime = 23:30\nevening = 21:00\n");
    try t.expectEqual(@as(?u16, 23 * 60 + 30), c.butler.bedtime);
    try t.expect((try parse(a, "[butler]\nbedtime = off\n")).butler.bedtime == null);
    for ([_][]const u8{ "24:00", "23.30", "11pm", "" }) |v|
        try t.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[butler]\nbedtime = {s}\n", .{v})));
    // the evening is a workflow now: its old key is read past, whatever
    // it says, and named with its own reason
    try t.expectEqualStrings("config.ini: [butler] evening is no longer used and can be removed (the evening is a workflow now: triggers.ini [evening-at]).", unusedNote(a, &c));
    for ([_][]const u8{ "off", "24:00", "" }) |v| {
        const old = try parse(a, try std.fmt.allocPrint(a, "[butler]\nevening = {s}\n", .{v}));
        try t.expectEqual(1, old.unused.len);
        try t.expectEqualStrings("[butler] evening", old.unused[0]);
    }
    // its value, for the move into triggers.ini (the last line's)
    try t.expectEqualStrings("21:30", retiredValue(a, "[butler]\nevening = 21:00\nquiet = 22:00-07:00\n[butler]\nevening = 21:30 ; later\n", "butler", "evening").?);
    try t.expect(retiredValue(a, "[butler]\nbedtime = 23:30\n[other]\nevening = 21:00\n", "butler", "evening") == null);
    try t.expect(retiredValue(a, "not ini", "butler", "evening") == null);
}

test "a_retired_setting_says_its_own_reason" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("the evening is a workflow now: triggers.ini [evening-at]", removedSetting("butler", "evening").?.why);
    try t.expectEqualStrings("[money]", removedSetting("money", "anything").?.name);
    try t.expectEqualStrings("[butler] flight_status", removedSetting("butler", "flight_status").?.name);
    try t.expect(removedSetting("butler", "bedtime") == null);
    // each reason once, in the order the settings come
    const c = try parse(a, "[butler]\nevening = 21:00\n[memory]\nauto = off\n[route]\nhide = x\n[money]\nscheduled = on\n");
    try t.expectEqualStrings("config.ini: [butler] evening, [memory] auto, [route], [money] are no longer used and can be removed (the evening is a workflow now: triggers.ini [evening-at]; private conversations go to [model] private_model; README: Memory; money tools are asked every time, with no caps or budgets).", unusedNote(a, &c));
    // whole errands of before: the section, any key and any value, read past
    const e = try parse(a, "[errands]\ncontacts = 12\ncontacts_per_day = lots\n");
    try t.expectEqual(1, e.unused.len);
    try t.expectEqualStrings("config.ini: [errands] is no longer used and can be removed (whole errands are no longer built in; the errands skill carries one).", unusedNote(a, &e));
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
    // a den's member of before is read past and said: den is an MCP server now
    const den = try parse(a, "[worker grok]\ncommand = grok agent stdio\n\n[worker hermes]\nserver = den\nkind = den\nroom = work\nto = hermes\n");
    try t.expectEqual(1, den.workers.len);
    try t.expectEqualStrings("grok", den.workers[0].name);
    try t.expectEqual(1, den.unused.len);
    try t.expectEqualStrings("config.ini: [worker hermes] (kind = den) is no longer used and can be removed (den workers are no longer used: den can be added as an MCP server in mcp.ini).", unusedNote(a, &den));
    const both = try parse(a, "[memory]\nauto = off\n[worker hermes]\nkind = den\n");
    try t.expectEqualStrings("config.ini: [memory] auto, [worker hermes] (kind = den) are no longer used and can be removed (private conversations go to [model] private_model; README: Memory; den workers are no longer used: den can be added as an MCP server in mcp.ini).", unusedNote(a, &both));
    // its keys are no worker's that harness starts
    try t.expectError(error.BadWorker, parse(a, "[worker h]\ncommand = x\nroom = work\n"));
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
    // a key [proxy] doesn't take: skipped and named; the proxy stays on
    // this machine
    const port = try parse(a, "[proxy]\nport = 1\n");
    try t.expectEqualStrings("127.0.0.1:8766", port.proxy.listen);
    try t.expectEqualStrings("[proxy] port", port.unknown[0].name);
    const long: [33]u8 = @splat('a');
    var seventeen: std.ArrayList(u8) = .empty;
    for (0..17) |i| try seventeen.print(a, "[client c{d}]\n", .{i});
    try t.expectEqual(16, (try parse(a, seventeen.items["[client c0]\n".len..])).clients.len);
    for ([_][]const u8{
        "[client Bad Name]\n",                                 "[client -x]\nservers = a\n",
        try std.fmt.allocPrint(a, "[client {s}]\n", .{&long}), "[client cc]\ncolour = red\n",
        "[client cc]\nservers = a__b\n",                       "[client cc]\nservers = *\n",
        "[client cc]\nservers = a,,b\n",                       "[client cc]\nservers = a b\n",
        "[client cc]\ntoken = -x\n",                           "[client cc]\ntoken =\n",
        "[client cc]\nmoney = maybe\n",                        "[client a:b]\n",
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
    // not a section of their own: no client, the section named as one
    // harness doesn't read
    for ([_][]const u8{ "[client]\nservers = a\n", "[clients]\nx = 1\n", "[clientcc]\nservers = a\n" }) |text| {
        const c = try parse(a, text);
        try t.expectEqual(0, c.clients.len);
        try t.expectEqual(1, c.unknown.len);
        try t.expectEqualStrings(text[0 .. std.mem.indexOfScalar(u8, text, ']').? + 1], c.unknown[0].name);
    }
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
        "listen = homeassistant.local:8765",   "listen = 0.0.0.0:8765", "listen = [::]:8765",
        "listen = 192.168.1.20",               "listen = ::1:8765",     "listen = 192.168.1.20:99999",
        "seconds = 3",                         "seconds = 90",          "token = Bad Name",
        "ask_seconds = 3",                     "ask_seconds = 121",
        // an IPv4 address in IPv6's clothes: every IPv4 address, maybe
            "listen = [::ffff:0.0.0.0]:8765",
        "listen = [::ffff:192.168.1.20]:8765",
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

/// 32 hex digits, for a made-up Twilio account id in the tests.
const hex32 = "0123456789abcdef" ++ "0123456789abcdef";

test "phone_settings_read_and_checked" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // off until an account is named
    const d = try parse(a, "");
    try t.expectEqualStrings("", d.phone.account);
    try t.expectEqualStrings("twilio", d.phone.token);
    try t.expectEqualStrings("127.0.0.1:8772", d.phone.listen);
    try t.expectEqual(30, d.phone.ring_seconds);
    try t.expectEqual(120, d.phone.max_seconds);
    try t.expectEqualDeep(d.phone, (try parse(a, defaults_ini)).phone);
    const on = "[phone]\naccount = AC" ++ hex32 ++ "\nfrom = +15550100002\nowner = +15550100001\nurl = wss://calls.example.com/phone\n";
    const p = (try parse(a, on)).phone;
    try t.expectEqualStrings("+15550100001", p.owner);
    try t.expectEqualStrings("/phone", wssPath(p.url).?);
    try t.expectEqualStrings("pl-PL", (try parse(a, on ++ "language = pl-PL\n")).phone.language);
    // answering calls is off until asked for, and needs the account
    try t.expect(!d.phone.dial_in and !p.dial_in);
    try t.expectEqual(300, d.phone.dial_seconds);
    try t.expect((try parse(a, on ++ "dial_in = on\ndial_seconds = 600\n")).phone.dial_in);
    try t.expectError(error.BadPhone, parse(a, "[phone]\ndial_in = on\n"));
    try t.expectError(error.BadPhone, parse(a, on ++ "dial_seconds = 1000\n"));
    // try calls: off as it comes, and on only with the account's lines
    try t.expect(!d.phone.try_calls and !p.try_calls);
    try t.expectEqualStrings("+1", d.phone.try_prefixes);
    const tr = (try parse(a, on ++ "try_calls = on\ntry_prefixes = +1, +48\ntry_per_day = 5\ntry_seconds = 60\ntry_alert = Smoke in the hall.\n")).phone;
    try t.expect(tr.try_calls and tr.try_per_day == 5 and tr.try_seconds == 60);
    try t.expectEqualStrings("Smoke in the hall.", tr.try_alert);
    try t.expectError(error.BadPhone, parse(a, "[phone]\ntry_calls = on\n"));
    inline for ([_][]const u8{ "try_prefixes = 1\n", "try_prefixes = +1 +\n", "try_per_day = 0\n", "try_per_day = 201\n", "try_seconds = 20\n", "try_alert = <b>\n", "try_code = No Name\n" }) |bad|
        try t.expectError(error.BadPhone, parse(a, on ++ bad));
    // an account with no numbers or no address, a number with spaces, the
    // same number twice, an address that is not wss: refused
    for ([_][]const u8{
        "[phone]\naccount = AC" ++ hex32 ++ "\n",
        "[phone]\naccount = AC" ++ hex32 ++ "\nfrom = +15550100002\nowner = +15550100001\n",
        "[phone]\naccount = AC" ++ hex32 ++ "\nfrom = +15550100001\nowner = +15550100001\nurl = wss://calls.example.com/phone\n",
        "[phone]\naccount = AC123\n",
        "[phone]\nowner = +1 555 0100 001\n",
        "[phone]\nowner = 15550100001\n",
        "[phone]\nurl = https://calls.example.com/phone\n",
        "[phone]\nurl = wss://calls.example.com\n",
        "[phone]\nurl = wss://calls.example.com/phone?x=1\n",
        "[phone]\nlisten = 0.0.0.0:8772\n",
        "[phone]\nring_seconds = 5\n",
        "[phone]\nmax_seconds = 900\n",
        "[phone]\ntoken = Bad Name\n",
        "[phone]\nlanguage = en US\n",
    }) |text| {
        if (parse(a, text)) |_| {
            std.debug.print("read: {s}\n", .{text});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    const why = (try @import("core.zig").parseProblem(a, "config.ini", "[phone]\nowner = 15550100001\n", parse)).?;
    try t.expect(std.mem.indexOf(u8, why, "your own number") != null);
}

test "butler_away_and_travel_read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // away after 12 hours out, 17 °C while away, 21 °C to come home to, at
    // the airport 2 hours before a flight
    const d = (try parse(a, "")).butler;
    try t.expectEqual(@as(u32, 12 * 60), d.away_after);
    try t.expectEqual(@as(u32, 17), d.away_temp);
    try t.expectEqual(@as(u32, 21), d.home_temp);
    try t.expectEqual(@as(u32, 120), d.airport);
    for ([_][]const u8{ "; away_after = 12h", "; away_temp = 17", "; home_temp = 21", "; airport = 2h" }) |line| try t.expect(std.mem.indexOf(u8, defaults_ini, line) != null);
    try t.expect(std.mem.indexOf(u8, defaults_ini, "flight_status") == null);
    const full = try parse(a, "[butler]\naway_after = 8h\naway_temp = 16\nhome_temp = 22\nairport = 1h30m\nflight_status = flights/status\n");
    const c = full.butler;
    try t.expectEqual(@as(u32, 8 * 60), c.away_after);
    try t.expectEqual(@as(u32, 16), c.away_temp);
    try t.expectEqual(@as(u32, 22), c.home_temp);
    try t.expectEqual(@as(u32, 90), c.airport);
    for ([_][]const u8{ "away_after = soon", "away_temp = 40", "home_temp = 3", "airport = 0m" }) |v| {
        try t.expectError(error.BadConfig, parse(a, try std.fmt.allocPrint(a, "[butler]\n{s}\n", .{v})));
    }
    // flight status is no longer followed: its key of before is read past,
    // whatever it says (a value without "/" too), and named with its reason
    try t.expectEqualStrings("config.ini: [butler] flight_status is no longer used and can be removed (no flight-status server exists; ask me and I'll read the airline's page).", unusedNote(a, &full));
    for ([_][]const u8{ "flights/status", "status", "", "off" }) |v| {
        const old = try parse(a, try std.fmt.allocPrint(a, "[butler]\nflight_status = {s}\nflight_status = x/y\n", .{v}));
        try t.expectEqual(1, old.unused.len);
        try t.expectEqualStrings("[butler] flight_status", old.unused[0]);
    }
}
