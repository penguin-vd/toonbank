//! Toony EQ: a low shelf, a peak and a high shelf (`dsp/biquad.zig`), on both sides. The same
//! bands and ranges as the equalizer that was built into toonbank before, which old projects
//! become.

const std = @import("std");
const framework = @import("framework.zig");
const biquad = @import("../dsp/biquad.zig");

pub const info: framework.Info = .{
    .id = "nl.toonbank.eq",
    .name = "Toony EQ",
    .description = "A three-band equalizer: low shelf, peak, high shelf",
    .features = &.{ "audio-effect", "equalizer", "stereo" },
};

/// Their ids stay as they are: saved states name them, and the old built-in's values come in
/// this order.
pub const params = [_]framework.Param{
    .{ .id = 0, .name = "Low", .min = 20, .max = 500, .default = 100, .unit = .hertz, .log = true },
    .{ .id = 1, .name = "Low gain", .min = -18, .max = 18, .default = 0, .unit = .gain },
    .{ .id = 2, .name = "Mid", .min = 200, .max = 8000, .default = 1000, .unit = .hertz, .log = true },
    .{ .id = 3, .name = "Mid gain", .min = -18, .max = 18, .default = 0, .unit = .gain },
    .{ .id = 4, .name = "Mid width", .min = 0.3, .max = 6, .default = 1, .unit = .none, .log = true },
    .{ .id = 5, .name = "High", .min = 2000, .max = 16000, .default = 8000, .unit = .hertz, .log = true },
    .{ .id = 6, .name = "High gain", .min = -18, .max = 18, .default = 0, .unit = .gain },
};

/// Its window: `eq_view.zig`.
pub const View = @import("eq_view.zig");

sample_rate: f32,
values: [params.len]f64,
bands: [3]biquad.Coefficients = @splat(.{}),
filters: [2][3]biquad.Filter = @splat(@splat(.{})),

const Self = @This();

pub fn init(_: std.mem.Allocator, sample_rate: f64, values: [params.len]f64) !Self {
    var self: Self = .{ .sample_rate = @floatCast(sample_rate), .values = values };
    self.design();
    return self;
}

pub fn deinit(_: *Self, _: std.mem.Allocator) void {}

fn design(self: *Self) void {
    const v = self.values;
    const f = struct {
        fn f(x: f64) f32 {
            return @floatCast(x);
        }
    }.f;
    self.bands = .{
        .design(.low_shelf, self.sample_rate, f(v[0]), f(v[1]), 1),
        .design(.peak, self.sample_rate, f(v[2]), f(v[3]), f(v[4])),
        .design(.high_shelf, self.sample_rate, f(v[5]), f(v[6]), 1),
    };
}

pub fn set(self: *Self, index: usize, value: f64) void {
    self.values[index] = value;
    self.design();
}

pub fn reset(self: *Self) void {
    self.filters = @splat(@splat(.{}));
}

pub fn process(self: *Self, left: []f32, right: []f32) void {
    for (left, right) |*l, *r| {
        for (self.bands, &self.filters[0], &self.filters[1]) |c, *fl, *fr| {
            l.* = fl.step(c, l.*);
            r.* = fr.step(c, r.*);
        }
    }
}
