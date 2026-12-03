//! The two speech services, over HTTP in the shapes of the OpenAI API
//! reference ("Create speech", "Create transcription"), which local
//! servers also answer to:
//!
//!   POST /v1/audio/speech           {"model", "input", "voice", "response_format": "wav"}
//!                                   the answer's body is the audio file
//!   POST /v1/audio/transcriptions   multipart/form-data: file, model, response_format=json[, language]
//!                                   {"text": "..."}
//!
//! A key, when there is one, goes as "Authorization: Bearer KEY".
//! Text-to-speech is asked for WAV, and 16-bit PCM WAV is the one format
//! read (see wav.zig). Nothing is written to disk.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const http = @import("http.zig");
const wav = @import("wav.zig");
const jv = @import("jv.zig");

/// What the line carries.
pub const line_rate = 8000;
/// The most audio taken from text-to-speech for one sentence: 5 minutes at 48 kHz.
const max_audio_bytes = 32 << 20;

pub const Settings = struct {
    tts: []const u8 = "",
    tts_model: []const u8 = "",
    tts_voice: []const u8 = "",
    stt: []const u8 = "",
    stt_model: []const u8 = "",
    /// Given to speech-to-text when not empty: "en".
    language: []const u8 = "",
};

pub const Error = error{
    /// No connection to the speech service.
    SpeechUnreachable,
    /// It did not answer in time.
    SpeechTimeout,
    /// It answered 401 or 403: the key.
    SpeechKeyRefused,
    /// It answered with another error.
    SpeechFailed,
    /// Text-to-speech answered with something that is not 16-bit PCM WAV.
    SpeechNotAudio,
    /// Speech-to-text answered with something that has no "text".
    SpeechNotText,
    OutOfMemory,
};

pub fn ttsBody(a: Allocator, s: Settings, text: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, "{{\"model\":{f},\"input\":{f},\"voice\":{f},\"response_format\":\"wav\"}}", .{ std.json.fmt(s.tts_model, .{}), std.json.fmt(text, .{}), std.json.fmt(s.tts_voice, .{}) });
}

/// The form for a transcription: the fields, then the file. `boundary` is
/// the line between the parts, without its leading dashes.
pub fn sttBody(a: Allocator, s: Settings, boundary: []const u8, file: []const u8) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    try o.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n{s}\r\n", .{ boundary, s.stt_model });
    try o.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n", .{boundary});
    if (s.language.len > 0) try o.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n{s}\r\n", .{ boundary, s.language });
    try o.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"turn.wav\"\r\nContent-Type: audio/wav\r\n\r\n", .{boundary});
    try o.appendSlice(a, file);
    try o.print(a, "\r\n--{s}--\r\n", .{boundary});
    return o.toOwnedSlice(a);
}

/// The "text" of a transcription, on one line; null when the answer has none.
pub fn parseText(a: Allocator, body: []const u8) !?[]const u8 {
    const text = jv.str(jv.get(jv.parse(a, body), "text")) orelse return null;
    const out = try a.dupe(u8, std.mem.trim(u8, text, " \t\r\n"));
    for (out) |*c| if (c.* < ' ' or c.* == 0x7f) {
        c.* = ' ';
    };
    return out;
}

/// A sentence as it is given to the voice: a number written as +38610000199
/// is spelled "plus 3 8 6 1 0 0 0 0 1 9 9", so that it is read digit by
/// digit and not as a quantity.
pub fn spoken(a: Allocator, text: []const u8) ![]u8 {
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '+') {
            var end = i + 1;
            while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
            if (end - i - 1 >= 7) {
                try o.appendSlice(a, "plus");
                for (text[i + 1 .. end]) |d| try o.appendSlice(a, &.{ ' ', d });
                i = end;
                continue;
            }
        }
        try o.append(a, text[i]);
        i += 1;
    }
    return o.toOwnedSlice(a);
}

