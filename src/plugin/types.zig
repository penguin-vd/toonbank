//! What every plugin format shares: what a plugin is, its parameters, the notes it is played
//! and the edits made in its own window.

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

pub const Note = struct {
    /// Within the block.
    offset: u32,
    key: u8,
    velocity: f32,
    on: bool,
};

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
