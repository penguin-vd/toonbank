//! The model and engine run headless through the offline backend.

const std = @import("std");
const core = @import("core");
const testing = std.testing;
const gpa = testing.allocator;

const Engine = core.Engine;
const Project = core.project.Project;
const Shared = core.sample.Shared;
const step_ticks = core.graph.step_ticks;
const fade = core.sampler.ramp_frames;

/// A ramp: no two frames alike, so a shifted or dropped frame shows. The right side is inverted.
fn ramp(rate: u32, frames: usize) !*Shared {
    const left = try gpa.alloc(f32, frames);
    const right = try gpa.alloc(f32, frames);
    for (left, right, 0..) |*l, *r, i| {
        l.* = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(frames + 1));
        r.* = -l.*;
    }
    return .create(gpa, .{ .sample_rate = rate, .channels = 2, .left = left, .right = right });
}

/// A project and an engine playing it at 48 kHz. Channels have unity gain, so output is exact.
const Rig = struct {
    project: Project,
    engine: *Engine,

    fn init(bpm: f64) !Rig {
        const engine = try gpa.create(Engine);
        engine.* = .init(48000);
        var project: Project = try .init(gpa);
        project.bpm = bpm;
        return .{ .project = project, .engine = engine };
    }

    fn deinit(self: *Rig) void {
        self.engine.releaseGraphs(gpa);
        gpa.destroy(self.engine);
        self.project.deinit();
    }

    /// A channel playing `sample` (whose reference it takes over) on `steps`.
    fn channel(self: *Rig, sample: *Shared, steps: []const usize) !usize {
        defer sample.release(gpa);
        const index = try self.project.addChannel("test", "", sample);
        self.project.channels.items[index].params.gain = 1;
        for (steps) |s| _ = self.project.setStep(index, s, true);
        return index;
    }

    fn send(self: *Rig, command: core.messages.Command) !void {
        try testing.expect(self.engine.commands.push(command));
    }

    fn load(self: *Rig) !void {
        try self.send(.{ .set_graph = try self.project.compile(gpa) });
    }

    fn play(self: *Rig) !void {
        try self.load();
        try self.send(.play);
    }

    fn render(self: *Rig, frames: usize, block: usize) !core.offline.Buffer {
        return core.offline.render(gpa, self.engine, frames, block);
    }

    /// Frees the graphs the engine has handed back; returns how many.
    fn drain(self: *Rig) usize {
        var retired: usize = 0;
        while (self.engine.events.pop()) |event| switch (event) {
            .graph_retired => |graph| {
                graph.destroy(gpa);
                retired += 1;
            },
            else => {},
        };
        return retired;
    }
};

fn expectAt(out: []const f32, frame: usize, sample: []const f32) !void {
    try testing.expectEqualSlices(f32, sample, out[frame..][0..sample.len]);
}

test "steps start on their exact frames, loop after loop" {
    var rig: Rig = try .init(130); // a step is 5538.46… frames
    defer rig.deinit();
    const sample = try ramp(48000, 1000);
    const data = sample.sample.left;
    _ = try rig.channel(sample, &.{ 0, 1, 13 });
    try rig.play();
    var out = try rig.render(200_000, 256);
    defer out.deinit(gpa);

    // A pattern is 4 beats = 88615.38… frames; boundaries come from the tick, never summed.
    const starts = [_]usize{ 0, 5538, 72000, 88615, 94153, 160615, 177230, 182769 };
    const expected = try gpa.alloc(f32, out.left.len);
    defer gpa.free(expected);
    @memset(expected, 0);
    for (starts) |at| @memcpy(expected[at..][0..data.len], data);
    try testing.expectEqualSlices(f32, expected, out.left);
    for (out.left, out.right) |l, r| try testing.expectEqual(-l, r);
}

/// Our own plugin `n` (in "Add effect"'s order: EQ, Comp, Reverb) on `insert`, with parameter
/// `id` set to `normalized` (0 to 1) from its first block.
fn ownEffect(host: *core.plugin.Host, rig: *Rig, insert: usize, n: usize, set: ?struct { id: u32, normalized: f64 }) !void {
    const own = host.ownOffers()[n];
    const plugin = try core.plugin.Plugin.create(gpa, own.bundle, own.class.cid, own.class.label());
    try host.instantiate(plugin, 48000);
    if (set) |s| plugin.instance.?.queueChange(s.id, s.normalized);
    try testing.expect(rig.project.addPlugin(insert, plugin));
}

/// Four channels with different rates, pitches and overlapping tails, and knobs turned mid-way.
fn busyRender(block: usize) !core.offline.Buffer {
    return busyRenderOn(block, 0);
}

