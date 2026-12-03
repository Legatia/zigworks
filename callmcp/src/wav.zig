//! WAV files of 16-bit PCM, in and out, and a change of sample rate. What
//! text-to-speech answers is read here and brought to 8000 samples a
//! second; what goes to speech-to-text is written here.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Audio = struct {
    rate: u32,
    /// One channel; a file with more has them averaged.
    samples: []i16,
};

pub const Error = error{
    /// Not a RIFF/WAVE file, or cut off before its format or its samples.
    NotWav,
    /// A WAV file in another encoding than 16-bit PCM.
    NotPcm16,
    OutOfMemory,
};

fn le16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .little);
}

fn le32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

pub fn parse(a: Allocator, bytes: []const u8) Error!Audio {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.NotWav;
    var at: usize = 12;
    var rate: u32 = 0;
    var channels: usize = 0;
    while (at + 8 <= bytes.len) {
        const id = bytes[at..][0..4];
        const said: usize = le32(bytes, at + 4);
        const left = bytes.len - (at + 8);
        // a file written as a stream says a length it did not know: 0, or
        // more than there is. The samples then run to the end of the file.
        const is_data = std.mem.eql(u8, id, "data");
        const size = if (said > left or (is_data and said == 0)) left else said;
        const chunk = bytes[at + 8 ..][0..size];
        if (std.mem.eql(u8, id, "fmt ")) {
            if (said > left or chunk.len < 16) return error.NotWav;
            var format = le16(chunk, 0);
            // "extensible": the real format is in the first two bytes of a GUID further on
            if (format == 0xFFFE and chunk.len >= 26) format = le16(chunk, 24);
            channels = le16(chunk, 2);
            rate = le32(chunk, 4);
            if (format != 1 or le16(chunk, 14) != 16) return error.NotPcm16;
            if (channels == 0 or channels > 8 or rate < 4000 or rate > 192_000) return error.NotWav;
        } else if (is_data) {
            if (channels == 0) return error.NotWav;
            const frames = chunk.len / (2 * channels);
            const out = try a.alloc(i16, frames);
            for (out, 0..) |*o, i| {
                var sum: i32 = 0;
                for (0..channels) |ch| sum += @as(i16, @bitCast(le16(chunk, (i * channels + ch) * 2)));
                o.* = @intCast(@divTrunc(sum, @as(i32, @intCast(channels))));
            }
            return .{ .rate = rate, .samples = out };
        }
        at += 8 + size + (size & 1);
    }
    return error.NotWav;
}

/// One channel of 16-bit PCM as a WAV file.
pub fn write(a: Allocator, samples: []const i16, rate: u32) ![]u8 {
    const data_len: u32 = @intCast(samples.len * 2);
    const out = try a.alloc(u8, 44 + data_len);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + data_len, .little);
    @memcpy(out[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, out[22..24], 1, .little); // one channel
    std.mem.writeInt(u32, out[24..28], rate, .little);
    std.mem.writeInt(u32, out[28..32], rate * 2, .little); // bytes a second
    std.mem.writeInt(u16, out[32..34], 2, .little); // bytes a sample
    std.mem.writeInt(u16, out[34..36], 16, .little); // bits a sample
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_len, .little);
    for (samples, 0..) |s, i| std.mem.writeInt(i16, out[44 + i * 2 ..][0..2], s, .little);
    return out;
}

/// How many zero crossings of the sinc are kept on each side.
const lobes = 16;

