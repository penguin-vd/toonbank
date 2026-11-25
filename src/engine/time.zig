//! Musical time. Positions are ticks at 960 PPQ; v1 has one tempo, so the tempo map is a ratio.

const std = @import("std");

pub const ppq = 960;

pub fn framesPerTick(bpm: f64, sample_rate: u32) f64 {
    return @as(f64, @floatFromInt(sample_rate)) * 60.0 / (bpm * ppq);
}

/// A loop of `ticks` repeating from frame 0. Its length in frames is usually fractional, so every
/// boundary is rounded from the exact multiple: iterations stay on tempo and never drift.
pub const Loop = struct {
    /// Frames per iteration, at least 1.
    length: f64,
    frames_per_tick: f64,
    ticks: u32,

    pub fn init(bpm: f64, ticks: u32, sample_rate: u32) Loop {
        const fpt = framesPerTick(bpm, sample_rate);
        return .{
            .length = @max(1.0, fpt * @as(f64, @floatFromInt(ticks))),
            .frames_per_tick = fpt,
            .ticks = ticks,
        };
    }

    /// First frame of iteration `k`.
    pub fn start(self: Loop, k: u64) u64 {
        return @intFromFloat(@round(@as(f64, @floatFromInt(k)) * self.length));
    }

    /// The iteration that frame `pos` falls in.
    pub fn indexAt(self: Loop, pos: u64) u64 {
        var k: u64 = @intFromFloat(@as(f64, @floatFromInt(pos)) / self.length);
        // The division and the rounding of `start` can disagree by one at a boundary.
        while (k > 0 and self.start(k) > pos) k -= 1;
        while (self.start(k + 1) <= pos) k += 1;
        return k;
    }

    /// Position within the loop, in ticks, of frame `pos`.
    pub fn tickAt(self: Loop, pos: u64) f64 {
        const offset: f64 = @floatFromInt(pos - self.start(self.indexAt(pos)));
        return @min(offset / self.frames_per_tick, @as(f64, @floatFromInt(self.ticks)));
    }

    /// The frame, in the first iteration, closest to `tick`.
    pub fn frameOfTick(self: Loop, tick: f64) u64 {
        const frame: u64 = @intFromFloat(@round(@max(0, tick) * self.frames_per_tick));
        return @min(frame, self.start(1) - 1);
    }
};

test "boundaries don't drift and every frame belongs to one iteration" {
    const loop: Loop = .init(130, ppq, 48000); // 22153.846… frames per beat
    try std.testing.expectEqual(22154, loop.start(1));
    try std.testing.expectEqual(288000, loop.start(13)); // 13 beats at 130 BPM are exactly 6 s
    var k: u64 = 1;
    while (k < 2000) : (k += 1) {
        try std.testing.expectEqual(k, loop.indexAt(loop.start(k)));
        try std.testing.expectEqual(k - 1, loop.indexAt(loop.start(k) - 1));
    }
}