/// `busyRender` with `threads` helping.
fn busyRenderOn(block: usize, threads: usize) !core.offline.Buffer {
    var workers: core.Workers = .{};
    try workers.startPlain(threads);
    defer workers.stop();
    // Outlives the project: our plugins' module stays open until their instances go.
    var host: core.plugin.Host = .{ .gpa = gpa };
    defer host.deinit();
    var rig: Rig = try .init(174.5);
    defer rig.deinit();
    _ = try rig.channel(try ramp(44100, 30_000), &.{ 0, 4, 8, 12 });
    const low = try rig.channel(try ramp(48000, 9000), &.{ 2, 3, 6, 10, 11 });
    // Drawn notes with ends, pitches and pans, running into a second bar.
    _ = try rig.project.addNote(low, .{ .tick = 100, .length = 700, .key = 67, .velocity = 0.7, .pan = -0.3 });
    _ = try rig.project.addNote(low, .{ .tick = 3000, .length = 1500, .key = 52, .fine_pitch = 30 });
    const high = try rig.channel(try ramp(96000, 4000), &.{ 0, 1, 2, 3, 4, 5, 6, 7 });
    rig.project.channels.items[high].params = .{ .gain = 0.3, .pan = -0.4, .pitch = 7 };
    // Through an insert, whose fader moves mid-way.
    rig.project.channels.items[high].insert = 2;
    rig.project.inserts[2] = .{ .volume = 0.6, .pan = 0.2 };
    // And on, through a send, into another.
    try testing.expect(rig.project.addSend(2, 7));
    rig.project.routes[2].sends[1].level = 0.3;
    rig.project.inserts[7].pan = 0.9;
    // With our own effects, whose knobs turn mid-way: Toony EQ's mid up 9 dB, Toony Comp on
    // the master, and Toony Reverb on the insert the send goes to.
    try ownEffect(&host, &rig, 2, 0, .{ .id = 3, .normalized = 0.75 });
    try ownEffect(&host, &rig, 0, 1, null);
    try ownEffect(&host, &rig, 7, 2, null);
    rig.engine.workers = &workers;
    try rig.play();

    // Commands land on the same frames whatever the block size, so render in sections.
    var left: std.ArrayList(f32) = .empty;
    defer left.deinit(gpa);
    var right: std.ArrayList(f32) = .empty;
    defer right.deinit(gpa);
    for (0..5) |section| {
        switch (section) {
            1 => try rig.send(.{ .set_params = .{ .slot = 0, .params = .{ .gain = 0.8, .pan = 0.7 } } }),
            2 => {
                try rig.send(.{ .set_tempo = 93 });
                try rig.send(.{ .set_insert = .{ .index = 2, .params = .{ .volume = 1.4, .pan = -0.5 } } });
            },
            3 => {
                try rig.send(.{ .set_params = .{ .slot = 1, .params = .{ .muted = true } } });
                try rig.send(.{ .set_send = .{ .insert = 2, .send = 1, .level = 0.9 } });
                // The master's threshold down to -40 dB.
                try rig.send(.{ .set_plugin_param = .{ .insert = 0, .slot = 0, .id = 0, .value = 1.0 / 3.0 } });
            },
            4 => try rig.send(.stop),
            else => {},
        }
        var part = try rig.render(40_000, block);
        defer part.deinit(gpa);
        try left.appendSlice(gpa, part.left);
        try right.appendSlice(gpa, part.right);
    }
    const out_left = try left.toOwnedSlice(gpa);
    errdefer gpa.free(out_left);
    return .{ .left = out_left, .right = try right.toOwnedSlice(gpa) };
}

test "renders bit-identically whatever the block size" {
    var reference = try busyRender(40_000);
    defer reference.deinit(gpa);
    for ([_]usize{ 1, 63, 256, 1024 }) |block| {
        var out = try busyRender(block);
        defer out.deinit(gpa);
        try testing.expectEqualSlices(f32, reference.left, out.left);
        try testing.expectEqualSlices(f32, reference.right, out.right);
    }
}

test "renders bit-identically with threads helping, whatever the block size" {
    var reference = try busyRender(40_000);
    defer reference.deinit(gpa);
    for ([_]usize{ 63, 256 }) |block| for ([_]usize{ 1, 3, 7 }) |threads| {
        var out = try busyRenderOn(block, threads);
        defer out.deinit(gpa);
        try testing.expectEqualSlices(f32, reference.left, out.left);
        try testing.expectEqualSlices(f32, reference.right, out.right);
    };
}

test "resampling and pitch read the sample at the right speed" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const index = try rig.channel(try ramp(44100, 1000), &.{0});
    rig.project.channels.items[index].params.pitch = 12; // an octave up: twice as fast
    try rig.play();
    var out = try rig.render(1000, 256);
    defer out.deinit(gpa);
    const ratio = 2.0 * 44100.0 / 48000.0;
    for (1..540) |i| {
        const source = @as(f64, @floatFromInt(i)) * ratio;
        try testing.expectApproxEqAbs(@as(f32, @floatCast((source + 1) / 1001.0)), out.left[i], 1e-5);
    }
    try testing.expectEqual(0, out.left[545]);
}

test "stop fades the notes out and rewinds; seek starts from a step" {
    var rig: Rig = try .init(120); // a step is 6000 frames
    defer rig.deinit();
    const sample = try ramp(48000, 20_000);
    const data = sample.sample.left;
    _ = try rig.channel(sample, &.{ 0, 2 });
    try rig.play();
    var first = try rig.render(500, 128);
    defer first.deinit(gpa);

    try rig.send(.stop);
    var tail = try rig.render(500, 128);
    defer tail.deinit(gpa);
    try testing.expectEqual(data[500], tail.left[0]); // no jump
    try testing.expect(tail.left[fade - 1] > 0 and tail.left[fade - 1] < data[500]);
    try testing.expect(std.mem.allEqual(f32, tail.left[fade..], 0));
    try testing.expectEqual(0, rig.engine.playheadTick());

    try rig.send(.{ .seek = 2 * step_ticks });
    try rig.send(.play);
    var after = try rig.render(100, 32);
    defer after.deinit(gpa);
    try expectAt(after.left, 0, data[0..100]);
}

test "a tempo change plays every step exactly once" {
    var rig: Rig = try .init(100);
    defer rig.deinit();
    var all: [16]usize = undefined;
    for (&all, 0..) |*s, i| s.* = i;
    // One frame long, so each note is one non-zero frame.
    _ = try rig.channel(try ramp(48000, 1), &all);
    try rig.play();

    var notes: usize = 0;
    var tick: f64 = 0;
    // Change the tempo every 97 frames for two loop passes.
    while (tick < 2 * 3840 - 1) {
        var part = try rig.render(97, 97);
        defer part.deinit(gpa);
        for (part.left) |x| notes += @intFromBool(x != 0);
        const now = rig.engine.tempo.tickAt(rig.engine.position);
        try testing.expect(now > tick);
        tick = now;
        try rig.send(.{ .set_tempo = if (@mod(rig.engine.position / 97, 2) == 0) 60 else 480 });
        _ = rig.drain();
    }
    // As many notes as steps the playhead has gone past: none skipped, none doubled.
    const passed: usize = @intFromFloat(@ceil(tick / step_ticks));
    try testing.expect(passed >= 32);
    try testing.expectEqual(passed, notes);
}

