//! `zig build probe [-- --shot ui.png]`: the real UI in a hidden window, driven by made-up mouse
//! and keyboard input, with the engine run by hand instead of by a sound card. Fails on a broken
//! interaction or a leak. `--shot` keeps a picture of the window with a pattern playing.

const std = @import("std");
const rl = @import("raylib");
const daw = @import("daw");
const App = @import("ui/app.zig").App;
const Input = @import("ui/input.zig").Input;
const layout_zig = @import("ui/layout.zig");

const Layout = layout_zig.Layout;
const sample_rate = 48000;
const block = sample_rate / 60;
const folder = ".zig-cache/probe";

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    var shot: ?[:0]const u8 = null;
    while (args.next()) |arg| {
        if (!std.mem.eql(u8, arg, "--shot")) return error.UnknownArgument;
        shot = args.next() orelse return error.MissingValue;
    }

    try makeSamples(init.io);

    rl.setTraceLogLevel(.warning);
    rl.setConfigFlags(.{ .window_hidden = true });
    rl.initWindow(layout_zig.default_width, layout_zig.default_height, "daw probe");
    if (!rl.isWindowReady()) return error.NoWindow;
    defer rl.closeWindow();

    var debug: std.heap.DebugAllocator(.{}) = .init;
    {
        try run(debug.allocator(), init.io, shot);
    }
    if (debug.deinit() == .leak) return error.Leak;
    std.debug.print("probe: ok\n", .{});
}

const Probe = struct {
    io: std.Io,
    app: App,
    target: rl.RenderTexture2D,
    layout: Layout = .{ .width = layout_zig.default_width, .height = layout_zig.default_height },
    time: f64 = 0,
    mouse: rl.Vector2 = .{ .x = 0, .y = 0 },
    left: [block]f32 = undefined,
    right: [block]f32 = undefined,
    /// The loudest sample the engine produced since this was last cleared.
    peak: f32 = 0,

    /// One frame of UI, then as much audio as passes in that time.
    fn frame(self: *Probe, extra: Input) void {
        var in = extra;
        in.mouse = self.mouse;
        in.time = self.time;
        rl.beginDrawing();
        rl.beginTextureMode(self.target);
        self.app.frame(in, self.layout.width, self.layout.height);
        rl.endTextureMode();
        rl.endDrawing();
        self.app.engine.process(&self.left, &self.right);
        for (self.left) |x| self.peak = @max(self.peak, @abs(x));
        self.time += 1.0 / 60.0;
    }

    fn frames(self: *Probe, count: usize) void {
        for (0..count) |_| self.frame(.{});
    }

    /// Past the double-click window, so the next click starts afresh.
    fn pause(self: *Probe) void {
        self.time += 1;
        self.frame(.{});
    }

    fn click(self: *Probe, area: rl.Rectangle) void {
        self.mouse = centre(area);
        self.frame(.{ .left_pressed = true, .left_down = true });
        self.frame(.{ .left_released = true });
    }

    fn doubleClick(self: *Probe, area: rl.Rectangle) void {
        self.click(area);
        self.click(area);
    }

    fn wheel(self: *Probe, area: rl.Rectangle, notches: f32) void {
        self.mouse = centre(area);
        self.frame(.{ .wheel = notches });
    }

    /// Holds a button from `from` to `to`, in two big jumps.
    fn drag(self: *Probe, from: rl.Vector2, to: rl.Vector2, button: enum { left, right }) void {
        const held: Input = if (button == .left) .{ .left_down = true } else .{ .right_down = true };
        var pressed = held;
        if (button == .left) pressed.left_pressed = true else pressed.right_pressed = true;
        self.mouse = from;
        self.frame(pressed);
        self.mouse = .{ .x = (from.x + to.x) / 2, .y = (from.y + to.y) / 2 };
        self.frame(held);
        self.mouse = to;
        self.frame(held);
        self.frame(.{ .left_released = button == .left });
    }

    /// Runs frames until the loader has nothing left to do.
    fn load(self: *Probe) !void {
        for (0..2000) |_| {
            self.frame(.{});
            if (!self.app.loader.busy()) return self.frame(.{});
            try self.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.LoaderStuck;
    }

    /// The browser line showing `name`.
    fn file(self: *Probe, name: []const u8) !rl.Rectangle {
        for (self.app.browser.entries, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.name, name)) return self.layout.file(i, self.app.browser.scroll);
        }
        return error.NotInBrowser;
    }

    fn row(self: *Probe, i: usize) rl.Rectangle {
        return self.layout.row(i, self.app.rack_scroll);
    }

    fn step(self: *Probe, channel: usize, s: usize) rl.Rectangle {
        return self.layout.step(self.row(channel), s);
    }
};

