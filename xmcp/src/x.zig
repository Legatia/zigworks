//! Reading X (API v2) with an app-only bearer token: users, an account's
//! mentions and posts, a recent search, and single posts. GET only. The
//! token can read public posts and nothing else: it cannot post, like,
//! follow or read anyone's private messages, and xmcp sends nothing but GET.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = @import("http.zig");
const jv = @import("jv.zig");

pub const Error = error{ Provider, OutOfMemory };

pub const tweet_fields = "created_at,author_id,conversation_id,in_reply_to_user_id,referenced_tweets,public_metrics,lang,note_tweet";
pub const user_fields = "username,name,description,public_metrics,verified,created_at";

pub const User = struct {
    id: []const u8 = "",
    username: []const u8 = "",
    name: []const u8 = "",
    description: []const u8 = "",
    followers: i64 = 0,
    following: i64 = 0,
    posts: i64 = 0,
    verified: bool = false,
};

pub const Post = struct {
    id: []const u8 = "",
    /// The whole text: a long post's `note_tweet` where there is one.
    text: []const u8 = "",
    created_at: []const u8 = "",
    author_id: []const u8 = "",
    author: User = .{},
    conversation_id: []const u8 = "",
    /// The post this one answers, quotes or reposts; "" when none.
    replied_to: []const u8 = "",
    quoted: []const u8 = "",
    reposted: []const u8 = "",
    likes: i64 = 0,
    replies: i64 = 0,
    reposts: i64 = 0,
    quotes: i64 = 0,
    lang: []const u8 = "",

    pub fn url(p: Post, a: Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "https://x.com/{s}/status/{s}", .{ if (p.author.username.len > 0) p.author.username else "i", p.id });
    }
};

pub const Page = struct {
    posts: []Post = &.{},
    newest_id: []const u8 = "",
    next_token: []const u8 = "",
    /// Posts X counted for this answer (what it bills by).
    count: u32 = 0,
};