test "an edit while playing keeps the place and never plays a step late" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const sample = try ramp(48000, 100);
    const data = sample.sample.left;
    const index = try rig.channel(sample, &.{0});
    try rig.play();
    var first = try rig.render(8000, 256);
    defer first.deinit(gpa);

    // Frame 8000 is past step 1 (6000) and before step 2 (12000).
    _ = rig.project.setStep(index, 1, true);
    _ = rig.project.setStep(index, 2, true);
    try rig.load();
    var rest = try rig.render(5000, 256);
    defer rest.deinit(gpa);
    try testing.expect(std.mem.allEqual(f32, rest.left[0..4000], 0));
    try expectAt(rest.left, 4000, data);
    try testing.expectEqual(1, rig.drain());
}

test "a removed channel's sample stays until its note has faded" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const index = try rig.channel(try ramp(48000, 20_000), &.{0});
    try rig.play();
    var first = try rig.render(1000, 256);
    defer first.deinit(gpa);
    _ = rig.drain();

    rig.project.removeChannel(index);
    try rig.load();
    var block = try rig.render(fade / 2, 32);
    defer block.deinit(gpa);
    try testing.expectEqual(0, rig.drain()); // still sounding: the old graph holds the sample
    try testing.expect(block.left[0] != 0);

    var rest = try rig.render(fade, 32);
    defer rest.deinit(gpa);
    try testing.expectEqual(1, rig.drain()); // freeing it here leaves nothing dangling
    try testing.expectEqual(0, rig.engine.sampler.activeVoices());
    try testing.expect(std.mem.allEqual(f32, rest.left[fade / 2 ..], 0));
}

test "a replaced graph comes back, even when the event queue was full" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    _ = try rig.channel(try ramp(48000, 100), &.{0});
    try rig.load();
    var block = try rig.render(64, 64);
    block.deinit(gpa);

    while (rig.engine.events.push(.{ .status = undefined })) {}
    try rig.load();
    try rig.load(); // waits until the first retired graph is on its way
    block = try rig.render(64, 64);
    block.deinit(gpa);
    try testing.expect(rig.engine.retired != null);
    try testing.expect(rig.engine.commands.peek() != null);

    var retired = rig.drain();
    for (0..2) |_| {
        block = try rig.render(64, 64);
        block.deinit(gpa);
        retired += rig.drain();
    }
    try testing.expectEqual(2, retired);
}

test "auditioning plays the preview slot once, replacing the last audition" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const sample = try ramp(48000, 4000);
    defer sample.release(gpa);
    rig.project.setPreview(sample);
    try rig.load();
    try rig.send(.{ .audition = .{ .slot = core.graph.preview_slot } });
    var out = try rig.render(1000, 100); // the transport is stopped
    defer out.deinit(gpa);
    const gain = core.graph.ChannelParams.default_gain;
    for (out.left, sample.sample.left[0..1000]) |x, s| try testing.expectEqual(s * gain, x);

    try rig.send(.{ .audition = .{ .slot = core.graph.preview_slot } });
    var again = try rig.render(fade + 1, 100);
    defer again.deinit(gpa);
    try testing.expectEqual(1, rig.engine.sampler.activeVoices());
}

test "more notes than voices cut off the oldest" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    _ = try rig.channel(try ramp(48000, 100_000), &.{0});
    try rig.load();
    for (0..core.sampler.max_voices + 5) |_| try rig.send(.{ .audition = .{ .slot = 0 } });
    var out = try rig.render(64, 64);
    defer out.deinit(gpa);
    try testing.expectEqual(core.sampler.max_voices, rig.engine.sampler.activeVoices());
}

test "a note ends on its exact frame and fades out" {
    var rig: Rig = try .init(120); // 25 frames per tick
    defer rig.deinit();
    const sample = try ramp(48000, 100_000);
    const data = sample.sample.left;
    const index = try rig.channel(sample, &.{});
    _ = try rig.project.addNote(index, .{ .tick = 40, .length = 400, .key = 60 });
    try rig.play();
    var out = try rig.render(20_000, 512);
    defer out.deinit(gpa);
    try testing.expect(std.mem.allEqual(f32, out.left[0..1000], 0));
    try expectAt(out.left, 1000, data[0..10_000]); // untouched until the end at frame 11000
    try testing.expect(out.left[11_000 + fade / 2] < data[10_000 + fade / 2]);
    try testing.expect(std.mem.allEqual(f32, out.left[11_000 + fade ..], 0));
}

test "a note's key sets its speed" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const index = try rig.channel(try ramp(48000, 1000), &.{});
    _ = try rig.project.addNote(index, .{ .tick = 0, .length = 960, .key = 72 }); // an octave up
    try rig.play();
    var out = try rig.render(600, 100);
    defer out.deinit(gpa);
    for (1..490) |i| {
        try testing.expectApproxEqAbs(@as(f32, @floatFromInt(2 * i + 1)) / 1001.0, out.left[i], 1e-5);
    }
    try testing.expectEqual(0, out.left[501]);
}

