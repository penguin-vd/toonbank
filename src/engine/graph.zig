//! What the audio thread plays. Compiled by the model on the UI thread, immutable afterwards,
//! and handed over by pointer.

const std = @import("std");
const time = @import("time.zig");
const Shared = @import("../io/sample.zig").Shared;
const effect = @import("effect.zig");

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

/// The key at which a sample plays at its own pitch: MIDI 60, named C5.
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

/// How many inserts one insert can send to.
pub const max_sends = 8;

/// Part of an insert's output, after its fader, going into another insert.
pub const Send = struct {
    target: u8 = master,
    /// Linear; changed without a new graph.
    level: f32 = 1,
};

/// Where an insert's output goes. Every insert but the master starts on the master.
pub const Route = struct {
    sends: [max_sends]Send = @splat(.{}),
    count: u8 = 0,

    pub const to_master: Route = .{ .count = 1 };

    pub fn items(self: *const Route) []const Send {
        return self.sends[0..self.count];
    }

    pub fn eql(a: Route, b: Route) bool {
        if (a.count != b.count) return false;
        for (a.items(), b.items()) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }
};

/// The master on nothing, every insert on the master.
pub const default_routes: [insert_count]Route = blk: {
    var routes: [insert_count]Route = @splat(Route.to_master);
    routes[master] = .{};
    break :blk routes;
};

pub const Slot = struct {
    /// The graph holds a reference.
    sample: ?*Shared = null,
    params: ChannelParams = .{},
    /// The mixer insert it plays into.
    insert: u8 = master,
    /// A plugin instrument in place of a sample. The graph holds a reference.
    plugin: ?*effect.Plugin = null,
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
    /// An audio clip: the slot's sample from `offset` ticks into it, for `length` ticks, and
    /// started too when the playhead lands inside it. Its `velocity` is the clip's own gain.
    audio: bool = false,
    offset: u32 = 0,
    /// An audio clip played backwards: `offset` then counts from the sample's end.
    reverse: bool = false,
    /// How long an audio clip takes to come up at its start and to go down to its end, in ticks.
    fade_in: u32 = 0,
    fade_out: u32 = 0,

    /// Which audio clip a voice plays, to know it again in the next graph.
    pub fn clip(self: NoteEvent) Clip {
        return .{ .tick = self.tick, .length = self.length, .offset = self.offset, .reverse = self.reverse };
    }
};

/// An audio clip as the voices playing it know it: with the slot, unique in a graph.
pub const Clip = struct {
    tick: u32,
    length: u32,
    offset: u32,
    reverse: bool = false,
};

pub const default_order: [insert_count - 1]u8 = blk: {
    var order: [insert_count - 1]u8 = undefined;
    for (&order, 1..) |*o, i| o.* = i;
    break :blk order;
};

pub const RenderGraph = struct {
    mode: Mode = .pattern,
    bpm: f64,
    loop_ticks: u32,
    /// Where in the song the loop begins: the events count from there.
    start_tick: u32 = 0,
    slots: [slot_count]Slot = @splat(.{}),
    inserts: [insert_count]InsertParams = @splat(.{}),
    routes: [insert_count]Route = default_routes,
    /// Each insert's effects, in order, before its fader.
    effects: [insert_count][effect.max_effects]effect.Settings = @splat(@splat(.{})),
    /// The inserts but the master, each before those it sends to.
    order: [insert_count - 1]u8 = default_order,
    /// Sorted by tick, all before `loop_ticks`. Owned.
    events: []const NoteEvent = &.{},

    /// UI thread: frees the graph and drops its sample and plugin references.
    pub fn destroy(self: *const RenderGraph, gpa: std.mem.Allocator) void {
        for (self.slots) |slot| {
            if (slot.sample) |sample| sample.release(gpa);
            if (slot.plugin) |plugin| plugin.release(gpa);
        }
        for (self.effects) |slots| for (slots) |settings| if (settings.plugin) |plugin| plugin.release(gpa);
        gpa.free(self.events);
        gpa.destroy(self);
    }

    /// Whether the graph has audio clip `clip` on `slot`.
    pub fn hasClip(self: *const RenderGraph, slot: u8, clip: Clip) bool {
        return self.clipGain(slot, clip) != null;
    }

    /// The gain of audio clip `clip` on `slot`; null if the graph doesn't have it.
    pub fn clipGain(self: *const RenderGraph, slot: u8, clip: Clip) ?f32 {
        return (self.clipEvent(slot, clip) orelse return null).velocity;
    }

    /// Audio clip `clip` on `slot` as the graph has it, with its gain and fades.
    pub fn clipEvent(self: *const RenderGraph, slot: u8, clip: Clip) ?NoteEvent {
        for (self.events[self.firstEventFrom(clip.tick)..]) |event| {
            if (event.tick != clip.tick) return null;
            if (event.audio and event.slot == slot and std.meta.eql(event.clip(), clip)) return event;
        }
        return null;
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
