//! Project data, owned by the UI thread, and its compiler to a `RenderGraph`.
//! Milestone 1: a tempo and one looping sample.

const std = @import("std");
const time = @import("../engine/time.zig");
const RenderGraph = @import("../engine/graph.zig").RenderGraph;
const Sample = @import("../io/sample.zig").Sample;

pub const min_bpm = 10.0;
pub const max_bpm = 522.0; // FL Studio's range
pub const max_loop_beats = 1024;

pub const Project = struct {
    bpm: f64 = 120,
    loop_beats: u32 = 4,
    sample: *const Sample,

    /// The caller owns the graph until the engine takes it.
    pub fn compile(self: Project, gpa: std.mem.Allocator) !*RenderGraph {
        if (!(self.bpm >= min_bpm and self.bpm <= max_bpm)) return error.TempoOutOfRange;
        if (self.loop_beats < 1 or self.loop_beats > max_loop_beats) return error.LoopOutOfRange;
        const graph = try gpa.create(RenderGraph);
        graph.* = .{
            .bpm = self.bpm,
            .loop_ticks = self.loop_beats * time.ppq,
            .sample = self.sample,
        };
        return graph;
    }
};

/// The sample's length in whole beats, to the nearest one: a drum loop recorded a little off the
/// project tempo still gets its bar, and a one-shot shorter than a beat repeats every beat.
pub fn defaultLoopBeats(seconds: f64, bpm: f64) u32 {
    const beats = @round(seconds * bpm / 60.0);
    return @intFromFloat(std.math.clamp(beats, 1, max_loop_beats));
}

test "loop length rounds to whole beats" {
    try std.testing.expectEqual(1, defaultLoopBeats(0.05, 120));
    try std.testing.expectEqual(4, defaultLoopBeats(2.0, 120));
    try std.testing.expectEqual(4, defaultLoopBeats(1.875, 120)); // a 128 BPM bar played at 120
}

test "compile validates the tempo" {
    const sample: Sample = .{ .sample_rate = 48000, .channels = 1, .left = &.{0}, .right = &.{0} };
    const bad: Project = .{ .bpm = std.math.nan(f64), .sample = &sample };
    try std.testing.expectError(error.TempoOutOfRange, bad.compile(std.testing.allocator));
}