test "a pattern that grows while playing keeps its place and its sounding notes" {
    var rig: Rig = try .init(120); // a bar is 96000 frames
    defer rig.deinit();
    const long = try ramp(48000, 300_000);
    const data = long.sample.left;
    const index = try rig.channel(long, &.{});
    _ = try rig.project.addNote(index, .{ .tick = 0, .length = 3840, .key = 60 });
    try rig.play();
    var first = try rig.render(120_000, 480); // a quarter into the second pass
    defer first.deinit(gpa);

    // A note in a second bar: the loop doubles under the playhead, which stays in bar 1.
    const short = try rig.channel(try ramp(48000, 50), &.{});
    _ = try rig.project.addNote(short, .{ .tick = 3840 + 960, .length = 100, .key = 60 });
    try rig.load();
    var rest = try rig.render(192_000, 480);
    defer rest.deinit(gpa);
    _ = rig.drain();
    // The note that began at frame 96000 carries on, and ends where it always would have.
    try expectAt(rest.left, 0, data[24_000 .. 72_000 - fade]);
    // Bar 2's note: one bar and a beat after the loop's origin at frame 96000.
    const at = 96_000 + 96_000 + 24_000 - 120_000;
    try testing.expectEqual(@as(f32, 1.0 / 51.0), rest.left[at]);
    try testing.expectEqual(0, rest.left[at - 1]);
}

test "song mode plays the playlist from the start" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const sample = try ramp(48000, 100);
    const data = sample.sample.left;
    _ = try rig.channel(sample, &.{0});
    _ = try rig.project.addClip(.{ .pattern = 0, .track = 0, .start = 3840, .length = 3840 });
    try rig.play();
    var first = try rig.render(1000, 100);
    defer first.deinit(gpa);
    try expectAt(first.left, 0, data);

    // Switching starts over: bar 1 of the song is empty, bar 2 holds the clip.
    rig.project.mode = .song;
    try rig.load();
    var song = try rig.render(200_000, 512);
    defer song.deinit(gpa);
    _ = rig.drain();
    try testing.expect(std.mem.allEqual(f32, song.left[200..96_000], 0));
    try expectAt(song.left, 96_000, data);
    try testing.expect(std.mem.allEqual(f32, song.left[96_100..192_000], 0));
}

test "status reports the playhead and the peak" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    _ = try rig.channel(try ramp(48000, 999), &.{0});
    try rig.play();
    var out = try rig.render(1000, 1000);
    defer out.deinit(gpa);
    const status = rig.engine.events.pop().?.status;
    try testing.expect(status.playing);
    try testing.expectApproxEqAbs(@as(f64, 40), status.tick, 1e-9); // 1000 frames at 25 per tick
    try testing.expectEqual([2]f32{ 0.999, 0.999 }, status.peak);
}

test "plugins are told the tempo and where the playhead is, whatever the block size" {
    for ([_]usize{ 64, 1000 }) |block| {
        var rig: Rig = try .init(120);
        defer rig.deinit();
        try rig.send(.{ .set_tempo = 120 });
        _ = try rig.channel(try ramp(48000, 10), &.{0});
        try rig.play();
        // Five beats at 24000 frames each: once round the four-beat pattern, and one more.
        var out = try rig.render(120_000, block);
        defer out.deinit(gpa);
        const transport = rig.engine.transportAt(true);
        try testing.expectEqual(@as(f64, 120), transport.bpm);
        try testing.expectEqual(@as(u64, 120_000), transport.frame);
        try testing.expectApproxEqAbs(@as(f64, 1), transport.beats, 1e-9);
        try testing.expectEqual(@as(f64, 0), transport.bar_start);
        try testing.expectEqual(@as(f64, 4), transport.loop_beats);
        try testing.expectEqual(@as(i32, 4), transport.bar_beats);
    }
}

test "a channel plays through its insert and the master" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const index = try rig.channel(try ramp(48000, 999), &.{0});
    rig.project.channels.items[index].insert = 5;
    rig.project.inserts[5] = .{ .volume = 0.5, .pan = 1 }; // right only
    rig.project.inserts[0].volume = 0.5;
    try rig.play();
    var out = try rig.render(1000, 1000);
    defer out.deinit(gpa);
    const data = (try ramp(48000, 999));
    defer data.release(gpa);
    for (0..999) |i| {
        try testing.expectEqual(0, out.left[i]);
        try testing.expectEqual(data.sample.right[i] * 0.25, out.right[i]);
    }
    const status = rig.engine.events.pop().?.status;
    try testing.expectEqual(0.999 * 0.5, status.inserts[5][1]);
    try testing.expectEqual(0, status.inserts[5][0]);
    try testing.expectEqual(0.999 * 0.25, status.inserts[0][1]);
    try testing.expectEqual(0, status.inserts[1][1]);

    // A muted insert is silent, after its short fade.
    try rig.send(.{ .set_insert = .{ .index = 5, .params = .{ .volume = 0.5, .pan = 1, .muted = true } } });
    try rig.send(.{ .seek = 0 });
    var quiet = try rig.render(1000, 1000);
    defer quiet.deinit(gpa);
    for (quiet.right[fade..]) |x| try testing.expectEqual(0, x);
}

test "an insert sends into another before the master" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const index = try rig.channel(try ramp(48000, 999), &.{0});
    rig.project.channels.items[index].insert = 5;
    // 5 goes only to 6, at half; 6 goes to the master.
    rig.project.removeSend(5, 0);
    try testing.expect(rig.project.addSend(5, 6));
    rig.project.routes[5].sends[0].level = 0.5;
    try rig.play();
    var out = try rig.render(1000, 1000);
    defer out.deinit(gpa);
    const data = try ramp(48000, 999);
    defer data.release(gpa);
    for (0..999) |i| try testing.expectEqual(data.sample.left[i] * 0.5, out.left[i]);
    const status = rig.engine.events.pop().?.status;
    try testing.expectEqual(0.999, status.inserts[5][0]);
    try testing.expectEqual(0.999 * 0.5, status.inserts[6][0]);

    // A send's level moves without a new graph.
    try rig.send(.{ .set_send = .{ .insert = 5, .send = 0, .level = 0.25 } });
    try rig.send(.{ .seek = 0 });
    var quieter = try rig.render(1000, 1000);
    defer quieter.deinit(gpa);
    for (fade..999) |i| try testing.expectEqual(data.sample.left[i] * 0.25, quieter.left[i]);
}

