//! Toony Comp: a feed-forward compressor linked across both sides (`dsp/compressor.zig`). The
//! same knobs and ranges as the compressor that was built into toonbank before, which old
//! projects become.

const std = @import("std");
const framework = @import("framework.zig");
const dsp = @import("../dsp/compressor.zig");

pub const info: framework.Info = .{
    .id = "nl.toonbank.compressor",
    .name = "Toony Comp",
    .description = "A stereo compressor",
    .features = &.{ "audio-effect", "compressor", "stereo" },
};

/// Their ids stay as they are: saved states name them, and the old built-in's values come in
/// this order.
pub const params = [_]framework.Param{
    .{ .id = 0, .name = "Threshold", .min = -60, .max = 0, .default = -18, .unit = .db },
    .{ .id = 1, .name = "Ratio", .min = 1, .max = 20, .default = 4, .unit = .ratio, .log = true },
    .{ .id = 2, .name = "Attack", .min = 0.1, .max = 100, .default = 10, .unit = .ms, .log = true },
    .{ .id = 3, .name = "Release", .min = 10, .max = 1000, .default = 100, .unit = .ms, .log = true },
    .{ .id = 4, .name = "Makeup", .min = 0, .max = 24, .default = 0, .unit = .db },
};

sample_rate: f32,
values: [params.len]f64,
compressor: dsp.Compressor = .{},

const Self = @This();

pub fn init(_: std.mem.Allocator, sample_rate: f64, values: [params.len]f64) !Self {
    var self: Self = .{ .sample_rate = @floatCast(sample_rate), .values = values };
    self.configure();
    return self;
}

pub fn deinit(_: *Self, _: std.mem.Allocator) void {}

fn configure(self: *Self) void {
    const v = self.values;
    self.compressor.configure(.{
        .threshold_db = @floatCast(v[0]),
        .ratio = @floatCast(v[1]),
        .attack_ms = @floatCast(v[2]),
        .release_ms = @floatCast(v[3]),
        .makeup_db = @floatCast(v[4]),
    }, self.sample_rate);
}

pub fn set(self: *Self, index: usize, value: f64) void {
    self.values[index] = value;
    self.configure();
}

pub fn reset(self: *Self) void {
    self.compressor.reduction = 0;
}

pub fn process(self: *Self, left: []f32, right: []f32) void {
    self.compressor.process(left, right);
}
