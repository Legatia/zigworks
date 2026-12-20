//! spendmcp's MCP server on stdio: purchase requests, the owner's soft
//! rules, the record, and checkouts through keygate. Each answer is a small
//! JSON object. The card stays in keygate: no answer, record line or
//! error here holds a card's number or a cookie's value; the model gets
//! statuses, the payee, the domain, the amount and the card's name.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const build_options = @import("build_options");
const jv = @import("jv.zig");
const record = @import("record.zig");
const rules = @import("rules.zig");
const keygate = @import("keygate.zig");

const versions = [_][]const u8{ "2025-06-18", "2025-03-26", "2024-11-05" };

pub const Result = struct { text: []const u8, is_error: bool = false };

/// A request found in the record (with the record it was read from, so a
/// call reads the record once), or the answer saying why not.
pub const Found = union(enum) { ok: Hit, bad: Result };
pub const Hit = struct { r: *record.Request, reqs: []record.Request };

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    /// The state folder: record.jsonl and handover/.
    state: []const u8,
    rules_path: []const u8,
    captured: ?*std.ArrayList(u8) = null,
    /// keygate's environment (null: spendmcp's own); the tests' stand-in's.
    env: ?*const std.process.Environ.Map = null,
    fixed_now: ?i64 = null,
    /// The requests whose keygate this process waits for (keys: gpa's).
    lock: Io.Mutex = .init,
    waiting: std.StringHashMapUnmanaged(void) = .empty,
    waiters: std.atomic.Value(u32) = .init(0),
    /// How many times the record was read (the tests: a call reads it once).
    loads: u32 = 0,

    /// With a waiter still running (serve ended while a window was open)
    /// nothing is freed: the process is about to end, and the waiter still
    /// holds its key.
    pub fn deinit(s: *Server) void {
        if (s.pending() > 0) return;
        var it = s.waiting.keyIterator();
        while (it.next()) |k| s.gpa.free(k.*);
        s.waiting.deinit(s.gpa);
    }

    /// The waiter threads still running.
    pub fn pending(s: *Server) u32 {
        return s.waiters.load(.acquire);
    }

    fn now(s: *const Server) i64 {
        return s.fixed_now orelse @intCast(@divFloor(Io.Clock.real.now(s.io).nanoseconds, std.time.ns_per_s));
    }

    fn recordPath(s: *const Server, a: Allocator) ![]const u8 {
        return std.fs.path.join(a, &.{ s.state, "record.jsonl" });
    }

    pub fn handoverDir(s: *const Server, a: Allocator) ![]const u8 {
        return std.fs.path.join(a, &.{ s.state, "handover" });
    }

    pub fn handleLine(s: *Server, raw: []const u8) !void {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) return;
        var arena_state = std.heap.ArenaAllocator.init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const v = jv.parse(a, line) orelse return s.send("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error\"}}");
        const method = jv.str(jv.get(v, "method")) orelse return;
        // notifications (no id) are not answered
        const idv = jv.get(v, "id") orelse return;
        const id = try std.json.Stringify.valueAlloc(a, idv, .{});
        if (eql(method, "initialize")) {
            const asked = jv.str(jv.at(v, &.{ "params", "protocolVersion" }));
            const version = for (versions) |ver| {
                if (asked != null and eql(asked.?, ver)) break ver;
            } else versions[0];
            const instructions = "spendmcp records purchases the agent wants to make and opens keygate's checkout window for them on this computer. keygate holds the card and fills it on the shop's checkout page; the owner reads the total and presses the shop's Pay button. Nothing is paid without the owner, and spendmcp never sees the card. The owner's payees list and budgets don't block a request: spend_request says which of them it is outside.";
            return s.reply(a, id, try std.fmt.allocPrint(a, "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{\"tools\":{{}}}},\"serverInfo\":{{\"name\":\"spendmcp\",\"version\":\"{s}\"}},\"instructions\":{f}}}", .{ version, build_options.version, std.json.fmt(instructions, .{}) }));
        }
        if (eql(method, "ping")) return s.reply(a, id, "{}");
        if (eql(method, "tools/list")) return s.reply(a, id, tools_json);
        if (eql(method, "tools/call")) {
            const name = jv.str(jv.at(v, &.{ "params", "name" })) orelse return s.answer(a, id, .{ .text = "no tool name", .is_error = true });
            const args = jv.at(v, &.{ "params", "arguments" });
            return s.answer(a, id, try s.call(a, name, args));
        }
        return s.send(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}", .{id}));
    }

    /// A tool's answer.
    pub fn call(s: *Server, a: Allocator, name: []const u8, args: ?jv.Value) !Result {
        const i = for (tool_names, 0..) |t, i| {
            if (eql(t, name)) break i;
        } else return err(a, "no tool called {s}", .{try cut(a, name, 40)});
        const fields = tool_fields[i];
        if (args) |av| {
            if (av != .object) return err(a, "{s} takes an object of fields", .{name});
            var it = av.object.iterator();
            while (it.next()) |e| {
                for (fields) |f| {
                    if (eql(f, e.key_ptr.*)) break;
                } else return err(a, "{s} has no field {s}; it takes {s}", .{ name, try cut(a, e.key_ptr.*, 40), try std.mem.join(a, ", ", fields) });
            }
        }
        return switch (i) {
            0 => s.request(a, args),
            1 => s.checkout(a, args),
            2 => s.statusTool(a, args),
            3 => s.list(a, args),
            else => unreachable,
        };
    }

    fn answer(s: *Server, a: Allocator, id: []const u8, r: Result) !void {
        return s.reply(a, id, try std.fmt.allocPrint(a, "{{\"content\":[{{\"type\":\"text\",\"text\":{f}}}],\"isError\":{}}}", .{ std.json.fmt(r.text, .{}), r.is_error }));
    }

    fn reply(s: *Server, a: Allocator, id: []const u8, result: []const u8) !void {
        return s.send(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id, result }));
    }

    fn send(s: *Server, line_: []const u8) !void {
        if (s.captured) |c| {
            try c.appendSlice(s.gpa, line_);
            try c.append(s.gpa, '\n');
            return;
        }
        const out = Io.File.stdout();
        try out.writeStreamingAll(s.io, line_);
        try out.writeStreamingAll(s.io, "\n");
    }

    // ---- the record ----

    fn load(s: *Server, a: Allocator) union(enum) { ok: []record.Request, bad: Result } {
        s.loads += 1;
        const path = s.recordPath(a) catch return .{ .bad = .{ .text = "out of memory", .is_error = true } };
        var d: record.Diag = .{};
        const reqs = record.load(a, s.io, path, &d) catch |e| return .{ .bad = .{
            .text = (if (e == error.BadRecord)
                std.fmt.allocPrint(a, "the record ({s}) can't be read: line {d} isn't one of spendmcp's", .{ path, d.line })
            else
                std.fmt.allocPrint(a, "the record ({s}) can't be read: {s}", .{ path, @errorName(e) })) catch "the record can't be read",
            .is_error = true,
        } };
        return .{ .ok = reqs };
    }

    /// Answers each line of `r` until it ends. A line longer than its
    /// buffer is answered -32700 and skipped; serving goes on.
    pub fn serveLines(s: *Server, r: *Io.Reader) !void {
        while (true) {
            const l = r.takeDelimiter('\n') catch |e| switch (e) {
                error.StreamTooLong => {
                    _ = r.discardDelimiterInclusive('\n') catch {};
                    try s.send("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"parse error: the line is longer than spendmcp reads\"}}");
                    continue;
                },
                error.ReadFailed => return,
            } orelse return;
            try s.handleLine(l);
        }
    }

    fn write(s: *Server, a: Allocator, e: record.Event) !void {
        try record.append(s.io, try s.recordPath(a), try record.line(a, e));
    }

    /// Whether this process waits for keygate's answer for `r`, or the
    /// spendmcp server that wrote its checkout line still serves: it holds
    /// serve.lock (process ids are reused; a lock goes with its process).
    fn waitingFor(s: *Server, r: *const record.Request) bool {
        const pid = r.pid orelse return false;
        if (pid == keygate.ownPid()) {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            return s.waiting.contains(r.id);
        }
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        return (serving(s.io, arena.allocator(), s.state) catch return false) == pid;
    }

    pub fn statusOf(s: *Server, r: *const record.Request) record.Status {
        return record.status(r, s, waitingFor);
    }

    /// The request `id` from the tool's arguments, or the answer saying why not.
    fn findArg(s: *Server, a: Allocator, args: ?jv.Value, tool_name: []const u8) Found {
        const id = jv.str(jv.get(args, "id")) orelse return .{ .bad = errNoFail(a, "{s} needs id: the request's id, as spend_request gave it", .{tool_name}) };
        return s.find(a, id);
    }

    pub fn find(s: *Server, a: Allocator, id: []const u8) Found {
        if (!isId(id)) return .{ .bad = errNoFail(a, "{s} isn't a request's id (r and 8 hex digits)", .{cut(a, id, 20) catch ""}) };
        const reqs = switch (s.load(a)) {
            .ok => |r| r,
            .bad => |b| return .{ .bad = b },
        };
        const r = record.find(reqs, id) orelse return .{ .bad = errNoFail(a, "no request {s} in the record", .{id}) };
        return .{ .ok = .{ .r = r, .reqs = reqs } };
    }

    fn loadRules(s: *Server, a: Allocator) union(enum) { ok: rules.Rules, bad: Result } {
        var d: rules.Diag = .{};
        const r = rules.load(a, s.io, s.rules_path, &d) catch |e| {
            if (e != error.BadRules) return .{ .bad = errNoFail(a, "the rules file {s} can't be read: {s}", .{ s.rules_path, @errorName(e) }) };
            if (d.line > 0) return .{ .bad = errNoFail(a, "the rules file {s}, line {d}: {s}", .{ s.rules_path, d.line, d.what }) };
            if (std.mem.startsWith(u8, d.what, "no rules file")) return .{ .bad = .{ .text = d.what, .is_error = true } };
            return .{ .bad = errNoFail(a, "the rules file {s}: {s}", .{ s.rules_path, d.what }) };
        };
        return .{ .ok = r };
    }

    // ---- the tools ----

    fn request(s: *Server, a: Allocator, args: ?jv.Value) !Result {
        const payee = jv.str(jv.get(args, "payee")) orelse return err(a, "spend_request needs payee: the shop's name", .{});
        if (payee.len == 0 or payee.len > 200) return err(a, "payee is the shop's name, at most 200 bytes", .{});
        const domain_in = jv.str(jv.get(args, "domain")) orelse return err(a, "spend_request needs domain: the shop's domain (shop.example)", .{});
        const domain = try std.ascii.allocLowerString(a, domain_in);
        if (!rules.validDomain(domain)) return err(a, "domain is the shop's domain, like shop.example (not an IP address or a single name)", .{});
        const amount_v = jv.get(args, "amount") orelse return err(a, "spend_request needs amount: a decimal as a string, like \"42.50\"", .{});
        const amount = jv.str(amount_v) orelse return err(a, "amount is a decimal as a string, like \"42.50\"", .{});
        const cur_in = jv.str(jv.get(args, "currency")) orelse return err(a, "spend_request needs currency: an ISO 4217 code ({s})", .{rules.currency_list});
        const cur = try std.ascii.allocUpperString(a, cur_in);
        const places = (if (cur.len == 3) rules.decimals(cur[0..3].*) else null) orelse
            return err(a, "spendmcp doesn't take the currency {s}; it takes {s}", .{ try cut(a, cur_in, 8), rules.currency_list });
        const minor = rules.parseAmount(amount, cur[0..3].*) orelse
            return err(a, "the amount is not a positive decimal with at most {d} decimals in {s} (like 42 or 42.50)", .{ places, cur });
        const reason = jv.str(jv.get(args, "reason")) orelse return err(a, "spend_request needs reason: what the purchase is for", .{});
        if (reason.len == 0 or reason.len > 1000) return err(a, "reason is what the purchase is for, at most 1000 bytes", .{});
        var items: std.ArrayList([]const u8) = .empty;
        if (jv.get(args, "items")) |iv| {
            const given = jv.arr(iv) orelse return err(a, "items is a list of strings", .{});
            if (given.len > 50) return err(a, "items is at most 50 strings", .{});
            for (given) |x| {
                const str = jv.str(x) orelse return err(a, "items is a list of strings", .{});
                if (str.len > 200) return err(a, "an item is at most 200 bytes", .{});
                try items.append(a, str);
            }
        }
        const reference = if (jv.get(args, "reference")) |rv| (jv.str(rv) orelse return err(a, "reference is a string", .{})) else "";
        if (reference.len > 200) return err(a, "reference is at most 200 bytes", .{});

        const r = switch (s.loadRules(a)) {
            .ok => |x| x,
            .bad => |b| return b,
        };
        const reqs = switch (s.load(a)) {
            .ok => |x| x,
            .bad => |b| return b,
        };
        const at = s.now();
        const money: rules.Money = .{ .currency = cur[0..3].*, .minor = minor };
        const outside = try rules.outside(a, r, domain, money, record.spentThisMonth(reqs, cur, at, ""));
        const id = try s.newId(a, reqs);
        var ab: [32]u8 = undefined;
        s.write(a, .{
            .at = at,
            .event = .request,
            .id = id,
            .payee = payee,
            .domain = domain,
            .amount = rules.fmtAmount(&ab, minor, places),
            .currency = cur,
            .reason = reason,
            .items = items.items,
            .reference = reference,
            .outside = outside,
        }) catch |e| return err(a, "the request couldn't be recorded: {s}", .{@errorName(e)});
        return .{ .text = try std.json.Stringify.valueAlloc(a, .{ .id = id, .outside = outside }, .{}) };
    }

    fn newId(s: *Server, a: Allocator, reqs: []record.Request) ![]const u8 {
        while (true) {
            var b: [4]u8 = undefined;
            try s.io.randomSecure(&b);
            const id = try std.fmt.allocPrint(a, "r{x}", .{&b});
            if (record.find(reqs, id) == null) return id;
        }
    }

    fn checkout(s: *Server, a: Allocator, args: ?jv.Value) !Result {
        // the record and the rules are read once for the whole call
        const hit = switch (s.findArg(a, args, "spend_checkout")) {
            .ok => |x| x,
            .bad => |b| return b,
        };
        const r = hit.r;
        // hand-over files nobody will use (an hour old, a request gone);
        // this request's own is prepare's to read or refuse
        s.cleanHandoversIn(r.id, hit.reqs);
        const url = jv.str(jv.get(args, "url")) orelse return err(a, "spend_checkout needs url: the shop's checkout page (https)", .{});
        if (!validUrl(url)) return err(a, "url is the shop's checkout page: https://, at most 2048 bytes, no spaces", .{});
        switch (s.statusOf(r)) {
            .open => return err(a, "a checkout for {s} is open; spend_status tells when it is over", .{r.id}),
            // no window will be opened for it again: the cookies handed over
            // for it are not left lying in the folder
            .paid => {
                s.dropHandover(a, r.id);
                return err(a, "{s} was paid; make a new request for another payment", .{r.id});
            },
            .unknown => {
                s.dropHandover(a, r.id);
                return err(a, "the last checkout for {s} has no clear outcome (keygate gave no clear answer, or spendmcp stopped while it was open); see keygate's log, or make a new request", .{r.id});
            },
            .waiting, .closed, .refused => {},
        }
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            var it = s.waiting.keyIterator();
            if (it.next()) |other| return err(a, "a checkout window is already open (for {s}); one at a time", .{other.*});
        }
        const ru = switch (s.loadRules(a)) {
            .ok => |x| x,
            .bad => |b| return b,
        };
        const outside = try s.outsideNow(a, r, ru, hit.reqs);
        var prep = switch (try keygate.prepare(s.gpa, a, s.io, try s.handoverDir(a), r.id, .{
            .card = ru.card,
            .payee_domain = r.domain,
            .amount = r.amount,
            .currency = r.currency,
            .url = url,
        })) {
            .ok => |p| p,
            .bad => |why| return err(a, "not opened: {s}", .{why}),
        };
        var handed = false;
        defer if (!handed) prep.deinit(s.gpa);
        const id = try s.gpa.dupe(u8, r.id);
        var id_owned = true;
        defer if (id_owned) s.gpa.free(id);

        s.write(a, .{ .at = s.now(), .event = .checkout, .id = r.id, .card = ru.card, .url = url, .pid = keygate.ownPid(), .cookies = prep.cookies, .outside = outside }) catch |e|
            return err(a, "not opened: the checkout couldn't be recorded: {s}", .{@errorName(e)});
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            try s.waiting.put(s.gpa, id, {});
            id_owned = false;
        }
        var child = keygate.start(s.io, ru.keygate, s.env) catch |e| {
            const why = try std.fmt.allocPrint(a, "keygate ({s}) can't be run: {s}", .{ ru.keygate, @errorName(e) });
            s.endWait(a, r.id, why);
            return err(a, "refused: {s}", .{why});
        };
        const w = s.gpa.create(Waiter) catch {
            child.kill(s.io);
            s.endWait(a, r.id, "spendmcp ran out of memory");
            return error.OutOfMemory;
        };
        w.* = .{ .s = s, .id = id, .child = child, .prep = prep };
        _ = s.waiters.fetchAdd(1, .acq_rel);
        const th = std.Thread.spawn(.{}, Waiter.run, .{w}) catch |e| {
            _ = s.waiters.fetchSub(1, .acq_rel);
            w.child.kill(s.io);
            s.gpa.destroy(w);
            const why = try std.fmt.allocPrint(a, "no thread to wait for keygate with ({s})", .{@errorName(e)});
            s.endWait(a, r.id, why);
            return err(a, "refused: {s}", .{why});
        };
        th.detach();
        handed = true;
        return .{ .text = try std.json.Stringify.valueAlloc(a, .{ .id = r.id, .status = "opened", .cookies = prep.cookies, .outside = outside }, .{}) };
    }

    /// Deletes the hand-over file of `id`, if there is one: in the
    /// hand-over folder only when it is a plain folder, through it.
    fn dropHandover(s: *Server, a: Allocator, id: []const u8) void {
        const path = s.handoverDir(a) catch return;
        const name = std.fmt.allocPrint(a, "{s}.json", .{id}) catch return;
        var dir = switch (keygate.openFolder(s.io, path)) {
            .open => |d| d,
            .missing, .refused => return,
        };
        defer dir.close(s.io);
        dir.deleteFile(s.io, name) catch {};
    }

    /// The rules `r` is outside as it stands: as of now while a window
    /// can still be opened for it (today's rules, what this month's other
    /// checkouts opened, and its own amount once), else as of its last
    /// window.
    /// `reqs`: the record `r` was read from.
    fn outsideOf(s: *Server, a: Allocator, r: *const record.Request, reqs: []record.Request) ![]const []const u8 {
        return switch (s.statusOf(r)) {
            .paid, .open, .unknown => r.outside,
            .waiting, .closed, .refused => {
                const ru = switch (s.loadRules(a)) {
                    .ok => |x| x,
                    .bad => return std.mem.concat(a, []const u8, &.{ r.outside, &.{"your rules can't be read now"} }),
                };
                return s.outsideNow(a, r, ru, reqs);
            },
        };
    }

    /// The rules `r` is outside now, by the rules `ru` and the record
    /// `reqs` the call has read.
    fn outsideNow(s: *Server, a: Allocator, r: *const record.Request, ru: rules.Rules, reqs: []record.Request) ![]const []const u8 {
        if (r.currency.len != 3) return r.outside;
        const cur = r.currency[0..3].*;
        const minor = rules.parseAmount(r.amount, cur) orelse return r.outside;
        return rules.outside(a, ru, r.domain, .{ .currency = cur, .minor = minor }, record.spentThisMonth(reqs, r.currency, s.now(), r.id));
    }

    /// Hand-over files nobody will use: for no request in the record, for
    /// one that can't be checked out again (paid, unknown), not a request's
    /// name, or older than an hour (harness writes one just before the
    /// checkout). Run when serving starts and before each checkout (but
    /// for the file of `except`, the request being checked out); a window
    /// open elsewhere keeps its file's request open, so its file stays.
    pub fn cleanHandovers(s: *Server, except: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const reqs: ?[]record.Request = switch (s.load(arena.allocator())) {
            .ok => |x| x,
            .bad => null,
        };
        s.cleanHandoversIn(except, reqs);
    }

    /// cleanHandovers with the record the call has read; null: it can't
    /// be read, and every file is taken for no request's, as before.
    fn cleanHandoversIn(s: *Server, except: []const u8, reqs_read: ?[]record.Request) void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const dir_path = s.handoverDir(a) catch return;
        // the folder itself, never what a link or a junction there leads
        // to: anything but a real folder is left alone (as harness's
        // writeHandover and keygate's prepare refuse it)
        var dir = switch (keygate.openFolder(s.io, dir_path)) {
            .open => |d| d,
            .missing, .refused => return,
        };
        defer dir.close(s.io);
        const reqs: []record.Request = reqs_read orelse &.{};
        var drop: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(s.io) catch null) |e| {
            const name = a.dupe(u8, e.name) catch return;
            const id = if (std.mem.endsWith(u8, name, ".json")) name[0 .. name.len - 5] else "";
            if (except.len > 0 and eql(id, except)) continue;
            const keep = blk: {
                if (e.kind != .file) break :blk false;
                // harness writes .<id>.json.<hex> and renames it: one
                // younger than a minute may be on its way in
                if (name.len > 0 and name[0] == '.') break :blk s.ageOf(dir, name) < 60;
                if (!isId(id)) break :blk false;
                const r = record.find(reqs, id) orelse break :blk false;
                switch (s.statusOf(r)) {
                    .paid, .unknown => break :blk false,
                    .open => break :blk true,
                    .waiting, .closed, .refused => {},
                }
                break :blk s.ageOf(dir, name) < 3600;
            };
            if (!keep) drop.append(a, name) catch return;
        }
        for (drop.items) |name| dir.deleteFile(s.io, name) catch {};
    }

    /// Seconds since `name` in `dir` was last written; one that can't be
    /// checked counts as old.
    fn ageOf(s: *Server, dir: Io.Dir, name: []const u8) i64 {
        const st = dir.statFile(s.io, name, .{ .follow_symlinks = false }) catch return std.math.maxInt(i64);
        return s.now() - @as(i64, @intCast(@divFloor(st.mtime.nanoseconds, std.time.ns_per_s)));
    }

    /// The checkout of `id` ended before a thread waited for it: its
    /// outcome recorded, and nobody waits for it.
    fn endWait(s: *Server, a: Allocator, id: []const u8, why: []const u8) void {
        s.write(a, .{ .at = s.now(), .event = .outcome, .id = id, .outcome = "refused", .why = why }) catch {};
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        if (s.waiting.fetchRemove(id)) |kv| s.gpa.free(kv.key);
    }

    fn statusTool(s: *Server, a: Allocator, args: ?jv.Value) !Result {
        const hit = switch (s.findArg(a, args, "spend_status")) {
            .ok => |x| x,
            .bad => |b| return b,
        };
        const r = hit.r;
        const st = s.statusOf(r);
        return .{ .text = try std.json.Stringify.valueAlloc(a, .{
            .id = r.id,
            .status = st.word(),
            .payee = r.payee,
            .domain = r.domain,
            .amount = r.amount,
            .currency = r.currency,
            .outside = try s.outsideOf(a, r, hit.reqs),
            .card = if (r.card.len > 0) r.card else null,
            .why = if ((st == .refused or st == .unknown) and r.why.len > 0) r.why else null,
        }, .{ .emit_null_optional_fields = false }) };
    }

    fn list(s: *Server, a: Allocator, args: ?jv.Value) !Result {
        var since: i64 = 0;
        if (jv.get(args, "since")) |sv| {
            const day = jv.str(sv) orelse return err(a, "since is a day, YYYY-MM-DD (UTC)", .{});
            since = dayStart(day) orelse return err(a, "since is a day, YYYY-MM-DD (UTC)", .{});
        }
        const reqs = switch (s.load(a)) {
            .ok => |x| x,
            .bad => |b| return b,
        };
        const Row = struct { id: []const u8, status: []const u8, payee: []const u8, domain: []const u8, amount: []const u8, currency: []const u8, at: []const u8 };
        var rows: std.ArrayList(Row) = .empty;
        for (reqs) |*r| {
            if (r.at < since) continue;
            try rows.append(a, .{ .id = r.id, .status = s.statusOf(r).word(), .payee = r.payee, .domain = r.domain, .amount = r.amount, .currency = r.currency, .at = try dayTime(a, r.at) });
        }
        // the latest 200
        const shown = rows.items[rows.items.len -| 200..];
        return .{ .text = try std.json.Stringify.valueAlloc(a, .{ .requests = shown, .left_out = if (shown.len < rows.items.len) rows.items.len - shown.len else null }, .{ .emit_null_optional_fields = false }) };
    }
};

