//! `toonbank --render`: opens a project file as the app would (its samples, its plugins with
//! their state), renders it to a WAV file without a window or a sound card, and reports on the
//! result: its length and level, and how long the blocks and each plugin took against the time a
//! sound card would give them.

const std = @import("std");
const offline = @import("offline.zig");
const project_file = @import("../io/project_file.zig");
const sample_zig = @import("../io/sample.zig");
const project_zig = @import("../model/project.zig");
const plugin_zig = @import("../plugin/plugin.zig");
const effect = @import("../engine/effect.zig");

const Export = offline.Export;
const Project = project_zig.Project;

pub const Options = struct {
    render: Export.Options = .{ .block = 256, .timed = true, .threads = 0 },
    /// The project's own mode if null.
    mode: ?project_zig.Mode = null,
    sample_rate: u32 = 48000,
    /// Where `~` in the project's paths points.
    home: []const u8,
};

/// A plugin's share of the time.
pub const PluginTime = struct {
    /// Where it plays, e.g. "insert 2, slot 1" or "channel Bass". Owned by the report.
    place: []const u8,
    name: []const u8,
    profile: plugin_zig.Plugin.Profile,
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    mode: project_zig.Mode,
    sample_rate: u32,
    block: usize,
    threads: usize,
    frames: u64,
    tail: u64,
    peak: f32,
    rms: f64,
    clipped: u64,
    /// Seconds the whole render took.
    seconds: f64,
    blocks: u64,
    block_total_ns: u64,
    block_worst_ns: u64,
    block_worst_at: u64,
    late: u64,
    plugins: []const PluginTime,
    /// What couldn't be loaded or started; the render goes on without it.
    problems: []const []const u8,

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
    }

    /// The time a sound card gives a block.
    pub fn deadlineNs(self: *const Report) f64 {
        return @as(f64, @floatFromInt(self.block)) / @as(f64, @floatFromInt(self.sample_rate)) * std.time.ns_per_s;
    }

    pub fn write(self: *const Report, w: *std.Io.Writer, path: []const u8) !void {
        const rate: f64 = @floatFromInt(self.sample_rate);
        const length = @as(f64, @floatFromInt(self.frames)) / rate;
        try w.print("{s}\n", .{path});
        try w.print("  {s}, {d:.2} s, of which {d:.2} s ring-out\n", .{ @tagName(self.mode), length, @as(f64, @floatFromInt(self.tail)) / rate });
        try w.print("  peak {d:.1} dBFS, RMS {d:.1} dBFS, {d} samples clipped\n", .{ decibels(self.peak), decibels(self.rms), self.clipped });
        const deadline = self.deadlineNs();
        const realtime = if (self.seconds > 0) length / self.seconds else 0;
        try w.print("  rendered in {d:.2} s, {d:.1}x real time, with {d} helper threads\n", .{ self.seconds, realtime, self.threads });
        if (self.blocks > 0) {
            const average: f64 = @as(f64, @floatFromInt(self.block_total_ns)) / @as(f64, @floatFromInt(self.blocks));
            try w.print("  blocks of {d} frames ({d:.2} ms): average {d:.3} ms ({d:.0}%), worst {d:.3} ms ({d:.0}%)\n", .{
                self.block,
                deadline / std.time.ns_per_ms,
                average / std.time.ns_per_ms,
                average / deadline * 100,
                @as(f64, @floatFromInt(self.block_worst_ns)) / std.time.ns_per_ms,
                @as(f64, @floatFromInt(self.block_worst_ns)) / deadline * 100,
            });
            try w.print("  worst block at {d:.2} s; {d} of {d} blocks late\n", .{ @as(f64, @floatFromInt(self.block_worst_at)) / rate, self.late, self.blocks });
        }
        if (self.plugins.len > 0) try w.print("  plugins, per block: average, worst\n", .{});
        for (self.plugins) |p| {
            const blocks: f64 = @floatFromInt(@max(1, p.profile.blocks));
            const average = @as(f64, @floatFromInt(p.profile.total_ns)) / blocks;
            const worst: f64 = @floatFromInt(p.profile.worst_ns);
            try w.print("    {s} ({s}): {d:.3} ms ({d:.0}%), {d:.3} ms ({d:.0}%)\n", .{
                p.name,                       p.place,
                average / std.time.ns_per_ms, average / deadline * 100,
                worst / std.time.ns_per_ms,   worst / deadline * 100,
            });
        }
        for (self.problems) |problem| try w.print("  problem: {s}\n", .{problem});
    }
};