test "an insert's compressor turns a loud sound down, and off it doesn't" {
    var host: core.plugin.Host = .{ .gpa = gpa };
    defer host.deinit();
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const index = try rig.channel(try ramp(48000, 20_000), &.{0});
    const insert = rig.project.channels.items[index].insert;
    // Toony Comp with its threshold at -30 dB.
    try ownEffect(&host, &rig, insert, 1, .{ .id = 0, .normalized = 0.5 });
    try rig.play();
    var out = try rig.render(20_000, 512);
    defer out.deinit(gpa);
    const data = try ramp(48000, 20_000);
    defer data.release(gpa);
    // Near the end the ramp is close to full scale: about 30 dB over, brought to 7.5 dB over.
    try testing.expect(@abs(out.left[19_000]) < data.sample.left[19_000] * 0.1);

    var off = rig.project.effects[insert][0];
    off.enabled = false;
    try rig.send(.{ .set_effect = .{ .insert = @intCast(insert), .slot = 0, .settings = off } });
    try rig.send(.{ .seek = 0 });
    var through = try rig.render(20_000, 512);
    defer through.deinit(gpa);
    try testing.expectEqual(data.sample.left[19_000], through.left[19_000]);
}

test "a channel played by a plugin instrument sounds its notes through its insert" {
    // Only with an instrument to try: zig build test -Dtest-vst3=/path/to/Synth.vst3.
    const bundle = std.mem.span(std.c.getenv("TOONBANK_TEST_VST3") orelse return error.SkipZigTest);
    var host: core.plugin.Host = .{ .gpa = gpa };
    defer host.deinit();
    const module = try host.module(bundle);
    const class = for (module.classes.items) |class| {
        if (class.kind == .instrument) break class;
    } else return error.SkipZigTest;

    var rig: Rig = try .init(120);
    defer rig.deinit();
    const plugin = try core.plugin.Plugin.create(gpa, bundle, class.cid, class.label());
    try host.instantiate(plugin, 48000);
    const index = try rig.project.addInstrument(plugin);
    rig.project.channels.items[index].params.gain = 1;
    _ = try rig.project.addNote(index, .{ .tick = 0, .length = 480, .key = 60 });
    // A few blocks before it plays, as in the app: some plugins (Ramzoid's 808 Cooker) ignore
    // notes in their first blocks.
    try rig.load();
    var before = try rig.render(1024, 256);
    before.deinit(gpa);
    try rig.send(.play);
    var out = try rig.render(24_000, 256); // half a second: the note and its release
    defer out.deinit(gpa);
    var energy: f32 = 0;
    for (out.left) |x| energy += x * x;
    try testing.expect(energy > 0);
    try testing.expect(rig.engine.instruments.count == 0); // its end came
    for (out.left) |x| try testing.expect(std.math.isFinite(x));
}

fn noteOn(frame: u32, key: u8, velocity: u8) core.midi.Event {
    return .{ .frame = frame, .message = .{ .note_on = .{ .key = key, .velocity = velocity } } };
}

fn noteOff(frame: u32, key: u8) core.midi.Event {
    return .{ .frame = frame, .message = .{ .note_off = key } };
}

/// A channel of a long ramp that a controller plays, its sample and its first `frames` frames
/// of output from `input`, in blocks of `block`.
fn playLive(frames: usize, block: usize, input: []const core.midi.Event) !core.offline.Buffer {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const index = try rig.channel(try ramp(48000, 100_000), &.{});
    try rig.load();
    try rig.send(.{ .set_midi_target = rig.project.channels.items[index].slot });
    const out = try core.offline.renderMidi(gpa, rig.engine, frames, block, input);
    _ = rig.drain();
    return out;
}

test "a controller's note sounds from its frame to its note-off, whatever the block size" {
    const input = [_]core.midi.Event{ noteOn(1000, 60, 127), noteOff(5000, 60), noteOn(6000, 72, 127), noteOff(6100, 72) };
    var reference = try playLive(10_000, 1000, &input);
    defer reference.deinit(gpa);
    const data = (try ramp(48000, 100_000));
    defer data.release(gpa);
    try testing.expect(std.mem.allEqual(f32, reference.left[0..1000], 0));
    try expectAt(reference.left, 1000, data.sample.left[0..4000]);
    try testing.expect(std.mem.allEqual(f32, reference.left[5000 + fade .. 6000], 0));
    try testing.expect(reference.left[6000] != 0); // an octave up, cut short
    try testing.expect(std.mem.allEqual(f32, reference.left[6100 + fade ..], 0));
    for ([_]usize{ 1, 64, 333, 4096 }) |block| {
        var out = try playLive(10_000, block, &input);
        defer out.deinit(gpa);
        try testing.expectEqualSlices(f32, reference.left, out.left);
        try testing.expectEqualSlices(f32, reference.right, out.right);
    }
}

test "velocity sets a controller note's level, and the pedal holds it" {
    const pedal = struct {
        fn at(frame: u32, down: bool) core.midi.Event {
            return .{ .frame = frame, .message = .{ .sustain = down } };
        }
    }.at;
    const input = [_]core.midi.Event{ noteOn(0, 60, 64), pedal(100, true), noteOff(200, 60), pedal(4000, false) };
    var out = try playLive(8000, 256, &input);
    defer out.deinit(gpa);
    const data = (try ramp(48000, 100_000));
    defer data.release(gpa);
    for (out.left[0..4000], data.sample.left[0..4000]) |x, s| try testing.expectEqual(s * (64.0 / 127.0), x);
    try testing.expect(std.mem.allEqual(f32, out.left[4000 + fade ..], 0));
}

