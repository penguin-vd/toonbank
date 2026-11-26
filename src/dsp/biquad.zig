//! A second-order filter, with the shelves and the peak of the Audio EQ Cookbook (Robert
//! Bristow-Johnson). No allocation: safe on the audio thread.

const std = @import("std");

pub const Shape = enum { low_shelf, peak, high_shelf };

pub const Coefficients = struct {
    b0: f32 = 1,
    b1: f32 = 0,
    b2: f32 = 0,
    a1: f32 = 0,
    a2: f32 = 0,

    /// `gain_db` at `hertz`, `q` wide (a shelf's slope is fixed at 1).
    pub fn design(shape: Shape, sample_rate: f32, hertz: f32, gain_db: f32, q: f32) Coefficients {
        const a = std.math.pow(f32, 10, gain_db / 40);
        const w = 2 * std.math.pi * std.math.clamp(hertz, 1, sample_rate * 0.49) / sample_rate;
        const cos = @cos(w);
        const sin = @sin(w);
        var b0: f32 = undefined;
        var b1: f32 = undefined;
        var b2: f32 = undefined;
        var a0: f32 = undefined;
        var a1: f32 = undefined;
        var a2: f32 = undefined;
        switch (shape) {
            .peak => {
                const alpha = sin / (2 * q);
                b0 = 1 + alpha * a;
                b1 = -2 * cos;
                b2 = 1 - alpha * a;
                a0 = 1 + alpha / a;
                a1 = -2 * cos;
                a2 = 1 - alpha / a;
            },
            .low_shelf, .high_shelf => {
                // Slope 1: alpha = sin/2 * sqrt(2).
                const alpha = sin / 2 * std.math.sqrt2;
                const root = 2 * std.math.sqrt(a) * alpha;
                const sign: f32 = if (shape == .low_shelf) 1 else -1;
                b0 = a * ((a + 1) - sign * (a - 1) * cos + root);
                b1 = sign * 2 * a * ((a - 1) - sign * (a + 1) * cos);
                b2 = a * ((a + 1) - sign * (a - 1) * cos - root);
                a0 = (a + 1) + sign * (a - 1) * cos + root;
                a1 = -sign * 2 * ((a - 1) + sign * (a + 1) * cos);
                a2 = (a + 1) + sign * (a - 1) * cos - root;
            },
        }
        return .{ .b0 = b0 / a0, .b1 = b1 / a0, .b2 = b2 / a0, .a1 = a1 / a0, .a2 = a2 / a0 };
    }
};

/// How loud the filter makes a steady sine at `hertz`, in dB, from its coefficients: for
/// drawing its curve.
pub fn gainDb(c: Coefficients, sample_rate: f32, hertz: f32) f32 {
    const w = 2 * std.math.pi * hertz / sample_rate;
    const c1 = @cos(w);
    const s1 = @sin(w);
    const c2 = @cos(2 * w);
    const s2 = @sin(2 * w);
    const num_re = c.b0 + c.b1 * c1 + c.b2 * c2;
    const num_im = -(c.b1 * s1 + c.b2 * s2);
    const den_re = 1 + c.a1 * c1 + c.a2 * c2;
    const den_im = -(c.a1 * s1 + c.a2 * s2);
    const power = (num_re * num_re + num_im * num_im) / @max(den_re * den_re + den_im * den_im, 1e-20);
    return 10 * std.math.log10(@max(power, 1e-20));
}

test "the drawn curve agrees with the sound" {
    const peak: Coefficients = .design(.peak, 48000, 1000, 6, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 6), gainDb(peak, 48000, 1000), 0.01);
    try std.testing.expectApproxEqAbs(response(peak, 48000, 300), gainDb(peak, 48000, 300), 0.05);
    const shelf: Coefficients = .design(.low_shelf, 48000, 100, -9, 1);
    try std.testing.expectApproxEqAbs(@as(f32, -9), gainDb(shelf, 48000, 20), 0.3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), gainDb(shelf, 48000, 10000), 0.05);
}

/// One channel's memory, in transposed direct form II.
pub const Filter = struct {
    z1: f32 = 0,
    z2: f32 = 0,

    pub fn step(self: *Filter, c: Coefficients, x: f32) f32 {
        const y = c.b0 * x + self.z1;
        self.z1 = c.b1 * x - c.a1 * y + self.z2;
        self.z2 = c.b2 * x - c.a2 * y;
        return y;
    }
};

/// The level a steady sine at `hertz` comes out at, after it settles.
fn response(c: Coefficients, sample_rate: f32, hertz: f32) f32 {
    // By the power, not the highest sample, which needn't fall on the wave's top.
    var filter: Filter = .{};
    var in: f64 = 0;
    var out: f64 = 0;
    const frames: usize = @intFromFloat(sample_rate);
    for (0..frames) |i| {
        const x = @sin(2 * std.math.pi * hertz * @as(f32, @floatFromInt(i)) / sample_rate);
        const y = filter.step(c, x);
        if (i < frames / 2) continue;
        in += x * x;
        out += y * y;
    }
    return @floatCast(10 * std.math.log10(out / in));
}

test "a peak lifts its own frequency and leaves the others" {
    const c: Coefficients = .design(.peak, 48000, 1000, 6, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 6), response(c, 48000, 1000), 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0), response(c, 48000, 50), 0.2);
}

test "shelves lift their end of the spectrum" {
    const low: Coefficients = .design(.low_shelf, 48000, 200, -9, 1);
    try std.testing.expectApproxEqAbs(@as(f32, -9), response(low, 48000, 30), 0.3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), response(low, 48000, 8000), 0.2);
    const high: Coefficients = .design(.high_shelf, 48000, 4000, 6, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 6), response(high, 48000, 16000), 0.3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), response(high, 48000, 100), 0.2);
}

test "no gain is no change" {
    const c: Coefficients = .design(.peak, 48000, 1000, 0, 1);
    var filter: Filter = .{};
    for (0..100) |i| {
        const x = @sin(@as(f32, @floatFromInt(i)));
        try std.testing.expectApproxEqAbs(x, filter.step(c, x), 1e-5);
    }
}