/// Waits for one keygate checkout in a thread of its own, and records its
/// outcome. The request (with the cookies' values) is wiped after.
const Waiter = struct {
    s: *Server,
    id: []u8,
    child: std.process.Child,
    prep: keygate.Prepared,

    fn run(w: *Waiter) void {
        const s = w.s;
        var arena_state = std.heap.ArenaAllocator.init(s.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const out = keygate.finish(s.io, a, &w.child, w.prep.request, w.prep.values, keygate.answer_limit_ms) catch keygate.Outcome{ .unknown = "spendmcp ran out of memory while waiting for keygate" };
        w.prep.deinit(s.gpa);
        s.write(a, switch (out) {
            .paid => .{ .at = s.now(), .event = .outcome, .id = w.id, .outcome = "paid" },
            .closed => .{ .at = s.now(), .event = .outcome, .id = w.id, .outcome = "closed" },
            .refused => |why| .{ .at = s.now(), .event = .outcome, .id = w.id, .outcome = "refused", .why = why },
            .unknown => |why| .{ .at = s.now(), .event = .outcome, .id = w.id, .outcome = "unknown", .why = why },
        }) catch {};
        {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            _ = s.waiting.remove(w.id);
        }
        s.gpa.free(w.id);
        s.gpa.destroy(w);
        _ = s.waiters.fetchSub(1, .acq_rel);
    }
};

/// The seven fields `spendmcp status ID --json` prints (harness reads
/// them, and shows the amount, payee and the rules it is outside when it
/// asks the owner about spend_checkout). `outside` is as of now while a
/// window can still be opened: what was opened since the request counts.
pub fn statusJson(s: *Server, a: Allocator, id: []const u8) !Result {
    const hit = switch (s.find(a, id)) {
        .ok => |x| x,
        .bad => |b| return b,
    };
    const r = hit.r;
    return .{ .text = try std.json.Stringify.valueAlloc(a, .{
        .id = r.id,
        .status = s.statusOf(r).word(),
        .payee = r.payee,
        .domain = r.domain,
        .amount = r.amount,
        .currency = r.currency,
        .outside = try s.outsideOf(a, r, hit.reqs),
    }, .{}) };
}

// ---- serve.lock: which spendmcp serves a state folder ----

/// serve.lock in `state`, made or taken over, its exclusive lock held for
/// as long as the file stays open (the server's life: the system lets go
/// of it when the process ends, however it ends), with `pid` in it after
/// its first byte (the one Windows locks). Null: another server holds it.
pub fn lockServe(io: Io, a: Allocator, state: []const u8, pid: u32) !?Io.File {
    const path = try std.fs.path.join(a, &.{ state, "serve.lock" });
    const f = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
    var tries: u32 = 0;
    while (!(f.tryLock(io, .exclusive) catch |e| {
        f.close(io);
        return e;
    })) : (tries += 1) {
        // a `spendmcp status` looks with a shared lock, for a moment
        if (tries >= 10) {
            f.close(io);
            return null;
        }
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    errdefer f.close(io);
    var b: [16]u8 = undefined;
    try f.setLength(io, 0);
    try f.writePositionalAll(io, std.fmt.bufPrint(&b, "\n{d}\n", .{pid}) catch unreachable, 0);
    return f;
}

/// The process id of the spendmcp server that holds serve.lock in
/// `state`; null: none does (0: one does, its id unreadable).
pub fn serving(io: Io, a: Allocator, state: []const u8) !?u32 {
    const path = try std.fs.path.join(a, &.{ state, "serve.lock" });
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer f.close(io);
    if (try f.tryLock(io, .shared)) {
        f.unlock(io);
        return null;
    }
    var b: [24]u8 = undefined;
    const n = f.readPositionalAll(io, &b, 1) catch 0;
    return std.fmt.parseInt(u32, std.mem.trim(u8, b[0..n], " \r\n"), 10) catch 0;
}

// ---- checkout-status: whether keygate's window is open ----

pub const Window = enum { open, none, unknown };

/// keygate's answer to `checkout status`, the keygate the rules name
/// (`keygate =`, else keygate on PATH): `open` (it says so), `none` (it
/// says so, or there is no keygate program to run), else `unknown` with
/// why. A rules file that is there but can't be read is `unknown`: which
/// keygate is not known.
pub fn checkoutStatus(s: *Server, a: Allocator) !struct { window: Window, why: []const u8 = "" } {
    var d: rules.Diag = .{};
    const program = if (rules.load(a, s.io, s.rules_path, &d)) |r| r.keygate else |e| blk: {
        if (e == error.BadRules and std.mem.startsWith(u8, d.what, "no rules file")) break :blk "keygate";
        return .{ .window = .unknown, .why = try std.fmt.allocPrint(a, "the rules file {s} can't be read ({s}{s}{s}), so which keygate is not known", .{ s.rules_path, @errorName(e), if (d.what.len > 0) ": " else "", d.what }) };
    };
    const r = std.process.run(a, s.io, .{
        .argv = &.{ program, "checkout", "status" },
        .environ_map = s.env,
        .stdout_limit = .limited(1 << 10),
        .stderr_limit = .limited(1 << 10),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
        .create_no_window = true,
    }) catch |e| switch (e) {
        error.FileNotFound => return .{ .window = .none },
        else => return .{ .window = .unknown, .why = try std.fmt.allocPrint(a, "keygate checkout status ({s}) could not be run: {s}", .{ program, @errorName(e) }) },
    };
    const said = std.mem.trim(u8, r.stdout, " \t\r\n");
    switch (r.term) {
        .exited => |code| {
            if (code == 0 and (std.mem.eql(u8, said, "open") or std.mem.startsWith(u8, said, "open "))) return .{ .window = .open };
            if (code == 1 and std.mem.eql(u8, said, "none")) return .{ .window = .none };
            return .{ .window = .unknown, .why = try std.fmt.allocPrint(a, "keygate checkout status ({s}) ended with {d} and said \"{s}\"", .{ program, code, try cut(a, said, 60) }) };
        },
        else => return .{ .window = .unknown, .why = try std.fmt.allocPrint(a, "keygate checkout status ({s}) did not end normally", .{program}) },
    }
}

pub fn serve(s: *Server) !void {
    // harness writes hand-over files here; only the owner may list it
    if (s.handoverDir(s.gpa)) |dir| {
        defer s.gpa.free(dir);
        Io.Dir.cwd().createDirPath(s.io, dir) catch {};
        if (@import("builtin").os.tag != .windows) if (Io.Dir.cwd().openDir(s.io, dir, .{ .iterate = true })) |d| {
            var dd = d;
            defer dd.close(s.io);
            dd.setPermissions(s.io, .fromMode(0o700)) catch {};
        } else |_| {};
    } else |_| {}
    // one server per state folder; held until this process ends
    const held = try lockServeWaiting(s);
    defer held.close(s.io);
    s.cleanHandovers("");
    const buf = try s.gpa.alloc(u8, 1 << 20);
    defer s.gpa.free(buf);
    var r = Io.File.stdin().reader(s.io, buf);
    try s.serveLines(&r.interface);
    // a checkout window still open: keygate's answer is not waited for (it
    // can take half an hour). The process ends here, before anything its
    // waiter uses is freed; the request's status reads unknown (see
    // keygate's log).
    if (s.pending() > 0) std.process.exit(0);
}

/// serve.lock, waited for up to 5 s (a server being ended lets go of it
/// as it ends); error.AnotherServer when another keeps it.
fn lockServeWaiting(s: *Server) !Io.File {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    Io.Dir.cwd().createDirPath(s.io, s.state) catch {};
    var waited: u32 = 0;
    while (true) : (waited += 1) {
        if (try lockServe(s.io, arena.allocator(), s.state, keygate.ownPid())) |f| return f;
        if (waited >= 25) return error.AnotherServer;
    }
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn err(a: Allocator, comptime fmt: []const u8, args: anytype) !Result {
    return .{ .text = try std.fmt.allocPrint(a, fmt, args), .is_error = true };
}

fn errNoFail(a: Allocator, comptime fmt: []const u8, args: anytype) Result {
    return .{ .text = std.fmt.allocPrint(a, fmt, args) catch "out of memory", .is_error = true };
}

/// At most `n` bytes of text the model gave, said back as one line, a
/// run of 12 digits or more left out.
fn cut(a: Allocator, v: []const u8, n: usize) ![]const u8 {
    var end = @min(v.len, n);
    // not in the middle of a character
    while (end > 0 and end < v.len and (v[end] & 0xc0) == 0x80) end -= 1;
    const c = try keygate.clean(a, v[0..end], &.{});
    return if (v.len <= n) c else std.fmt.allocPrint(a, "{s}...", .{c});
}

/// `r` and 8 lowercase hex digits.
pub fn isId(id: []const u8) bool {
    if (id.len != 9 or id[0] != 'r') return false;
    for (id[1..]) |c| if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

fn validUrl(u: []const u8) bool {
    if (u.len > 2048 or !std.ascii.startsWithIgnoreCase(u, "https://") or u.len <= "https://".len) return false;
    for (u) |c| if (c <= 0x20 or c == 0x7f) return false;
    return true;
}

/// "2026-12-18" as the second it starts (UTC).
fn dayStart(d: []const u8) ?i64 {
    if (d.len != 10 or d[4] != '-' or d[7] != '-') return null;
    const y = std.fmt.parseInt(u16, d[0..4], 10) catch return null;
    const m = std.fmt.parseInt(u8, d[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, d[8..10], 10) catch return null;
    if (y < 1970 or m < 1 or m > 12 or day < 1) return null;
    const ep = std.time.epoch;
    if (day > ep.getDaysInMonth(y, @fromBackingInt(@intCast(m)))) return null;
    var days: i64 = 0;
    var yy: u16 = 1970;
    while (yy < y) : (yy += 1) days += ep.getDaysInYear(yy);
    var mm: u8 = 1;
    while (mm < m) : (mm += 1) days += ep.getDaysInMonth(y, @fromBackingInt(@intCast(mm)));
    return (days + day - 1) * 86_400;
}

pub fn dayTime(a: Allocator, t: i64) ![]const u8 {
    const secs: u64 = @intCast(@max(0, t));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{ yd.year, md.month.numeric(), md.day_index + 1, (secs / 3600) % 24, (secs / 60) % 60 });
}

// ---- the tools' declarations ----

pub const tool_names = [_][]const u8{ "spend_request", "spend_checkout", "spend_status", "spend_list" };
const tool_fields = [_][]const []const u8{
    &.{ "payee", "domain", "amount", "currency", "reason", "items", "reference" },
    &.{ "id", "url" },
    &.{"id"},
    &.{"since"},
};

const reads = "\"annotations\":{\"readOnlyHint\":true,\"openWorldHint\":false}";
const id_prop = "\"id\":{\"type\":\"string\",\"description\":\"The request's id from spend_request: r and 8 hex digits\"}";

const tools_json = "{\"tools\":[" ++
    tool("spend_request", "Records a purchase to make: the shop's name and domain, the amount and currency, and what it is for. Answers the request's id and which of the owner's rules it is outside, if any (not on your payees list, over your budget per payment, over your monthly budget). Being outside a rule doesn't block it: the owner is asked before the checkout window opens, and harness's question names the amount, the payee and those rules. Changes only spendmcp's record; pays nothing.", "{\"type\":\"object\",\"properties\":{" ++
        "\"payee\":{\"type\":\"string\",\"description\":\"The shop's name\"}," ++
        "\"domain\":{\"type\":\"string\",\"description\":\"The shop's domain, like shop.example\"}," ++
        "\"amount\":{\"type\":\"string\",\"description\":\"The total as a decimal, like 42.50; at most the currency's decimals (none for JPY)\"}," ++
        "\"currency\":{\"type\":\"string\",\"enum\":[\"EUR\",\"USD\",\"GBP\",\"PLN\",\"CHF\",\"CZK\",\"SEK\",\"NOK\",\"DKK\",\"HUF\",\"RON\",\"BGN\",\"JPY\",\"CAD\",\"AUD\"]}," ++
        "\"reason\":{\"type\":\"string\",\"description\":\"What the purchase is for\"}," ++
        "\"items\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"What is in the cart\"}," ++
        "\"reference\":{\"type\":\"string\",\"description\":\"An order or cart number, if the shop gave one\"}" ++
        "},\"required\":[\"payee\",\"domain\",\"amount\",\"currency\",\"reason\"]}", reads) ++ "," ++
    tool("spend_checkout", "Opens keygate's checkout window on this computer for request id at url, the shop's checkout page (https, on the request's domain). The owner is asked first (harness's question names the amount, the payee and the rules the request is outside). keygate checks the card's limits and fills the card on the shop's page; the owner compares the total, presses the shop's Pay button and answers the bank's check. Nothing is paid without the owner. Cookies handed over for the request are passed to the window, and their file is deleted. Answers opened at once; spend_status tells the outcome. One window at a time.", "{\"type\":\"object\",\"properties\":{" ++ id_prop ++ ",\"url\":{\"type\":\"string\",\"description\":\"The shop's checkout page, https\"}},\"required\":[\"id\",\"url\"]}", "\"annotations\":{\"readOnlyHint\":false,\"destructiveHint\":false,\"openWorldHint\":true},\"_meta\":{\"anthropic/requiresUserInteraction\":true}") ++ "," ++
    tool("spend_status", "A request's status: waiting (no checkout yet), open (its checkout window is open), paid (the owner pressed Pay and the page left the checkout; not a receipt), closed (the window closed otherwise), refused (keygate refused it, with why), or unknown (see keygate's log) when spendmcp stopped while the window was open. With the payee, domain, amount and the card's name.", "{\"type\":\"object\",\"properties\":{" ++ id_prop ++ "},\"required\":[\"id\"]}", reads) ++ "," ++
    tool("spend_list", "The requests in the record, oldest first (the latest 200), each with its status, payee, domain, amount and time.", "{\"type\":\"object\",\"properties\":{\"since\":{\"type\":\"string\",\"description\":\"Only requests made on this day (UTC) or later: YYYY-MM-DD\"}}}", reads) ++
    "]}";

fn tool(comptime name: []const u8, comptime desc: []const u8, comptime schema: []const u8, comptime ann: []const u8) []const u8 {
    return "{\"name\":\"" ++ name ++ "\",\"description\":\"" ++ desc ++ "\",\"inputSchema\":" ++ schema ++ "," ++ ann ++ "}";
}

// ---- tests ----

const tt = std.testing;

const T = struct {
    arena: std.heap.ArenaAllocator,
    tmp: tt.TmpDir,
    dir: []const u8,
    env: std.process.Environ.Map,
    s: Server,
    out: std.ArrayList(u8) = .empty,
    n: u32 = 0,

    /// A state folder of its own, with `rules_text` as its spend.ini.
    fn init(t: *T, rules_text: []const u8) !void {
        t.arena = .init(tt.allocator);
        t.tmp = tt.tmpDir(.{});
        const a = t.arena.allocator();
        t.dir = try t.tmp.dir.realPathFileAlloc(tt.io, ".", a);
        try t.tmp.dir.writeFile(tt.io, .{ .sub_path = "spend.ini", .data = rules_text });
        t.env = .init(a);
        try t.env.put("STANDIN_KEYGATE_MS", "300");
        try t.env.put("STANDIN_KEYGATE_STDIN", try std.fs.path.join(a, &.{ t.dir, "keygate-stdin.txt" }));
        t.out = .empty;
        t.n = 0;
        t.s = .{ .gpa = tt.allocator, .io = tt.io, .state = t.dir, .rules_path = try std.fs.path.join(a, &.{ t.dir, "spend.ini" }), .captured = &t.out, .env = &t.env };
    }

    fn deinit(t: *T) void {
        // the waiters first: they write to the state folder
        var waited: u32 = 0;
        while (t.s.pending() > 0 and waited < 10_000) : (waited += 20) tt.io.sleep(.fromMilliseconds(20), .awake) catch {};
        t.s.deinit();
        t.out.deinit(tt.allocator);
        t.tmp.cleanup();
        t.arena.deinit();
    }

    const Got = struct { text: []const u8, err: bool, v: ?jv.Value };

    fn call(t: *T, name: []const u8, args: []const u8) !Got {
        const a = t.arena.allocator();
        t.n += 1;
        t.out.clearRetainingCapacity();
        try t.s.handleLine(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{s}}}}}", .{ t.n, name, args }));
        const v = jv.parse(a, try a.dupe(u8, t.out.items)) orelse return error.NoAnswer;
        const res = jv.get(v, "result") orelse return error.NoAnswer;
        const text = try a.dupe(u8, jv.str(jv.at(res, &.{ "content", "0", "text" })) orelse "");
        return .{ .text = text, .err = jv.boolean(jv.get(res, "isError")) orelse false, .v = jv.parse(a, text) };
    }

    fn status(t: *T, id: []const u8) ![]const u8 {
        const g = try t.call("spend_status", try std.fmt.allocPrint(t.arena.allocator(), "{{\"id\":\"{s}\"}}", .{id}));
        return jv.str(jv.get(g.v, "status")) orelse g.text;
    }

    fn file(t: *T, name: []const u8) []const u8 {
        return t.tmp.dir.readFileAlloc(tt.io, name, t.arena.allocator(), .limited(1 << 20)) catch "";
    }
};

fn expectIn(text: []const u8, want: []const u8) !void {
    if (std.mem.indexOf(u8, text, want) == null) {
        std.debug.print("\n--- wanted ---\n{s}\n--- in ---\n{s}\n", .{ want, text });
        return error.TestExpectedIn;
    }
}

const req_42 = "{\"payee\":\"Shop\",\"domain\":\"shop.example\",\"amount\":\"42.5\",\"currency\":\"EUR\",\"reason\":\"socks\",\"items\":[\"socks\"]}";

test "tools_list_has_the_four_tools_with_their_declarations" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = jv.parse(a, tools_json).?;
    const list = jv.arr(jv.get(v, "tools")).?;
    const want = [_]struct { name: []const u8, ro: bool, ask: bool, required: []const []const u8 }{
        .{ .name = "spend_request", .ro = true, .ask = false, .required = &.{ "payee", "domain", "amount", "currency", "reason" } },
        .{ .name = "spend_checkout", .ro = false, .ask = true, .required = &.{ "id", "url" } },
        .{ .name = "spend_status", .ro = true, .ask = false, .required = &.{"id"} },
        .{ .name = "spend_list", .ro = true, .ask = false, .required = &.{} },
    };
    try tt.expectEqual(want.len, list.len);
    try tt.expectEqual(want.len, tool_names.len);
    for (want, list, tool_names) |w, t, n| {
        try tt.expectEqualStrings(w.name, jv.str(jv.get(t, "name")).?);
        try tt.expectEqualStrings(w.name, n);
        try tt.expectEqual(w.ro, jv.boolean(jv.at(t, &.{ "annotations", "readOnlyHint" })).?);
        try tt.expectEqual(w.ask, jv.boolean(jv.at(t, &.{ "_meta", "anthropic/requiresUserInteraction" })) orelse false);
        const req = jv.arr(jv.at(t, &.{ "inputSchema", "required" })) orelse &.{};
        try tt.expectEqual(w.required.len, req.len);
        for (w.required, req) |x, y| try tt.expectEqualStrings(x, jv.str(y).?);
    }
}

