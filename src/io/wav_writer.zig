//! Writes stereo WAV files: 16-bit and 24-bit PCM, or 32-bit float.

const std = @import("std");

pub const Format = enum {
    pcm16,
    pcm24,
    float32,

    pub fn label(self: Format) [:0]const u8 {
        return switch (self) {
            .pcm16 => "16-bit",
            .pcm24 => "24-bit",
            .float32 => "32-bit float",
        };
    }

    pub fn bytes(self: Format) u16 {
        return switch (self) {
            .pcm16 => 2,
            .pcm24 => 3,
            .float32 => 4,
        };
    }
};

pub const header_bytes = 44;

/// The 44 bytes before the samples, for `frames` stereo frames.
pub fn header(format: Format, sample_rate: u32, frames: u64) [header_bytes]u8 {
    var out: [header_bytes]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    const block: u16 = 2 * format.bytes();
    // A RIFF size can't pass 4 GiB: a longer file says the most it can.
    const data: u32 = @intCast(@min(frames * block, std.math.maxInt(u32) - 36));
    w.writeAll("RIFF") catch unreachable;
    w.writeInt(u32, 36 + data, .little) catch unreachable;
    w.writeAll("WAVEfmt ") catch unreachable;
    w.writeInt(u32, 16, .little) catch unreachable;
    w.writeInt(u16, if (format == .float32) 3 else 1, .little) catch unreachable;
    w.writeInt(u16, 2, .little) catch unreachable;
    w.writeInt(u32, sample_rate, .little) catch unreachable;
    w.writeInt(u32, sample_rate * block, .little) catch unreachable;
    w.writeInt(u16, block, .little) catch unreachable;
    w.writeInt(u16, format.bytes() * 8, .little) catch unreachable;
    w.writeAll("data") catch unreachable;
    w.writeInt(u32, data, .little) catch unreachable;
    return out;
}

/// Turns float frames into a format's bytes. 16 bits get triangular dither, from a fixed
/// seed, so the same render always gives the same file.
pub const Encoder = struct {
    format: Format,
    random: std.Random.DefaultPrng = .init(0x746f6f6e62616e6b),

    /// Writes `left` and `right` interleaved.
    pub fn write(self: *Encoder, w: *std.Io.Writer, left: []const f32, right: []const f32) std.Io.Writer.Error!void {
        for (left, right) |l, r| {
            try self.sample(w, l);
            try self.sample(w, r);
        }
    }

    fn sample(self: *Encoder, w: *std.Io.Writer, x: f32) std.Io.Writer.Error!void {
        switch (self.format) {
            .float32 => try w.writeInt(u32, @bitCast(x), .little),
            .pcm24 => try w.writeInt(i24, quantize(i24, x, 0), .little),
            .pcm16 => {
                const random = self.random.random();
                const dither = random.float(f32) - random.float(f32);
                try w.writeInt(i16, quantize(i16, x, dither), .little);
            },
        }
    }
};

/// `x` (-1 to 1) as a whole `T`, plus `dither` steps; clipped beyond full scale. Scaled by a
/// power of two, as readers scale back, so a sample keeps its value.
fn quantize(comptime T: type, x: f32, dither: f32) T {
    const full: f32 = @floatFromInt(-@as(i64, std.math.minInt(T)));
    const scaled = @round(x * full + dither);
    if (std.math.isNan(scaled)) return 0;
    if (scaled <= -full) return std.math.minInt(T);
    if (scaled >= full - 1) return std.math.maxInt(T);
    return @intFromFloat(scaled);
}

test "a header for float and PCM" {
    const pcm = header(.pcm24, 48000, 10);
    try std.testing.expectEqualStrings("RIFF", pcm[0..4]);
    try std.testing.expectEqual(36 + 60, std.mem.readInt(u32, pcm[4..8], .little));
    try std.testing.expectEqual(1, std.mem.readInt(u16, pcm[20..22], .little));
    try std.testing.expectEqual(48000 * 6, std.mem.readInt(u32, pcm[28..32], .little));
    try std.testing.expectEqual(24, std.mem.readInt(u16, pcm[34..36], .little));
    try std.testing.expectEqual(60, std.mem.readInt(u32, pcm[40..44], .little));
    const float = header(.float32, 44100, 1);
    try std.testing.expectEqual(3, std.mem.readInt(u16, float[20..22], .little));
}

test "quantizes and clips" {
    try std.testing.expectEqual(32767, quantize(i16, 1, 0));
    try std.testing.expectEqual(32767, quantize(i16, 2, 0));
    try std.testing.expectEqual(-32768, quantize(i16, -2, 0));
    try std.testing.expectEqual(0, quantize(i16, std.math.nan(f32), 0));
    try std.testing.expectEqual(4194304, quantize(i24, 0.5, 0));
}
