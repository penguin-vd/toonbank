//! A stereo reverb in three parts:
//!
//! - a pre-delay;
//! - early reflections from a shoebox room: the source mirrored in the walls, floor and ceiling
//!   (up to three bounces), each image a tap with its own delay at each ear and its own level,
//!   so the room sounds like a place; six allpasses smooth them into a dense cloud;
//! - a late tail: a feedback delay network of sixteen lines mixed by a Hadamard matrix (each
//!   line feeds every line equally, so none rings on its own like a comb filter), fed
//!   through allpass diffusers, each line's length slowly moving ("motion", which takes away
//!   the metallic ring of fixed lines), each with an allpass of its own for density, its highs
//!   above the damping frequency fading twice as fast, and scaled so its echoes fall by 60 dB
//!   in the decay time; a low cut keeps the tail's lows from piling up.
//!
//! Every knob glides to its target one sample at a time and every oscillator counts frames, so
//! the output is the same whatever the blocks it is processed in. Its buffers are made by
//! `init`; `process` never allocates.

const std = @import("std");

const lines = 16;
/// The lines' lengths at the largest size, in samples at 48 kHz: about 47 to 119 ms, spread so
/// their echoes don't line up, and long enough together that the tail's resonances overlap
/// rather than ring one by one.
const line_lengths = [lines]f64{ 2251, 2459, 2683, 2879, 3083, 3301, 3527, 3761, 3989, 4211, 4441, 4663, 4909, 5153, 5419, 5701 };
/// The smallest size, as a share of the largest.
const min_size = 0.2;
/// Each side's diffusers, in samples at 48 kHz; the right side's are a little longer.
const diffuser_lengths = [4]f64{ 142, 107, 379, 277 };
const diffuser_spread = 23;
const diffusion = 0.7;
pub const max_predelay_ms = 200;
/// How far, at most, a line's length moves with full motion, in samples at 48 kHz.
const motion_depth = 40;
/// The allpass inside each line, in samples at 48 kHz, and how much it diffuses.
const line_diffuser_lengths = [lines]f64{ 67, 79, 97, 113, 131, 149, 167, 181, 199, 223, 241, 263, 283, 307, 331, 353 };
const line_diffusion = 0.5;
/// The allpasses that smooth the early reflections into a cloud, in samples at 48 kHz.
const early_diffuser_lengths = [early_stages]f64{ 89, 131, 193, 277, 383, 541 };
const early_stages = 6;
const early_diffusion = 0.62;
/// How long a knob takes to glide most of the way to its target.
const glide_seconds = 0.02;
/// Keeps the loop out of denormal numbers once the sound has died away.
const tiny = 1e-20;

/// The room at the largest size, in metres: length, width, height.
const room_size = [3]f64{ 28, 19, 11 };
/// Where the source and the listener stand, as shares of the room.
const source_at = [3]f64{ 0.28, 0.62, 0.4 };
const listener_at = [3]f64{ 0.72, 0.4, 0.45 };
const speed_of_sound = 343;
/// What a wall gives back of a reflection.
const wall_gain = 0.8;
const max_taps = 64;
const max_bounces = 3;