test "a controller plays nothing without a target, and stop doesn't cut a held key" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const index = try rig.channel(try ramp(48000, 100_000), &.{});
    try rig.load();
    var silent = try core.offline.renderMidi(gpa, rig.engine, 512, 256, &.{noteOn(0, 60, 127)});
    defer silent.deinit(gpa);
    try testing.expect(std.mem.allEqual(f32, silent.left, 0));
    var saw_key = false;
    while (rig.engine.events.pop()) |event| switch (event) {
        .midi_key => |key| saw_key = saw_key or (key.key == 60 and key.on),
        .graph_retired => |graph| graph.destroy(gpa),
        else => {},
    };
    try testing.expect(saw_key);

    try rig.send(.{ .set_midi_target = rig.project.channels.items[index].slot });
    try rig.send(.play);
    var held = try core.offline.renderMidi(gpa, rig.engine, 512, 256, &.{noteOn(0, 64, 127)});
    defer held.deinit(gpa);
    try rig.send(.stop);
    var after = try rig.render(fade + 256, 256);
    defer after.deinit(gpa);
    try testing.expect(after.left[after.left.len - 1] != 0);
    _ = rig.drain();
}

test "the pitch wheel bends a held sample from its frame on, without a jump, whatever the block size" {
    const input = [_]core.midi.Event{
        noteOn(0, 60, 127),
        .{ .frame = 1000, .message = .{ .bend = 1 } },
        .{ .frame = 3000, .message = .{ .bend = 0 } },
    };
    var reference = try playLive(5000, 1000, &input);
    defer reference.deinit(gpa);
    const data = try ramp(48000, 100_000);
    defer data.release(gpa);
    // The ramp's frame i is (i + 1) / 100_001: its speed shows as the step between frames.
    try expectAt(reference.left, 0, data.sample.left[0..1000]);
    const step = 1.0 / 100_001.0;
    const up = std.math.pow(f64, 2, @as(f64, core.Engine.bend_range) / 12.0);
    try testing.expectApproxEqAbs(up * step, reference.left[2000] - reference.left[1999], 1e-8);
    try testing.expectApproxEqAbs(reference.left[999] + step, reference.left[1000], 1e-8); // no jump
    try testing.expectApproxEqAbs(step, reference.left[4000] - reference.left[3999], 1e-8);
    for ([_]usize{ 1, 64, 333 }) |block| {
        var out = try playLive(5000, block, &input);
        defer out.deinit(gpa);
        try testing.expectEqualSlices(f32, reference.left, out.left);
    }
}

test "a held engine plays nothing until it is let go, after letting its notes go" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    _ = try rig.channel(try ramp(48000, 40_000), &.{0});
    try rig.play();
    var first = try rig.render(512, 256);
    first.deinit(gpa);
    try rig.send(.hold);
    var held = try rig.render(256, 256);
    held.deinit(gpa);
    var told = false;
    while (rig.engine.events.pop()) |event| switch (event) {
        .held => told = true,
        .graph_retired => |graph| graph.destroy(gpa),
        else => {},
    };
    try testing.expect(told and !rig.engine.playing);
    // Play is ignored while held: nothing may reach a plugin.
    try rig.send(.play);
    var quiet = try rig.render(2048, 256);
    defer quiet.deinit(gpa);
    for (quiet.left) |x| try testing.expectEqual(0, x);
    try rig.send(.unhold);
    try rig.send(.play);
    var again = try rig.render(256, 256);
    defer again.deinit(gpa);
    try testing.expect(again.left[0] != 0);
}

/// Renders `rig`'s project to a WAV file in `folder` and reads it back.
fn exportTo(rig: *Rig, folder: []const u8, options: core.offline.Export.Options) !struct { sample: core.sample.Sample, length: u64, tail: u64 } {
    const path = try std.fs.path.join(gpa, &.{ folder, "Renders", "out.wav" });
    defer gpa.free(path);
    const job = try core.offline.Export.start(gpa, testing.io, &rig.project, rig.project.mode, 48000, path, options);
    var waited: u32 = 0;
    while (!job.done()) : (waited += 1) {
        if (waited == 20_000) {
            job.cancel.store(true, .monotonic);
            job.deinit();
            return error.NeverFinished;
        }
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    const length = job.length;
    const tail = job.tail;
    const result = job.result;
    job.deinit();
    try result;
    return .{ .sample = try core.sample.loadWav(gpa, testing.io, path), .length = length, .tail = tail };
}

test "a render to WAV holds what playback plays, then rings out until it is quiet" {
    var host: core.plugin.Host = .{ .gpa = gpa };
    defer host.deinit();
    var rig: Rig = try .init(120);
    defer rig.deinit();
    // The last step's sample runs past the end of the pattern, and a reverb rings on.
    _ = try rig.channel(try ramp(48000, 30_000), &.{ 0, 15 });
    try ownEffect(&host, &rig, 0, 2, null);
    const length = 96_000; // a bar at 120 BPM
    try rig.play();
    var played = try rig.render(length, 256);
    defer played.deinit(gpa);
    _ = rig.drain();
    // As the app does before a render: what playback left in the reverb is forgotten.
    for (rig.project.effects[0]) |settings| if (settings.plugin) |plugin| plugin.instance.?.reset();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(folder);
    var file = try exportTo(&rig, folder, .{ .format = .float32 });
    defer file.sample.deinit(gpa);
    try testing.expectEqual(length, file.length);
    try testing.expectEqualSlices(f32, played.left, file.sample.left[0..length]);
    try testing.expectEqualSlices(f32, played.right, file.sample.right[0..length]);
    // The sample plays on past the end (24 000 frames of it), then the reverb's tail, which
    // ends quiet.
    try testing.expect(file.tail > 24_000 and file.tail < core.offline.Export.max_tail_seconds * 48000);
    try testing.expectEqual(length + file.tail, file.sample.left.len);
    try testing.expect(file.sample.left[length + 1000] != 0);
    const quiet = 24_000; // half a second
    for (file.sample.left[file.sample.left.len - quiet ..]) |x| try testing.expect(@abs(x) < core.offline.Export.quiet_level);
}

test "a render cut at the end holds the pattern exactly, in 16 bits" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    _ = try rig.channel(try ramp(48000, 30_000), &.{ 0, 15 });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(folder);
    var file = try exportTo(&rig, folder, .{ .format = .pcm16, .ring_out = false });
    defer file.sample.deinit(gpa);
    try testing.expectEqual(0, file.tail);
    try testing.expectEqual(96_000, file.sample.left.len);

    try rig.play();
    var played = try rig.render(96_000, 256);
    defer played.deinit(gpa);
    // Within the dither and a step.
    for (played.left, file.sample.left) |want, got| try testing.expectApproxEqAbs(want, got, 2.0 / 32768.0);
}