test "initialize_and_tools_list_over_mcp" {
    var t: T = undefined;
    try t.init("card = shop\n");
    defer t.deinit();
    try t.s.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}");
    try expectIn(t.out.items, "\"name\":\"spendmcp\"");
    try expectIn(t.out.items, "\"protocolVersion\":\"2025-06-18\"");
    t.out.clearRetainingCapacity();
    try t.s.handleLine("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    try tt.expectEqual(0, t.out.items.len);
    try t.s.handleLine("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}");
    try expectIn(t.out.items, "\"name\":\"spend_checkout\"");
}

test "a_request_is_recorded_with_the_rules_it_is_outside" {
    var t: T = undefined;
    try t.init("card = shop\npayees = shop.example\nbudget_per_payment = 40 EUR\nbudget_per_month = 100 EUR\n");
    defer t.deinit();
    const g = try t.call("spend_request", req_42);
    try tt.expect(!g.err);
    const id = jv.str(jv.get(g.v, "id")).?;
    try tt.expectEqual(9, id.len);
    try tt.expect(isId(id));
    const out = jv.arr(jv.get(g.v, "outside")).?;
    try tt.expectEqual(1, out.len);
    try tt.expectEqualStrings("over your budget per payment", jv.str(out[0]).?);
    // the amount in the currency's decimals
    const st = try t.call("spend_status", try std.fmt.allocPrint(t.arena.allocator(), "{{\"id\":\"{s}\"}}", .{id}));
    try tt.expectEqualStrings("waiting", jv.str(jv.get(st.v, "status")).?);
    try tt.expectEqualStrings("42.50", jv.str(jv.get(st.v, "amount")).?);
    try tt.expectEqualStrings("shop.example", jv.str(jv.get(st.v, "domain")).?);
    try expectIn(t.file("record.jsonl"), "\"event\":\"request\"");
    // another shop, another currency
    const g2 = try t.call("spend_request", "{\"payee\":\"B\",\"domain\":\"B.Example\",\"amount\":\"5\",\"currency\":\"usd\",\"reason\":\"a book\",\"reference\":\"order 7\"}");
    const out2 = jv.arr(jv.get(g2.v, "outside")).?;
    try tt.expectEqual(3, out2.len);
    try tt.expectEqualStrings("not on your payees list", jv.str(out2[0]).?);
    const list = try t.call("spend_list", "{}");
    try tt.expectEqual(2, jv.arr(jv.get(list.v, "requests")).?.len);
    try tt.expectEqual(0, jv.arr(jv.get((try t.call("spend_list", "{\"since\":\"2999-01-01\"}")).v, "requests")).?.len);
    try tt.expect((try t.call("spend_list", "{\"since\":\"yesterday\"}")).err);
}