/// A ring buffer read at a fractional delay.
const Delay = struct {
    buffer: []f32,
    mask: usize,
    at: usize = 0,

    fn init(gpa: std.mem.Allocator, longest: f64) !Delay {
        const size = std.math.ceilPowerOfTwo(usize, @as(usize, @intFromFloat(@ceil(longest))) + 4) catch return error.TooLong;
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

    /// What was written `delay` samples ago (0: the last), between samples linearly.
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
    g: f32,

    fn init(gpa: std.mem.Allocator, samples: f64, g: f32) !Allpass {
        return .{ .delay = try .init(gpa, samples), .length = @max(samples, 1), .g = g };
    }

    fn run(self: *Allpass, x: f32) f32 {
        const old = self.delay.read(self.length - 1);
        const v = x + self.g * old;
        self.delay.write(v);
        return old - self.g * v;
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

/// One early reflection at the largest size: when it reaches each ear, and how loud.
const Tap = struct { seconds: f64, left_seconds: f64, right_seconds: f64, left: f32, right: f32 };
/// How much later a sound from the side reaches the far ear.
const ear_gap = 0.0006;

/// The image sources of the room, up to `max_bounces`, sorted by arrival. The direct sound is
/// left out: the dry signal is the direct sound.
fn roomTaps() struct { taps: [max_taps]Tap, count: usize } {
    var found: [max_taps * 2]Tap = undefined;
    var n: usize = 0;
    const src = .{ room_size[0] * source_at[0], room_size[1] * source_at[1], room_size[2] * source_at[2] };
    const lis = .{ room_size[0] * listener_at[0], room_size[1] * listener_at[1], room_size[2] * listener_at[2] };
    const direct = @sqrt((src[0] - lis[0]) * (src[0] - lis[0]) + (src[1] - lis[1]) * (src[1] - lis[1]) + (src[2] - lis[2]) * (src[2] - lis[2]));
    const most: i32 = max_bounces;
    var ix: i32 = -most;
    while (ix <= most) : (ix += 1) {
        var iy: i32 = -most;
        while (iy <= most) : (iy += 1) {
            var iz: i32 = -most;
            while (iz <= most) : (iz += 1) {
                const bounces = @abs(ix) + @abs(iy) + @abs(iz);
                if (bounces == 0 or bounces > max_bounces) continue;
                const image = [3]f64{ mirror(src[0], room_size[0], ix), mirror(src[1], room_size[1], iy), mirror(src[2], room_size[2], iz) };
                const dx = image[0] - lis[0];
                const dy = image[1] - lis[1];
                const dz = image[2] - lis[2];
                const distance = @sqrt(dx * dx + dy * dy + dz * dz);
                const level = std.math.pow(f64, wall_gain, @floatFromInt(bounces)) * direct / distance;
                // Left and right by where it comes from across the room (y), equal power.
                const side = std.math.clamp(dy / distance, -1, 1);
                const angle = (side + 1) * std.math.pi / 4;
                if (n == found.len) break;
                const seconds = (distance - direct) / speed_of_sound;
                found[n] = .{
                    .seconds = seconds,
                    .left_seconds = seconds + @max(side, 0) * ear_gap,
                    .right_seconds = seconds + @max(-side, 0) * ear_gap,
                    .left = @floatCast(level * @cos(angle)),
                    .right = @floatCast(level * @sin(angle)),
                };
                n += 1;
            }
        }
    }
    std.mem.sort(Tap, found[0..n], {}, struct {
        fn earlier(_: void, a: Tap, b: Tap) bool {
            return a.seconds < b.seconds;
        }
    }.earlier);
    var out: [max_taps]Tap = undefined;
    const count = @min(n, max_taps);
    @memcpy(out[0..count], found[0..count]);
    // The same loudness whatever the room: the taps together as loud as one.
    var energy: f64 = 0;
    for (out[0..count]) |t| energy += t.left * t.left + t.right * t.right;
    const norm: f32 = @floatCast(1 / @sqrt(@max(energy, 1e-9)));
    for (out[0..count]) |*t| {
        t.left *= norm;
        t.right *= norm;
    }
    return .{ .taps = out, .count = count };
}

/// Where the source's image lies after `n` bounces along one axis of a room `size` long.
fn mirror(at: f64, size: f64, n: i32) f64 {
    const whole: f64 = @floatFromInt(n);
    return if (@mod(n, 2) == 0) whole * size + at else whole * size + (size - at);
}

pub const Settings = struct {
    /// 0 to 1: the room, from a small one to a hall.
    size: f64 = 0.6,
    /// Seconds for the echoes to fall by 60 dB.
    decay: f64 = 2.5,
    /// Above it the echoes fade twice as fast, in Hz.
    damping: f64 = 4000,
    /// Milliseconds before the first echo.
    predelay: f64 = 10,
    /// 0 for mono echoes, 1 for wide ones.
    width: f64 = 1,
    /// 0 for only the dry sound, 1 for only the echoes.
    mix: f64 = 0.3,
    /// 0 to 1: the early reflections against the tail.
    early: f64 = 0.5,
    /// Where the echoes' lows are cut, in Hz.
    lowcut: f64 = 80,
    /// 0 to 1: how much the tail's lines move.
    motion: f64 = 0.3,
};

pub const Reverb = struct {
    sample_rate: f64,
    /// Sample-rate scale of the lengths at 48 kHz.
    scale: f64,
    k: f64,
    lines: [lines]Delay,
    diffusers: [2][4]Allpass,
    line_diffusers: [lines]Allpass,
    early_diffusers: [2][early_stages]Allpass,
    predelay: [2]Delay,
    /// The pre-delayed input, for the early reflections.
    early_line: Delay,
    taps: [max_taps]Tap,
    tap_count: usize,
    /// Each line's low-pass state.
    damped: [lines]f32 = @splat(0),
    /// The low cut's two one-pole stages on each side.
    lowcut_state: [2][2]f32 = @splat(@splat(0)),
    lowcut_last: [2][2]f32 = @splat(@splat(0)),
    /// Frames since the start, for the lines' motion.
    frame: u64 = 0,

    // The knobs, gliding.
    size: Glide,
    gains: [lines]Glide,
    damping: Glide,
    lowcut: Glide,
    predelay_samples: Glide,
    width: Glide,
    mix: Glide,
    early: Glide,
    motion: Glide,
    settings: Settings,

    pub fn init(gpa: std.mem.Allocator, sample_rate: f64, settings: Settings) !Reverb {
        const scale = sample_rate / 48000;
        const room = roomTaps();
        var self: Reverb = .{
            .sample_rate = sample_rate,
            .scale = scale,
            .k = 1 - @exp(-1 / (glide_seconds * sample_rate)),
            .lines = undefined,
            .diffusers = undefined,
            .line_diffusers = undefined,
            .early_diffusers = undefined,
            .predelay = undefined,
            .early_line = undefined,
            .taps = room.taps,
            .tap_count = room.count,
            .size = .at(sizeShare(settings.size)),
            .gains = undefined,
            .damping = .at(onePole(settings.damping, sample_rate)),
            .lowcut = .at(lowcutOf(settings.lowcut, sample_rate)),
            .predelay_samples = .at(predelayOf(settings.predelay, sample_rate)),
            .width = .at(settings.width),
            .mix = .at(settings.mix),
            .early = .at(settings.early),
            .motion = .at(settings.motion),
            .settings = settings,
        };
        var made: usize = 0;
        errdefer for (self.lines[0..made]) |*d| d.deinit(gpa);
        for (&self.lines, line_lengths) |*d, length| {
            d.* = try .init(gpa, (length + motion_depth + 2) * scale);
            made += 1;
        }
        var diffusers_made: usize = 0;
        errdefer for (0..diffusers_made) |n| self.diffusers[n / 4][n % 4].delay.deinit(gpa);
        for (0..2) |side| for (diffuser_lengths, 0..) |length, i| {
            const samples = @round((length + @as(f64, if (side == 1) diffuser_spread else 0)) * scale);
            self.diffusers[side][i] = try .init(gpa, samples, diffusion);
            diffusers_made += 1;
        };
        var line_diffusers_made: usize = 0;
        errdefer for (self.line_diffusers[0..line_diffusers_made]) |*a| a.delay.deinit(gpa);
        for (&self.line_diffusers, line_diffuser_lengths) |*a, length| {
            a.* = try .init(gpa, @round(length * scale), line_diffusion);
            line_diffusers_made += 1;
        }
        var early_made: usize = 0;
        errdefer for (0..early_made) |n| self.early_diffusers[n / early_stages][n % early_stages].delay.deinit(gpa);
        for (0..2) |side| for (early_diffuser_lengths, 0..) |length, i| {
            const samples = @round((length + @as(f64, if (side == 1) 13 else 0)) * scale);
            self.early_diffusers[side][i] = try .init(gpa, samples, early_diffusion);
            early_made += 1;
        };
        var predelays_made: usize = 0;
        errdefer for (self.predelay[0..predelays_made]) |*d| d.deinit(gpa);
        for (&self.predelay) |*d| {
            d.* = try .init(gpa, predelayOf(max_predelay_ms, sample_rate) + 1);
            predelays_made += 1;
        }
        const last_tap = room.taps[room.count - 1].seconds + ear_gap;
        self.early_line = try .init(gpa, last_tap * sample_rate + 2);
        errdefer self.early_line.deinit(gpa);
        const targets = self.gainsFor(settings.decay, self.size.target);
        for (&self.gains, targets) |*g, t| g.* = .at(t);
        return self;
    }

    pub fn deinit(self: *Reverb, gpa: std.mem.Allocator) void {
        for (&self.lines) |*d| d.deinit(gpa);
        for (&self.diffusers) |*side| for (side) |*a| a.delay.deinit(gpa);
        for (&self.line_diffusers) |*a| a.delay.deinit(gpa);
        for (&self.early_diffusers) |*side| for (side) |*a| a.delay.deinit(gpa);
        for (&self.predelay) |*d| d.deinit(gpa);
        self.early_line.deinit(gpa);
    }

    /// Silence: no echo left.
    pub fn reset(self: *Reverb) void {
        for (&self.lines) |*d| d.clear();
        for (&self.diffusers) |*side| for (side) |*a| a.delay.clear();
        for (&self.line_diffusers) |*a| a.delay.clear();
        for (&self.early_diffusers) |*side| for (side) |*a| a.delay.clear();
        for (&self.predelay) |*d| d.clear();
        self.early_line.clear();
        self.damped = @splat(0);
        self.lowcut_state = @splat(@splat(0));
        self.lowcut_last = @splat(@splat(0));
    }

    fn sizeShare(size: f64) f64 {
        return min_size + (1 - min_size) * std.math.clamp(size, 0, 1);
    }

    /// A one-pole low-pass's coefficient for `hz`.
    fn onePole(hz: f64, sample_rate: f64) f64 {
        const cutoff = std.math.clamp(hz, 10, sample_rate * 0.45);
        return 1 - @exp(-2 * std.math.pi * cutoff / sample_rate);
    }

    fn lowcutOf(hz: f64, sample_rate: f64) f64 {
        return onePole(std.math.clamp(hz, 10, 2000), sample_rate);
    }

    fn predelayOf(ms: f64, sample_rate: f64) f64 {
        return std.math.clamp(ms, 0, max_predelay_ms) * sample_rate / 1000;
    }

    /// Each line's gain per trip round the loop, for echoes that fall 60 dB in `decay`.
    fn gainsFor(self: *const Reverb, decay: f64, share: f64) [lines]f64 {
        var gains: [lines]f64 = undefined;
        const seconds = @max(decay, 0.05);
        for (&gains, line_lengths, line_diffuser_lengths) |*g, length, diffuser| {
            const trip = (length * share + diffuser) * self.scale / self.sample_rate;
            g.* = std.math.pow(f64, 10, -3 * trip / seconds);
        }
        return gains;
    }

    /// Changes the knobs; they glide there. Never mid-block.
    pub fn set(self: *Reverb, settings: Settings) void {
        self.settings = settings;
        self.size.target = sizeShare(settings.size);
        const targets = self.gainsFor(settings.decay, self.size.target);
        for (&self.gains, targets) |*g, t| g.target = t;
        self.damping.target = onePole(settings.damping, self.sample_rate);
        self.lowcut.target = lowcutOf(settings.lowcut, self.sample_rate);
        self.predelay_samples.target = predelayOf(settings.predelay, self.sample_rate);
        self.width.target = std.math.clamp(settings.width, 0, 1);
        self.mix.target = std.math.clamp(settings.mix, 0, 1);
        self.early.target = std.math.clamp(settings.early, 0, 1);
        self.motion.target = std.math.clamp(settings.motion, 0, 1);
    }

    /// Runs `left` and `right` through the reverb in place.
    pub fn process(self: *Reverb, left: []f32, right: []f32) void {
        std.debug.assert(left.len == right.len);
        const k = self.k;
        // Each line moves at its own slow rate, between 0.13 and 0.9 Hz.
        const two_pi = 2 * std.math.pi;
        for (left, right) |*l, *r| {
            const share = self.size.step(k);
            const damping: f32 = @floatCast(self.damping.step(k));
            const low: f32 = @floatCast(self.lowcut.step(k));
            const pre = self.predelay_samples.step(k);
            const width: f32 = @floatCast(self.width.step(k));
            const mix: f32 = @floatCast(self.mix.step(k));
            const early: f32 = @floatCast(self.early.step(k));
            const depth = self.motion.step(k) * motion_depth * self.scale;
            const t = @as(f64, @floatFromInt(self.frame)) / self.sample_rate;
            self.frame += 1;

            // The pre-delay.
            self.predelay[0].write(l.*);
            self.predelay[1].write(r.*);
            const in_l = self.predelay[0].read(pre);
            const in_r = self.predelay[1].read(pre);

            // The early reflections, from the room's taps on the mono input.
            self.early_line.write(0.5 * (in_l + in_r));
            var er_l: f32 = 0;
            var er_r: f32 = 0;
            const room_scale = share * self.sample_rate;
            for (self.taps[0..self.tap_count]) |tap| {
                er_l += self.early_line.read(tap.left_seconds * room_scale) * tap.left;
                er_r += self.early_line.read(tap.right_seconds * room_scale) * tap.right;
            }
            for (&self.early_diffusers[0]) |*a| er_l = a.run(er_l);
            for (&self.early_diffusers[1]) |*a| er_r = a.run(er_r);

            // The tail's input, diffused. Not the reflections: their regular spacing would colour
            // the tail like a comb.
            var in: [2]f32 = .{ in_l, in_r };
            for (&in, &self.diffusers) |*x, *side| {
                for (side) |*a| x.* = a.run(x.*);
            }

            // The network: read (moving), damp, scale, mix and feed back.
            var out: [lines]f32 = undefined;
            for (&out, &self.lines, &self.line_diffusers, &self.damped, &self.gains, line_lengths, 0..) |*o, *d, *a, *state, *gain, length, i| {
                const g: f32 = @floatCast(gain.step(k));
                const rate = 0.13 + 0.77 * @as(f64, @floatFromInt(i)) / (lines - 1);
                const wobble = depth * (1 + @sin(two_pi * rate * t + @as(f64, @floatFromInt(i)) * 1.7)) * 0.5;
                const x = a.run(d.read(@max(length * self.scale * share - 1 - wobble, 1)));
                // A shelf: the lows at the line's gain, the highs at its square, so they fade
                // twice as fast.
                state.* += (x - state.*) * damping;
                o.* = (state.* + (x - state.*) * g) * g;
            }
            var mixed = out;
            hadamard(&mixed);
            var late_l: f32 = 0;
            var late_r: f32 = 0;
            for (out, &self.lines, 0..) |o, *d, i| {
                d.write(mixed[i] + 0.3 * in[i % 2] + tiny);
                // Each line goes to both sides, with signs that differ between them.
                late_l += if ((i / 2) % 2 == 0) o else -o;
                late_r += if (i % 2 == 0) o else -o;
            }

            // Early against late, then the low cut (two one-pole high-passes) and the width.
            var wet: [2]f32 = .{
                early * 0.9 * er_l + (1 - 0.5 * early) * 0.25 * late_l,
                early * 0.9 * er_r + (1 - 0.5 * early) * 0.25 * late_r,
            };
            for (&wet, &self.lowcut_state, &self.lowcut_last) |*x, *states, *lasts| {
                for (states, lasts) |*lp, *last| {
                    lp.* += (x.* - lp.*) * low;
                    last.* = x.* - lp.*;
                    x.* = last.*;
                }
            }
            const mid = 0.5 * (wet[0] + wet[1]);
            const side = 0.5 * (wet[0] - wet[1]) * width;
            l.* = l.* * (1 - mix) + (mid + side) * mix;
            r.* = r.* * (1 - mix) + (mid - side) * mix;
        }
    }
};

/// The fast Walsh-Hadamard transform, scaled to keep the energy: an orthogonal mix of all.
fn hadamard(x: *[lines]f32) void {
    var span: usize = 1;
    while (span < lines) : (span *= 2) {
        var i: usize = 0;
        while (i < lines) : (i += span * 2) {
            for (i..i + span) |j| {
                const a = x[j];
                const b = x[j + span];
                x[j] = a + b;
                x[j + span] = a - b;
            }
        }
    }
    const norm = 1 / @sqrt(@as(f32, lines));
    for (x) |*v| v.* *= norm;
}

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

/// The time the response takes to fall 60 dB, from its fall from -5 to -35 dB (T30), by
/// Schroeder's backward integration.
fn measuredDecay(left: []const f32, right: []const f32, sample_rate: f64) f64 {
    var total: f64 = 0;
    for (left, right) |l, r| total += l * l + r * r;
    var remaining = total;
    var at5: ?usize = null;
    var at35: ?usize = null;
    for (left, right, 0..) |l, r, i| {
        const db = 10 * @log10(@max(remaining / total, 1e-30));
        if (at5 == null and db <= -5) at5 = i;
        if (at35 == null and db <= -35) {
            at35 = i;
            break;
        }
        remaining -= l * l + r * r;
    }
    const span: f64 = @floatFromInt(at35.? - at5.?);
    return 2 * span / sample_rate;
}

test "the room's reflections arrive after the direct sound, and add up to one" {
    const room = roomTaps();
    try testing.expect(room.count >= 16);
    var energy: f64 = 0;
    for (room.taps[0..room.count], 0..) |tap, i| {
        try testing.expect(tap.seconds > 0);
        if (i > 0) try testing.expect(tap.seconds >= room.taps[i - 1].seconds);
        energy += tap.left * tap.left + tap.right * tap.right;
    }
    try testing.expectApproxEqAbs(@as(f64, 1), energy, 1e-4);
}

test "the tail falls 60 dB in the decay time" {
    const gpa = testing.allocator;
    for ([_]f64{ 0.8, 2.5 }) |decay| {
        var reverb: Reverb = try .init(gpa, 48000, .{ .mix = 1, .decay = decay, .predelay = 0, .early = 0, .lowcut = 20, .damping = 20000, .motion = 0.3 });
        defer reverb.deinit(gpa);
        const frames: usize = @intFromFloat(48000 * decay * 1.5);
        const left = try gpa.alloc(f32, frames);
        defer gpa.free(left);
        const right = try gpa.alloc(f32, frames);
        defer gpa.free(right);
        impulseResponse(&reverb, frames, 512, left, right);
        const measured = measuredDecay(left, right, 48000);
        try testing.expect(measured > decay * 0.8 and measured < decay * 1.2);
    }
}

test "an impulse rings out wide and dies away" {
    const gpa = testing.allocator;
    var reverb: Reverb = try .init(gpa, 48000, .{ .mix = 1, .decay = 1, .predelay = 0 });
    defer reverb.deinit(gpa);
    const frames = 48000 * 3;
    const left = try gpa.alloc(f32, frames);
    defer gpa.free(left);
    const right = try gpa.alloc(f32, frames);
    defer gpa.free(right);
    impulseResponse(&reverb, frames, 256, left, right);
    var early: f32 = 0;
    var late: f32 = 0;
    var lr: f64 = 0;
    var ll: f64 = 0;
    var rr: f64 = 0;
    for (left[0..24000], right[0..24000]) |l, r| {
        early += l * l + r * r;
        lr += l * r;
        ll += l * l;
        rr += r * r;
    }
    for (left[96000..], right[96000..]) |l, r| {
        try testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
        late += l * l + r * r;
    }
    try testing.expect(early > 0.01);
    // Two seconds after a one-second decay: more than 60 dB down.
    try testing.expect(late < early * 1e-6);
    // Wide: the sides are far from the same.
    try testing.expect(@abs(lr / @sqrt(ll * rr)) < 0.5);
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
        reverb.set(.{ .size = 0.1, .decay = 8, .width = 0.2, .mix = 0.9, .predelay = 50, .early = 1, .lowcut = 400, .motion = 1 });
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
