//! Sample interpolation.

const std = @import("std");

/// 4-point, 3rd-order Hermite (Catmull-Rom) between `y1` and `y2`; `t` in [0, 1).
/// At `t == 0` it returns `y1` exactly, so playback at the file's own rate is a bit-exact copy.
pub fn hermite4(y0: f32, y1: f32, y2: f32, y3: f32, t: f32) f32 {
    const c1 = 0.5 * (y2 - y0);
    const c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3;
    const c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2);
    return ((c3 * t + c2) * t + c1) * t + y1;
}

test "passes through the points and keeps a straight line straight" {
    try std.testing.expectEqual(@as(f32, 0.3), hermite4(-0.7, 0.3, 0.9, 0.1, 0));
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), hermite4(-0.7, 0.3, 0.9, 0.1, 0.999999), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.25), hermite4(0, 1, 2, 3, 0.25), 1e-6);
}