test "requests_spendmcp_refuses" {
    var t: T = undefined;
    try t.init("card = shop\n");
    defer t.deinit();
    const Bad = struct { args: []const u8, want: []const u8 };
    for ([_]Bad{
        .{ .args = "{\"payee\":\"S\",\"domain\":\"shop.example\",\"amount\":\"0\",\"currency\":\"EUR\",\"reason\":\"x\"}", .want = "not a positive decimal" },
        .{ .args = "{\"payee\":\"S\",\"domain\":\"shop.example\",\"amount\":\"12.345\",\"currency\":\"EUR\",\"reason\":\"x\"}", .want = "at most 2 decimals" },
        .{ .args = "{\"payee\":\"S\",\"domain\":\"shop.example\",\"amount\":\"-5\",\"currency\":\"EUR\",\"reason\":\"x\"}", .want = "not a positive decimal" },
        .{ .args = "{\"payee\":\"S\",\"domain\":\"shop.example\",\"amount\":\"5\",\"currency\":\"XXX\",\"reason\":\"x\"}", .want = "currency XXX" },
        .{ .args = "{\"payee\":\"S\",\"domain\":\"shop.example\",\"amount\":5,\"currency\":\"EUR\",\"reason\":\"x\"}", .want = "amount" },
        .{ .args = "{\"payee\":\"S\",\"domain\":\"127.0.0.1\",\"amount\":\"5\",\"currency\":\"EUR\",\"reason\":\"x\"}", .want = "domain" },
        .{ .args = "{\"payee\":\"S\",\"domain\":\"shop.example\",\"amount\":\"5\",\"currency\":\"EUR\"}", .want = "reason" },
        .{ .args = "{\"payee\":\"S\",\"domain\":\"shop.example\",\"amount\":\"5\",\"currency\":\"EUR\",\"reason\":\"x\",\"card\":\"4242424242424242\"}", .want = "no field card" },
        .{ .args = "{\"payee\":\"S\",\"domain\":\"shop.example\",\"amount\":\"5\",\"currency\":\"EUR\",\"reason\":\"x\",\"4242 4242 4242 4242\":1}", .want = "no field [digits left out]" },
    }) |b| {
        const g = try t.call("spend_request", b.args);
        try tt.expect(g.err);
        try expectIn(g.text, b.want);
        // the card number given is said back nowhere
        try tt.expect(std.mem.indexOf(u8, g.text, "4242424242424242") == null);
    }
    try tt.expectEqualStrings("", t.file("record.jsonl"));
    try tt.expect((try t.call("spend_status", "{\"id\":\"r00000000\"}")).err);
    try tt.expect((try t.call("spend_status", "{\"id\":\"../x\"}")).err);
    try expectIn((try t.call("spend_pay", "{}")).text, "no tool called spend_pay");
}

