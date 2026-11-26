//! What the audio thread plays. Compiled by the model on the UI thread, immutable afterwards,
//! and handed over by pointer.

const std = @import("std");
const time = @import("time.zig");
const Shared = @import("../io/sample.zig").Shared;

/// Channels in the rack. A channel keeps its slot for life, so voices and parameters follow it
/// from one graph to the next.
pub const max_channels = 64;
/// One more slot, for auditioning a file from the browser.
pub const preview_slot = max_channels;
pub const slot_count = max_channels + 1;

/// The mixer's master and the inserts channels can play into; the master is the first.
pub const insert_count = 33;
pub const master = 0;

/// A bar of steps.
pub const steps_per_bar = 16;
/// A step is a sixteenth note.
pub const step_ticks = time.ppq / 4;

/// The key at which a sample plays at its own pitch: MIDI 60, which FL Studio calls C5.
pub const root_key = 60;
pub const max_key = 127;

/// What the transport loops over.
pub const Mode = enum { pattern, song };

/// What a knob changes: sent as a command of its own, without a new graph.
pub const ChannelParams = struct {
    /// Linear. The default leaves 6 dB of headroom for channels to add up.
    gain: f32 = default_gain,
    /// -1 left, 1 right.
    pan: f32 = 0,
    /// Semitones; takes effect at the next note.
    pitch: f32 = 0,
    muted: bool = false,

    pub const default_gain = 0.5;
    /// The pitch knob's reach either way, in semitones.
    pub const pitch_range = 12;
};

/// An insert's or the master's fader, pan and mute: sent like a channel's, without a new graph.
pub const InsertParams = struct {
    /// Linear.
    volume: f32 = 1,
    /// -1 left, 1 right.
    pan: f32 = 0,
    muted: bool = false,

    /// The fader's top: about +6 dB.
    pub const max_volume = 2;
};

pub const Slot = struct {
    /// The graph holds a reference.
    sample: ?*Shared = null,
    params: ChannelParams = .{},
    /// The mixer insert it plays into.
    insert: u8 = master,
};

pub const NoteEvent = struct {
    /// Within the loop.
    tick: u32,
    slot: u8,
    /// In ticks; 0 plays the whole sample, as a step does.
    length: u32 = 0,
    key: u8 = root_key,
    velocity: f32 = 1,
    /// -1 left, 1 right, on top of the channel's.
    pan: f32 = 0,
    /// In cents.
    fine_pitch: f32 = 0,
};

pub const RenderGraph = struct {
    mode: Mode = .pattern,
    bpm: f64,
    loop_ticks: u32,
    slots: [slot_count]Slot = @splat(.{}),
    inserts: [insert_count]InsertParams = @splat(.{}),
    /// Sorted by tick, all before `loop_ticks`. Owned.
    events: []const NoteEvent = &.{},

    /// UI thread: frees the graph and drops its sample references.
    pub fn destroy(self: *const RenderGraph, gpa: std.mem.Allocator) void {
        for (self.slots) |slot| if (slot.sample) |sample| sample.release(gpa);
        gpa.free(self.events);
        gpa.destroy(self);
    }

    /// Index of the first event at `tick` or later.
    pub fn firstEventFrom(self: *const RenderGraph, tick: u64) usize {
        var low: usize = 0;
        var high = self.events.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (self.events[middle].tick < tick) low = middle + 1 else high = middle;
        }
        return low;
    }
};
