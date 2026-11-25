//! Project data, owned by the UI thread, and its compiler to a `RenderGraph`.

const std = @import("std");
const graph_zig = @import("../engine/graph.zig");
const Shared = @import("../io/sample.zig").Shared;

const RenderGraph = graph_zig.RenderGraph;
const ChannelParams = graph_zig.ChannelParams;
const NoteEvent = graph_zig.NoteEvent;
const max_channels = graph_zig.max_channels;
const steps_per_pattern = graph_zig.steps_per_pattern;
const step_ticks = graph_zig.step_ticks;

pub const min_bpm = 10.0;
pub const max_bpm = 522.0; // FL Studio's range
pub const default_bpm = 120.0;
pub const max_patterns = 999;

pub const Channel = struct {
    /// Kept for life; see `graph.max_channels`.
    slot: u8,
    /// Owned.
    name: [:0]const u8,
    sample: *Shared,
    params: ChannelParams = .{},
};

pub const Pattern = struct {
    /// One bit per step, indexed by channel slot.
    steps: [max_channels]u16 = @splat(0),
};

pub const Project = struct {
    gpa: std.mem.Allocator,
    bpm: f64 = default_bpm,
    /// In rack order.
    channels: std.ArrayList(Channel) = .empty,
    /// Never empty.
    patterns: std.ArrayList(Pattern) = .empty,
    /// The pattern shown and played.
    current: usize = 0,
    /// The file being auditioned from the browser.
    preview: ?*Shared = null,

    pub fn init(gpa: std.mem.Allocator) !Project {
        var project: Project = .{ .gpa = gpa };
        try project.patterns.append(gpa, .{});
        return project;
    }

    pub fn deinit(self: *Project) void {
        for (self.channels.items) |channel| self.freeChannel(channel);
        self.channels.deinit(self.gpa);
        self.patterns.deinit(self.gpa);
        if (self.preview) |sample| sample.release(self.gpa);
        self.* = undefined;
    }

    /// Adds a channel at the bottom of the rack, taking a reference to `sample`. Returns its index.
    pub fn addChannel(self: *Project, name: []const u8, sample: *Shared) !usize {
        const slot = self.freeSlot() orelse return error.RackFull;
        const owned = try self.gpa.dupeSentinel(u8, name, 0);
        errdefer self.gpa.free(owned);
        try self.channels.append(self.gpa, .{ .slot = slot, .name = owned, .sample = sample });
        _ = sample.retain();
        return self.channels.items.len - 1;
    }

    /// Puts another sample on a channel, keeping its steps and settings.
    pub fn setSample(self: *Project, index: usize, name: []const u8, sample: *Shared) !void {
        const owned = try self.gpa.dupeSentinel(u8, name, 0);
        const channel = &self.channels.items[index];
        _ = sample.retain();
        self.freeChannel(channel.*);
        channel.name = owned;
        channel.sample = sample;
    }

    pub fn removeChannel(self: *Project, index: usize) void {
        const channel = self.channels.orderedRemove(index);
        for (self.patterns.items) |*pattern| pattern.steps[channel.slot] = 0;
        self.freeChannel(channel);
    }

    pub fn step(self: *const Project, index: usize, s: usize) bool {
        const slot = self.channels.items[index].slot;
        return self.patterns.items[self.current].steps[slot] & bit(s) != 0;
    }

    /// Returns whether it changed anything.
    pub fn setStep(self: *Project, index: usize, s: usize, on: bool) bool {
        if (self.step(index, s) == on) return false;
        self.patterns.items[self.current].steps[self.channels.items[index].slot] ^= bit(s);
        return true;
    }

    /// Adds an empty pattern and selects it.
    pub fn addPattern(self: *Project) !void {
        if (self.patterns.items.len == max_patterns) return error.TooManyPatterns;
        try self.patterns.append(self.gpa, .{});
        self.current = self.patterns.items.len - 1;
    }

    /// Takes a reference to `sample`.
    pub fn setPreview(self: *Project, sample: *Shared) void {
        _ = sample.retain();
        if (self.preview) |old| old.release(self.gpa);
        self.preview = sample;
    }

    /// The current pattern as the engine plays it. The caller owns the graph until the engine
    /// takes it.
    pub fn compile(self: *const Project, gpa: std.mem.Allocator) !*RenderGraph {
        if (!(self.bpm >= min_bpm and self.bpm <= max_bpm)) return error.TempoOutOfRange;
        const pattern = &self.patterns.items[self.current];

        var events: std.ArrayList(NoteEvent) = .empty;
        errdefer events.deinit(gpa);
        // Step by step, so they come out sorted by tick.
        for (0..steps_per_pattern) |s| {
            for (self.channels.items) |channel| {
                if (pattern.steps[channel.slot] & bit(s) == 0) continue;
                try events.append(gpa, .{ .tick = @intCast(s * step_ticks), .slot = channel.slot });
            }
        }

        const graph = try gpa.create(RenderGraph);
        errdefer gpa.destroy(graph);
        graph.* = .{
            .bpm = self.bpm,
            .loop_ticks = steps_per_pattern * step_ticks,
            .events = try events.toOwnedSlice(gpa),
        };
        // Nothing can fail from here, so the references can't leak.
        for (self.channels.items) |channel| {
            graph.slots[channel.slot] = .{ .sample = channel.sample.retain(), .params = channel.params };
        }
        if (self.preview) |sample| graph.slots[graph_zig.preview_slot] = .{ .sample = sample.retain() };
        return graph;
    }

    fn freeSlot(self: *const Project) ?u8 {
        var used: u64 = 0;
        for (self.channels.items) |channel| used |= @as(u64, 1) << @intCast(channel.slot);
        const slot = @ctz(~used);
        return if (slot < max_channels) @intCast(slot) else null;
    }

    fn freeChannel(self: *Project, channel: Channel) void {
        self.gpa.free(channel.name);
        channel.sample.release(self.gpa);
    }

    fn bit(s: usize) u16 {
        return @as(u16, 1) << @intCast(s);
    }
};

