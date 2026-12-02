//! Sample loading and decoding. Allocates and does file I/O: never call from the audio thread.

const std = @import("std");
const wav = @import("dr_wav");

/// A decoded sample: planar f32, immutable once loaded, so the audio thread can borrow it.
pub const Sample = struct {
    sample_rate: u32,
    channels: u16,
    left: []const f32,
    /// The same slice as `left` for a mono file.
    right: []const f32,
    /// For drawing its waveform.
    overview: Overview = .{},

    pub fn frames(self: Sample) usize {
        return self.left.len;
    }

    pub fn seconds(self: Sample) f64 {
        return @as(f64, @floatFromInt(self.frames())) / @as(f64, @floatFromInt(self.sample_rate));
    }

    /// The loudest either side gets from frame `from` up to `to`, from the overview where that
    /// is close enough.
    pub fn peak(self: Sample, from: usize, to: usize) f32 {
        const end = @min(to, self.frames());
        if (from >= end) return 0;
        inline for (.{ .{ self.overview.coarse, Overview.coarse_frames }, .{ self.overview.fine, Overview.fine_frames } }) |level| {
            const blocks, const size = level;
            if (blocks.len > 0 and end - from >= 2 * size) {
                var loudest: f32 = 0;
                for (blocks[from / size .. @min(blocks.len, (end + size - 1) / size)]) |p| loudest = @max(loudest, p);
                return loudest;
            }
        }
        var loudest: f32 = 0;
        for (self.left[from..end], self.right[from..end]) |l, r| loudest = @max(loudest, @abs(l), @abs(r));
        return loudest;
    }

    pub fn deinit(self: *Sample, gpa: std.mem.Allocator) void {
        self.overview.deinit(gpa);
        if (self.channels > 1) gpa.free(self.right);
        gpa.free(self.left);
        self.* = undefined;
    }
};

/// The loudest point of each block of a sample, at two sizes, so a long one draws quickly.
pub const Overview = struct {
    pub const fine_frames = 256;
    pub const coarse_frames = 8192;

    fine: []const f32 = &.{},
    coarse: []const f32 = &.{},

    pub fn build(gpa: std.mem.Allocator, left: []const f32, right: []const f32) !Overview {
        const fine = try gpa.alloc(f32, (left.len + fine_frames - 1) / fine_frames);
        errdefer gpa.free(fine);
        for (fine, 0..) |*p, b| {
            const from = b * fine_frames;
            const to = @min(left.len, from + fine_frames);
            var loudest: f32 = 0;
            for (left[from..to], right[from..to]) |l, r| loudest = @max(loudest, @abs(l), @abs(r));
            p.* = loudest;
        }
        const per = coarse_frames / fine_frames;
        const coarse = try gpa.alloc(f32, (fine.len + per - 1) / per);
        for (coarse, 0..) |*p, b| p.* = std.mem.max(f32, fine[b * per .. @min(fine.len, b * per + per)]);
        return .{ .fine = fine, .coarse = coarse };
    }

    pub fn deinit(self: *Overview, gpa: std.mem.Allocator) void {
        gpa.free(self.fine);
        gpa.free(self.coarse);
        self.* = .{};
    }
};

/// A sample shared between the model and the graphs compiled from it. Only the UI thread counts
/// references; the audio thread just reads `sample`, which never changes.
pub const Shared = struct {
    sample: Sample,
    refs: u32 = 1,

    /// Takes over `sample`, freeing it if this fails.
    pub fn create(gpa: std.mem.Allocator, sample: Sample) !*Shared {
        errdefer {
            var owned = sample;
            owned.deinit(gpa);
        }
        const shared = try gpa.create(Shared);
        shared.* = .{ .sample = sample };
        return shared;
    }

    pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !*Shared {
        return create(gpa, try loadWav(gpa, io, path));
    }

    pub fn retain(self: *Shared) *Shared {
        self.refs += 1;
        return self;
    }

    pub fn release(self: *Shared, gpa: std.mem.Allocator) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        self.sample.deinit(gpa);
        gpa.destroy(self);
    }
};

pub const DecodeError = error{ NotAWavFile, UnsupportedWav, EmptySample, SampleTooLong, OutOfMemory };

/// About 23 minutes at 48 kHz; anything longer is a broken header or not a sample.
const max_frames = 1 << 26;
const max_channels = 32;
const max_file_bytes = 1 << 30;

pub fn loadWav(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Sample {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_bytes));
    defer gpa.free(bytes);
    return decodeWav(gpa, bytes);
}

