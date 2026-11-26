//! The built-in effects a mixer insert can hold, and their parameters. An effect's settings
//! are plain values, sent like a fader's; its processor keeps the filter and level memory on
//! the audio thread.
//!
//! The shape follows the processor interface in ARCHITECTURE.md (parameters by index, stereo
//! in place); a plugin (VST 3 or VST2) is one more kind, whose parameters live in the plugin itself.

const std = @import("std");
const biquad = @import("../dsp/biquad.zig");
const compressor_zig = @import("../dsp/compressor.zig");
pub const Plugin = @import("../plugin/plugin.zig").Plugin;
pub const isOwnPlugin = @import("../plugin/plugin.zig").isOwn;
const Transport = @import("../plugin/types.zig").Transport;

/// Effects per insert.
pub const max_effects = 5;
pub const max_params = 8;

pub const Kind = enum(u8) {
    none,
    eq,
    compressor,
    plugin,

    pub fn name(self: Kind) [:0]const u8 {
        return switch (self) {
            .none => "",
            .eq => "Equalizer",
            .compressor => "Compressor",
            .plugin => "Plugin",
        };
    }

    /// The built-in ones'; a plugin's are its own.
    pub fn params(self: Kind) []const Param {
        return switch (self) {
            .none, .plugin => &.{},
            .eq => &eq_params,
            .compressor => &compressor_params,
        };
    }
};

pub const Unit = enum { hertz, decibels, ratio, milliseconds, width };

pub const Param = struct {
    name: [:0]const u8,
    min: f32,
    max: f32,
    default: f32,
    unit: Unit,
    /// Turned on a log scale: frequencies and times.
    log: bool = false,

    /// Where `value` lies between min and max, 0 to 1, as a knob shows it.
    pub fn position(self: Param, value: f32) f32 {
        const v = std.math.clamp(value, self.min, self.max);
        if (self.log) return @log(v / self.min) / @log(self.max / self.min);
        return (v - self.min) / (self.max - self.min);
    }

    pub fn valueAt(self: Param, at: f32) f32 {
        const p = std.math.clamp(at, 0, 1);
        if (self.log) return self.min * @exp(p * @log(self.max / self.min));
        return self.min + p * (self.max - self.min);
    }
};

const eq_params = [_]Param{
    .{ .name = "Low", .min = 20, .max = 500, .default = 100, .unit = .hertz, .log = true },
    .{ .name = "Low gain", .min = -18, .max = 18, .default = 0, .unit = .decibels },
    .{ .name = "Mid", .min = 200, .max = 8000, .default = 1000, .unit = .hertz, .log = true },
    .{ .name = "Mid gain", .min = -18, .max = 18, .default = 0, .unit = .decibels },
    .{ .name = "Mid width", .min = 0.3, .max = 6, .default = 1, .unit = .width, .log = true },
    .{ .name = "High", .min = 2000, .max = 16000, .default = 8000, .unit = .hertz, .log = true },
    .{ .name = "High gain", .min = -18, .max = 18, .default = 0, .unit = .decibels },
};

const compressor_params = [_]Param{
    .{ .name = "Threshold", .min = -60, .max = 0, .default = -18, .unit = .decibels },
    .{ .name = "Ratio", .min = 1, .max = 20, .default = 4, .unit = .ratio, .log = true },
    .{ .name = "Attack", .min = 0.1, .max = 100, .default = 10, .unit = .milliseconds, .log = true },
    .{ .name = "Release", .min = 10, .max = 1000, .default = 100, .unit = .milliseconds, .log = true },
    .{ .name = "Makeup", .min = 0, .max = 24, .default = 0, .unit = .decibels },
};

