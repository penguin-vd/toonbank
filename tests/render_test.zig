//! The engine run headless through the offline backend.

const std = @import("std");
const daw = @import("daw");
const testing = std.testing;
const gpa = testing.allocator;

const Sample = daw.sample.Sample;

/// A short stereo ramp: no two frames alike, so a shifted or dropped frame shows.
const ramp_left = blk: {
    var data: [1000]f32 = undefined;
    for (&data, 0..) |*x, i| x.* = @as(f32, @floatFromInt(i + 1)) / 1024.0;
    break :blk data;
};
const ramp_right = blk: {
    var data: [1000]f32 = undefined;
    for (&data, ramp_left) |*x, l| x.* = -l;
    break :blk data;
};

fn ramp(rate: u32) Sample {
    return .{ .sample_rate = rate, .channels = 2, .left = &ramp_left, .right = &ramp_right };
}

/// An engine with the project loaded and playback requested. Free with `destroy`.
fn start(project: daw.project.Project, sample_rate: u32) !*daw.Engine {
    const engine = try gpa.create(daw.Engine);
    errdefer gpa.destroy(engine);
    engine.* = .init(sample_rate);
    try testing.expect(engine.commands.push(.{ .set_graph = try project.compile(gpa) }));
    try testing.expect(engine.commands.push(.play));
    return engine;
}

fn destroy(engine: *daw.Engine) void {
    engine.releaseGraphs(gpa);
    gpa.destroy(engine);
}

fn renderFresh(project: daw.project.Project, sample_rate: u32, frames: usize, block: usize) !daw.offline.Buffer {
    const engine = try start(project, sample_rate);
    defer destroy(engine);
    return daw.offline.render(gpa, engine, frames, block);
}

test "the sample retriggers on the exact frame of every loop" {
    const sample = ramp(48000);
    // One beat at 130 BPM and 48 kHz is 22153.846… frames: boundaries are rounded, not summed.
    const project: daw.project.Project = .{ .bpm = 130, .loop_beats = 1, .sample = &sample };
    var out = try renderFresh(project, 48000, 100_000, 256);
    defer out.deinit(gpa);

    const expected_left = try gpa.alloc(f32, out.left.len);
    defer gpa.free(expected_left);
    @memset(expected_left, 0);
    for ([_]usize{ 0, 22154, 44308, 66462, 88615 }) |trigger| {
        @memcpy(expected_left[trigger..][0..ramp_left.len], &ramp_left);
    }
    try testing.expectEqualSlices(f32, expected_left, out.left);
    for (out.left, out.right) |l, r| try testing.expectEqual(-l, r);
}

test "renders deterministically whatever the block size, with resampling" {
    const sample = ramp(44100);
    const project: daw.project.Project = .{ .bpm = 174.5, .loop_beats = 1, .sample = &sample };
    var reference = try renderFresh(project, 48000, 60_000, 60_000);
    defer reference.deinit(gpa);

    for ([_]usize{ 1, 63, 256, 1024, 4096 }) |block| {
        var out = try renderFresh(project, 48000, 60_000, block);
        defer out.deinit(gpa);
        try testing.expectEqualSlices(f32, reference.left, out.left);
        try testing.expectEqualSlices(f32, reference.right, out.right);
    }

    // 1000 frames at 44.1 kHz last 1088.4 frames at 48 kHz, and a ramp resamples to a ramp.
    for (1..1085) |i| {
        const source = @as(f64, @floatFromInt(i)) * 44100.0 / 48000.0;
        try testing.expectApproxEqAbs(@as(f32, @floatCast((source + 1) / 1024.0)), reference.left[i], 1e-5);
    }
    try testing.expectEqual(0, reference.left[1090]);
}

test "stop is silent and rewinds, seek jumps into the loop" {
    const sample = ramp(48000);
    const engine = try start(.{ .bpm = 120, .loop_beats = 1, .sample = &sample }, 48000);
    defer destroy(engine);

    var first = try daw.offline.render(gpa, engine, 500, 128);
    defer first.deinit(gpa);
    try testing.expectEqual(500, engine.position);

    try testing.expect(engine.commands.push(.stop));
    var silent = try daw.offline.render(gpa, engine, 500, 128);
    defer silent.deinit(gpa);
    try testing.expect(std.mem.allEqual(f32, silent.left, 0));
    try testing.expectEqual(0, engine.position);

    // Tick 24 is frame 600 at 120 BPM and 48 kHz.
    try testing.expect(engine.commands.push(.{ .seek = 24 }));
    try testing.expect(engine.commands.push(.play));
    var after = try daw.offline.render(gpa, engine, 100, 32);
    defer after.deinit(gpa);
    try testing.expectEqualSlices(f32, ramp_left[600..700], after.left);
}

test "a replaced graph comes back, even when the event queue was full" {
    const sample = ramp(48000);
    const engine = try start(.{ .bpm = 120, .loop_beats = 1, .sample = &sample }, 48000);
    defer destroy(engine);
    var block: [64]f32 = undefined;
    var other: [64]f32 = undefined;
    engine.process(&block, &other);
    const first = engine.graph.?;

    while (engine.events.push(.{ .status = undefined })) {}
    const next: daw.project.Project = .{ .bpm = 240, .loop_beats = 1, .sample = &sample };
    const tick = engine.playheadTick();
    try testing.expect(engine.commands.push(.{ .set_graph = try next.compile(gpa) }));
    engine.process(&block, &other);
    try testing.expectEqual(first, engine.retired.?);
    // The tempo doubled; the musical position carried over and then advanced one block.
    try testing.expectApproxEqAbs(tick + 64.0 / 12.5, engine.playheadTick(), 0.1);

    while (engine.events.pop()) |_| {}
    engine.process(&block, &other);
    const event = engine.events.pop().?;
    try testing.expectEqual(first, event.graph_retired);
    gpa.destroy(event.graph_retired);
}

test "status reports the playhead and the peak" {
    const sample = ramp(48000);
    const engine = try start(.{ .bpm = 120, .loop_beats = 1, .sample = &sample }, 48000);
    defer destroy(engine);
    var out = try daw.offline.render(gpa, engine, 1000, 1000);
    defer out.deinit(gpa);
    const status = engine.events.pop().?.status;
    try testing.expect(status.playing);
    try testing.expectApproxEqAbs(@as(f64, 40), status.tick, 1e-9); // 1000 frames at 25 per tick
    try testing.expectEqual([2]f32{ 1000.0 / 1024.0, 1000.0 / 1024.0 }, status.peak);
}
