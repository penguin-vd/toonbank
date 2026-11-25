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

pub const steps_per_pattern = 16;
/// A step is a sixteenth note.
pub const step_ticks = time.ppq / 4;

/// What a knob changes: sent as a command of its own, without a new graph.
pub const ChannelParams = struct {
    /// Linear. The default leaves 6 dB of headroom for channels to add up (no mixer yet).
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

pub const Slot = struct {
    /// The graph holds a reference.
    sample: ?*Shared = null,
    params: ChannelParams = .{},
};

pub const NoteEvent = struct {
    /// Within the loop.
    tick: u32,
    slot: u8,
    velocity: f32 = 1,
};

pub const RenderGraph = struct {
    bpm: f64,
    loop_ticks: u32,
    slots: [slot_count]Slot = @splat(.{}),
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
