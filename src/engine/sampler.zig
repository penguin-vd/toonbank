//! Sample voices and channel gains. Audio thread.
//!
//! Everything that moves counts frames: a voice's source position comes from its age, fades and
//! gain ramps from the frames since they began. So the output is the same whatever the block size.

const std = @import("std");
const graph_zig = @import("graph.zig");
const hermite4 = @import("../dsp/interpolate.zig").hermite4;
const Shared = @import("../io/sample.zig").Shared;

const ChannelParams = graph_zig.ChannelParams;
const RenderGraph = graph_zig.RenderGraph;
const slot_count = graph_zig.slot_count;

pub const max_voices = 128;
/// Length of a cut-off voice's fade and of a gain change: short, but without a click.
pub const ramp_frames = 128;

const Voice = struct {
    /// Null for a free voice. Borrowed from the graph; see `strays`.
    sample: ?*const Shared = null,
    slot: u8 = 0,
    /// Output frames since the note began.
    age: u64 = 0,
    /// Source frames per output frame.
    ratio: f64 = 1,
    velocity: f32 = 1,
    /// Frames left of the fade out, once cut off.
    fade: ?u32 = null,
};

/// A channel's left and right gain, moving in a straight line to wherever the knobs last put it.
const Gain = struct {
    from: [2]f32 = .{ 0, 0 },
    to: [2]f32 = .{ 0, 0 },
    elapsed: u32 = ramp_frames,

    /// The gain `frames` after the ramp began.
    fn at(self: Gain, frames: usize) [2]f32 {
        if (frames >= ramp_frames) return self.to;
        const t = @as(f32, @floatFromInt(frames)) / ramp_frames;
        return .{
            self.from[0] + (self.to[0] - self.from[0]) * t,
            self.from[1] + (self.to[1] - self.from[1]) * t,
        };
    }
};

pub const Sampler = struct {
    voices: [max_voices]Voice = @splat(.{}),
    params: [slot_count]ChannelParams = @splat(.{}),
    gains: [slot_count]Gain = @splat(.{}),

    /// `snap` for a channel that wasn't there before: nothing to ramp from.
    pub fn setParams(self: *Sampler, slot: usize, params: ChannelParams, snap: bool) void {
        self.params[slot] = params;
        const level: f32 = if (params.muted) 0 else params.gain;
        // Balance: the centre leaves a stereo sample as it is.
        const target: [2]f32 = .{ level * @min(1, 1 - params.pan), level * @min(1, 1 + params.pan) };
        const gain = &self.gains[slot];
        if (snap) {
            gain.* = .{ .from = target, .to = target };
        } else if (target[0] != gain.to[0] or target[1] != gain.to[1]) {
            gain.* = .{ .from = gain.at(gain.elapsed), .to = target, .elapsed = 0 };
        }
    }

    /// Starts a note. With every voice busy, the oldest is cut off for it.
    pub fn start(self: *Sampler, slot: u8, sample: *const Shared, velocity: f32, output_rate: u32) void {
        var chosen = &self.voices[0];
        for (&self.voices) |*voice| {
            if (voice.sample == null) {
                chosen = voice;
                break;
            }
            if (voice.age > chosen.age) chosen = voice;
        }
        const pitch = std.math.pow(f64, 2, @as(f64, self.params[slot].pitch) / 12.0);
        chosen.* = .{
            .sample = sample,
            .slot = slot,
            .ratio = @as(f64, @floatFromInt(sample.sample.sample_rate)) /
                @as(f64, @floatFromInt(output_rate)) * pitch,
            .velocity = velocity,
        };
    }

    /// Fades out every voice, or only those of `slot`.
    pub fn release(self: *Sampler, slot: ?u8) void {
        for (&self.voices) |*voice| {
            if (voice.sample == null or voice.fade != null) continue;
            if (slot == null or voice.slot == slot.?) voice.fade = ramp_frames;
        }
    }

    pub fn silence(self: *Sampler) void {
        for (&self.voices) |*voice| voice.sample = null;
    }

    /// Fades out the voices playing a sample `graph` no longer has in their slot.
    pub fn releaseStrays(self: *Sampler, graph: *const RenderGraph) void {
        for (&self.voices) |*voice| {
            if (isStray(voice.*, graph) and voice.fade == null) voice.fade = ramp_frames;
        }
    }

    /// Whether any voice still borrows a sample that only an earlier graph holds.
    pub fn strays(self: *const Sampler, graph: *const RenderGraph) bool {
        for (self.voices) |voice| if (isStray(voice, graph)) return true;
        return false;
    }

    fn isStray(voice: Voice, graph: *const RenderGraph) bool {
        const sample = voice.sample orelse return false;
        return graph.slots[voice.slot].sample != sample;
    }

    pub fn activeVoices(self: *const Sampler) usize {
        var count: usize = 0;
        for (self.voices) |voice| count += @intFromBool(voice.sample != null);
        return count;
    }

    /// Adds every voice into `left`/`right`.
    pub fn render(self: *Sampler, left: []f32, right: []f32) void {
        for (&self.voices) |*voice| {
            if (voice.sample != null) renderVoice(voice, self.gains[voice.slot], left, right);
        }
        for (&self.gains) |*gain| {
            gain.elapsed = @intCast(@min(@as(usize, gain.elapsed) + left.len, ramp_frames));
        }
    }

    fn renderVoice(voice: *Voice, gain: Gain, left: []f32, right: []f32) void {
        const data = voice.sample.?.sample;
        const end: f64 = @floatFromInt(data.frames());
        for (left, right, 0..) |*l, *r, i| {
            const source = @as(f64, @floatFromInt(voice.age)) * voice.ratio;
            if (source >= end) {
                voice.sample = null;
                return;
            }
            var level = voice.velocity;
            if (voice.fade) |remaining| {
                if (remaining == 0) {
                    voice.sample = null;
                    return;
                }
                level *= @as(f32, @floatFromInt(remaining)) / ramp_frames;
                voice.fade = remaining - 1;
            }
            const index: usize = @intFromFloat(source);
            const t: f32 = @floatCast(source - @as(f64, @floatFromInt(index)));
            const g = gain.at(gain.elapsed + i + 1);
            l.* += read(data.left, index, t) * level * g[0];
            r.* += read(data.right, index, t) * level * g[1];
            voice.age += 1;
        }
    }

    /// Silence lies before and after the sample.
    fn read(data: []const f32, index: usize, t: f32) f32 {
        const y0 = if (index > 0) data[index - 1] else 0;
        const y2 = if (index + 1 < data.len) data[index + 1] else 0;
        const y3 = if (index + 2 < data.len) data[index + 2] else 0;
        return hermite4(y0, data[index], y2, y3, t);
    }
};
