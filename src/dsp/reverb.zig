//! A stereo reverb: a pre-delay, four allpass diffusers per side, and a feedback delay network
//! of eight lines mixed by a Householder matrix, each line damped by a one-pole low-pass and
//! scaled so its echoes fall by 60 dB in the decay time.
//!
//! Every knob glides to its target one sample at a time, so the output is the same whatever
//! the blocks it is processed in. Its buffers are made by `init`; `process` never allocates.

const std = @import("std");

const lines = 8;
/// The lines' lengths at the largest size, in samples at 48 kHz: about 43 to 72 ms, far
/// enough apart that their echoes don't line up.
const line_lengths = [lines]f64{ 2053, 2251, 2399, 2617, 2797, 3011, 3251, 3463 };
/// The smallest size, as a share of the largest.
const min_size = 0.25;
/// Each side's diffusers, in samples at 48 kHz; the right side's are a little longer.
const diffuser_lengths = [4]f64{ 142, 107, 379, 277 };
const diffuser_spread = 23;
const diffusion = 0.7;
pub const max_predelay_ms = 200;
/// How long a knob takes to glide most of the way to its target.
const glide_seconds = 0.02;
/// Keeps the loop out of denormal numbers once the sound has died away.
const tiny = 1e-20;

/// A ring buffer read at a fractional delay.
const Delay = struct {
    buffer: []f32,
    mask: usize,
    at: usize = 0,

    fn init(gpa: std.mem.Allocator, longest: f64) !Delay {
        const size = std.math.ceilPowerOfTwo(usize, @as(usize, @intFromFloat(@ceil(longest))) + 2) catch return error.TooLong;
        const buffer = try gpa.alloc(f32, size);
        @memset(buffer, 0);
        return .{ .buffer = buffer, .mask = size - 1 };
    }

    fn deinit(self: *Delay, gpa: std.mem.Allocator) void {
        gpa.free(self.buffer);
    }

    fn clear(self: *Delay) void {
        @memset(self.buffer, 0);
    }

    /// What was written `delay` samples ago, between samples linearly.
    fn read(self: *const Delay, delay: f64) f32 {
        const whole: usize = @intFromFloat(delay);
        const part: f32 = @floatCast(delay - @as(f64, @floatFromInt(whole)));
        const a = self.buffer[(self.at -% whole) & self.mask];
        const b = self.buffer[(self.at -% whole -% 1) & self.mask];
        return a + (b - a) * part;
    }

    fn write(self: *Delay, x: f32) void {
        self.at = (self.at + 1) & self.mask;
        self.buffer[self.at] = x;
    }
};

/// A Schroeder allpass: v = x + g·v[n−M], y = −g·v + v[n−M].
const Allpass = struct {
    delay: Delay,
    length: f64,

    fn run(self: *Allpass, x: f32) f32 {
        const old = self.delay.read(self.length - 1);
        const v = x + diffusion * old;
        self.delay.write(v);
        return old - diffusion * v;
    }
};

/// One knob's value, gliding to its target.
const Glide = struct {
    now: f64,
    target: f64,

    fn at(value: f64) Glide {
        return .{ .now = value, .target = value };
    }

    fn step(self: *Glide, k: f64) f64 {
        self.now += (self.target - self.now) * k;
        return self.now;
    }
};

pub const Settings = struct {
    /// 0 to 1: the room, from a small one to a hall.
    size: f64 = 0.6,
    /// Seconds for the echoes to fall by 60 dB.
    decay: f64 = 2.5,
    /// Where the echoes' highs are cut, in Hz.
    damping: f64 = 6000,
    /// Milliseconds before the first echo.
    predelay: f64 = 10,
    /// 0 for mono echoes, 1 for wide ones.
    width: f64 = 1,
    /// 0 for only the dry sound, 1 for only the echoes.
    mix: f64 = 0.3,
};