/// What a slot holds and how it is set.
pub const Settings = struct {
    kind: Kind = .none,
    /// Off, it lets the sound through untouched.
    enabled: bool = true,
    values: [max_params]f32 = @splat(0),
    /// For a plugin: which, shared like a sample. The graph and the project hold references.
    plugin: ?*Plugin = null,

    pub fn init(kind: Kind) Settings {
        var settings: Settings = .{ .kind = kind };
        for (kind.params(), 0..) |param, i| settings.values[i] = param.default;
        return settings;
    }

    /// What the mixer's panel calls it.
    pub fn label(self: Settings) []const u8 {
        if (self.plugin) |plugin| return plugin.name;
        return self.kind.name();
    }

    /// Only the values its kind has count.
    pub fn eql(a: Settings, b: Settings) bool {
        if (a.kind != b.kind or a.enabled != b.enabled or !samePlugin(a.plugin, b.plugin)) return false;
        const n = a.kind.params().len;
        return std.mem.eql(f32, a.values[0..n], b.values[0..n]);
    }
};

/// The same plugin: one object, or the same bundle and class (as a saved one comes back).
pub fn samePlugin(a: ?*Plugin, b: ?*Plugin) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return x == y or (std.mem.eql(u8, x.bundle, y.bundle) and std.mem.eql(u8, &x.cid, &y.cid));
}

/// A slot's memory on the audio thread.
pub const Processor = struct {
    settings: Settings = .{},
    eq: Eq = .{},
    compressor: compressor_zig.Compressor = .{},

    /// Takes new settings; another kind starts from silence.
    pub fn configure(self: *Processor, settings: Settings, sample_rate: f32) void {
        if (settings.kind != self.settings.kind) self.* = .{};
        self.settings = settings;
        const v = settings.values;
        switch (settings.kind) {
            .none, .plugin => {},
            .eq => self.eq.design(v, sample_rate),
            .compressor => self.compressor.configure(.{
                .threshold_db = v[0],
                .ratio = v[1],
                .attack_ms = v[2],
                .release_ms = v[3],
                .makeup_db = v[4],
            }, sample_rate),
        }
    }

    /// `transport` is for plugins that follow the song.
    pub fn process(self: *Processor, left: []f32, right: []f32, transport: Transport) void {
        if (!self.settings.enabled) return;
        switch (self.settings.kind) {
            .none => {},
            .eq => self.eq.process(left, right),
            .compressor => self.compressor.process(left, right),
            // One that couldn't be made lets the sound through.
            .plugin => if (self.settings.plugin.?.instance) |instance| instance.process(left, right, &.{}, transport),
        }
    }

    /// A plugin parameter's new value, for the next block.
    pub fn change(self: *Processor, id: u32, value: f64) void {
        const plugin = self.settings.plugin orelse return;
        if (plugin.instance) |instance| instance.queueChange(id, value);
    }
};

/// A low shelf, a peak and a high shelf, on both sides.
const Eq = struct {
    bands: [3]biquad.Coefficients = @splat(.{}),
    filters: [2][3]biquad.Filter = @splat(@splat(.{})),

    fn design(self: *Eq, v: [max_params]f32, sample_rate: f32) void {
        self.bands = .{
            .design(.low_shelf, sample_rate, v[0], v[1], 1),
            .design(.peak, sample_rate, v[2], v[3], v[4]),
            .design(.high_shelf, sample_rate, v[5], v[6], 1),
        };
    }

    fn process(self: *Eq, left: []f32, right: []f32) void {
        for (left, right) |*l, *r| {
            for (self.bands, &self.filters[0], &self.filters[1]) |c, *fl, *fr| {
                l.* = fl.step(c, l.*);
                r.* = fr.step(c, r.*);
            }
        }
    }
};

test "a knob's position and its value agree, on either scale" {
    for ([_]Kind{ .eq, .compressor }) |kind| for (kind.params()) |param| {
        try std.testing.expectApproxEqRel(param.default, param.valueAt(param.position(param.default)), 1e-4);
    };
}

test "an equalizer at rest and a disabled effect leave the sound alone" {
    var processor: Processor = .{};
    processor.configure(.init(.eq), 48000);
    var left = [_]f32{ 0.5, -0.25, 0.125, 0 };
    var right = left;
    processor.process(&left, &right, .{});
    for (left, [_]f32{ 0.5, -0.25, 0.125, 0 }) |got, was| try std.testing.expectApproxEqAbs(was, got, 1e-5);

    var off: Settings = .init(.compressor);
    off.values[4] = 12;
    off.enabled = false;
    processor.configure(off, 48000);
    processor.process(&left, &right, .{});
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), left[0], 1e-5);
}
