//! `zig build probe [-- --shot ui.png] [--size 980x480]`: the real UI in a hidden window, driven by made-up mouse
//! and keyboard input, with the engine run by hand instead of by a sound card. Fails on a broken
//! interaction or a leak. `--shot` keeps a picture of the window with a pattern playing.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const App = @import("ui/app.zig").App;
const Input = @import("ui/input.zig").Input;
const Fonts = @import("ui/text.zig").Fonts;
const theme = @import("ui/theme.zig");
const paint = @import("ui/paint.zig");
const window = @import("ui/components/window.zig");
const desktop = @import("ui/desktop.zig");
const dock = @import("ui/dock.zig");
const browser = @import("ui/views/browser.zig");
const channels = @import("ui/views/channels.zig");

const Rect = rl.Rectangle;
const WindowId = desktop.WindowId;
const sample_rate = 48000;
const block = sample_rate / 60;
const folder = ".zig-cache/probe";
var width: f32 = theme.window.width;
var height: f32 = theme.window.height;

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    var shot: ?[:0]const u8 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--shot")) {
            shot = args.next() orelse return error.MissingValue;
        } else if (std.mem.eql(u8, arg, "--size")) {
            var parts = std.mem.splitScalar(u8, args.next() orelse return error.MissingValue, 'x');
            width = try std.fmt.parseFloat(f32, parts.first());
            height = try std.fmt.parseFloat(f32, parts.next() orelse return error.MissingValue);
            if (width < theme.window.min_width or height < theme.window.min_height) return error.TooSmall;
        } else return error.UnknownArgument;
    }

    try makeSamples(init.io);

    rl.setTraceLogLevel(.warning);
    // As the app draws, so a picture shows what the owner sees.
    rl.setConfigFlags(.{ .window_hidden = true, .msaa_4x_hint = true });
    rl.initWindow(@intFromFloat(width), @intFromFloat(height), "toonbank probe");
    if (!rl.isWindowReady()) return error.NoWindow;
    defer rl.closeWindow();
    var fonts: Fonts = try .load();
    defer fonts.unload();

    var debug: std.heap.DebugAllocator(.{}) = .init;
    {
        try run(debug.allocator(), init.io, &fonts, shot);
    }
    if (debug.deinit() == .leak) return error.Leak;
    std.debug.print("probe: ok\n", .{});
}