pub const Reverb = struct {
    sample_rate: f64,
    /// Sample-rate scale of the lengths at 48 kHz.
    scale: f64,
    k: f64,
    lines: [lines]Delay,
    diffusers: [2][4]Allpass,
    predelay: [2]Delay,
    /// Each line's low-pass state.
    damped: [lines]f32 = @splat(0),

    // The knobs, gliding.
    size: Glide,
    gains: [lines]Glide,
    damping: Glide,
    predelay_samples: Glide,
    width: Glide,
    mix: Glide,
    settings: Settings,

    pub fn init(gpa: std.mem.Allocator, sample_rate: f64, settings: Settings) !Reverb {
        const scale = sample_rate / 48000;
        var self: Reverb = .{
            .sample_rate = sample_rate,
            .scale = scale,
            .k = 1 - @exp(-1 / (glide_seconds * sample_rate)),
            .lines = undefined,
            .diffusers = undefined,
            .predelay = undefined,
            .size = .at(sizeShare(settings.size)),
            .gains = undefined,
            .damping = .at(dampingOf(settings.damping, sample_rate)),
            .predelay_samples = .at(predelayOf(settings.predelay, sample_rate)),
            .width = .at(settings.width),
            .mix = .at(settings.mix),
            .settings = settings,
        };
        var made: usize = 0;
        errdefer for (self.lines[0..made]) |*d| d.deinit(gpa);
        for (&self.lines, line_lengths) |*d, length| {
            d.* = try .init(gpa, length * scale);
            made += 1;
        }
        var diffusers_made: usize = 0;
        errdefer for (0..diffusers_made) |n| self.diffusers[n / 4][n % 4].delay.deinit(gpa);
        for (0..2) |side| for (diffuser_lengths, 0..) |length, i| {
            const samples = @round((length + @as(f64, if (side == 1) diffuser_spread else 0)) * scale);
            self.diffusers[side][i] = .{ .delay = try .init(gpa, samples), .length = @max(samples, 1) };
            diffusers_made += 1;
        };
        var predelays_made: usize = 0;
        errdefer for (self.predelay[0..predelays_made]) |*d| d.deinit(gpa);
        for (&self.predelay) |*d| {
            d.* = try .init(gpa, predelayOf(max_predelay_ms, sample_rate) + 1);
            predelays_made += 1;
        }
        const targets = self.gainsFor(settings.decay, self.size.target);
        for (&self.gains, targets) |*g, t| g.* = .at(t);
        return self;
    }

    pub fn deinit(self: *Reverb, gpa: std.mem.Allocator) void {
        for (&self.lines) |*d| d.deinit(gpa);
        for (&self.diffusers) |*side| for (side) |*a| a.delay.deinit(gpa);
        for (&self.predelay) |*d| d.deinit(gpa);
    }

    /// Silence: no echo left.
    pub fn reset(self: *Reverb) void {
        for (&self.lines) |*d| d.clear();
        for (&self.diffusers) |*side| for (side) |*a| a.delay.clear();
        for (&self.predelay) |*d| d.clear();
        self.damped = @splat(0);
    }

    fn sizeShare(size: f64) f64 {
        return min_size + (1 - min_size) * std.math.clamp(size, 0, 1);
    }

    fn dampingOf(hz: f64, sample_rate: f64) f64 {
        const cutoff = std.math.clamp(hz, 20, sample_rate * 0.45);
        return 1 - @exp(-2 * std.math.pi * cutoff / sample_rate);
    }

    fn predelayOf(ms: f64, sample_rate: f64) f64 {
        return std.math.clamp(ms, 0, max_predelay_ms) * sample_rate / 1000;
    }

    /// Each line's gain per trip round the loop, for echoes that fall 60 dB in `decay`.
    fn gainsFor(self: *const Reverb, decay: f64, share: f64) [lines]f64 {
        var gains: [lines]f64 = undefined;
        const seconds = @max(decay, 0.05);
        for (&gains, line_lengths) |*g, length| {
            const trip = length * self.scale * share / self.sample_rate;
            g.* = std.math.pow(f64, 10, -3 * trip / seconds);
        }
        return gains;
    }

    /// Changes the knobs; they glide there. Any thread that owns the reverb, never mid-block.
    pub fn set(self: *Reverb, settings: Settings) void {
        self.settings = settings;
        self.size.target = sizeShare(settings.size);
        const targets = self.gainsFor(settings.decay, self.size.target);
        for (&self.gains, targets) |*g, t| g.target = t;
        self.damping.target = dampingOf(settings.damping, self.sample_rate);
        self.predelay_samples.target = predelayOf(settings.predelay, self.sample_rate);
        self.width.target = std.math.clamp(settings.width, 0, 1);
        self.mix.target = std.math.clamp(settings.mix, 0, 1);
    }

    /// Runs `left` and `right` through the reverb in place.
    pub fn process(self: *Reverb, left: []f32, right: []f32) void {
        std.debug.assert(left.len == right.len);
        const k = self.k;
        for (left, right) |*l, *r| {
            const share = self.size.step(k);
            const damping: f32 = @floatCast(self.damping.step(k));
            const pre = self.predelay_samples.step(k);
            const width: f32 = @floatCast(self.width.step(k));
            const mix: f32 = @floatCast(self.mix.step(k));

            // The pre-delay, then the diffusers.
            self.predelay[0].write(l.*);
            self.predelay[1].write(r.*);
            var in: [2]f32 = .{ self.predelay[0].read(pre), self.predelay[1].read(pre) };
            for (&in, &self.diffusers) |*x, *side| {
                for (side) |*a| x.* = a.run(x.*);
            }

            // The network: read, damp, scale, mix and feed back.
            var out: [lines]f32 = undefined;
            var sum: f32 = 0;
            for (&out, &self.lines, &self.damped, &self.gains, line_lengths) |*o, *d, *state, *gain, length| {
                const g: f32 = @floatCast(gain.step(k));
                const x = d.read(@max(length * self.scale * share - 1, 1));
                state.* += (x - state.*) * damping;
                o.* = state.* * g;
                sum += o.*;
            }
            const householder = sum * (2.0 / @as(f32, lines));
            var wet_l: f32 = 0;
            var wet_r: f32 = 0;
            for (out, &self.lines, 0..) |o, *d, i| {
                const feed = o - householder + 0.35 * in[i % 2] + tiny;
                d.write(feed);
                // Each line goes to both sides, with signs that differ between them.
                wet_l += if (i % 4 < 2) o else -o;
                wet_r += if (i % 2 == 0) o else -o;
            }
            wet_l *= 0.35;
            wet_r *= 0.35;
            const mid = 0.5 * (wet_l + wet_r);
            const side = 0.5 * (wet_l - wet_r) * width;
            l.* = l.* * (1 - mix) + (mid + side) * mix;
            r.* = r.* * (1 - mix) + (mid - side) * mix;
        }
    }
};