/// `in` at `from` samples a second as `to` samples a second. A windowed
/// sinc (Hann) with its cutoff at 0.45 of the lower rate, worked out for
/// every output sample where it falls between the input samples: what the
/// new rate cannot carry is taken out, not folded back in.
pub fn resample(a: Allocator, in: []const i16, from: u32, to: u32) ![]i16 {
    if (from == to) return a.dupe(i16, in);
    const out = try a.alloc(i16, @intCast(@as(u64, in.len) * to / from));
    // the cutoff, in cycles per input sample
    const fc: f64 = 0.45 * @as(f64, @floatFromInt(@min(from, to))) / @as(f64, @floatFromInt(from));
    const reach: f64 = lobes / (2.0 * fc);
    const step: f64 = @as(f64, @floatFromInt(from)) / @as(f64, @floatFromInt(to));
    // what a constant comes out as: divided out below
    var unity: f64 = 0;
    {
        var t: f64 = -@floor(reach);
        while (t <= reach) : (t += 1) unity += kernel(t, fc, reach);
    }
    for (out, 0..) |*o, k| {
        const p = @as(f64, @floatFromInt(k)) * step;
        const lo: usize = @intFromFloat(@max(0, @ceil(p - reach)));
        const hi: usize = @min(in.len, @as(usize, @intFromFloat(@floor(p + reach))) + 1);
        var sum: f64 = 0;
        for (in[lo..hi], lo..) |s, i| sum += @as(f64, @floatFromInt(s)) * kernel(@as(f64, @floatFromInt(i)) - p, fc, reach);
        o.* = @intFromFloat(std.math.clamp(@round(sum / unity), -32768, 32767));
    }
    return out;
}

fn kernel(t: f64, fc: f64, reach: f64) f64 {
    if (@abs(t) >= reach) return 0;
    const x = 2.0 * std.math.pi * fc * t;
    const sinc = if (@abs(x) < 1e-9) 1.0 else @sin(x) / x;
    return 2.0 * fc * sinc * 0.5 * (1.0 + @cos(std.math.pi * t / reach));
}

const testing = std.testing;

fn tone(a: Allocator, hz: f64, rate: u32, n: usize, amplitude: f64) ![]i16 {
    const out = try a.alloc(i16, n);
    for (out, 0..) |*o, i| o.* = @intFromFloat(amplitude * @sin(2.0 * std.math.pi * hz * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(rate))));
    return out;
}

/// The root mean square of the middle half.
fn loudness(samples: []const i16) f64 {
    const part = samples[samples.len / 4 .. samples.len * 3 / 4];
    var sum: f64 = 0;
    for (part) |s| sum += @as(f64, @floatFromInt(s)) * @as(f64, @floatFromInt(s));
    return @sqrt(sum / @as(f64, @floatFromInt(part.len)));
}

test "a_wav_file_is_written_and_read_back" {
    const a = testing.allocator;
    const samples = [_]i16{ 0, 1, -1, 32767, -32768, 1000 };
    const file = try write(a, &samples, 8000);
    defer a.free(file);
    try testing.expectEqual(@as(usize, 44 + 12), file.len);
    try testing.expectEqualStrings("RIFF", file[0..4]);
    try testing.expectEqual(@as(u32, 48), le32(file, 4));
    try testing.expectEqualStrings("WAVEfmt ", file[8..16]);
    try testing.expectEqual(@as(u32, 8000), le32(file, 24));
    try testing.expectEqual(@as(u32, 16000), le32(file, 28));
    try testing.expectEqual(@as(u32, 12), le32(file, 40));
    const back = try parse(a, file);
    defer a.free(back.samples);
    try testing.expectEqual(@as(u32, 8000), back.rate);
    try testing.expectEqualSlices(i16, &samples, back.samples);
}

test "two_channels_are_averaged_and_other_chunks_are_stepped_over" {
    const a = testing.allocator;
    // a LIST chunk of odd length (and its padding byte) before the format
    const file = "RIFF" ++ [_]u8{ 0, 0, 0, 0 } ++ "WAVE" ++ "LIST" ++ [_]u8{ 3, 0, 0, 0 } ++ "abc" ++ [_]u8{0} ++
        "fmt " ++ [_]u8{ 16, 0, 0, 0, 1, 0, 2, 0, 0x22, 0x56, 0, 0, 0x88, 0x58, 1, 0, 4, 0, 16, 0 } ++
        "data" ++ [_]u8{ 8, 0, 0, 0 } ++ [_]u8{ 100, 0, 200, 0, 0xF6, 0xFF, 0xEC, 0xFF };
    const got = try parse(a, file);
    defer a.free(got.samples);
    try testing.expectEqual(@as(u32, 22050), got.rate);
    try testing.expectEqualSlices(i16, &.{ 150, -15 }, got.samples);
}

