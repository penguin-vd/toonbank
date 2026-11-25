//! The audio engine: transport, graph swapping, rendering and metering.
//!
//! `process` and everything it calls run on the audio thread and must never allocate, free,
//! lock, do I/O, log or wait. The other threads reach the engine only through `commands` and
//! `events`; every other field belongs to the audio thread while a backend is running.

const std = @import("std");
const messages = @import("messages.zig");
const time = @import("time.zig");
const sampler = @import("sampler.zig");
const RenderGraph = @import("graph.zig").RenderGraph;

pub const Engine = struct {
    commands: messages.CommandQueue = .{},
    events: messages.EventQueue = .{},

    sample_rate: u32,
    graph: ?*const RenderGraph = null,
    /// A replaced graph the event queue had no room for yet.
    retired: ?*const RenderGraph = null,
    playing: bool = false,
    /// Frames since the start of the timeline.
    position: u64 = 0,
    peak: [2]f32 = .{ 0, 0 },

    pub fn init(sample_rate: u32) Engine {
        return .{ .sample_rate = sample_rate };
    }

    /// Renders the next block, overwriting `left` and `right` (of equal length, any length).
    pub fn process(self: *Engine, left: []f32, right: []f32) void {
        std.debug.assert(left.len == right.len);
        self.flushRetired();
        self.handleCommands();

        @memset(left, 0);
        @memset(right, 0);
        if (self.playing) {
            if (self.graph) |graph| self.render(graph, left, right);
        }

        self.meter(left, right);
        self.sendStatus();
    }

    /// Follows a backend whose rate changed, keeping the musical position.
    pub fn setSampleRate(self: *Engine, sample_rate: u32) void {
        if (sample_rate == self.sample_rate) return;
        const tick = self.playheadTick();
        self.sample_rate = sample_rate;
        self.seek(tick);
    }

    pub fn playheadTick(self: *const Engine) f64 {
        const graph = self.graph orelse return 0;
        return self.loopOf(graph).tickAt(self.position);
    }

    /// Frees every graph the engine still holds, wherever it is. Only call once the backend has
    /// stopped: this touches audio-thread state from the UI thread.
    pub fn releaseGraphs(self: *Engine, gpa: std.mem.Allocator) void {
        while (self.commands.pop()) |command| switch (command) {
            .set_graph => |graph| gpa.destroy(graph),
            else => {},
        };
        while (self.events.pop()) |event| switch (event) {
            .graph_retired => |graph| gpa.destroy(graph),
            .status => {},
        };
        if (self.retired) |graph| gpa.destroy(graph);
        if (self.graph) |graph| gpa.destroy(graph);
        self.retired = null;
        self.graph = null;
    }

    fn loopOf(self: *const Engine, graph: *const RenderGraph) time.Loop {
        return .init(graph.bpm, graph.loop_ticks, self.sample_rate);
    }

    fn handleCommands(self: *Engine) void {
        // Bounded, so a UI that keeps pushing can't hold the callback here.
        for (0..messages.CommandQueue.len) |_| {
            const command = self.commands.peek() orelse return;
            // One retired graph at a time: a further swap waits until that one is on its way.
            if (command == .set_graph and self.retired != null) return;
            _ = self.commands.pop();
            switch (command) {
                .play => self.playing = true,
                .stop => {
                    self.playing = false;
                    self.position = 0;
                },
                .seek => |tick| self.seek(@floatFromInt(tick)),
                .set_graph => |graph| self.swapGraph(graph),
            }
        }
    }

    fn seek(self: *Engine, tick: f64) void {
        const graph = self.graph orelse return;
        self.position = self.loopOf(graph).frameOfTick(tick);
    }

    fn swapGraph(self: *Engine, new: *const RenderGraph) void {
        const old = self.graph orelse {
            self.graph = new;
            return;
        };
        const tick = self.playheadTick();
        self.graph = new;
        // With the timing unchanged the frame position stays valid; otherwise keep the beat.
        if (old.bpm != new.bpm or old.loop_ticks != new.loop_ticks) self.seek(tick);
        self.retired = old;
        self.flushRetired();
    }

    fn flushRetired(self: *Engine) void {
        const graph = self.retired orelse return;
        if (self.events.push(.{ .graph_retired = graph })) self.retired = null;
    }

    /// Splits the block at loop boundaries so every retrigger lands on its exact frame.
    fn render(self: *Engine, graph: *const RenderGraph, left: []f32, right: []f32) void {
        const loop = self.loopOf(graph);
        var done: usize = 0;
        while (done < left.len) {
            const k = loop.indexAt(self.position);
            const until_boundary = loop.start(k + 1) - self.position;
            const n: usize = @intCast(@min(left.len - done, until_boundary));
            sampler.render(
                graph.sample,
                self.sample_rate,
                self.position - loop.start(k),
                left[done..][0..n],
                right[done..][0..n],
            );
            self.position += n;
            done += n;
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