fn centre(area: rl.Rectangle) rl.Vector2 {
    return .{ .x = area.x + area.width / 2, .y = area.y + area.height / 2 };
}

fn expect(ok: bool, what: []const u8) !void {
    if (ok) return;
    std.debug.print("probe: failed: {s}\n", .{what});
    return error.ProbeFailed;
}

fn run(gpa: std.mem.Allocator, io: std.Io, shot: ?[:0]const u8) !void {
    var project: daw.project.Project = try .init(gpa);
    defer project.deinit();
    const engine = try gpa.create(daw.Engine);
    defer gpa.destroy(engine);
    engine.* = .init(sample_rate);
    defer engine.releaseGraphs(gpa);

    const target = try rl.loadRenderTexture(layout_zig.default_width, layout_zig.default_height);
    defer rl.unloadRenderTexture(target);

    var probe: Probe = .{ .io = io, .app = try .init(gpa, io, engine, &project, folder), .target = target };
    defer probe.app.deinit();
    const p = &probe;
    const channels = &project.channels;
    p.frames(2);

    // Adding channels from the browser: double click, and a drag into the rack.
    p.doubleClick(try p.file("kick.wav"));
    try p.load();
    try expect(channels.items.len == 1, "double click adds a channel");
    p.pause();
    p.drag(centre(try p.file("snare.wav")), centre(p.row(4)), .left);
    try p.load();
    try expect(channels.items.len == 2, "dragging a file into the rack adds a channel");
    p.pause();
    p.doubleClick(try p.file("hat.wav"));
    try p.load();
    try expect(channels.items.len == 3, "a third channel");
    try expect(std.mem.eql(u8, channels.items[1].name, "snare"), "channels are named after their files");

    // Steps.
    for ([_]usize{ 0, 4, 8, 12 }) |s| p.click(p.step(0, s));
    for ([_]usize{ 4, 12 }) |s| p.click(p.step(1, s));
    p.drag(centre(p.step(2, 0)), centre(p.step(2, 15)), .left);
    var painted: usize = 0;
    for (0..16) |s| painted += @intFromBool(project.step(2, s));
    try expect(painted == 16, "a left stroke paints every step it passes");
    for ([_]usize{ 1, 3, 5, 7, 9, 11, 13, 15 }) |s| p.drag(centre(p.step(2, s)), centre(p.step(2, s)), .right);
    try expect(project.step(2, 0) and !project.step(2, 1), "right click clears a step");
    try expect(project.step(0, 4) and !project.step(0, 5), "clicks set single steps");

    // Knobs.
    const volume = p.layout.volume(p.row(2));
    const at = centre(volume);
    p.pause();
    p.drag(at, .{ .x = at.x, .y = at.y - 300 }, .left); // well out of the rack
    try expect(channels.items[2].params.gain == 1, "a knob follows a drag out of the rack");
    p.pause();
    p.doubleClick(volume);
    try expect(@abs(channels.items[2].params.gain - 0.5) < 1e-6, "double click resets a knob");
    p.wheel(volume, -4);
    try expect(channels.items[2].params.gain < 0.5, "the wheel turns a knob");
    p.wheel(p.layout.pan(p.row(2)), 6);
    try expect(@abs(channels.items[2].params.pan - 0.3) < 1e-6, "pan");
    p.wheel(p.layout.pitch(p.row(1)), -2);
    try expect(channels.items[1].params.pitch == -2, "pitch moves in semitones");
    p.click(p.layout.mute(p.row(2)));
    p.frames(1);
    try expect(channels.items[2].params.muted and engine.sampler.params[channels.items[2].slot].muted, "mute reaches the engine");
    p.click(p.layout.mute(p.row(2)));

    // Tempo and patterns.
    p.pause();
    p.wheel(p.layout.tempo(), 8);
    p.frames(1);
    try expect(project.bpm == 128 and engine.bpm == 128, "the wheel over BPM changes the tempo");
    p.click(p.layout.patternAdd());
    try expect(project.current == 1 and !project.step(0, 0), "a new pattern is empty");
    p.click(p.layout.patternPrevious());
    try expect(project.current == 0 and project.step(0, 0), "and the first one is still there");

    // Playing.
    p.peak = 0;
    p.click(p.layout.play());
    p.frames(20);
    try expect(p.app.playing and p.app.tick > 0 and p.peak > 0.05, "play makes sound");

    // Folders, auditioning and replacing a sample.
    p.click(try p.file("more"));
    p.frames(1);
    p.pause();
    p.click(try p.file("clap.wav"));
    try p.load();
    try expect(project.preview != null, "a click auditions a file");
    p.pause();
    p.drag(centre(try p.file("clap.wav")), centre(p.layout.name(p.row(1))), .left);
    try p.load();
    try expect(std.mem.eql(u8, channels.items[1].name, "clap"), "a file dropped on a channel replaces its sample");
    try expect(project.step(1, 4), "and keeps its steps");
    p.pause();
    p.click(try p.file(".."));
    p.frames(1);
    _ = try p.file("kick.wav");

    if (shot) |path| {
        p.pause();
        p.frames(17);
        p.mouse = centre(p.layout.volume(p.row(0)));
        p.frame(.{});
        var image = try rl.loadImageFromTexture(target.texture);
        defer rl.unloadImage(image);
        rl.imageFlipVertical(&image);
        rl.imageFormat(&image, .uncompressed_r8g8b8);
        try expect(rl.exportImage(image, path), "the picture can be written");
    }

    // Removing, and stopping.
    p.click(p.layout.name(p.row(0)));
    p.frame(.{ .delete = true });
    try expect(channels.items.len == 2, "Delete removes the selected channel");
    p.frame(.{ .space = true });
    p.frames(30);
    try expect(!p.app.playing and p.app.tick == 0, "space stops and rewinds");
    p.peak = 0;
    p.frames(60);
    try expect(p.peak == 0, "stopped is silent");

    // A channel list longer than the window scrolls.
    for (0..20) |_| _ = try project.addChannel("filler", channels.items[0].sample);
    p.app.dirty = true;
    p.mouse = centre(p.step(3, 8));
    p.frame(.{ .wheel = -100 });
    try expect(p.app.rack_scroll > 0, "the rack scrolls");
    try expect(p.row(channels.items.len - 1).y < p.layout.status().y, "to its last row");

    try expect(p.app.message_len == 0, "nothing was reported as failing");
}

