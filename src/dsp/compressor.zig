//! A feed-forward compressor, linked across left and right: above the threshold the level
//! rises only 1/ratio as fast; the gain follows with the attack and release times. Counts
//! frames only, so it is the same whatever the block size. Audio thread.

const std = @import("std");

pub const Settings = struct {
    threshold_db: f32 = -18,
    ratio: f32 = 4,
    attack_ms: f32 = 10,
    release_ms: f32 = 100,
    makeup_db: f32 = 0,
};

pub const Compressor = struct {
    settings: Settings = .{},
    attack: f32 = 0,
    release: f32 = 0,
    /// The reduction now, in dB (0 or more).
    reduction: f32 = 0,

    pub fn configure(self: *Compressor, settings: Settings, sample_rate: f32) void {
        self.settings = settings;
        self.attack = smoothing(settings.attack_ms, sample_rate);
        self.release = smoothing(settings.release_ms, sample_rate);
    }

    /// How much of the way to the target stays behind each frame, for a time constant in ms.
    fn smoothing(ms: f32, sample_rate: f32) f32 {
        return @exp(-1 / (@max(ms, 0.01) / 1000 * sample_rate));
    }

    pub fn process(self: *Compressor, left: []f32, right: []f32) void {
        const s = self.settings;
        const makeup = s.makeup_db;
        const slope = 1 - 1 / @max(s.ratio, 1);
        for (left, right) |*l, *r| {
            const peak = @max(@abs(l.*), @abs(r.*));
            const level = 20 * std.math.log10(@max(peak, 1e-9));
            const target = @max(0, level - s.threshold_db) * slope;
            const coefficient = if (target > self.reduction) self.attack else self.release;
            self.reduction = target + (self.reduction - target) * coefficient;
            const gain = std.math.pow(f32, 10, (makeup - self.reduction) / 20);
            l.* *= gain;
            r.* *= gain;
        }
    }
};

test "a steady loud sine comes down by the ratio" {
    var compressor: Compressor = .{};
    compressor.configure(.{ .threshold_db = -20, .ratio = 4, .attack_ms = 1, .release_ms = 50 }, 48000);
    // A square wave at -8 dB: 12 dB over, which comes out 3 dB over: -17 dB.
    const level = std.math.pow(f32, 10, -8.0 / 20.0);
    var left: [48000]f32 = undefined;
    var right: [48000]f32 = undefined;
    for (&left, &right, 0..) |*l, *r, i| {
        l.* = if (i % 100 < 50) level else -level;
        r.* = l.*;
    }
    compressor.process(&left, &right);
    try std.testing.expectApproxEqAbs(@as(f32, -17), 20 * std.math.log10(@abs(left[47999])), 0.1);
}

test "below the threshold nothing changes but the makeup" {
    var compressor: Compressor = .{};
    compressor.configure(.{ .threshold_db = -6, .makeup_db = 6 }, 48000);
    var left = [_]f32{ 0.1, -0.2, 0.05 };
    var right = [_]f32{ 0.1, -0.2, 0.05 };
    compressor.process(&left, &right);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1995), left[0], 1e-3);
}
