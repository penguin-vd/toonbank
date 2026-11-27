//! What every plugin format shares: what a plugin is, its parameters, the notes it is played
//! and the edits made in its own window.

const std = @import("std");

pub const Kind = enum { effect, instrument, other };

/// A plugin a module offers.
pub const Class = struct {
    /// VST 3: the class id. VST2: the plugin's unique id in the first four bytes, big-endian.
    cid: [16]u8,
    name: [64]u8,
    name_len: usize,
    kind: Kind,

    pub fn label(self: *const Class) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn named(cid: [16]u8, name: []const u8, kind: Kind) Class {
        var class: Class = .{ .cid = cid, .name = undefined, .name_len = @min(name.len, 64), .kind = kind };
        @memcpy(class.name[0..class.name_len], name[0..class.name_len]);
        return class;
    }
};

/// A parameter as the plugin describes it.
pub const Param = struct {
    id: u32,
    name: [64]u8,
    name_len: usize,
    default: f64,
    /// 0 for continuous.
    steps: i32,
    /// Meant to be seen and changed by the user.
    shown: bool,

    pub fn label(self: *const Param) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// What an instrument is told: a note on or off, or a controller's move.
pub const Note = struct {
    /// Within the block.
    offset: u32,
    key: u8 = 0,
    velocity: f32 = 0,
    on: bool = false,
    /// A controller's move in place of a note: then `key`, `velocity` and `on` don't count.
    control: ?Control = null,

    /// As a MIDI message on the first channel.
    pub fn midi(self: Note) [3]u8 {
        if (self.control) |control| return control.midi();
        const status: u8 = if (self.on) 0x90 else 0x80;
        const velocity: u8 = @intFromFloat(std.math.clamp(@round(self.velocity * 127), @as(f32, if (self.on) 1 else 0), 127));
        return .{ status, self.key & 0x7f, velocity };
    }
};

/// A controller's wheel or knob, as a keyboard sends it.
pub const Control = union(enum) {
    /// The pitch wheel, -1 to 1 over its whole travel, 0 in the middle.
    bend: f32,
    /// A control change (1 is the mod wheel), 0 to 1.
    cc: struct { number: u8, value: f32 },

    /// The pitch wheel's place for VST 3's MIDI mapping, after the 128 controllers and aftertouch.
    pub const bend_number = 129;

    /// As a MIDI message on the first channel.
    pub fn midi(self: Control) [3]u8 {
        return switch (self) {
            .bend => |b| blk: {
                const v: u16 = @intFromFloat(std.math.clamp(@round((b + 1) * 8192), 0, 16383));
                break :blk .{ 0xe0, @intCast(v & 0x7f), @intCast(v >> 7) };
            },
            .cc => |c| .{ 0xb0, c.number & 0x7f, @intFromFloat(std.math.clamp(@round(c.value * 127), 0, 127)) },
        };
    }

    /// The 0-to-1 value of the parameter a VST 3 maps it to.
    pub fn normalized(self: Control) f64 {
        return switch (self) {
            .bend => |b| (b + 1) / 2,
            .cc => |c| c.value,
        };
    }

    /// Its number for VST 3's MIDI mapping.
    pub fn number(self: Control) u8 {
        return switch (self) {
            .bend => bend_number,
            .cc => |c| c.number,
        };
    }
};

test "notes and controls as MIDI" {
    try std.testing.expectEqual([3]u8{ 0x90, 60, 127 }, (Note{ .offset = 0, .key = 60, .velocity = 1, .on = true }).midi());
    try std.testing.expectEqual([3]u8{ 0x80, 60, 0 }, (Note{ .offset = 0, .key = 60 }).midi());
    try std.testing.expectEqual([3]u8{ 0xe0, 0, 64 }, (Control{ .bend = 0 }).midi());
    try std.testing.expectEqual([3]u8{ 0xe0, 0, 0 }, (Control{ .bend = -1 }).midi());
    try std.testing.expectEqual([3]u8{ 0xe0, 127, 127 }, (Control{ .bend = 1 }).midi());
    try std.testing.expectEqual([3]u8{ 0xb0, 1, 127 }, (Control{ .cc = .{ .number = 1, .value = 1 } }).midi());
}

/// Where the song is, for plugins that follow it (arpeggiators, synced delays and LFOs). The
/// engine fills one for every piece it renders, from frames counted, never summed.
pub const Transport = struct {
    bpm: f64 = 120,
    playing: bool = false,
    /// Frames the transport has run, at the start of the piece.
    frame: u64 = 0,
    /// The playhead in quarter notes, at the start of the piece.
    beats: f64 = 0,
    /// Where the bar the playhead is in starts, in quarter notes.
    bar_start: f64 = 0,
    /// The loop the playhead goes round, from 0, in quarter notes; 0 for none.
    loop_beats: f64 = 0,
    /// Beats to the bar, of a quarter note each.
    bar_beats: i32 = 4,
};

/// A parameter changed in the plugin's own window.
pub const Edit = extern struct { id: u32, value: f64 };