test "no_rules_file_no_request" {
    var t: T = undefined;
    try t.init("card = shop\n");
    defer t.deinit();
    try t.tmp.dir.deleteFile(tt.io, "spend.ini");
    const g = try t.call("spend_request", req_42);
    try tt.expect(g.err);
    try expectIn(g.text, "no rules file at ");
}

test "a_checkout_through_the_stand_in_open_then_paid_and_the_handover_used_once" {
    var t: T = undefined;
    const standin = @import("test_options").standin;
    const text = try std.fmt.allocPrint(tt.allocator, "card = shop\nkeygate = {s}\n", .{standin});
    defer tt.allocator.free(text);
    try t.init(text);
    defer t.deinit();
    const a = t.arena.allocator();
    const id = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    try t.tmp.dir.createDirPath(tt.io, "handover");
    const hname = try std.fmt.allocPrint(a, "handover/{s}.json", .{id});
    try t.tmp.dir.writeFile(tt.io, .{ .sub_path = hname, .data = "[{\"name\":\"sid\",\"value\":\"cookie-secret-77\",\"domain\":\".shop.example\",\"path\":\"/\",\"secure\":true,\"httpOnly\":true,\"expires\":-1,\"session\":true}]", .flags = .{ .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) } });

    try tt.expect((try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"http://shop.example/c\"}}", .{id}))).err);
    const g = try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/checkout\"}}", .{id}));
    try tt.expect(!g.err);
    try tt.expectEqualStrings("opened", jv.str(jv.get(g.v, "status")).?);
    try tt.expectEqual(1, jv.int(jv.get(g.v, "cookies")).?);
    try tt.expectEqualStrings("open", try t.status(id));
    // the file is gone once read
    try tt.expectError(error.FileNotFound, t.tmp.dir.statFile(tt.io, hname, .{}));
    // a second while it is open: refused
    const again = try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/checkout\"}}", .{id}));
    try tt.expect(again.err);
    try expectIn(again.text, "open");
    var waited: u32 = 0;
    while (t.s.pending() > 0 and waited < 10_000) : (waited += 20) try tt.io.sleep(.fromMilliseconds(20), .awake);
    try tt.expectEqualStrings("paid", try t.status(id));
    // keygate got the request with the cookie; the record and answers never have it
    const got = t.file("keygate-stdin.txt");
    try expectIn(got, "\"card\":\"shop\",\"payee_domain\":\"shop.example\",\"amount\":\"42.50\",\"currency\":\"EUR\",\"url\":\"https://shop.example/checkout\",\"cookies\":[");
    try expectIn(got, "cookie-secret-77");
    const rec = t.file("record.jsonl");
    try expectIn(rec, "\"event\":\"outcome\"");
    try expectIn(rec, "\"cookies\":1");
    try tt.expect(std.mem.indexOf(u8, rec, "cookie-secret-77") == null);
    try tt.expect(std.mem.indexOf(u8, t.out.items, "cookie-secret-77") == null);
    // paid: no second checkout
    const paid = try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/checkout\"}}", .{id}));
    try tt.expect(paid.err);
    try expectIn(paid.text, "paid");
}

