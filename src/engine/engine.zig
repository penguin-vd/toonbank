//! The audio engine: transport, graph swapping, note scheduling and metering.
//!
//! `process` and everything it calls run on the audio thread and must never allocate, free,
//! lock, do I/O, log or wait. The other threads reach the engine only through `commands` and
//! `events`; every other field belongs to the audio thread while a backend is running.

const std = @import("std");
const messages = @import("messages.zig");
const time = @import("time.zig");
const Sampler = @import("sampler.zig").Sampler;
const graph_zig = @import("graph.zig");
const RenderGraph = graph_zig.RenderGraph;

pub const Engine = struct {
    commands: messages.CommandQueue = .{},
    events: messages.EventQueue = .{},

    sample_rate: u32,
    graph: ?*const RenderGraph = null,
    /// A replaced graph, until no voice plays from it and the event queue has room.
    retired: ?*const RenderGraph = null,
    sampler: Sampler = .{},

    playing: bool = false,
    /// Frames the transport has run; only moves while playing.
    position: u64 = 0,
    bpm: f64 = 120,
    tempo: time.TempoMap,
    /// Every note before this tick (counted over all loop passes) has been played.
    next_tick: u64 = 0,

    peak: [2]f32 = .{ 0, 0 },

    pub fn init(sample_rate: u32) Engine {
        return .{
            .sample_rate = sample_rate,
            .tempo = .{ .frames_per_tick = time.framesPerTick(120, sample_rate) },
        };
    }

    /// Renders the next block, overwriting `left` and `right` (of equal length, any length).
    pub fn process(self: *Engine, left: []f32, right: []f32) void {
        std.debug.assert(left.len == right.len);
        self.flushRetired();
        self.handleCommands();

        @memset(left, 0);
        @memset(right, 0);
        self.render(left, right);

        self.meter(left, right);
        self.flushRetired();
        self.sendStatus();
    }

    /// Follows a backend whose rate changed, keeping the musical position. Playing notes are cut.
    pub fn setSampleRate(self: *Engine, sample_rate: u32) void {
        if (sample_rate == self.sample_rate) return;
        self.sample_rate = sample_rate;
        self.retime(self.bpm);
        self.sampler.silence();
    }

    /// The playhead within the loop.
    pub fn playheadTick(self: *const Engine) f64 {
        const graph = self.graph orelse return 0;
        return @mod(self.tempo.tickAt(self.position), @as(f64, @floatFromInt(graph.loop_ticks)));
    }

    /// Frees every graph the engine still holds, wherever it is. Only call once the backend has
    /// stopped: this touches audio-thread state from the UI thread.
    pub fn releaseGraphs(self: *Engine, gpa: std.mem.Allocator) void {
        self.sampler.silence();
        while (self.commands.pop()) |command| switch (command) {
            .set_graph => |graph| graph.destroy(gpa),
            else => {},
        };
        while (self.events.pop()) |event| switch (event) {
            .graph_retired => |graph| graph.destroy(gpa),
            .status => {},
        };
        if (self.retired) |graph| graph.destroy(gpa);
        if (self.graph) |graph| graph.destroy(gpa);
        self.retired = null;
        self.graph = null;
    }

    fn handleCommands(self: *Engine) void {
        // Bounded, so a UI that keeps pushing can't hold the callback here.
        for (0..messages.CommandQueue.len) |_| {
            const command = self.commands.peek() orelse return;
            // One retired graph at a time: a further swap, and all that follows it, waits.
            if (command == .set_graph and self.retired != null) return;
            _ = self.commands.pop();
            switch (command) {
                .play => self.playing = true,
                .stop => {
                    self.playing = false;
                    self.sampler.release(null);
                    self.seek(0);
                },
                .seek => |tick| {
                    self.sampler.release(null);
                    self.seek(@floatFromInt(tick));
                },
                .set_graph => |graph| self.swapGraph(graph),
                .set_tempo => |bpm| self.retime(bpm),
                .set_params => |c| self.sampler.setParams(c.slot, c.params, false),
                .trigger => |slot| self.trigger(slot),
            }
        }
    }

    /// Moves the playhead. Notes from `tick` on play, those before it don't.
    fn seek(self: *Engine, tick: f64) void {
        self.tempo.anchor_frame = self.position;
        self.tempo.anchor_tick = tick;
        self.next_tick = @intFromFloat(@ceil(tick));
    }

    /// Changes the tempo (or follows the sample rate) without moving the playhead.
    fn retime(self: *Engine, bpm: f64) void {
        const tick = self.tempo.tickAt(self.position);
        self.tempo = .{
            .anchor_tick = tick,
            .anchor_frame = self.position,
            .frames_per_tick = time.framesPerTick(bpm, self.sample_rate),
        };
        self.bpm = bpm;
    }

    fn trigger(self: *Engine, slot: u8) void {
        const graph = self.graph orelse return;
        const sample = graph.slots[slot].sample orelse return;
        // Auditions don't pile up.
        if (slot == graph_zig.preview_slot) self.sampler.release(slot);
        self.sampler.start(slot, sample, 1, self.sample_rate);
    }

    fn swapGraph(self: *Engine, new: *const RenderGraph) void {
        const old = self.graph;
        const playhead = self.playheadTick();
        self.graph = new;
        // An emptied slot keeps its settings, so what is still fading there doesn't jump.
        for (new.slots, 0..) |slot, i| {
            if (slot.sample == null) continue;
            const appeared = old == null or old.?.slots[i].sample == null;
            self.sampler.setParams(i, slot.params, appeared);
        }
        if (new.bpm != self.bpm) self.retime(new.bpm);
        const previous = old orelse return;
        // A different length changes where the loop passes fall: keep the place within the loop.
        if (new.loop_ticks != previous.loop_ticks) {
            self.seek(@mod(playhead, @as(f64, @floatFromInt(new.loop_ticks))));
        }
        self.sampler.releaseStrays(new);
        self.retired = previous;
        self.flushRetired();
    }

    fn flushRetired(self: *Engine) void {
        const retired = self.retired orelse return;
        // Its samples stay borrowed until the fading voices are done.
        if (self.sampler.strays(self.graph.?)) return;
        if (self.events.push(.{ .graph_retired = retired })) self.retired = null;
    }

    /// Splits the block at note times so every note starts on its exact frame.
    fn render(self: *Engine, left: []f32, right: []f32) void {
        var done: usize = 0;
        while (done < left.len) {
            var n = left.len - done;
            const running = self.playing and self.graph != null;
            if (running) n = @intCast(@min(n, self.playDue(self.graph.?)));
            self.sampler.render(left[done..][0..n], right[done..][0..n]);
            if (running) {
                self.position += n;
                // Notes a later graph adds behind the playhead mustn't sound late.
                self.next_tick = @max(self.next_tick, self.tempo.firstTickFrom(self.position));
            }
            done += n;
        }
    }

    /// Starts the notes due at the current frame; returns the frames until the next one.
    fn playDue(self: *Engine, graph: *const RenderGraph) u64 {
        if (graph.events.len == 0) return std.math.maxInt(u64);
        while (true) {
            var pass = self.next_tick / graph.loop_ticks;
            var index = graph.firstEventFrom(self.next_tick % graph.loop_ticks);
            if (index == graph.events.len) {
                pass += 1;
                index = 0;
            }
            const tick = graph.events[index].tick;
            const absolute = pass * graph.loop_ticks + tick;
            const frame = self.tempo.frameOf(absolute);
            if (frame > self.position) return frame - self.position;
            for (graph.events[index..]) |event| {
                if (event.tick != tick) break;
                const sample = graph.slots[event.slot].sample orelse continue;
                self.sampler.start(event.slot, sample, event.velocity, self.sample_rate);
            }
            self.next_tick = absolute + 1;
        }
    }

    fn meter(self: *Engine, left: []const f32, right: []const f32) void {
        for (left) |x| self.peak[0] = @max(self.peak[0], @abs(x));
        for (right) |x| self.peak[1] = @max(self.peak[1], @abs(x));
    }

    fn sendStatus(self: *Engine) void {
        const sent = self.events.push(.{ .status = .{
            .playing = self.playing,
            .tick = self.playheadTick(),
            .peak = self.peak,
        } });
        // A dropped status must not lose a peak.
        if (sent) self.peak = .{ 0, 0 };
    }
};