pub const Speech = struct {
    gpa: Allocator,
    io: Io,
    s: Settings,
    tts_key: ?[]const u8,
    stt_key: ?[]const u8,
    tts_client: http.Client,
    stt_client: http.Client,

    /// The clients keep a connection each: `sp` must not move while one is in use.
    pub fn init(gpa: Allocator, io: Io, s: Settings, tts_key: ?[]const u8, stt_key: ?[]const u8) !Speech {
        var sp: Speech = .{
            .gpa = gpa,
            .io = io,
            .s = s,
            .tts_key = tts_key,
            .stt_key = stt_key,
            .tts_client = http.Client.init(gpa, io, http.Target.parse(s.tts) catch return error.BadUrl),
            .stt_client = http.Client.init(gpa, io, http.Target.parse(s.stt) catch return error.BadUrl),
        };
        sp.tts_client.user_agent = "callmcp";
        sp.stt_client.user_agent = "callmcp";
        return sp;
    }

    pub fn deinit(sp: *Speech) void {
        sp.tts_client.deinit();
        sp.stt_client.deinit();
    }

    /// `text` as sound for the line: 8000 samples a second, one channel.
    pub fn speak(sp: *Speech, a: Allocator, text: []const u8) Error![]i16 {
        const said = try spoken(a, text);
        const body = try ask(&sp.tts_client, a, .{
            .path = "/v1/audio/speech",
            .body = try ttsBody(a, sp.s, said),
            .key = sp.tts_key,
            .limits = .{ .idle_ms = 30_000, .total_ms = 90_000 },
        });
        if (body.len > max_audio_bytes) return error.SpeechNotAudio;
        const audio = wav.parse(a, body) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.SpeechNotAudio;
        return wav.resample(a, audio.samples, audio.rate, line_rate);
    }

    /// What was said in `samples` (8000 a second), as text. "" when the
    /// service heard no words.
    pub fn hear(sp: *Speech, a: Allocator, samples: []const i16) Error![]const u8 {
        var rnd: [12]u8 = undefined;
        sp.io.random(&rnd);
        const boundary = try std.fmt.allocPrint(a, "callmcp-{s}", .{&std.fmt.bytesToHex(rnd, .lower)});
        const file = try wav.write(a, samples, line_rate);
        defer @memset(file, 0);
        const form = try sttBody(a, sp.s, boundary, file);
        defer @memset(form, 0);
        const body = try ask(&sp.stt_client, a, .{
            .path = "/v1/audio/transcriptions",
            .body = form,
            .content_type = try std.fmt.allocPrint(a, "multipart/form-data; boundary={s}", .{boundary}),
            .key = sp.stt_key,
            .limits = .{ .idle_ms = 30_000, .total_ms = 90_000 },
        });
        return (try parseText(a, body)) orelse error.SpeechNotText;
    }
};

fn ask(client: *http.Client, a: Allocator, req: http.Request) Error![]u8 {
    const ans = http.fetch(client, a, req) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Timeout => error.SpeechTimeout,
        error.ConnectFailed, error.TlsFailed, error.CertificateRejected => error.SpeechUnreachable,
        else => error.SpeechFailed,
    };
    if (ans.status == 401 or ans.status == 403) return error.SpeechKeyRefused;
    if (ans.status < 200 or ans.status > 299) return error.SpeechFailed;
    return ans.body;
}

const testing = std.testing;

test "the_request_for_speech_asks_for_wav" {
    const a = testing.allocator;
    const body = try ttsBody(a, .{ .tts_model = "model-a", .tts_voice = "voice-b" }, "She said \"yes\".");
    defer a.free(body);
    try testing.expectEqualStrings("{\"model\":\"model-a\",\"input\":\"She said \\\"yes\\\".\",\"voice\":\"voice-b\",\"response_format\":\"wav\"}", body);
}

test "the_request_for_a_transcription_is_a_form_with_the_file_last" {
    const a = testing.allocator;
    const body = try sttBody(a, .{ .stt_model = "model-c", .language = "en" }, "XYZ", "RIFFdata");
    defer a.free(body);
    try testing.expectEqualStrings("--XYZ\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nmodel-c\r\n" ++
        "--XYZ\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\njson\r\n" ++
        "--XYZ\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nen\r\n" ++
        "--XYZ\r\nContent-Disposition: form-data; name=\"file\"; filename=\"turn.wav\"\r\nContent-Type: audio/wav\r\n\r\nRIFFdata\r\n" ++
        "--XYZ--\r\n", body);
    const plain = try sttBody(a, .{ .stt_model = "m" }, "B", "");
    defer a.free(plain);
    try testing.expect(std.mem.indexOf(u8, plain, "language") == null);
}

test "a_transcription_is_its_text_on_one_line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("Bistro, good morning.", (try parseText(a, "{\"text\":\" Bistro, good morning.\\n\",\"usage\":{\"type\":\"duration\",\"seconds\":2}}")).?);
    try testing.expectEqualStrings("one two", (try parseText(a, "{\"text\":\"one\\ntwo\"}")).?);
    try testing.expectEqualStrings("", (try parseText(a, "{\"text\":\"\"}")).?);
    try testing.expect((try parseText(a, "{\"error\":{\"message\":\"no\"}}")) == null);
    try testing.expect((try parseText(a, "{\"text\":5}")) == null);
    try testing.expect((try parseText(a, "<html>")) == null);
}

test "a_number_is_spoken_digit_by_digit" {
    const a = testing.allocator;
    const one = try spoken(a, "You can call Example Owner back on +38610000199.");
    defer a.free(one);
    try testing.expectEqualStrings("You can call Example Owner back on plus 3 8 6 1 0 0 0 0 1 9 9.", one);
    // short runs and a plus by itself stay as they are
    const two = try spoken(a, "2 + 2 is 4, +1 for that, at +123456.");
    defer a.free(two);
    try testing.expectEqualStrings("2 + 2 is 4, +1 for that, at +123456.", two);
    const three = try spoken(a, "+1234567");
    defer a.free(three);
    try testing.expectEqualStrings("plus 1 2 3 4 5 6 7", three);
}