test "keygate_refusing_and_keygate_missing" {
    var t: T = undefined;
    const standin = @import("test_options").standin;
    const text = try std.fmt.allocPrint(tt.allocator, "card = shop\nkeygate = {s}\n", .{standin});
    defer tt.allocator.free(text);
    try t.init(text);
    defer t.deinit();
    const a = t.arena.allocator();
    try t.env.put("STANDIN_KEYGATE_ANSWER", "{\"ok\":false,\"why\":\"the amount is over the card's max_per_payment\"}");
    try t.env.put("STANDIN_KEYGATE_MS", "0");
    const id = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    const co = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/checkout\"}}", .{id});
    try tt.expect(!(try t.call("spend_checkout", co)).err);
    var waited: u32 = 0;
    while (t.s.pending() > 0 and waited < 10_000) : (waited += 20) try tt.io.sleep(.fromMilliseconds(20), .awake);
    const st = try t.call("spend_status", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{id}));
    try tt.expectEqualStrings("refused", jv.str(jv.get(st.v, "status")).?);
    try tt.expectEqualStrings("the amount is over the card's max_per_payment", jv.str(jv.get(st.v, "why")).?);
    // refused: it may be tried again; with no keygate there, refused at once
    try t.tmp.dir.writeFile(tt.io, .{ .sub_path = "spend.ini", .data = "card = shop\nkeygate = /no/such/keygate\n" });
    const g = try t.call("spend_checkout", co);
    try tt.expect(g.err);
    try expectIn(g.text, "keygate (/no/such/keygate) can't be run");
    try tt.expectEqualStrings("refused", try t.status(id));
}

test "a_checkout_left_without_an_outcome_after_a_restart_is_unknown" {
    var t: T = undefined;
    try t.init("card = shop\n");
    defer t.deinit();
    const a = t.arena.allocator();
    const id = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    // a checkout line written by a spendmcp that is gone (pid 0: no process)
    const path = try std.fs.path.join(a, &.{ t.dir, "record.jsonl" });
    try record.append(tt.io, path, try record.line(a, .{ .at = 1, .event = .checkout, .id = id, .card = "shop", .pid = 0 }));
    try tt.expectEqualStrings("unknown (see keygate's log)", try t.status(id));
    // the CLI's --json: the seven fields, the rules it is outside among them
    const j = try statusJson(&t.s, a, id);
    const v = jv.parse(a, j.text).?;
    try tt.expectEqual(7, v.object.count());
    for ([_][]const u8{ "id", "status", "payee", "domain", "amount", "currency", "outside" }) |k| try tt.expect(jv.get(v, k) != null);
    try tt.expectEqual(0, jv.arr(jv.get(v, "outside")).?.len);
}

test "status_json_names_the_rules_a_request_is_outside" {
    var t: T = undefined;
    try t.init("card = shop\npayees = other.example\nbudget_per_payment = 10 EUR\n");
    defer t.deinit();
    const a = t.arena.allocator();
    const id = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    const v = jv.parse(a, (try statusJson(&t.s, a, id)).text).?;
    const out = jv.arr(jv.get(v, "outside")).?;
    try tt.expectEqual(2, out.len);
    try tt.expectEqualStrings("not on your payees list", jv.str(out[0]).?);
    try tt.expectEqualStrings("over your budget per payment", jv.str(out[1]).?);
}