pub const Client = struct {
    hc: http.Client,
    token: []const u8,
    /// Why the last request failed, in a sentence.
    why: []const u8 = "",
    requests: u32 = 0,
    /// Requests left in the endpoint's window and when it ends (Unix s), as X said last.
    limit_remaining: ?i64 = null,
    limit_reset: ?i64 = null,
    /// Profiles the last answer carried (a user lookup's one, or the
    /// authors under `includes.users`): X bills them apart from posts.
    last_users: u32 = 0,

    pub fn init(gpa: Allocator, io: Io, url: []const u8, token: []const u8) !Client {
        const target = http.Target.parse(url) catch return error.BadUrl;
        var hc: http.Client = .init(gpa, io, target);
        hc.user_agent = "xmcp";
        return .{ .hc = hc, .token = token };
    }

    pub fn deinit(c: *Client) void {
        c.hc.deinit();
    }

    /// One GET; the parsed answer, or error.Provider with `why` set.
    pub fn get(c: *Client, a: Allocator, path: []const u8) Error!jv.Value {
        c.requests += 1;
        c.last_users = 0;
        const ans = http.fetch(&c.hc, a, .{ .method = .GET, .path = path, .key = c.token, .limits = .{ .idle_ms = 20_000, .total_ms = 60_000 } }) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            c.why = try std.fmt.allocPrint(a, "X couldn't be reached ({s})", .{@errorName(e)});
            return error.Provider;
        };
        c.limit_remaining = ans.limit_remaining;
        c.limit_reset = ans.limit_reset;
        const v = jv.parse(a, ans.body);
        if (ans.status == 200) {
            return v orelse {
                c.why = "X's answer wasn't JSON";
                return error.Provider;
            };
        }
        c.why = try refusal(a, ans.status, v, ans.limit_reset);
        return error.Provider;
    }

    pub fn userBy(c: *Client, a: Allocator, username: []const u8) Error!User {
        const v = try c.get(a, try std.fmt.allocPrint(a, "/2/users/by/username/{s}?user.fields={s}", .{ username, user_fields }));
        const d = jv.get(v, "data") orelse {
            c.why = try std.fmt.allocPrint(a, "X has no account @{s}{s}", .{ username, try firstError(a, v) });
            return error.Provider;
        };
        c.last_users = 1;
        return user(d);
    }

    pub fn mentions(c: *Client, a: Allocator, user_id: []const u8, max: u8, since_id: []const u8) Error!Page {
        return c.page(a, try std.fmt.allocPrint(a, "/2/users/{s}/mentions?max_results={d}{s}{s}&tweet.fields={s}&expansions=author_id&user.fields={s}", .{ user_id, @max(max, 5), if (since_id.len > 0) "&since_id=" else "", since_id, tweet_fields, user_fields }));
    }

    pub fn posts(c: *Client, a: Allocator, user_id: []const u8, max: u8) Error!Page {
        return c.page(a, try std.fmt.allocPrint(a, "/2/users/{s}/tweets?max_results={d}&exclude=retweets&tweet.fields={s}&expansions=author_id&user.fields={s}", .{ user_id, @max(max, 5), tweet_fields, user_fields }));
    }

    pub fn search(c: *Client, a: Allocator, query: []const u8, max: u8) Error!Page {
        return c.page(a, try std.fmt.allocPrint(a, "/2/tweets/search/recent?query={s}&max_results={d}&tweet.fields={s}&expansions=author_id&user.fields={s}", .{ try encode(a, query), @max(max, 10), tweet_fields, user_fields }));
    }

    /// Posts by their ids (at most 100), with their authors.
    pub fn lookup(c: *Client, a: Allocator, ids: []const []const u8) Error!Page {
        return c.page(a, try std.fmt.allocPrint(a, "/2/tweets?ids={s}&tweet.fields={s}&expansions=author_id&user.fields={s}", .{ try std.mem.join(a, ",", ids), tweet_fields, user_fields }));
    }

    fn page(c: *Client, a: Allocator, path: []const u8) Error!Page {
        const v = try c.get(a, path);
        var users: std.ArrayList(User) = .empty;
        for (jv.arr(jv.at(v, &.{ "includes", "users" })) orelse &.{}) |u| try users.append(a, user(u));
        c.last_users = @intCast(users.items.len);
        var out: std.ArrayList(Post) = .empty;
        for (jv.arr(jv.get(v, "data")) orelse &.{}) |p| {
            var post = try tweet(a, p);
            for (users.items) |u| if (std.mem.eql(u8, u.id, post.author_id)) {
                post.author = u;
            };
            try out.append(a, post);
        }
        // an answer with no data and only errors (an id that doesn't exist): said
        if (out.items.len == 0 and jv.get(v, "data") == null) if (jv.arr(jv.get(v, "errors"))) |errs| if (errs.len > 0) {
            c.why = try std.fmt.allocPrint(a, "X answered without posts{s}", .{try firstError(a, v)});
            return error.Provider;
        };
        return .{
            .posts = out.items,
            .newest_id = jv.str(jv.at(v, &.{ "meta", "newest_id" })) orelse "",
            .next_token = jv.str(jv.at(v, &.{ "meta", "next_token" })) orelse "",
            .count = @intCast(@max(0, jv.int(jv.at(v, &.{ "meta", "result_count" })) orelse @as(i64, @intCast(out.items.len)))),
        };
    }
};

fn user(v: jv.Value) User {
    return .{
        .id = jv.str(jv.get(v, "id")) orelse "",
        .username = jv.str(jv.get(v, "username")) orelse "",
        .name = jv.str(jv.get(v, "name")) orelse "",
        .description = jv.str(jv.get(v, "description")) orelse "",
        .followers = jv.int(jv.at(v, &.{ "public_metrics", "followers_count" })) orelse 0,
        .following = jv.int(jv.at(v, &.{ "public_metrics", "following_count" })) orelse 0,
        .posts = jv.int(jv.at(v, &.{ "public_metrics", "tweet_count" })) orelse 0,
        .verified = jv.boolean(jv.get(v, "verified")) orelse false,
    };
}

fn tweet(a: Allocator, v: jv.Value) !Post {
    _ = a;
    var p: Post = .{
        .id = jv.str(jv.get(v, "id")) orelse "",
        // (X's guides spell it note_tweet, its reference note_post: either is read)
        .text = jv.str(jv.at(v, &.{ "note_tweet", "text" })) orelse jv.str(jv.at(v, &.{ "note_post", "text" })) orelse jv.str(jv.get(v, "text")) orelse "",
        .created_at = jv.str(jv.get(v, "created_at")) orelse "",
        .author_id = jv.str(jv.get(v, "author_id")) orelse "",
        .conversation_id = jv.str(jv.get(v, "conversation_id")) orelse "",
        .likes = jv.int(jv.at(v, &.{ "public_metrics", "like_count" })) orelse 0,
        .replies = jv.int(jv.at(v, &.{ "public_metrics", "reply_count" })) orelse 0,
        .reposts = jv.int(jv.at(v, &.{ "public_metrics", "retweet_count" })) orelse 0,
        .quotes = jv.int(jv.at(v, &.{ "public_metrics", "quote_count" })) orelse 0,
        .lang = jv.str(jv.get(v, "lang")) orelse "",
    };
    for (jv.arr(jv.get(v, "referenced_tweets")) orelse jv.arr(jv.get(v, "referenced_posts")) orelse &.{}) |r| {
        const kind = jv.str(jv.get(r, "type")) orelse "";
        const id = jv.str(jv.get(r, "id")) orelse "";
        if (std.mem.eql(u8, kind, "replied_to")) p.replied_to = id;
        if (std.mem.eql(u8, kind, "quoted")) p.quoted = id;
        if (std.mem.eql(u8, kind, "retweeted")) p.reposted = id;
    }
    return p;
}