const Probe = struct {
    io: std.Io,
    app: App,
    time: f64 = 0,
    mouse: rl.Vector2 = .{ .x = 0, .y = 0 },
    left: [block]f32 = undefined,
    right: [block]f32 = undefined,
    /// The loudest sample the engine produced since this was last cleared.
    peak: f32 = 0,
    /// Keep the next frame's picture here.
    picture: ?[:0]const u8 = null,

    /// One frame of UI, then as much audio as passes in that time.
    fn frame(self: *Probe, extra: Input) void {
        var in = extra;
        in.mouse = self.mouse;
        in.time = self.time;
        rl.beginDrawing();
        self.app.frame(in, width, height);
        if (self.picture) |path| save(path);
        rl.endDrawing();
        self.picture = null;
        self.app.engine.process(&self.left, &self.right);
        for (self.left) |x| self.peak = @max(self.peak, @abs(x));
        self.time += 1.0 / 60.0;
    }

    fn save(path: [:0]const u8) void {
        rl.gl.rlDrawRenderBatchActive();
        var image = rl.loadImageFromScreen() catch return;
        defer rl.unloadImage(image);
        rl.imageFormat(&image, .uncompressed_r8g8b8);
        if (!rl.exportImage(image, path)) std.debug.print("probe: can't write {s}\n", .{path});
    }

    fn frames(self: *Probe, count: usize) void {
        for (0..count) |_| self.frame(.{});
    }

    /// Past the double-click window, so the next click starts afresh.
    fn pause(self: *Probe) void {
        self.time += 1;
        self.frame(.{});
    }

    fn click(self: *Probe, area: Rect) void {
        self.clickAt(paint.middleOf(area));
    }

    fn clickAt(self: *Probe, point: rl.Vector2) void {
        self.mouse = point;
        self.frame(.{ .left_pressed = true, .left_down = true });
        self.frame(.{ .left_released = true });
    }

    fn doubleClick(self: *Probe, area: Rect) void {
        self.click(area);
        self.click(area);
    }

    fn wheel(self: *Probe, area: Rect, notches: f32) void {
        self.mouse = paint.middleOf(area);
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

    fn typeText(self: *Probe, string: []const u8) void {
        var in: Input = .{};
        for (string) |c| {
            in.typed[in.typed_len] = c;
            in.typed_len += 1;
        }
        self.frame(in);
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

    fn rect(self: *Probe, id: WindowId) Rect {
        return self.app.desktop.rect(id, App.desktopArea(width, height));
    }

    fn content(self: *Probe, id: WindowId) Rect {
        return window.content(self.rect(id));
    }

    /// The browser line showing `name`.
    fn file(self: *Probe, name: []const u8) !Rect {
        const b = &self.app.browser;
        for (b.visible(), 0..) |i, n| {
            if (std.mem.eql(u8, b.entries[i].name, name)) {
                return browser.line(self.content(.browser), n, b.scroll, b.preview != null);
            }
        }
        return error.NotInBrowser;
    }

    fn row(self: *Probe, i: usize) channels.Row {
        return .init(self.content(.channels), i, self.app.channels.scroll);
    }

    fn step(self: *Probe, channel: usize, s: usize) Rect {
        return self.row(channel).step(s);
    }
};

fn expect(ok: bool, what: []const u8) !void {
    if (ok) return;
    std.debug.print("probe: failed: {s}\n", .{what});
    return error.ProbeFailed;
}

fn run(gpa: std.mem.Allocator, io: std.Io, fonts: *const Fonts, shot: ?[:0]const u8) !void {
    var project: core.project.Project = try .init(gpa);
    defer project.deinit();
    const engine = try gpa.create(core.Engine);
    defer gpa.destroy(engine);
    engine.* = .init(sample_rate);
    defer engine.releaseGraphs(gpa);

    var probe: Probe = .{ .io = io, .app = try .init(gpa, io, engine, &project, folder) };
    defer probe.app.deinit();
    probe.app.ui.fonts = fonts;
    probe.app.audio = .{ .sample_rate = sample_rate, .buffer_size = 256, .xruns = 0, .dsp_load = 4, .gone = false };
    const p = &probe;
    const list = &project.channels;
    const bar: dock.Layout = .init(width, height);
    p.frames(2);

    // Adding channels from the browser: double click, and a drag into the channels.
    p.doubleClick(try p.file("kick.wav"));
    try p.load();
    try expect(list.items.len == 1, "double click adds a channel");
    p.pause();
    p.drag(paint.middleOf(try p.file("snare.wav")), paint.middleOf(p.row(4).area), .left);
    try p.load();
    try expect(list.items.len == 2, "dragging a file into the channels adds one");
    p.pause();
    p.doubleClick(try p.file("hat.wav"));
    try p.load();
    try expect(list.items.len == 3, "a third channel");
    try expect(std.mem.eql(u8, list.items[1].name, "snare"), "channels are named after their files");

    // Steps.
    for ([_]usize{ 0, 4, 8, 12 }) |s| p.click(p.step(0, s));
    for ([_]usize{ 4, 12 }) |s| p.click(p.step(1, s));
    p.drag(paint.middleOf(p.step(2, 0)), paint.middleOf(p.step(2, 15)), .left);
    var painted: usize = 0;
    for (0..16) |s| painted += @intFromBool(project.step(2, s));
    try expect(painted == 16, "a left stroke paints every step it passes");
    for ([_]usize{ 1, 3, 5, 7, 9, 11, 13, 15 }) |s| p.drag(paint.middleOf(p.step(2, s)), paint.middleOf(p.step(2, s)), .right);
    try expect(project.step(2, 0) and !project.step(2, 1), "right click clears a step");
    try expect(project.step(0, 4) and !project.step(0, 5), "clicks set single steps");

    // The volume slider and the knobs.
    const volume = p.row(2).volume;
    const middle = paint.middleOf(volume);
    p.pause();
    p.drag(middle, .{ .x = middle.x + 400, .y = middle.y + 200 }, .left); // well off the slider
    try expect(list.items[2].params.gain == 1, "the slider follows a drag past its end");
    p.pause();
    p.doubleClick(volume);
    try expect(@abs(list.items[2].params.gain - 0.5) < 1e-6, "double click resets the slider");
    p.wheel(volume, -4);
    try expect(list.items[2].params.gain < 0.5, "the wheel moves the slider");
    p.wheel(p.row(2).pan, 6);
    try expect(@abs(list.items[2].params.pan - 0.3) < 1e-6, "pan");
    const pitch = paint.middleOf(p.row(1).pitch);
    p.pause();
    p.drag(pitch, .{ .x = pitch.x, .y = pitch.y + 20 }, .left);
    try expect(list.items[1].params.pitch == -2, "dragging a knob down turns it down, in semitones");
    p.click(p.row(2).mute);
    p.frames(1);
    try expect(list.items[2].params.muted and engine.sampler.params[list.items[2].slot].muted, "mute reaches the engine");
    p.click(p.row(2).mute);

    // Tempo and patterns, in the dock.
    p.pause();
    p.wheel(bar.tempo, 8);
    p.frames(1);
    try expect(project.bpm == 128 and engine.bpm == 128, "the wheel over the tempo changes it");
    p.click(bar.add);
    try expect(project.current == 1 and !project.step(0, 0), "a new pattern is empty");
    p.click(bar.previous);
    try expect(project.current == 0 and project.step(0, 0), "and the first one is still there");

    // Playing.
    p.peak = 0;
    p.click(bar.play);
    p.frames(20);
    try expect(p.app.playing and p.app.tick > 0 and p.peak > 0.05, "play makes sound");

    // The search filters, and takes the keys while it has them.
    p.click(browser.search(p.content(.browser)));
    p.typeText("sn");
    p.frame(.{ .space = true });
    p.frames(2);
    try expect(p.app.playing, "space in the search field doesn't stop playback");
    try expect(p.app.browser.visible().len == 2, "the filter shows the way up and the match");
    _ = try p.file("snare.wav");
    p.frame(.{ .escape = true });
    try expect(p.app.browser.visible().len == 5, "escape clears the filter");

    // Folders, auditioning and replacing a sample.
    p.click(try p.file("more"));
    p.pause();
    p.click(try p.file("clap.wav"));
    try p.load();
    try expect(project.preview != null and p.app.browser.preview != null, "a click auditions a file");
    p.pause();
    p.drag(paint.middleOf(try p.file("clap.wav")), paint.middleOf(p.row(1).name), .left);
    try p.load();
    try expect(std.mem.eql(u8, list.items[1].name, "clap"), "a file dropped on a channel replaces its sample");
    try expect(project.step(1, 4), "and keeps its steps");
    p.pause();

    // Widgets: move one over the other; only the top one hears the mouse.
    const home = p.rect(.channels);
    const grab: rl.Vector2 = .{ .x = home.x + 150, .y = home.y + 20 };
    p.drag(grab, .{ .x = grab.x - 200, .y = grab.y }, .left);
    try expect(p.rect(.channels).x == home.x - 200, "a widget moves by its title");
    const before = p.app.browser.path.len;
    p.pause();
    p.click(try p.file("..")); // now under the channels
    p.frames(1);
    try expect(p.app.browser.path.len == before, "a covered widget doesn't react");
    // The part of its title still showing brings the browser forward again.
    p.clickAt(.{ .x = p.rect(.browser).x + 20, .y = p.rect(.browser).y + 20 });
    p.pause();
    p.click(try p.file(".."));
    p.frames(1);
    try expect(p.app.browser.path.len < before, "and does once it is in front");

    // Resizing, closing and reopening.
    p.clickAt(.{ .x = p.rect(.channels).x + p.rect(.channels).width - 100, .y = p.rect(.channels).y + 20 });
    const sized = p.rect(.channels);
    const corner = paint.middleOf(window.resizeGrip(sized));
    const narrower = @min(120, sized.width - theme.channels.min_width);
    p.drag(corner, .{ .x = corner.x - narrower, .y = corner.y - 150 }, .left);
    try expect(p.rect(.channels).width == sized.width - narrower and p.rect(.channels).height == sized.height - 150, "a widget resizes by its corner");
    p.click(window.closeButton(p.rect(.channels)));
    p.frames(1);
    try expect(!p.app.desktop.isOpen(.channels), "the close button closes");
    p.click(bar.switches[@backingInt(WindowId.channels)]);
    p.frames(1);
    try expect(p.app.desktop.isOpen(.channels), "and the dock opens it again");

    if (shot) |path| {
        // Back to where everything starts, a sample auditioned, a knob under the mouse.
        p.app.desktop = .{};
        p.pause();
        p.click(try p.file("snare.wav"));
        try p.load();
        p.click(p.row(1).name);
        p.pause();
        p.mouse = paint.middleOf(p.row(0).volume);
        p.frames(14);
        p.picture = path;
        p.frame(.{});
    }

    // Removing, and stopping.
    p.app.desktop = .{};
    p.pause();
    p.click(p.row(0).name);
    p.frame(.{ .delete = true });
    try expect(list.items.len == 2, "Delete removes the selected channel");
    p.frame(.{ .space = true });
    p.frames(30);
    try expect(!p.app.playing and p.app.tick == 0, "space stops and rewinds");
    p.peak = 0;
    p.frames(60);
    try expect(p.peak == 0, "stopped is silent");

    // More channels than fit scroll.
    for (0..20) |_| _ = try project.addChannel("filler", list.items[0].sample);
    p.app.dirty = true;
    p.mouse = paint.middleOf(p.step(3, 8));
    p.frame(.{ .wheel = -100 });
    try expect(p.app.channels.scroll > 0, "the channels scroll");
    const last = p.row(list.items.len - 1).area;
    try expect(last.y + last.height <= p.rect(.channels).y + p.rect(.channels).height, "to the last row");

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