/// Below -200 dB (denormals, a reverb's last breath) counts as silence.
fn decibels(x: f64) f64 {
    return if (x > 1e-10) 20 * std.math.log10(x) else -std.math.inf(f64);
}

/// Renders the project at `project_path` to `out_path`. A sample or plugin that won't load is
/// left out and named in the report.
pub fn run(gpa: std.mem.Allocator, io: std.Io, project_path: []const u8, out_path: []const u8, options: Options) !Report {
    var report: Report = undefined;
    report.arena = .init(gpa);
    errdefer report.arena.deinit();
    const arena = report.arena.allocator();
    var problems: std.ArrayList([]const u8) = .empty;

    // The host outlives the project: the plugins' modules stay open until their instances go.
    var host: plugin_zig.Host = .{ .gpa = gpa };
    defer host.deinit();
    var project = try project_file.load(gpa, io, project_path, options.home);
    defer project.deinit();

    for (project.channels.items) |channel| {
        if (channel.plugin != null or channel.sample != null or channel.path.len == 0) continue;
        const loaded = sample_zig.loadWav(gpa, io, channel.path) catch |err| {
            try problems.append(arena, try std.fmt.allocPrint(arena, "can't load {s}: {s}", .{ channel.path, @errorName(err) }));
            continue;
        };
        const shared = try sample_zig.Shared.create(gpa, loaded);
        defer shared.release(gpa);
        _ = project.fillSample(channel.path, shared);
    }

    var timed: std.ArrayList(struct { place: []const u8, plugin: *plugin_zig.Plugin }) = .empty;
    const rate: f64 = @floatFromInt(options.sample_rate);
    for (project.channels.items) |channel| {
        const plugin = channel.plugin orelse continue;
        try start(&host, plugin, rate, arena, &problems);
        try timed.append(arena, .{ .place = try std.fmt.allocPrint(arena, "channel {s}", .{channel.name}), .plugin = plugin });
    }
    for (project.effects, 0..) |slots, insert| for (slots, 0..) |settings, slot| {
        const plugin = settings.plugin orelse continue;
        if (settings.kind != .plugin) continue;
        try start(&host, plugin, rate, arena, &problems);
        const where = if (insert == 0) "master" else try std.fmt.allocPrint(arena, "insert {d}", .{insert});
        const place = if (settings.enabled)
            try std.fmt.allocPrint(arena, "{s}, slot {d}", .{ where, slot + 1 })
        else
            try std.fmt.allocPrint(arena, "{s}, slot {d}, bypassed", .{ where, slot + 1 });
        try timed.append(arena, .{ .place = place, .plugin = plugin });
    };
    if (options.render.timed) for (timed.items) |t| {
        t.plugin.profile = .{};
    };

    const mode = options.mode orelse project.mode;
    const began = plugin_zig.nanoseconds();
    const job = try Export.start(gpa, io, &project, mode, options.sample_rate, out_path, options.render);
    while (!job.done()) try io.sleep(.fromMilliseconds(5), .awake);
    const took = plugin_zig.nanoseconds() -| began;
    const result = job.result;
    const total = job.length + job.tail;
    report = .{
        .arena = report.arena,
        .mode = mode,
        .sample_rate = options.sample_rate,
        .block = options.render.block,
        .threads = options.render.threads,
        .frames = total,
        .tail = job.tail,
        .peak = job.peak,
        .rms = if (total > 0) @sqrt(job.sum_squares / @as(f64, @floatFromInt(2 * total))) else 0,
        .clipped = job.clipped,
        .seconds = @as(f64, @floatFromInt(took)) / std.time.ns_per_s,
        .blocks = job.blocks,
        .block_total_ns = job.block_total_ns,
        .block_worst_ns = job.block_worst_ns,
        .block_worst_at = job.block_worst_at,
        .late = job.late,
        .plugins = &.{},
        .problems = &.{},
    };
    job.deinit();
    try result;

    // A plugin shared by two places is counted once, at the first.
    var times: std.ArrayList(PluginTime) = .empty;
    for (timed.items, 0..) |t, i| {
        const seen = for (timed.items[0..i]) |earlier| {
            if (earlier.plugin == t.plugin) break true;
        } else false;
        if (seen) continue;
        try times.append(arena, .{ .place = t.place, .name = try arena.dupe(u8, t.plugin.name), .profile = t.plugin.profile orelse .{} });
    }
    report.plugins = times.items;
    report.problems = problems.items;
    return report;
}

