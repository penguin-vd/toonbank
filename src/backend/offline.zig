//! Renders the engine without an audio device: into memory for the tests, into a WAV file for
//! the user.

const std = @import("std");
const Engine = @import("../engine/engine.zig").Engine;
const midi = @import("../engine/midi.zig");
const time = @import("../engine/time.zig");
const wav = @import("../io/wav_writer.zig");
const project_zig = @import("../model/project.zig");
const Project = project_zig.Project;
const Mode = project_zig.Mode;
const plugin = @import("../plugin/plugin.zig");
const Workers = @import("../engine/workers.zig").Workers;

pub const Buffer = struct {
    left: []f32,
    right: []f32,

    pub fn deinit(self: *Buffer, gpa: std.mem.Allocator) void {
        gpa.free(self.left);
        gpa.free(self.right);
        self.* = undefined;
    }
};

/// Runs `engine` for `frames` frames in blocks of `block_size`, as a sound card would.
/// The engine keeps its state, so a second call continues where the first stopped.
pub fn render(gpa: std.mem.Allocator, engine: *Engine, frames: usize, block_size: usize) !Buffer {
    return renderMidi(gpa, engine, frames, block_size, &.{});
}

/// `render`, with controller messages at frames counted from the start of this call, sorted.
pub fn renderMidi(gpa: std.mem.Allocator, engine: *Engine, frames: usize, block_size: usize, input: []const midi.Event) !Buffer {
    std.debug.assert(block_size > 0);
    const left = try gpa.alloc(f32, frames);
    errdefer gpa.free(left);
    const right = try gpa.alloc(f32, frames);

    var done: usize = 0;
    while (done < frames) {
        const n = @min(block_size, frames - done);
        var block: [midi.max_events]midi.Event = undefined;
        var count: usize = 0;
        for (input) |event| {
            if (event.frame < done or event.frame >= done + n or count == block.len) continue;
            block[count] = .{ .frame = @intCast(event.frame - done), .message = event.message };
            count += 1;
        }
        engine.processMidi(left[done..][0..n], right[done..][0..n], block[0..count]);
        done += n;
    }
    return .{ .left = left, .right = right };
}

