//! Toony Reverb, toonbank's reverb, as a CLAP plugin: `dsp/reverb.zig` with its knobs as parameters.

const std = @import("std");
const framework = @import("framework.zig");
const dsp = @import("../dsp/reverb.zig");

pub const info: framework.Info = .{
    .id = "nl.toonbank.reverb",
    .name = "Toony Reverb",
    .description = "A stereo room-to-hall reverb",
    .features = &.{ "audio-effect", "reverb", "stereo" },
};

const defaults: dsp.Settings = .{};

/// Their ids stay as they are: saved states name them.
pub const params = [_]framework.Param{
    .{ .id = 0, .name = "Size", .min = 0, .max = 1, .default = defaults.size, .unit = .percent },
    .{ .id = 1, .name = "Decay", .min = 0.2, .max = 20, .default = defaults.decay, .unit = .seconds, .log = true },
    .{ .id = 2, .name = "Damping", .min = 1000, .max = 20000, .default = defaults.damping, .unit = .hertz, .log = true },
    .{ .id = 3, .name = "Pre-delay", .min = 0, .max = dsp.max_predelay_ms, .default = defaults.predelay, .unit = .ms },
    .{ .id = 4, .name = "Width", .min = 0, .max = 1, .default = defaults.width, .unit = .percent },
    .{ .id = 5, .name = "Mix", .min = 0, .max = 1, .default = defaults.mix, .unit = .percent },
};

reverb: dsp.Reverb,

const Self = @This();

fn settingsOf(values: [params.len]f64) dsp.Settings {
    return .{ .size = values[0], .decay = values[1], .damping = values[2], .predelay = values[3], .width = values[4], .mix = values[5] };
}

pub fn init(gpa: std.mem.Allocator, sample_rate: f64, values: [params.len]f64) !Self {
    return .{ .reverb = try .init(gpa, sample_rate, settingsOf(values)) };
}

pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
    self.reverb.deinit(gpa);
}

pub fn set(self: *Self, index: usize, value: f64) void {
    var settings = self.reverb.settings;
    switch (index) {
        0 => settings.size = value,
        1 => settings.decay = value,
        2 => settings.damping = value,
        3 => settings.predelay = value,
        4 => settings.width = value,
        5 => settings.mix = value,
        else => return,
    }
    self.reverb.set(settings);
}

pub fn reset(self: *Self) void {
    self.reverb.reset();
}

pub fn process(self: *Self, left: []f32, right: []f32) void {
    self.reverb.process(left, right);
}