fn start(host: *plugin_zig.Host, plugin: *plugin_zig.Plugin, rate: f64, arena: std.mem.Allocator, problems: *std.ArrayList([]const u8)) !void {
    host.instantiate(plugin, rate) catch |err| {
        try problems.append(arena, try std.fmt.allocPrint(arena, "can't start {s}: {s}", .{ plugin.name, @errorName(err) }));
    };
}

test "a saved project renders from its file, with a report" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(folder);

    // A sample, a channel playing it on two steps, and Toony Reverb on the master.
    const sample_path = try std.fs.path.join(gpa, &.{ folder, "ramp.wav" });
    defer gpa.free(sample_path);
    {
        var file = try std.Io.Dir.cwd().createFile(io, sample_path, .{});
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        const frames = 4800;
        try writer.interface.writeAll(&@import("../io/wav_writer.zig").header(.float32, 48000, frames));
        var encoder: @import("../io/wav_writer.zig").Encoder = .{ .format = .float32 };
        for (0..frames) |i| {
            const x: f32 = 0.5 * @as(f32, @floatFromInt(i)) / frames;
            try encoder.write(&writer.interface, &.{x}, &.{-x});
        }
        try writer.interface.flush();
    }
    var host: plugin_zig.Host = .{ .gpa = gpa };
    defer host.deinit();
    const project_path = try std.fs.path.join(gpa, &.{ folder, "song.toonbank" });
    defer gpa.free(project_path);
    {
        var project: Project = try .init(gpa);
        defer project.deinit();
        const loaded = try sample_zig.loadWav(gpa, io, sample_path);
        const shared = try sample_zig.Shared.create(gpa, loaded);
        defer shared.release(gpa);
        const index = try project.addChannel("ramp", sample_path, shared);
        _ = project.setStep(index, 0, true);
        _ = project.setStep(index, 8, true);
        const own = host.ownOffers()[2];
        const reverb = try plugin_zig.Plugin.create(gpa, own.bundle, own.class.cid, own.class.label());
        try host.instantiate(reverb, 48000);
        try std.testing.expect(project.addPlugin(0, reverb));
        try project_file.save(gpa, io, &project, project_path, "/nonexistent");
    }

    const out_path = try std.fs.path.join(gpa, &.{ folder, "song.wav" });
    defer gpa.free(out_path);
    var report = try run(gpa, io, project_path, out_path, .{ .home = "/nonexistent" });
    defer report.deinit();
    try std.testing.expectEqual(0, report.problems.len);
    try std.testing.expect(report.frames > 96_000 and report.tail > 0);
    try std.testing.expect(report.peak > 0.1 and report.clipped == 0);
    try std.testing.expect(report.blocks > 0 and report.block_worst_ns > 0);
    try std.testing.expectEqual(1, report.plugins.len);
    try std.testing.expectEqualStrings("Toony Reverb", report.plugins[0].name);
    try std.testing.expect(report.plugins[0].profile.blocks > 0);

    var buffer: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try report.write(&w, out_path);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "Toony Reverb (master, slot 1)") != null);
}
