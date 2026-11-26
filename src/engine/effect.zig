//! What a mixer insert's effect slots hold: plugins (VST 3, VST2, CLAP), our own among them
//! (Toony EQ, Comp and Reverb, linked in). A slot's settings say which plugin and whether it is
//! on; the plugin keeps its parameters itself. Its processor runs it on the audio thread.
//!
//! The equalizer and compressor that were built in before are our own CLAP plugins now
//! (`plugins/`); old projects are read as those.

const std = @import("std");
pub const Plugin = @import("../plugin/plugin.zig").Plugin;
pub const isOwnPlugin = @import("../plugin/plugin.zig").isOwn;
const Transport = @import("../plugin/types.zig").Transport;

/// Effects per insert.
pub const max_effects = 5;

pub const Kind = enum(u8) {
    none,
    plugin,
};

/// What a slot holds and how it is set.
pub const Settings = struct {
    kind: Kind = .none,
    /// Off, it lets the sound through untouched.
    enabled: bool = true,
    /// Which plugin, shared like a sample. The graph and the project hold references.
    plugin: ?*Plugin = null,

    /// What the mixer's panel calls it.
    pub fn label(self: Settings) []const u8 {
        if (self.plugin) |plugin| return plugin.name;
        return "";
    }

    pub fn eql(a: Settings, b: Settings) bool {
        return a.kind == b.kind and a.enabled == b.enabled and samePlugin(a.plugin, b.plugin);
    }
};

/// The same plugin: one object, or the same bundle and class (as a saved one comes back).
pub fn samePlugin(a: ?*Plugin, b: ?*Plugin) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return x == y or (std.mem.eql(u8, x.bundle, y.bundle) and std.mem.eql(u8, &x.cid, &y.cid));
}

/// A slot on the audio thread.
pub const Processor = struct {
    settings: Settings = .{},

    pub fn configure(self: *Processor, settings: Settings) void {
        self.settings = settings;
    }

    /// `transport` is for plugins that follow the song.
    pub fn process(self: *Processor, left: []f32, right: []f32, transport: Transport) void {
        if (!self.settings.enabled) return;
        switch (self.settings.kind) {
            .none => {},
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

test "an empty or disabled slot leaves the sound alone" {
    var processor: Processor = .{};
    var left = [_]f32{ 0.5, -0.25, 0.125, 0 };
    var right = left;
    processor.process(&left, &right, .{});
    try std.testing.expectEqual(@as(f32, 0.5), left[0]);
    processor.configure(.{ .kind = .plugin, .enabled = false });
    processor.process(&left, &right, .{});
    try std.testing.expectEqual(@as(f32, 0.5), left[0]);
}
