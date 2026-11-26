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

/// Its window: `reverb_view.zig`.
pub const View = @import("reverb_view.zig");

/// Their ids stay as they are: saved states name them. In the order the window groups them:
/// the room, its tone, the output.
pub const params = [_]framework.Param{
    .{ .id = 0, .name = "Size", .min = 0, .max = 1, .default = defaults.size, .unit = .percent },
    .{ .id = 1, .name = "Decay", .min = 0.2, .max = 20, .default = defaults.decay, .unit = .seconds, .log = true },
    .{ .id = 3, .name = "Pre-delay", .min = 0, .max = dsp.max_predelay_ms, .default = defaults.predelay, .unit = .ms },
    .{ .id = 6, .name = "Early", .min = 0, .max = 1, .default = defaults.early, .unit = .percent },
    .{ .id = 2, .name = "Damping", .min = 1000, .max = 20000, .default = defaults.damping, .unit = .hertz, .log = true },
    .{ .id = 7, .name = "Low cut", .min = 20, .max = 1000, .default = defaults.lowcut, .unit = .hertz, .log = true },
    .{ .id = 8, .name = "Motion", .min = 0, .max = 1, .default = defaults.motion, .unit = .percent },
    .{ .id = 4, .name = "Width", .min = 0, .max = 1, .default = defaults.width, .unit = .percent },
    .{ .id = 5, .name = "Mix", .min = 0, .max = 1, .default = defaults.mix, .unit = .percent },
};

reverb: dsp.Reverb,

const Self = @This();

fn settingsOf(values: [params.len]f64) dsp.Settings {
    var settings: dsp.Settings = .{};
    for (values, 0..) |v, i| apply(&settings, i, v);
    return settings;
}

/// The parameter at `index` of `params` into the reverb's settings.
fn apply(settings: *dsp.Settings, index: usize, value: f64) void {
    switch (params[index].id) {
        0 => settings.size = value,
        1 => settings.decay = value,
        2 => settings.damping = value,
        3 => settings.predelay = value,
        4 => settings.width = value,
        5 => settings.mix = value,
        6 => settings.early = value,
        7 => settings.lowcut = value,
        8 => settings.motion = value,
        else => {},
    }
}

pub fn init(gpa: std.mem.Allocator, sample_rate: f64, values: [params.len]f64) !Self {
    return .{ .reverb = try .init(gpa, sample_rate, settingsOf(values)) };
}

pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
    self.reverb.deinit(gpa);
}

pub fn set(self: *Self, index: usize, value: f64) void {
    var settings = self.reverb.settings;
    apply(&settings, index, value);
    self.reverb.set(settings);
}

pub fn reset(self: *Self) void {
    self.reverb.reset();
}

pub fn process(self: *Self, left: []f32, right: []f32) void {
    self.reverb.process(left, right);
}