/// `frames` of `level` on both sides.
fn constant(level: f32, frames: usize) !*Shared {
    const data = try gpa.alloc(f32, frames);
    @memset(data, level);
    return .create(gpa, .{ .sample_rate = 48000, .channels = 1, .left = data, .right = data });
}

/// A song with `sample` (whose reference it takes over) as an audio clip from tick `start`.
fn audioClip(rig: *Rig, sample: *Shared, track: u8, start: u32) !usize {
    defer sample.release(gpa);
    const clip = try rig.project.addAudioClip("stem", "", sample, track, start);
    const slot = rig.project.clips.items[clip].audio.?;
    rig.project.channels.items[rig.project.channelIn(slot).?].params.gain = 1;
    rig.project.mode = .song;
    return clip;
}

test "an audio clip plays through, and from wherever the playhead lands in it, whatever the block size" {
    var rig: Rig = try .init(120); // 25 frames a tick
    defer rig.deinit();
    const sample = try ramp(48000, 200_000);
    const data = sample.sample.left;
    _ = try audioClip(&rig, sample, 0, 960);
    try testing.expectEqual(8000, rig.project.clips.items[0].length);
    try rig.play();
    var whole = try rig.render(230_000, 256);
    defer whole.deinit(gpa);
    try testing.expect(std.mem.allEqual(f32, whole.left[0..24_000], 0));
    try expectAt(whole.left, 24_000, data);
    try testing.expect(std.mem.allEqual(f32, whole.left[224_000..], 0));

    // Into the middle of it: it starts at the frame it would have reached, fading in.
    var reference: ?core.offline.Buffer = null;
    defer if (reference) |*r| r.deinit(gpa);
    for ([_]usize{ 1000, 1, 63, 256 }) |block| {
        try rig.send(.stop);
        var quiet = try rig.render(fade, 64);
        quiet.deinit(gpa);
        try rig.send(.{ .seek = 960 + 2000 });
        try rig.send(.play);
        var out = try rig.render(1000, block);
        if (reference) |r| {
            defer out.deinit(gpa);
            try testing.expectEqualSlices(f32, r.left, out.left);
            continue;
        }
        reference = out;
        try testing.expect(out.left[0] == 0 and out.left[fade / 2] < data[50_000 + fade / 2]);
        try expectAt(out.left, fade, data[50_000 + fade .. 51_000]);
        for (out.left, out.right) |l, r| try testing.expectEqual(-l, r);
    }
}

test "an audio clip plays on through an edit, and one placed under the playhead starts there" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const sample = try ramp(48000, 200_000);
    const data = sample.sample.left;
    _ = try audioClip(&rig, sample, 0, 0);
    try rig.play();
    var first = try rig.render(30_000, 256);
    defer first.deinit(gpa);

    // Another file, on another track, under the playhead: it joins in; the first doesn't stop.
    _ = try audioClip(&rig, try constant(0.5, 100_000), 1, 0);
    try rig.load();
    var after = try rig.render(1000, 256);
    defer after.deinit(gpa);
    _ = rig.drain();
    try testing.expectEqual(2, rig.engine.sampler.activeVoices());
    for (after.left[fade..], fade..) |x, i| try testing.expectEqual(data[30_000 + i] + 0.5, x);

    // Moved, a clip is faded out and started again where the playhead is in it.
    rig.project.clips.items[0].start = 960;
    try rig.load();
    var moved = try rig.render(1000, 256);
    defer moved.deinit(gpa);
    _ = rig.drain();
    const into = 31_000 - 24_000;
    for (moved.left[2 * fade ..], 2 * fade..) |x, i| try testing.expectApproxEqAbs(data[into + i] + 0.5, x, 1e-6);
}

test "an audio clip has a gain of its own, which a playing one moves to without a jump" {
    var reference: ?core.offline.Buffer = null;
    defer if (reference) |*r| r.deinit(gpa);
    for ([_]usize{ 256, 1, 63, 1000 }) |block| {
        var rig: Rig = try .init(120);
        defer rig.deinit();
        const clip = try audioClip(&rig, try constant(0.5, 100_000), 0, 0);
        rig.project.clips.items[clip].gain = 0.5;
        try rig.play();
        var quiet = try rig.render(2000, block);
        defer quiet.deinit(gpa);
        try testing.expect(std.mem.allEqual(f32, quiet.left, 0.25));

        rig.project.clips.items[clip].gain = 1;
        try rig.load();
        var out = try rig.render(2000, block);
        _ = rig.drain();
        // The same voice plays on, and gets there step by step.
        try testing.expectEqual(1, rig.engine.sampler.activeVoices());
        try testing.expect(out.left[0] > 0.25 and out.left[0] < 0.26);
        try testing.expect(out.left[fade / 2] > 0.3 and out.left[fade / 2] < 0.45);
        try testing.expect(std.mem.allEqual(f32, out.left[fade..], 0.5));
        if (reference) |r| {
            defer out.deinit(gpa);
            try testing.expectEqualSlices(f32, r.left, out.left);
        } else reference = out;
    }
}

