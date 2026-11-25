//! Musical time. Positions are ticks at 960 PPQ; v1 has one tempo.

const std = @import("std");

pub const ppq = 960;
/// Four beats to the bar; v1 has no other time signature.
pub const bar_ticks = 4 * ppq;

pub fn framesPerTick(bpm: f64, sample_rate: u32) f64 {
    return @as(f64, @floatFromInt(sample_rate)) * 60.0 / (bpm * ppq);
}

/// Converts between frames and ticks from an anchor, which moves whenever the tempo, the sample
/// rate or the playhead jumps. Between moves every conversion is a pure function of its argument,
/// so where a note lands never depends on how the audio was split into blocks.
pub const TempoMap = struct {
    /// The frame at which the playhead was (or will be) at `anchor_tick`.
    anchor_frame: u64 = 0,
    anchor_tick: f64 = 0,
    frames_per_tick: f64,

    /// For frames from the anchor on.
    pub fn tickAt(self: TempoMap, frame: u64) f64 {
        const elapsed: f64 = @floatFromInt(frame - self.anchor_frame);
        return self.anchor_tick + elapsed / self.frames_per_tick;
    }

    /// The frame during which `tick` occurs; the anchor's for a tick that has already passed.
    /// Computed from the tick itself, never summed, so a fractional beat length doesn't drift.
    pub fn frameOf(self: TempoMap, tick: u64) u64 {
        const offset = (@as(f64, @floatFromInt(tick)) - self.anchor_tick) * self.frames_per_tick;
        if (offset <= 0) return self.anchor_frame;
        return self.anchor_frame + @as(u64, @intFromFloat(offset));
    }

    /// The first whole tick that occurs at `frame` or later.
    pub fn firstTickFrom(self: TempoMap, frame: u64) u64 {
        // The margin keeps a tick that is exactly on the frame from rounding past it.
        return @intFromFloat(@max(0, @ceil(self.tickAt(frame) - 1e-6)));
    }
};

test "ticks land on their frames without drift" {
    const map: TempoMap = .{ .frames_per_tick = framesPerTick(130, 48000) }; // 23.0769… per tick
    try std.testing.expectEqual(0, map.frameOf(0));
    try std.testing.expectEqual(22153, map.frameOf(ppq));
    try std.testing.expectEqual(288000, map.frameOf(13 * ppq)); // 13 beats at 130 BPM are 6 s
    try std.testing.expectEqual(ppq, map.firstTickFrom(22153));
    try std.testing.expectEqual(ppq + 1, map.firstTickFrom(22154));
}

test "an anchor in the middle of the timeline" {
    const map: TempoMap = .{ .anchor_frame = 1000, .anchor_tick = 10.5, .frames_per_tick = 10 };
    try std.testing.expectEqual(1000, map.frameOf(10));
    try std.testing.expectEqual(1005, map.frameOf(11));
    try std.testing.expectEqual(11, map.firstTickFrom(1000));
    try std.testing.expectEqual(11.5, map.tickAt(1010));
}