/// Renders a project's song or pattern into a WAV file on a thread of its own, once through,
/// then lets it ring out. The plugins it plays must not be run by anyone else meanwhile: hold
/// the live engine first (`Command.hold`).
pub const Export = struct {
    pub const Options = struct {
        format: wav.Format = .pcm24,
        /// Play on after the end until the sound dies away; else stop at the end.
        ring_out: bool = true,
        /// Frames per block: the file is the same at any size, the timing isn't.
        block: usize = 1024,
        /// Count how long each block takes.
        timed: bool = false,
        /// Threads that help with the plugins and inserts; the file is the same with any.
        threads: usize = 0,
    };

    pub const max_block = 4096;

    /// The longest ring-out.
    pub const max_tail_seconds = 30;
    /// Quiet this long ends the ring-out.
    pub const quiet_seconds = 0.5;
    /// Below this (-100 dB) counts as quiet.
    pub const quiet_level: f32 = 1e-5;

    gpa: std.mem.Allocator,
    io: std.Io,
    engine: *Engine,
    options: Options,
    sample_rate: u32,
    /// Frames of the song or pattern, without the ring-out.
    length: u64,
    file: std.Io.File.Atomic,
    thread: std.Thread = undefined,
    workers: Workers = .{},
    /// Frames rendered so far, ring-out included.
    frames: std.atomic.Value(u64) = .init(0),
    cancel: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    /// What the thread came to. The rest is valid once `finished`.
    result: anyerror!void = {},
    /// The loudest sample, linear.
    peak: f32 = 0,
    /// Frames after the end.
    tail: u64 = 0,
    /// For the loudness.
    sum_squares: f64 = 0,
    /// Samples beyond full scale.
    clipped: u64 = 0,
    /// With `timed`: how long the blocks took.
    blocks: u64 = 0,
    block_total_ns: u64 = 0,
    block_worst_ns: u64 = 0,
    /// The frame the worst block began at.
    block_worst_at: u64 = 0,
    /// Blocks that took longer than a sound card would give them.
    late: u64 = 0,
    /// Frames rendered so far, for `block_worst_at`.
    rendered: u64 = 0,

    /// Compiles `mode` of `project` and starts rendering it to `path`, which is replaced once
    /// it is done. `project` may change afterwards; the graph holds what it needs.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, project: *const Project, mode: Mode, sample_rate: u32, path: []const u8, options: Options) !*Export {
        const graph = try project.compileAs(gpa, mode);
        var graph_owned = true;
        defer if (graph_owned) graph.destroy(gpa);
        if (options.block == 0 or options.block > max_block) return error.BadBlockSize;
        const engine = try gpa.create(Engine);
        errdefer gpa.destroy(engine);
        engine.* = .init(sample_rate);
        const tempo: time.TempoMap = .{ .frames_per_tick = time.framesPerTick(graph.bpm, sample_rate) };
        const self = try gpa.create(Export);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .engine = engine,
            .options = options,
            .sample_rate = sample_rate,
            .length = tempo.frameOf(graph.loop_ticks),
            .file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .make_path = true }),
        };
        errdefer self.file.deinit(io);
        errdefer self.workers.stop();
        try self.workers.startPlain(options.threads);
        engine.workers = &self.workers;
        // The queue is empty: these fit.
        std.debug.assert(engine.commands.push(.{ .set_graph = graph }));
        graph_owned = false;
        std.debug.assert(engine.commands.push(.play));
        errdefer engine.releaseGraphs(gpa);
        self.thread = try .spawn(.{}, run, .{self});
        return self;
    }

    /// Waits for the thread. UI thread: the graph's references are let go here.
    pub fn deinit(self: *Export) void {
        self.thread.join();
        self.workers.stop();
        self.engine.releaseGraphs(self.gpa);
        self.gpa.destroy(self.engine);
        self.file.deinit(self.io);
        self.gpa.destroy(self);
    }

    pub fn done(self: *const Export) bool {
        return self.finished.load(.acquire);
    }

    /// 0 to 1, the ring-out not counted.
    pub fn progress(self: *const Export) f32 {
        if (self.length == 0) return 1;
        const frames = self.frames.load(.monotonic);
        return @floatCast(@min(1, @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(self.length))));
    }

    fn run(self: *Export) void {
        self.result = self.work();
        self.finished.store(true, .release);
    }

    fn work(self: *Export) !void {
        var buffer: [64 * 1024]u8 = undefined;
        var file_writer = self.file.file.writer(self.io, &buffer);
        const w = &file_writer.interface;
        try w.writeAll(&wav.header(self.options.format, self.sample_rate, 0));
        var encoder: wav.Encoder = .{ .format = self.options.format };
        const block = self.options.block;
        var left: [max_block]f32 = undefined;
        var right: [max_block]f32 = undefined;

        var frames: u64 = 0;
        while (frames < self.length) {
            if (self.cancel.load(.monotonic)) return error.Canceled;
            const n: usize = @intCast(@min(block, self.length - frames));
            self.process(left[0..n], right[0..n]);
            self.measure(left[0..n], right[0..n]);
            try encoder.write(w, left[0..n], right[0..n]);
            frames += n;
            self.frames.store(frames, .monotonic);
        }

        if (self.options.ring_out) {
            self.engine.finish();
            const most: u64 = max_tail_seconds * @as(u64, self.sample_rate);
            const quiet_frames: u64 = @intFromFloat(quiet_seconds * @as(f64, @floatFromInt(self.sample_rate)));
            var quiet: u64 = 0;
            while (self.tail < most and quiet < quiet_frames) {
                if (self.cancel.load(.monotonic)) return error.Canceled;
                const n: usize = @intCast(@min(block, most - self.tail));
                self.process(left[0..n], right[0..n]);
                // Stops on the frame the quiet is long enough, whatever the block.
                var kept: usize = 0;
                while (kept < n and quiet < quiet_frames) : (kept += 1) {
                    const loud = @max(@abs(left[kept]), @abs(right[kept])) >= quiet_level;
                    quiet = if (loud) 0 else quiet + 1;
                }
                self.measure(left[0..kept], right[0..kept]);
                try encoder.write(w, left[0..kept], right[0..kept]);
                self.tail += kept;
                self.frames.store(frames + self.tail, .monotonic);
            }
        }

        try w.flush();
        try self.file.file.writePositionalAll(self.io, &wav.header(self.options.format, self.sample_rate, frames + self.tail), 0);
        try self.file.replace(self.io);
    }

    fn process(self: *Export, left: []f32, right: []f32) void {
        if (!self.options.timed) return self.engine.process(left, right);
        const began = plugin.nanoseconds();
        self.engine.process(left, right);
        const took = plugin.nanoseconds() -| began;
        self.blocks += 1;
        self.block_total_ns += took;
        if (took > self.block_worst_ns) {
            self.block_worst_ns = took;
            self.block_worst_at = self.rendered;
        }
        const deadline = left.len * std.time.ns_per_s / self.sample_rate;
        if (took > deadline) self.late += 1;
        self.rendered += left.len;
    }

    fn measure(self: *Export, left: []const f32, right: []const f32) void {
        for (left, right) |l, r| {
            self.peak = @max(self.peak, @abs(l), @abs(r));
            self.sum_squares += @as(f64, l) * l + @as(f64, r) * r;
            self.clipped += @as(u64, @intFromBool(@abs(l) > 1)) + @intFromBool(@abs(r) > 1);
        }
    }
};