test "an audio clip cut short without a fade out ends in silence, not in NaN" {
    var rig: Rig = try .init(120); // 25 frames a tick
    defer rig.deinit();
    // 200 ticks of a sample twice as long, so the voice is let go inside it.
    const clip = try audioClip(&rig, try constant(0.5, 10_000), 0, 0);
    rig.project.clips.items[clip].length = 200;
    try rig.play();
    var out = try rig.render(6000, 256);
    defer out.deinit(gpa);
    for (out.left, out.right) |l, r| try testing.expect(std.math.isFinite(l) and std.math.isFinite(r));
    try testing.expectEqual(0.5, out.left[4000]);
    try testing.expectEqual(0, out.left[5000 + fade]);
}

test "an audio clip fades in and out and plays backwards, whatever the block size" {
    var reference: ?core.offline.Buffer = null;
    defer if (reference) |*r| r.deinit(gpa);
    for ([_]usize{ 256, 1, 63, 1000 }) |block| {
        var rig: Rig = try .init(120); // 25 frames a tick
        defer rig.deinit();
        // 400 ticks of a constant, with fades of 40 ticks: 1000 frames each.
        const clip = try audioClip(&rig, try constant(0.5, 10_000), 0, 0);
        rig.project.clips.items[clip].fade_in = 40;
        rig.project.clips.items[clip].fade_out = 40;
        // And a ramp backwards on another track, from 100 ticks into its end.
        const back = try audioClip(&rig, try ramp(48000, 10_000), 1, 0);
        rig.project.clips.items[back].reverse = true;
        rig.project.clips.items[back].offset = 100;
        rig.project.clips.items[back].length = 300;
        try rig.play();
        var out = try rig.render(11_000, block);
        if (reference) |r| {
            defer out.deinit(gpa);
            try testing.expectEqualSlices(f32, r.left, out.left);
            continue;
        }
        reference = out;
    }
    // Checked on a clip of its own: the fade's line, and silence at its ends.
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const clip = try audioClip(&rig, try constant(0.5, 10_000), 0, 0);
    rig.project.clips.items[clip].fade_in = 40;
    rig.project.clips.items[clip].fade_out = 80;
    try rig.play();
    var out = try rig.render(10_000, 256);
    defer out.deinit(gpa);
    try testing.expectEqual(0, out.left[0]);
    try testing.expectApproxEqAbs(0.25, out.left[500], 1e-4);
    try testing.expectEqual(0.5, out.left[1000]);
    try testing.expectEqual(0.5, out.left[8000]);
    try testing.expectApproxEqAbs(0.25, out.left[9000], 1e-4);
    try testing.expect(out.left[9999] < 0.001);

    // Backwards from 100 ticks into the turned-round sample: its frames from the end.
    var turned: Rig = try .init(120);
    defer turned.deinit();
    const sample = try ramp(48000, 10_000);
    const data = try gpa.dupe(f32, sample.sample.left);
    defer gpa.free(data);
    const back = try audioClip(&turned, sample, 0, 0);
    turned.project.clips.items[back].reverse = true;
    turned.project.clips.items[back].offset = 100;
    turned.project.clips.items[back].length = 200;
    try turned.play();
    var reversed = try turned.render(4000, 256);
    defer reversed.deinit(gpa);
    // It begins inside its sample, so it rises over the usual fade first.
    for (reversed.left[fade..4000], fade..) |x, i| try testing.expectApproxEqAbs(data[10_000 - 1 - 2500 - i], x, 1e-6);
}

test "a part of the song plays round, and the playhead says where in the song it is" {
    const bar = core.time.bar_ticks;
    var rig: Rig = try .init(120); // 25 frames a tick
    defer rig.deinit();
    const sample = try ramp(48000, 192_000); // two bars
    const data = try gpa.dupe(f32, sample.sample.left);
    defer gpa.free(data);
    _ = try audioClip(&rig, sample, 0, 0);
    rig.project.loop = .{ bar, 2 * bar };
    try rig.play();
    // From the second bar of the sample, rising as any clip begun inside itself does.
    var out = try rig.render(1000, 256);
    defer out.deinit(gpa);
    try expectAt(out.left, fade, data[96_000 + fade .. 97_000]);
    try testing.expectApproxEqAbs(@as(f64, bar) + 40, rig.engine.songTick(), 0.01);
    // Round at the part's end, to its start and not the song's.
    var rest = try rig.render(96_000, 256);
    defer rest.deinit(gpa);
    try testing.expectApproxEqAbs(@as(f64, bar) + 40, rig.engine.songTick(), 0.01);
    // A seek is to a place in the song.
    try rig.send(.{ .seek = bar + bar / 2 });
    var sought = try rig.render(250, 250);
    defer sought.deinit(gpa);
    try testing.expectApproxEqAbs(@as(f64, bar + bar / 2) + 10, rig.engine.songTick(), 0.01);
}

test "audio clips only play in song mode, and a muted one not at all" {
    var rig: Rig = try .init(120);
    defer rig.deinit();
    const clip = try audioClip(&rig, try constant(0.5, 10_000), 0, 0);
    rig.project.clips.items[clip].muted = true;
    try rig.play();
    var muted = try rig.render(1000, 256);
    defer muted.deinit(gpa);
    try testing.expect(std.mem.allEqual(f32, muted.left, 0));
    rig.project.clips.items[clip].muted = false;
    rig.project.mode = .pattern;
    try rig.load();
    var pattern = try rig.render(1000, 256);
    defer pattern.deinit(gpa);
    _ = rig.drain();
    try testing.expect(std.mem.allEqual(f32, pattern.left, 0));
}