const testing = std.testing;

fn testSample() !*Shared {
    const data = try testing.allocator.dupe(f32, &.{ 1, 0.5 });
    return .create(testing.allocator, .{ .sample_rate = 48000, .channels = 1, .left = data, .right = data });
}

test "compiles the current pattern's steps into sorted events" {
    const sample = try testSample();
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    const kick = try project.addChannel("kick", sample);
    const hat = try project.addChannel("hat", sample);
    try testing.expect(project.setStep(hat, 2, true));
    try testing.expect(project.setStep(kick, 4, true));
    try testing.expect(project.setStep(kick, 0, true));
    try testing.expect(!project.setStep(kick, 0, true));

    const graph = try project.compile(testing.allocator);
    defer graph.destroy(testing.allocator);
    try testing.expectEqualSlices(NoteEvent, &.{
        .{ .tick = 0, .slot = 0 },
        .{ .tick = 2 * step_ticks, .slot = 1 },
        .{ .tick = 4 * step_ticks, .slot = 0 },
    }, graph.events);
    try testing.expectEqual(5, sample.refs); // ours, two channels, the graph's two

    try project.addPattern();
    const empty = try project.compile(testing.allocator);
    defer empty.destroy(testing.allocator);
    try testing.expectEqual(0, empty.events.len);
}

test "a removed channel's slot comes back empty" {
    const sample = try testSample();
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    _ = try project.addChannel("a", sample);
    _ = try project.addChannel("b", sample);
    _ = project.setStep(0, 3, true);
    project.removeChannel(0);
    const c = try project.addChannel("c", sample);
    try testing.expectEqual(0, project.channels.items[c].slot);
    try testing.expect(!project.step(c, 3));
    try project.setSample(c, "d", sample); // the same sample again must survive the swap
    try testing.expectEqual(3, sample.refs);
}

test "the rack fills up" {
    const sample = try testSample();
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    for (0..max_channels) |_| _ = try project.addChannel("x", sample);
    try testing.expectError(error.RackFull, project.addChannel("x", sample));
}

test "compile validates the tempo" {
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    project.bpm = std.math.nan(f64);
    try testing.expectError(error.TempoOutOfRange, project.compile(testing.allocator));
}
