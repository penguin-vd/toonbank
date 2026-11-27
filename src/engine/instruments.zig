//! Channels played by a plugin instrument: their notes go to the plugin as events, and what it
//! plays goes, through the channel's gain and pan, into the channel's insert. Audio thread.
//!
//! The engine starts and ends notes on their exact frames by splitting the block there, so
//! every event lands at the start of the piece it is played in.

const std = @import("std");
const graph_zig = @import("graph.zig");
const Gain = @import("gain.zig").Gain;
const TempoMap = @import("time.zig").TempoMap;
const chunk = @import("mixer.zig").chunk;
const Note = @import("../plugin/types.zig").Note;
const Control = @import("../plugin/types.zig").Control;
const Transport = @import("../plugin/types.zig").Transport;

const RenderGraph = graph_zig.RenderGraph;
const slot_count = graph_zig.slot_count;

/// Notes sounding on plugins at once; past this the oldest is let go.
pub const max_notes = 256;
/// Events one slot can take in one piece.
const max_pending = 64;

const Sounding = struct {
    slot: u8,
    key: u8,
    /// The transport tick it ends at; null for one held by hand.
    end: ?u64,
    audition: bool,
    /// The controller's key, for a note held on one (`key` has the channel's pitch in it).
    live: ?u8 = null,
};

pub const Instruments = struct {
    sounding: [max_notes]Sounding = undefined,
    count: usize = 0,
    pending: [slot_count][max_pending]Note = undefined,
    pending_count: [slot_count]u8 = @splat(0),
    buffer: [2][chunk]f32 = undefined,

    fn queue(self: *Instruments, slot: u8, note: Note) void {
        const n = self.pending_count[slot];
        if (n == max_pending) return;
        self.pending[slot][n] = note;
        self.pending_count[slot] = n + 1;
    }

    /// Starts `key` on `slot`'s plugin now; `live` is the controller's key, for one held there.
    pub fn start(self: *Instruments, slot: u8, key: u8, velocity: f32, end: ?u64, audition: bool, live: ?u8) void {
        if (self.count == max_notes) self.stop(0);
        self.sounding[self.count] = .{ .slot = slot, .key = key, .end = end, .audition = audition, .live = live };
        self.count += 1;
        self.queue(slot, .{ .offset = 0, .key = key, .velocity = velocity, .on = true });
    }

    /// Moves a wheel or knob of `slot`'s plugin now.
    pub fn control(self: *Instruments, slot: u8, move: Control) void {
        self.queue(slot, .{ .offset = 0, .control = move });
    }

    /// Lets go of sounding note `i`.
    fn stop(self: *Instruments, i: usize) void {
        const note = self.sounding[i];
        self.queue(note.slot, .{ .offset = 0, .key = note.key, .velocity = 0, .on = false });
        self.count -= 1;
        self.sounding[i] = self.sounding[self.count];
    }

    /// Lets go of the notes whose end has come by `frame`.
    pub fn releaseDue(self: *Instruments, tempo: TempoMap, frame: u64) void {
        var i: usize = 0;
        while (i < self.count) {
            const end = self.sounding[i].end orelse {
                i += 1;
                continue;
            };
            if (tempo.frameOf(end) <= frame) self.stop(i) else i += 1;
        }
    }

    /// The frame at which the next sounding note ends.
    pub fn nextRelease(self: *const Instruments, tempo: TempoMap) ?u64 {
        var next: ?u64 = null;
        for (self.sounding[0..self.count]) |note| {
            const frame = tempo.frameOf(note.end orelse continue);
            if (next == null or frame < next.?) next = frame;
        }
        return next;
    }

    /// Lets go of every note, or those of `slot`; with `auditions_only`, only those held by hand.
    /// A key held on a controller sounds on.
    pub fn release(self: *Instruments, slot: ?u8, auditions_only: bool) void {
        var i: usize = 0;
        while (i < self.count) {
            const note = self.sounding[i];
            const mine = (slot == null or note.slot == slot.?) and note.live == null;
            if (mine and (!auditions_only or note.audition)) self.stop(i) else i += 1;
        }
    }

    /// Lets go of what a controller's `key` plays, on any slot, or of all it plays.
    pub fn releaseLive(self: *Instruments, key: ?u8) void {
        var i: usize = 0;
        while (i < self.count) {
            const held = self.sounding[i].live orelse {
                i += 1;
                continue;
            };
            if (key == null or held == key.?) self.stop(i) else i += 1;
        }
    }

    /// Forgets the notes of slots whose plugin `graph` changed or took away: a new plugin
    /// mustn't get the old one's note-offs.
    pub fn forget(self: *Instruments, old: ?*const RenderGraph, new: *const RenderGraph) void {
        var i: usize = 0;
        while (i < self.count) {
            const slot = self.sounding[i].slot;
            const was = if (old) |g| g.slots[slot].plugin else null;
            if (new.slots[slot].plugin == was and was != null) {
                i += 1;
                continue;
            }
            self.count -= 1;
            self.sounding[i] = self.sounding[self.count];
        }
        for (new.slots, 0..) |slot, s| {
            const was = if (old) |g| g.slots[s].plugin else null;
            if (slot.plugin != was) self.pending_count[s] = 0;
        }
    }

    /// Runs every plugin channel for `frames`, adding it into its insert's bus.
    pub fn render(
        self: *Instruments,
        graph: *const RenderGraph,
        buses: *[graph_zig.insert_count][2][chunk]f32,
        gains: *const [slot_count]Gain,
        routes: *const [slot_count]u8,
        frames: usize,
        transport: Transport,
    ) void {
        for (graph.slots, 0..) |slot, s| {
            const plugin = slot.plugin orelse continue;
            const instance = plugin.instance orelse {
                self.pending_count[s] = 0;
                continue;
            };
            const left = self.buffer[0][0..frames];
            const right = self.buffer[1][0..frames];
            @memset(left, 0);
            @memset(right, 0);
            instance.process(left, right, self.pending[s][0..self.pending_count[s]], transport);
            self.pending_count[s] = 0;
            const bus = &buses[routes[s]];
            const gain = gains[s];
            for (left, right, 0..) |l, r, f| {
                const g = gain.at(gain.elapsed + f + 1);
                bus[0][f] += l * g[0];
                bus[1][f] += r * g[1];
            }
        }
    }
};