/// Synthetic drum hits, so the probe needs nobody's files.
fn makeSamples(io: std.Io) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, folder ++ "/more");
    try writeHit(io, folder ++ "/kick.wav", .{ .seconds = 0.25, .hertz = 55, .noise = 0 });
    try writeHit(io, folder ++ "/snare.wav", .{ .seconds = 0.18, .hertz = 190, .noise = 0.7 });
    try writeHit(io, folder ++ "/hat.wav", .{ .seconds = 0.05, .hertz = 0, .noise = 1 });
    try writeHit(io, folder ++ "/more/clap.wav", .{ .seconds = 0.12, .hertz = 0, .noise = 1 });
}

const Hit = struct { seconds: f32, hertz: f32, noise: f32 };

fn writeHit(io: std.Io, path: []const u8, hit: Hit) !void {
    const rate = 44100;
    var buffer: [44 + rate]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    const frames: u32 = @intFromFloat(hit.seconds * rate);
    try w.writeAll("RIFF");
    try w.writeInt(u32, 36 + frames * 2, .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, 16, .little);
    try w.writeInt(u16, 1, .little); // PCM
    try w.writeInt(u16, 1, .little); // mono
    try w.writeInt(u32, rate, .little);
    try w.writeInt(u32, rate * 2, .little);
    try w.writeInt(u16, 2, .little);
    try w.writeInt(u16, 16, .little);
    try w.writeAll("data");
    try w.writeInt(u32, frames * 2, .little);
    var random: std.Random.DefaultPrng = .init(1);
    for (0..frames) |i| {
        const t = @as(f32, @floatFromInt(i)) / rate;
        const decay = std.math.exp(-5 * t / hit.seconds);
        const tone = @sin(2 * std.math.pi * hit.hertz * t);
        const noise = random.random().float(f32) * 2 - 1;
        const x = decay * (tone * (1 - hit.noise) + noise * hit.noise);
        try w.writeInt(i16, @intFromFloat(x * 30000), .little);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = w.buffered() });
}