test "a_checkout_line_of_another_spendmcp_whose_pid_is_running_but_no_server_holds_serve_lock_is_unknown" {
    var t: T = undefined;
    try t.init("card = shop\n");
    defer t.deinit();
    const a = t.arena.allocator();
    const id = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    // pid 1 is always running (a process id reused since, as far as spendmcp can tell)
    const path = try std.fs.path.join(a, &.{ t.dir, "record.jsonl" });
    try record.append(tt.io, path, try record.line(a, .{ .at = 1, .event = .checkout, .id = id, .card = "shop", .pid = 1 }));
    try tt.expectEqualStrings("unknown (see keygate's log)", try t.status(id));
}


test "a_checkout_line_of_another_spendmcp_is_open_while_that_server_holds_serve_lock" {
    var t: T = undefined;
    try t.init("card = shop\n");
    defer t.deinit();
    const a = t.arena.allocator();
    const id = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    const path = try std.fs.path.join(a, &.{ t.dir, "record.jsonl" });
    try record.append(tt.io, path, try record.line(a, .{ .at = 1, .event = .checkout, .id = id, .card = "shop", .pid = 4242 }));
    // a server (here the test, as spendmcp 4242 would) holding serve.lock
    var held = (try lockServe(tt.io, a, t.dir, 4242)).?;
    try tt.expectEqualStrings("open", try t.status(id));
    // a second server on the same state folder can't take it
    try tt.expectEqual(null, try lockServe(tt.io, a, t.dir, 4343));
    // another server holds it: not the one that wrote the line
    held.close(tt.io);
    var other = (try lockServe(tt.io, a, t.dir, 4343)).?;
    try tt.expectEqualStrings("unknown (see keygate's log)", try t.status(id));
    other.close(tt.io);
    try tt.expectEqualStrings("unknown (see keygate's log)", try t.status(id));
}

test "checkout_status_asks_the_configured_keygate_only_none_or_no_keygate_is_none" {
    const standin = @import("test_options").standin;
    var t: T = undefined;
    const text = try std.fmt.allocPrint(tt.allocator, "card = shop\nkeygate = {s}\n", .{standin});
    defer tt.allocator.free(text);
    try t.init(text);
    defer t.deinit();
    const a = t.arena.allocator();
    try tt.expectEqual(Window.none, (try checkoutStatus(&t.s, a)).window);
    try t.env.put("STANDIN_KEYGATE_STATUS", "open");
    try tt.expectEqual(Window.open, (try checkoutStatus(&t.s, a)).window);
    // anything else: it can't be told
    try t.env.put("STANDIN_KEYGATE_STATUS", "broken");
    const b = try checkoutStatus(&t.s, a);
    try tt.expectEqual(Window.unknown, b.window);
    try expectIn(b.why, "keygate checkout status");
    // no keygate program at all: no window can be open through it
    try t.tmp.dir.writeFile(tt.io, .{ .sub_path = "spend.ini", .data = "card = shop\nkeygate = /no/such/keygate\n" });
    try tt.expectEqual(Window.none, (try checkoutStatus(&t.s, a)).window);
    // a rules file that can't be read: it can't be told which keygate
    try t.tmp.dir.writeFile(tt.io, .{ .sub_path = "spend.ini", .data = "card = shop\nbogus line\n" });
    try tt.expectEqual(Window.unknown, (try checkoutStatus(&t.s, a)).window);
}

fn waitAll(t: *T) !void {
    var waited: u32 = 0;
    while (t.s.pending() > 0 and waited < 10_000) : (waited += 20) try tt.io.sleep(.fromMilliseconds(20), .awake);
}

test "audit_outside_is_recomputed_when_the_owner_is_asked_and_recorded_at_checkout" {
    var t: T = undefined;
    const standin = @import("test_options").standin;
    const text = try std.fmt.allocPrint(tt.allocator, "card = shop\nkeygate = {s}\nbudget_per_month = 100 EUR\n", .{standin});
    defer tt.allocator.free(text);
    try t.init(text);
    defer t.deinit();
    const a = t.arena.allocator();
    try t.env.put("STANDIN_KEYGATE_MS", "0");
    const req90 = "{\"payee\":\"Shop\",\"domain\":\"shop.example\",\"amount\":\"90\",\"currency\":\"EUR\",\"reason\":\"socks\"}";
    const r1 = try t.call("spend_request", req90);
    const r2 = try t.call("spend_request", req90);
    try tt.expectEqual(0, jv.arr(jv.get(r1.v, "outside")).?.len);
    try tt.expectEqual(0, jv.arr(jv.get(r2.v, "outside")).?.len);
    const id1 = jv.str(jv.get(r1.v, "id")).?;
    const id2 = jv.str(jv.get(r2.v, "id")).?;
    try tt.expect(!(try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/c\"}}", .{id1}))).err);
    try waitAll(&t);
    // 90 opened this month: the second 90 is over the 100 budget now
    const v = jv.parse(a, (try statusJson(&t.s, a, id2)).text).?;
    try tt.expectEqualStrings("over your monthly budget", jv.str(jv.arr(jv.get(v, "outside")).?[0]).?);
    const st = try t.call("spend_status", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{id2}));
    try tt.expectEqual(1, jv.arr(jv.get(st.v, "outside")).?.len);
    // the first, paid: within the rules when its window opened
    const v1 = jv.parse(a, (try statusJson(&t.s, a, id1)).text).?;
    try tt.expectEqual(0, jv.arr(jv.get(v1, "outside")).?.len);
    // the second's window: the checkout line has the rules it is outside
    try tt.expect(!(try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/c\"}}", .{id2}))).err);
    try waitAll(&t);
    try expectIn(t.file("record.jsonl"), try std.fmt.allocPrint(a, "\"event\":\"checkout\",\"id\":\"{s}\",\"outside\":[\"over your monthly budget\"]", .{id2}));
}

test "audit_a_request_tried_again_counts_its_own_amount_once" {
    var t: T = undefined;
    const standin = @import("test_options").standin;
    const text = try std.fmt.allocPrint(tt.allocator, "card = shop\nkeygate = {s}\nbudget_per_month = 100 EUR\n", .{standin});
    defer tt.allocator.free(text);
    try t.init(text);
    defer t.deinit();
    const a = t.arena.allocator();
    try t.env.put("STANDIN_KEYGATE_MS", "0");
    try t.env.put("STANDIN_KEYGATE_ANSWER", "{\"ok\":true,\"outcome\":\"closed\"}");
    const id = jv.str(jv.get((try t.call("spend_request", "{\"payee\":\"Shop\",\"domain\":\"shop.example\",\"amount\":\"60\",\"currency\":\"EUR\",\"reason\":\"x\"}")).v, "id")).?;
    try tt.expect(!(try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/c\"}}", .{id}))).err);
    try waitAll(&t);
    try tt.expectEqualStrings("closed", try t.status(id));
    const v = jv.parse(a, (try statusJson(&t.s, a, id)).text).?;
    try tt.expectEqual(0, jv.arr(jv.get(v, "outside")).?.len);
}

test "audit_keygate_without_a_clear_answer_is_unknown_and_its_window_counts" {
    var t: T = undefined;
    const standin = @import("test_options").standin;
    const text = try std.fmt.allocPrint(tt.allocator, "card = shop\nkeygate = {s}\nbudget_per_month = 100 EUR\n", .{standin});
    defer tt.allocator.free(text);
    try t.init(text);
    defer t.deinit();
    const a = t.arena.allocator();
    try t.env.put("STANDIN_KEYGATE_MS", "0");
    try t.env.put("STANDIN_KEYGATE_ANSWER", "not keygate's kind of answer");
    const id = jv.str(jv.get((try t.call("spend_request", "{\"payee\":\"Shop\",\"domain\":\"shop.example\",\"amount\":\"60\",\"currency\":\"EUR\",\"reason\":\"x\"}")).v, "id")).?;
    const co = try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/c\"}}", .{id});
    try tt.expect(!(try t.call("spend_checkout", co)).err);
    try waitAll(&t);
    try tt.expectEqualStrings("unknown (see keygate's log)", try t.status(id));
    const again = try t.call("spend_checkout", co);
    try tt.expect(again.err);
    try expectIn(again.text, "no clear outcome");
    // its 60 counts: another 60 is over the 100 budget
    const g = try t.call("spend_request", "{\"payee\":\"Shop\",\"domain\":\"shop.example\",\"amount\":\"60\",\"currency\":\"EUR\",\"reason\":\"y\"}");
    try tt.expectEqualStrings("over your monthly budget", jv.str(jv.arr(jv.get(g.v, "outside")).?[0]).?);
}

test "audit_text_said_back_is_cut_at_a_character_boundary" {
    var arena = std.heap.ArenaAllocator.init(tt.allocator);
    defer arena.deinit();
    const c = try cut(arena.allocator(), "EUR\u{e9}\u{e9}\u{e9}", 8);
    try tt.expect(std.unicode.utf8ValidateSlice(c));
    try tt.expectEqualStrings("EUR\u{e9}\u{e9}...", c);
}