/// ": <detail of X's first error>" or "".
fn firstError(a: Allocator, v: ?jv.Value) ![]const u8 {
    const errs = jv.arr(jv.get(v, "errors")) orelse return "";
    if (errs.len == 0) return "";
    const detail = jv.str(jv.get(errs[0], "detail")) orelse jv.str(jv.get(errs[0], "message")) orelse return "";
    return std.fmt.allocPrint(a, ": {s}", .{detail});
}

/// X's refusal as a sentence a person can act on.
fn refusal(a: Allocator, status: u16, v: ?jv.Value, reset: ?i64) ![]const u8 {
    const title = jv.str(jv.get(v, "title")) orelse "";
    // (a problem object's detail, or the older {"errors":[{"message"}]})
    const detail = std.mem.trimEnd(u8, jv.str(jv.get(v, "detail")) orelse jv.str(jv.at(v, &.{ "errors", "0", "message" })) orelse jv.str(jv.get(v, "reason")) orelse "", ". ");
    const kind = jv.str(jv.get(v, "type")) orelse "";
    const reason = if (std.mem.indexOf(u8, kind, "client-forbidden") != null) "client-not-enrolled" else jv.str(jv.get(v, "reason")) orelse "";
    return switch (status) {
        401 => "X refused the token (401): it is wrong, was regenerated, or belongs to an app that was deleted",
        402 => try std.fmt.allocPrint(a, "X wants payment before it answers (402){s}{s}: the app's account has no credits left for reading. Buy credits in the developer portal", .{ if (detail.len > 0) ": " else "", detail }),
        403 => if (std.mem.eql(u8, reason, "client-not-enrolled") or std.mem.indexOf(u8, detail, "enroll") != null)
            "X refused (403, client-not-enrolled): the app isn't attached to a project, or its access level doesn't include this read. Attach it to a project in the developer portal"
        else
            try std.fmt.allocPrint(a, "X refused (403){s}{s}", .{ if (detail.len > 0) ": " else "", detail }),
        429 => if (std.mem.indexOf(u8, kind, "usage-capped") != null or std.mem.indexOf(u8, title, "Usage") != null or std.mem.indexOf(u8, detail, "usage") != null)
            try std.fmt.allocPrint(a, "X's monthly usage cap for this app is reached (429){s}{s}", .{ if (detail.len > 0) ": " else "", detail })
        else if (reset) |r|
            try std.fmt.allocPrint(a, "X's rate limit for this read is reached (429); it opens again at Unix time {d}", .{r})
        else
            "X's rate limit for this read is reached (429)",
        else => try std.fmt.allocPrint(a, "X answered {d}{s}{s}", .{ status, if (detail.len > 0) ": " else "", if (detail.len > 200) detail[0..200] else detail }),
    };
}

/// A query string value, percent-encoded.
pub fn encode(a: Allocator, v: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (v) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try o.append(a, c);
        } else try o.print(a, "%{X:0>2}", .{c});
    }
    return o.items;
}

/// A post id: digits only, at most 20 of them.
pub fn postId(v: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, v, " \t");
    // (a post's address is taken too: https://x.com/name/status/ID)
    const id = if (std.mem.lastIndexOf(u8, s, "/status/")) |i| blk: {
        const rest = s[i + 8 ..];
        break :blk rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    } else s;
    if (id.len == 0 or id.len > 20) return null;
    for (id) |c| if (!std.ascii.isDigit(c)) return null;
    return id;
}

const t = std.testing;

test "post_ids_and_addresses" {
    try t.expectEqualStrings("1863000000000000001", postId(" 1863000000000000001 ").?);
    try t.expectEqualStrings("1863000000000000001", postId("https://x.com/someone/status/1863000000000000001?s=20").?);
    try t.expect(postId("12a") == null and postId("") == null and postId("123456789012345678901") == null);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("from%3Afernhillco%20-is%3Aretweet", try encode(arena.allocator(), "from:fernhillco -is:retweet"));
}