const testing = std.testing;

fn impulseResponse(reverb: *Reverb, frames: usize, block: usize, out_left: []f32, out_right: []f32) void {
    @memset(out_left[0..frames], 0);
    @memset(out_right[0..frames], 0);
    out_left[0] = 1;
    out_right[0] = 1;
    var at: usize = 0;
    while (at < frames) : (at += block) {
        const n = @min(block, frames - at);
        reverb.process(out_left[at..][0..n], out_right[at..][0..n]);
    }
}

test "an impulse rings out and dies away" {
    var reverb: Reverb = try .init(testing.allocator, 48000, .{ .mix = 1, .decay = 1, .predelay = 0 });
    defer reverb.deinit(testing.allocator);
    const frames = 48000 * 3;
    const left = try testing.allocator.alloc(f32, frames);
    defer testing.allocator.free(left);
    const right = try testing.allocator.alloc(f32, frames);
    defer testing.allocator.free(right);
    impulseResponse(&reverb, frames, 256, left, right);
    var early: f32 = 0;
    var late: f32 = 0;
    for (left[0..24000], right[0..24000]) |l, r| early += l * l + r * r;
    for (left[96000..], right[96000..]) |l, r| {
        try testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
        late += l * l + r * r;
    }
    try testing.expect(early > 0.01);
    // Two seconds after a one-second decay: more than 60 dB down.
    try testing.expect(late < early * 1e-6);
    var differs = false;
    for (left[0..24000], right[0..24000]) |l, r| differs = differs or l != r;
    try testing.expect(differs);
}

test "the same sound whatever the blocks, also while a knob glides" {
    const gpa = testing.allocator;
    var outs: [3][2][]f32 = undefined;
    for (&outs, [_]usize{ 1, 77, 4096 }) |*out, block| {
        var reverb: Reverb = try .init(gpa, 44100, .{});
        defer reverb.deinit(gpa);
        out[0] = try gpa.alloc(f32, 20000);
        out[1] = try gpa.alloc(f32, 20000);
        impulseResponse(&reverb, 10000, block, out[0], out[1]);
        // A knob turned at the same frame in each.
        reverb.set(.{ .size = 0.1, .decay = 8, .width = 0.2, .mix = 0.9, .predelay = 50 });
        @memset(out[0][10000..], 0);
        @memset(out[1][10000..], 0);
        var at: usize = 10000;
        while (at < 20000) : (at += block) {
            const n = @min(block, 20000 - at);
            reverb.process(out[0][at..][0..n], out[1][at..][0..n]);
        }
    }
    defer for (outs) |out| {
        gpa.free(out[0]);
        gpa.free(out[1]);
    };
    for (outs[1..]) |out| {
        try testing.expectEqualSlices(f32, outs[0][0], out[0]);
        try testing.expectEqualSlices(f32, outs[0][1], out[1]);
    }
}

test "fully dry passes the sound through, and reset leaves silence" {
    var reverb: Reverb = try .init(testing.allocator, 48000, .{ .mix = 0 });
    defer reverb.deinit(testing.allocator);
    var left = [_]f32{ 0.5, -0.25, 1, 0 };
    var right = [_]f32{ 0.1, 0.2, 0.3, 0.4 };
    reverb.process(&left, &right);
    try testing.expectEqualSlices(f32, &.{ 0.5, -0.25, 1, 0 }, &left);
    reverb.set(.{ .mix = 1 });
    reverb.reset();
    reverb.mix = .at(1);
    var silent: [64]f32 = @splat(0);
    var silent_r: [64]f32 = @splat(0);
    reverb.process(&silent, &silent_r);
    for (silent) |x| try testing.expect(@abs(x) < 1e-12);
}