test "audit_handover_files_nobody_will_use_are_deleted" {
    var t: T = undefined;
    try t.init("card = shop\n");
    defer t.deinit();
    const a = t.arena.allocator();
    const waiting = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    const paid = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    const path = try std.fs.path.join(a, &.{ t.dir, "record.jsonl" });
    try record.append(tt.io, path, try record.line(a, .{ .at = 1, .event = .checkout, .id = paid, .card = "shop", .pid = 0 }));
    try record.append(tt.io, path, try record.line(a, .{ .at = 2, .event = .outcome, .id = paid, .outcome = "paid" }));
    try t.tmp.dir.createDirPath(tt.io, "handover");
    const names = [_][]const u8{ try std.fmt.allocPrint(a, "handover/{s}.json", .{waiting}), try std.fmt.allocPrint(a, "handover/{s}.json", .{paid}), "handover/r0badbad0.json", "handover/notes.txt" };
    for (names) |n| try t.tmp.dir.writeFile(tt.io, .{ .sub_path = n, .data = "[]" });
    t.s.cleanHandovers("");
    _ = try t.tmp.dir.statFile(tt.io, names[0], .{});
    for (names[1..]) |n| try tt.expectError(error.FileNotFound, t.tmp.dir.statFile(tt.io, n, .{}));
    // an hour later the waiting one's file goes too
    t.s.fixed_now = @as(i64, @intCast(@divFloor(Io.Clock.real.now(tt.io).nanoseconds, std.time.ns_per_s))) + 7200;
    t.s.cleanHandovers(waiting);
    _ = try t.tmp.dir.statFile(tt.io, names[0], .{});
    t.s.cleanHandovers("");
    try tt.expectError(error.FileNotFound, t.tmp.dir.statFile(tt.io, names[0], .{}));
    // a checkout refused early drops the file handed over for it
    t.s.fixed_now = null;
    try t.tmp.dir.writeFile(tt.io, .{ .sub_path = names[1], .data = "[]" });
    const g = try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/c\"}}", .{paid}));
    try tt.expect(g.err);
    try tt.expectError(error.FileNotFound, t.tmp.dir.statFile(tt.io, names[1], .{}));
}

test "audit_handover_cleanup_leaves_a_linked_folder_alone" {
    var t: T = undefined;
    try t.init("card = shop\n");
    defer t.deinit();
    const a = t.arena.allocator();
    try t.tmp.dir.createDirPath(tt.io, "elsewhere");
    for ([_][]const u8{ "elsewhere/r0badbad0.json", "elsewhere/notes.txt" }) |n| try t.tmp.dir.writeFile(tt.io, .{ .sub_path = n, .data = "mine" });
    const real = try std.fs.path.join(a, &.{ t.dir, "elsewhere" });
    const link = try std.fs.path.join(a, &.{ t.dir, "handover" });
    if (@import("builtin").os.tag == .windows) {
        // a junction: no privilege needed to make one
        var child = try std.process.spawn(tt.io, .{ .argv = &.{ "cmd.exe", "/c", "mklink", "/J", link, real }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .create_no_window = true });
        const term = try child.wait(tt.io);
        if (!(term == .exited and term.exited == 0)) return error.SkipZigTest;
    } else try t.tmp.dir.symLink(tt.io, real, "handover", .{ .is_directory = true });
    t.s.cleanHandovers("");
    for ([_][]const u8{ "elsewhere/r0badbad0.json", "elsewhere/notes.txt" }) |n| try tt.expectEqualStrings("mine", try t.tmp.dir.readFileAlloc(tt.io, n, a, .limited(16)));
    // a file in its place: nothing done either
    if (@import("builtin").os.tag == .windows) try t.tmp.dir.deleteDir(tt.io, "handover") else try t.tmp.dir.deleteFile(tt.io, "handover");
    try t.tmp.dir.writeFile(tt.io, .{ .sub_path = "handover", .data = "a file" });
    t.s.cleanHandovers("");
    try tt.expectEqualStrings("a file", try t.tmp.dir.readFileAlloc(tt.io, "handover", a, .limited(16)));
}

test "audit_handover_cleanup_leaves_a_temp_file_being_written" {
    var t: T = undefined;
    try t.init("card = shop\n");
    defer t.deinit();
    const id = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    try t.tmp.dir.createDirPath(tt.io, "handover");
    const name = try std.fmt.allocPrint(t.arena.allocator(), "handover/.{s}.json.0123456789abcdef", .{id});
    try t.tmp.dir.writeFile(tt.io, .{ .sub_path = name, .data = "[]" });
    // harness is between writing and renaming it: left
    t.s.cleanHandovers("");
    _ = try t.tmp.dir.statFile(tt.io, name, .{});
    // a minute later it is a leftover: deleted
    t.s.fixed_now = @as(i64, @intCast(@divFloor(Io.Clock.real.now(tt.io).nanoseconds, std.time.ns_per_s))) + 61;
    t.s.cleanHandovers("");
    try tt.expectError(error.FileNotFound, t.tmp.dir.statFile(tt.io, name, .{}));
}

test "audit_a_line_longer_than_the_buffer_is_answered_and_serving_goes_on" {
    var t: T = undefined;
    try t.init("card = shop\n");
    defer t.deinit();
    const pad: [200]u8 = @splat('x');
    var buf: [64]u8 = undefined;
    var r: std.testing.Reader = .init(&buf, &.{
        .{ .buffer = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\",\"params\":{\"pad\":\"" ++ &pad ++ "\"}}\n" },
        .{ .buffer = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}\n" },
    });
    try t.s.serveLines(&r.interface);
    try expectIn(t.out.items, "-32700");
    try expectIn(t.out.items, "\"id\":2,\"result\":{}");
}

test "audit_a_checkout_and_a_status_read_the_record_once" {
    var t: T = undefined;
    const standin = @import("test_options").standin;
    const text = try std.fmt.allocPrint(tt.allocator, "card = shop\nkeygate = {s}\nbudget_per_month = 100 EUR\n", .{standin});
    defer tt.allocator.free(text);
    try t.init(text);
    defer t.deinit();
    const a = t.arena.allocator();
    const id = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    try t.tmp.dir.createDirPath(tt.io, "handover");
    t.s.loads = 0;
    _ = try t.call("spend_status", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{id}));
    try tt.expectEqual(1, t.s.loads);
    t.s.loads = 0;
    var ar: std.heap.ArenaAllocator = .init(tt.allocator);
    defer ar.deinit();
    _ = try statusJson(&t.s, ar.allocator(), id);
    try tt.expectEqual(1, t.s.loads);
    t.s.loads = 0;
    const g = try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/checkout\"}}", .{id}));
    try tt.expect(!g.err);
    // the checkout line's outside is as the status said before it
    try tt.expectEqual(1, t.s.loads);
}

test "audit_a_checkout_through_a_linked_handover_folder_reads_and_deletes_nothing_there" {
    var t: T = undefined;
    const standin = @import("test_options").standin;
    const text = try std.fmt.allocPrint(tt.allocator, "card = shop\nkeygate = {s}\n", .{standin});
    defer tt.allocator.free(text);
    try t.init(text);
    defer t.deinit();
    const a = t.arena.allocator();
    const id = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    const paid = jv.str(jv.get((try t.call("spend_request", req_42)).v, "id")).?;
    const path = try std.fs.path.join(a, &.{ t.dir, "record.jsonl" });
    try record.append(tt.io, path, try record.line(a, .{ .at = 1, .event = .checkout, .id = paid, .card = "shop", .pid = 0 }));
    try record.append(tt.io, path, try record.line(a, .{ .at = 2, .event = .outcome, .id = paid, .outcome = "paid" }));
    try t.tmp.dir.createDirPath(tt.io, "elsewhere");
    const cookie = "[{\"name\":\"sid\",\"value\":\"not-yours\",\"domain\":\".shop.example\",\"path\":\"/\"}]";
    const mine = [_][]const u8{ try std.fmt.allocPrint(a, "elsewhere/{s}.json", .{id}), try std.fmt.allocPrint(a, "elsewhere/{s}.json", .{paid}) };
    for (mine) |n| try t.tmp.dir.writeFile(tt.io, .{ .sub_path = n, .data = cookie, .flags = .{ .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) } });
    const real = try std.fs.path.join(a, &.{ t.dir, "elsewhere" });
    const link = try std.fs.path.join(a, &.{ t.dir, "handover" });
    if (@import("builtin").os.tag == .windows) {
        var child = try std.process.spawn(tt.io, .{ .argv = &.{ "cmd.exe", "/c", "mklink", "/J", link, real }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .create_no_window = true });
        const term = try child.wait(tt.io);
        if (!(term == .exited and term.exited == 0)) return error.SkipZigTest;
    } else try t.tmp.dir.symLink(tt.io, real, "handover", .{ .is_directory = true });
    // a checkout: no window, the folder named, nothing read or deleted there
    const g = try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/checkout\"}}", .{id}));
    try tt.expect(g.err);
    try expectIn(g.text, "isn't a plain folder");
    try tt.expectEqual(0, t.s.pending());
    // a paid request's checkout drops its file: not through the link
    try tt.expect((try t.call("spend_checkout", try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"url\":\"https://shop.example/checkout\"}}", .{paid}))).err);
    for (mine) |n| try tt.expectEqualStrings(cookie, try t.tmp.dir.readFileAlloc(tt.io, n, a, .limited(1024)));
}