/// Decodes a WAV held in memory. Files with more than two channels keep the first two.
pub fn decodeWav(gpa: std.mem.Allocator, bytes: []const u8) DecodeError!Sample {
    var decoder: wav.drwav = undefined;
    if (wav.drwav_init_memory(&decoder, bytes.ptr, bytes.len, null) == 0) return error.NotAWavFile;
    defer _ = wav.drwav_uninit(&decoder);

    const channels: usize = decoder.channels;
    if (channels == 0 or channels > max_channels or decoder.sampleRate == 0) return error.UnsupportedWav;
    // The header is untrusted: no format dr_wav decodes yields more than 2 frames per byte.
    const claimed: u64 = @min(decoder.totalPCMFrameCount, @as(u64, bytes.len) * 2);
    if (claimed == 0) return error.EmptySample;
    if (claimed > max_frames) return error.SampleTooLong;

    const kept: u16 = @intCast(@min(channels, 2));
    var left = try gpa.alloc(f32, @intCast(claimed));
    errdefer gpa.free(left);
    var right = if (kept == 2) try gpa.alloc(f32, left.len) else left;
    errdefer if (kept == 2) gpa.free(right);

    var chunk: [4096]f32 = undefined;
    const chunk_frames = chunk.len / channels;
    var done: usize = 0;
    while (done < left.len) {
        const want = @min(chunk_frames, left.len - done);
        const got: usize = @intCast(wav.drwav_read_pcm_frames_f32(&decoder, want, &chunk));
        if (got == 0) break;
        for (0..got) |i| {
            left[done + i] = finite(chunk[i * channels]);
            if (kept == 2) right[done + i] = finite(chunk[i * channels + 1]);
        }
        done += got;
    }
    // Compressed formats dr_wav can't read (some sample packs ship Ogg-in-WAV) decode to nothing.
    if (done == 0) return error.UnsupportedWav;

    if (done < left.len) {
        // Truncated file: keep what there was. Both new buffers exist before either old one goes.
        const new_left = try gpa.dupe(f32, left[0..done]);
        errdefer gpa.free(new_left);
        const new_right = if (kept == 2) try gpa.dupe(f32, right[0..done]) else new_left;
        if (kept == 2) gpa.free(right);
        gpa.free(left);
        left = new_left;
        right = new_right;
    }

    return .{
        .sample_rate = decoder.sampleRate,
        .channels = kept,
        .left = left,
        .right = right,
        .overview = try .build(gpa, left, right),
    };
}

/// A NaN or infinity in a float file would poison the meters and, later, every filter.
fn finite(x: f32) f32 {
    return if (std.math.isFinite(x)) x else 0;
}

/// A 16-bit PCM WAV in `buffer`, for tests.
fn testWav(buffer: []u8, channels: u16, rate: u32, pcm: []const i16) []u8 {
    var w: std.Io.Writer = .fixed(buffer);
    const data_bytes: u32 = @intCast(pcm.len * 2);
    w.writeAll("RIFF") catch unreachable;
    w.writeInt(u32, 36 + data_bytes, .little) catch unreachable;
    w.writeAll("WAVEfmt ") catch unreachable;
    w.writeInt(u32, 16, .little) catch unreachable;
    w.writeInt(u16, 1, .little) catch unreachable; // PCM
    w.writeInt(u16, channels, .little) catch unreachable;
    w.writeInt(u32, rate, .little) catch unreachable;
    w.writeInt(u32, rate * channels * 2, .little) catch unreachable;
    w.writeInt(u16, channels * 2, .little) catch unreachable;
    w.writeInt(u16, 16, .little) catch unreachable;
    w.writeAll("data") catch unreachable;
    w.writeInt(u32, data_bytes, .little) catch unreachable;
    for (pcm) |s| w.writeInt(i16, s, .little) catch unreachable;
    return w.buffered();
}

test "decodes stereo to planar f32" {
    var buffer: [128]u8 = undefined;
    const bytes = testWav(&buffer, 2, 44100, &.{ 16384, -16384, 8192, -8192 });
    var sample = try decodeWav(std.testing.allocator, bytes);
    defer sample.deinit(std.testing.allocator);
    try std.testing.expectEqual(44100, sample.sample_rate);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, 0.25 }, sample.left);
    try std.testing.expectEqualSlices(f32, &.{ -0.5, -0.25 }, sample.right);
}

test "mono shares one buffer, and a truncated file keeps what it has" {
    var buffer: [128]u8 = undefined;
    const bytes = testWav(&buffer, 1, 48000, &.{ 16384, 8192, 4096, 2048 });
    var sample = try decodeWav(std.testing.allocator, bytes[0 .. bytes.len - 4]);
    defer sample.deinit(std.testing.allocator);
    try std.testing.expectEqual(sample.left.ptr, sample.right.ptr);
    try std.testing.expectEqualSlices(f32, &.{ 0.5, 0.25 }, sample.left);
}

test "the overview holds each block's loudest point" {
    const gpa = std.testing.allocator;
    const left = try gpa.alloc(f32, 3 * Overview.coarse_frames);
    defer gpa.free(left);
    @memset(left, 0.1);
    left[Overview.coarse_frames + 5] = -0.9;
    var overview: Overview = try .build(gpa, left, left);
    defer overview.deinit(gpa);
    try std.testing.expectEqual(3 * Overview.coarse_frames / Overview.fine_frames, overview.fine.len);
    try std.testing.expectEqualSlices(f32, &.{ 0.1, 0.9, 0.1 }, overview.coarse);
    const sample: Sample = .{ .sample_rate = 48000, .channels = 1, .left = left, .right = left, .overview = overview };
    try std.testing.expectEqual(0.9, sample.peak(0, left.len));
    try std.testing.expectEqual(0.1, sample.peak(0, Overview.coarse_frames));
    try std.testing.expectEqual(0.9, sample.peak(Overview.coarse_frames, Overview.coarse_frames + 6));
    try std.testing.expectEqual(0.1, sample.peak(Overview.coarse_frames + 6, Overview.coarse_frames + 10));
}

test "rejects what isn't a WAV" {
    try std.testing.expectError(error.NotAWavFile, decodeWav(std.testing.allocator, "not a wav at all"));
}