test "a_streamed_file_that_does_not_know_its_length_is_read_to_its_end" {
    const a = testing.allocator;
    const head = "RIFF" ++ [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF } ++ "WAVE" ++ "fmt " ++ [_]u8{ 16, 0, 0, 0, 1, 0, 1, 0, 0xC0, 0x5D, 0, 0, 0x80, 0xBB, 0, 0, 2, 0, 16, 0 } ++ "data";
    for ([_][4]u8{ .{ 0xFF, 0xFF, 0xFF, 0xFF }, .{ 0, 0, 0, 0 } }) |len| {
        const got = try parse(a, head ++ len ++ [_]u8{ 1, 0, 2, 0, 3, 0 });
        defer a.free(got.samples);
        try testing.expectEqual(@as(u32, 24000), got.rate);
        try testing.expectEqualSlices(i16, &.{ 1, 2, 3 }, got.samples);
    }
}

test "what_is_not_16_bit_pcm_is_refused" {
    const a = testing.allocator;
    try testing.expectError(error.NotWav, parse(a, ""));
    try testing.expectError(error.NotWav, parse(a, "ID3\x04 an mp3 file, as a server sends that ignores the format asked for"));
    try testing.expectError(error.NotWav, parse(a, "RIFF\x00\x00\x00\x00WAVE"));
    try testing.expectError(error.NotWav, parse(a, "RIFF\x00\x00\x00\x00WAVEdata\x02\x00\x00\x00\x01\x00"));
    const float = "RIFF" ++ [_]u8{ 0, 0, 0, 0 } ++ "WAVE" ++ "fmt " ++ [_]u8{ 16, 0, 0, 0, 3, 0, 1, 0, 0x40, 0x1F, 0, 0, 0, 0x7D, 0, 0, 4, 0, 32, 0 } ++ "data" ++ [_]u8{ 4, 0, 0, 0, 0, 0, 0, 0 };
    try testing.expectError(error.NotPcm16, parse(a, float));
    const eight = "RIFF" ++ [_]u8{ 0, 0, 0, 0 } ++ "WAVE" ++ "fmt " ++ [_]u8{ 16, 0, 0, 0, 1, 0, 1, 0, 0x40, 0x1F, 0, 0, 0x40, 0x1F, 0, 0, 1, 0, 8, 0 } ++ "data" ++ [_]u8{ 1, 0, 0, 0, 128 };
    try testing.expectError(error.NotPcm16, parse(a, eight));
}

test "resampling_keeps_what_the_new_rate_can_carry" {
    const a = testing.allocator;
    const in = try tone(a, 1000, 24000, 12000, 10000);
    defer a.free(in);
    const out = try resample(a, in, 24000, 8000);
    defer a.free(out);
    try testing.expectEqual(@as(usize, 4000), out.len);
    // a sine of amplitude 10000 has an RMS of 7071
    try testing.expectApproxEqAbs(@as(f64, 7071), loudness(out), 150);
    // and it is still 1000 Hz: it crosses zero upwards once every 8 samples
    var ups: usize = 0;
    for (out[1000..3000], out[1001..3001]) |x, y| {
        if (x < 0 and y >= 0) ups += 1;
    }
    try testing.expectEqual(@as(usize, 250), ups);
}

test "resampling_takes_out_what_the_new_rate_cannot_carry" {
    const a = testing.allocator;
    // 6000 Hz would come out of every third sample as a tone of 2000 Hz
    const in = try tone(a, 6000, 24000, 12000, 10000);
    defer a.free(in);
    const out = try resample(a, in, 24000, 8000);
    defer a.free(out);
    try testing.expect(loudness(out) < 50);
}

test "resampling_handles_rates_that_do_not_divide_and_going_up" {
    const a = testing.allocator;
    const in = try tone(a, 440, 22050, 22050, 8000);
    defer a.free(in);
    const down = try resample(a, in, 22050, 8000);
    defer a.free(down);
    try testing.expectEqual(@as(usize, 8000), down.len);
    try testing.expectApproxEqAbs(@as(f64, 5657), loudness(down), 120);
    const up = try resample(a, down, 8000, 16000);
    defer a.free(up);
    try testing.expectEqual(@as(usize, 16000), up.len);
    try testing.expectApproxEqAbs(@as(f64, 5657), loudness(up), 160);
    const same = try resample(a, down, 8000, 8000);
    defer a.free(same);
    try testing.expectEqualSlices(i16, down, same);
    const none = try resample(a, &.{}, 24000, 8000);
    defer a.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}
