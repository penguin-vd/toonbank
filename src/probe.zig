//! `zig build probe [-- --shot ui.png] [--size 980x480]`: the real UI in a hidden window, driven by made-up mouse
//! and keyboard input, with the engine run by hand instead of by a sound card. Fails on a broken
//! interaction or a leak. `--shot` keeps a picture of the window with a pattern playing.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const App = @import("ui/app.zig").App;
const Settings = @import("ui/app.zig").Settings;
const input_keys = @import("ui/input.zig");
const Input = input_keys.Input;
const Fonts = @import("ui/text.zig").Fonts;
const theme = @import("ui/theme.zig");
const paint = @import("ui/paint.zig");
const window = @import("ui/components/window.zig");
const desktop = @import("ui/desktop.zig");
const dock = @import("ui/dock.zig");
const browser = @import("ui/views/browser.zig");
const channels = @import("ui/views/channels.zig");
const playlist = @import("ui/views/playlist.zig");
const piano = @import("ui/views/piano.zig");
const mixer = @import("ui/views/mixer.zig");
const fader = @import("ui/components/fader.zig");
const effect_view = @import("ui/views/effect.zig");
const dialogs = @import("ui/dialogs.zig");
const settings_dialog = @import("ui/settings_dialog.zig");
const dropdown = @import("ui/components/dropdown.zig");
const snap = @import("ui/components/snap.zig");

const Rect = rl.Rectangle;
const WindowId = desktop.WindowId;
const ppq = core.time.ppq;
const bar_ticks = core.time.bar_ticks;
const sample_rate = 48000;
const block = sample_rate / 60;
const folder = ".zig-cache/probe";
const projects_folder = ".zig-cache/probe-projects";
const state_path = projects_folder ++ "/state.json";
const config_path = projects_folder ++ "/config.json";
const settings: Settings = .{
    .library = .{ .folders = &.{folder} },
    .projects = .{ .folder = projects_folder },
    .state_path = state_path,
    .home = "/nonexistent",
    .hidden_plugin_windows = true,
    .plugin_cache = plugin_cache,
    .config_path = config_path,
};
const plugin_cache = ".zig-cache/probe-plugins.json";
/// With `--plugin-shots` (and `--plugins`, `--shot`): pictures of the plugins' own windows,
/// which are shown on screen for a moment to be drawn.
var plugin_shots = false;
/// With `--plugins DIR`, the plugin checks run with the plugins there.
var plugin_folder: ?[]const u8 = null;
var width: f32 = theme.window.width;
var height: f32 = theme.window.height;

pub fn main(init: std.process.Init) !void {
    core.vst2.prepareEnvironment(init, init.arena.allocator(), null, null);
    // The plugin scan asks this same program what a plugin file holds, as the app does.
    const all = try init.minimal.args.toSlice(init.arena.allocator());
    if (all.len == 3 and std.mem.eql(u8, all[1], "--describe")) std.process.exit(core.plugin.describe(init.arena.allocator(), init.io, all[2]));
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    var shot: ?[:0]const u8 = null;
    var load: ?[]const u8 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--load")) {
            load = args.next() orelse return error.MissingValue;
        } else if (std.mem.eql(u8, arg, "--shot")) {
            shot = args.next() orelse return error.MissingValue;
        } else if (std.mem.eql(u8, arg, "--plugin-shots")) {
            plugin_shots = true;
        } else if (std.mem.eql(u8, arg, "--plugins")) {
            plugin_folder = args.next() orelse return error.MissingValue;
        } else if (std.mem.eql(u8, arg, "--size")) {
            var parts = std.mem.splitScalar(u8, args.next() orelse return error.MissingValue, 'x');
            width = try std.fmt.parseFloat(f32, parts.first());
            height = try std.fmt.parseFloat(f32, parts.next() orelse return error.MissingValue);
            if (width < theme.window.min_width or height < theme.window.min_height) return error.TooSmall;
        } else return error.UnknownArgument;
    }

    // Nothing from an earlier run: no saved projects, no remembered widgets.
    try std.Io.Dir.cwd().deleteTree(init.io, projects_folder);
    std.Io.Dir.cwd().deleteFile(init.io, plugin_cache) catch {};
    try makeSamples(init.io);

    rl.setTraceLogLevel(.warning);
    // As the app draws, so a picture shows what the owner sees.
    rl.setConfigFlags(.{ .window_hidden = true, .msaa_4x_hint = true });
    rl.initWindow(@intFromFloat(width), @intFromFloat(height), "toonbank probe");
    if (!rl.isWindowReady()) return error.NoWindow;
    defer rl.closeWindow();
    var fonts: Fonts = try .load();
    defer fonts.unload();

    // Timing a project of the user's: the app's own allocator, as the timing is the point.
    if (load) |path| return timeLoad(std.heap.c_allocator, init.io, &fonts, path, shot);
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
    /// What a controller plays in the next frame's audio.
    midi: ?core.midi.Message = null,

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
        const input: []const core.midi.Event = if (self.midi) |message| &.{.{ .frame = 0, .message = message }} else &.{};
        self.app.engine.processMidi(&self.left, &self.right, input);
        self.midi = null;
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

    fn rightClickAt(self: *Probe, point: rl.Vector2) void {
        self.mouse = point;
        self.frame(.{ .right_pressed = true, .right_down = true });
        self.frame(.{});
    }

    /// Item `n` of the list that is open.
    fn item(self: *Probe, n: usize) Rect {
        return dropdown.List.row(self.app.dialog.dropdown.rect(width, height), n);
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

    /// As many frames as it takes, a frame's worth of keys at a time.
    fn typeText(self: *Probe, string: []const u8) void {
        var rest = string;
        while (true) {
            var in: Input = .{};
            const n = @min(rest.len, in.typed.len);
            for (rest[0..n]) |c| {
                in.typed[in.typed_len] = c;
                in.typed_len += 1;
            }
            self.frame(in);
            rest = rest[n..];
            if (rest.len == 0) return;
        }
    }

    /// Runs frames until the loader has nothing left to do.
    fn load(self: *Probe) !void {
        for (0..2000) |_| {
            self.frame(.{});
            if (!self.app.loader.busy() and self.app.dialog != .loading) return self.frame(.{});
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

    /// The plugin widget in front.
    fn fx(self: *Probe) desktop.WindowId {
        return self.app.frontEffect().?;
    }

    /// What it shows.
    fn fxw(self: *Probe) *effect_view.Effect {
        return &self.app.effects[self.fx().effectIndex().?];
    }

    /// Browser, playlist and channels side by side, for checks that need them all in view.
    fn layOut(self: *Probe) void {
        const margin = theme.desktop.margin;
        const area = App.desktopArea(width, height);
        const tall = area.height - 2 * margin;
        const x = margin + theme.browser.width + margin;
        const across = area.width - margin - x;
        const upper = @min(@round(tall * 0.5), tall - margin - theme.channels.min_height);
        var windows: desktop.Desktop = .{ .tidy = false };
        windows.windows.set(.browser, .{ .open = true });
        windows.windows.set(.playlist, .{});
        windows.windows.set(.playlist, .{ .open = true, .placed = .{ .x = x, .y = margin, .width = across, .height = upper } });
        windows.windows.set(.channels, .{ .open = true, .placed = .{ .x = x, .y = margin + upper + margin, .width = across, .height = tall - upper - margin } });
        self.app.desktop = windows;
    }

    fn lanes(self: *Probe) playlist.Layout {
        return .init(self.content(.playlist));
    }

    /// A point on the playlist, `bar` bars in (fractions allowed) on `track`.
    fn onTrack(self: *Probe, bar: f64, track: usize) rl.Vector2 {
        const area = self.lanes().lanes;
        const line = self.app.playlist.trackRect(area, track);
        return .{ .x = self.app.playlist.xOf(area, bar * bar_ticks), .y = line.y + line.height / 2 };
    }

    fn roll(self: *Probe) piano.Layout {
        return .init(self.content(.piano), self.app.piano.lane_open);
    }

    /// A point on the piano roll, just into `tick` on `key`'s row.
    fn onKey(self: *Probe, tick: u32, key: u8) rl.Vector2 {
        const grid = self.roll().grid;
        return .{
            .x = self.app.piano.xOf(grid, tick) + 2,
            .y = self.app.piano.yOf(grid, key) + self.app.piano.key_height / 2,
        };
    }
};

/// `--load FILE`: opens a project in the hidden window as the app would, and times it: the
/// opening, its samples, and the UI's frames while it plays with every widget open. The engine
/// runs here between frames, with helpers as in the app, but outside the frames' time.
fn timeLoad(gpa: std.mem.Allocator, io: std.Io, fonts: *const Fonts, path: []const u8, shot: ?[:0]const u8) !void {
    var project: core.project.Project = try .init(gpa);
    defer project.deinit();
    const engine = try gpa.create(core.Engine);
    defer gpa.destroy(engine);
    engine.* = .init(sample_rate);
    defer engine.releaseGraphs(gpa);
    var workers: core.Workers = .{};
    try workers.startPlain(core.Workers.suggested());
    defer workers.stop();
    engine.workers = &workers;

    var probe: Probe = .{ .io = io, .app = try .init(gpa, io, engine, &project, settings) };
    defer probe.app.deinit();
    probe.app.ui.fonts = fonts;
    probe.app.audio = .{ .sample_rate = sample_rate, .buffer_size = 256, .xruns = 0, .dsp_load = 4, .gone = false };
    const p = &probe;
    p.frames(2);

    const began = core.plugin.nanoseconds();
    p.app.openProject(path);
    const opened = core.plugin.nanoseconds();
    try p.load();
    const loaded = core.plugin.nanoseconds();
    try expect(std.mem.eql(u8, p.app.projectName(), std.fs.path.stem(path)), "the project opens");
    const ms = struct {
        fn of(ns: u64) f64 {
            return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
        }
    };
    std.debug.print("{s}: {d} channels\n  opened (file and plugins) in {d:.0} ms, samples decoded {d:.0} ms later\n", .{
        path, project.channels.items.len, ms.of(opened - began), ms.of(loaded - opened),
    });

    // Every widget open, as busy as the screen gets, and playing.
    p.layOut();
    for ([_]WindowId{ .mixer, .piano }) |id| p.app.toggleWidget(id);
    p.app.openPiano(0);
    p.frame(.{ .space = true });
    try expect(p.app.playing or p.app.engine.playing, "and plays");

    const count = 600;
    var times: [count]u64 = undefined;
    var audio: u64 = 0;
    for (&times, 0..) |*took, n| {
        // The mouse wanders over the widgets, so hovers and tooltips are drawn too.
        p.mouse = .{ .x = @floatFromInt(n * 7 % @as(usize, @intFromFloat(width))), .y = @floatFromInt(n * 3 % @as(usize, @intFromFloat(height))) };
        var in: Input = .{ .mouse = p.mouse, .time = p.time };
        if (n % 120 == 60) in.wheel = 1;
        const start = core.plugin.nanoseconds();
        rl.beginDrawing();
        p.app.frame(in, width, height);
        rl.endDrawing();
        took.* = core.plugin.nanoseconds() - start;
        const sound = core.plugin.nanoseconds();
        p.app.engine.process(&p.left, &p.right);
        audio += core.plugin.nanoseconds() - sound;
        p.time += 1.0 / 60.0;
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    var total: u64 = 0;
    for (times) |t| total += t;
    std.debug.print("  UI frames while playing: average {d:.2} ms, 99% under {d:.2} ms, worst {d:.2} ms (60 Hz gives 16.7, 144 Hz 6.9)\n", .{
        ms.of(total / count), ms.of(times[count * 99 / 100]), ms.of(times[count - 1]),
    });
    std.debug.print("  audio between frames: {d:.2} ms per 1/60 s on average\n", .{ms.of(audio / count)});
    if (shot) |_| try picture(p, shot, "loaded");
}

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

    var with_plugins = settings;
    var folders: [1][]const u8 = undefined;
    if (plugin_folder) |plugin_dir| {
        folders[0] = plugin_dir;
        with_plugins.plugins = &folders;
    }
    var probe: Probe = .{ .io = io, .app = try .init(gpa, io, engine, &project, with_plugins) };
    defer probe.app.deinit();
    probe.app.plugins.describer = "/proc/self/exe";
    probe.app.ui.fonts = fonts;
    probe.app.audio = .{ .sample_rate = sample_rate, .buffer_size = 256, .xruns = 0, .dsp_load = 4, .gone = false };
    const p = &probe;
    const list = &project.channels;
    const bar: dock.Layout = .init(width, height);
    p.frames(2);
    try openings(p, bar);
    p.layOut();

    // The browser starts at the library's folders.
    try expect(p.app.browser.location == null and p.app.browser.visible().len == 1, "the browser starts at the library");
    p.click(try p.file("probe"));
    try expect(p.app.browser.location != null, "and opens a folder of it");

    // Adding channels from the browser: double click, and a drag into the channels.
    p.doubleClick(try p.file("kick.wav"));
    try p.load();
    try expect(list.items.len == 1, "double click adds a channel");
    p.pause();
    p.drag(paint.middleOf(try p.file("snare.wav")), paint.middleOf(channels.list(p.content(.channels))), .left);
    try p.load();
    try expect(list.items.len == 2, "dragging a file into the channels adds one");
    p.pause();
    p.doubleClick(try p.file("hat.wav"));
    try p.load();
    try expect(list.items.len == 3, "a third channel");
    try expect(std.mem.eql(u8, list.items[1].name, "snare"), "channels are named after their files");

    try routing(p, &project, bar, shot);
    try pluginWidgets(p, &project);

    // Steps, as the piano roll makes them; a channel's notes open it in the piano roll.
    for ([_]usize{ 0, 4, 8, 12 }) |s| _ = project.setStep(0, s, true);
    for ([_]usize{ 4, 12 }) |s| _ = project.setStep(1, s, true);
    for (0..8) |s| _ = project.setStep(2, 2 * s, true);
    p.app.dirty = true;
    p.pause();
    p.click(p.row(1).notes);
    try expect(p.app.desktop.isOpen(.piano) and p.app.selected == 1, "a channel's notes open it in the piano roll");
    p.app.desktop.close(.piano);
    p.frames(1);

    // The volume slider and the knobs, on the third row: scrolled into view in a small window.
    p.mouse = paint.middleOf(channels.list(p.content(.channels)));
    p.frame(.{ .wheel = -10 });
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
    try expect(project.mode == .pattern, "play starts on the pattern");
    p.click(bar.pattern);
    try expect(p.app.dropdownOpen(.patterns), "a click on the lit pattern lists them all");
    const patterns = p.app.dialog.dropdown;
    p.click(patterns.itemRect(patterns.rect(width, height), patterns.count - 1));
    try expect(project.current == 1 and !project.step(0, 0), "the last tile makes a new, empty pattern");
    p.wheel(bar.pattern, 1);
    try expect(project.current == 0 and project.step(0, 0), "the wheel goes back to the first one, still there");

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
    try expect(p.app.browser.visible().len == 6, "escape clears the filter");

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

    p.click(bar.stop);
    p.frames(2);
    try arrange(p, &project, bar);

    // Widgets: move one over the other; only the top one hears the mouse.
    p.layOut();
    p.pause();
    const home = p.rect(.playlist);
    const free = playlist.Bar.init(home).controls();
    const grab: rl.Vector2 = .{ .x = free.x + free.width + 20, .y = home.y + 20 };
    p.drag(grab, .{ .x = grab.x - 200, .y = grab.y }, .left);
    try expect(p.rect(.playlist).x == home.x - 200, "a widget moves by its title");
    const deep = p.app.browser.location.?.len; // in the folder "more"
    p.pause();
    p.click(try p.file("..")); // now under the playlist
    p.frames(1);
    try expect(p.app.browser.location.?.len == deep, "a covered widget doesn't react");
    // Clicking the browser leaves it underneath; moving the playlist away uncovers it.
    p.clickAt(.{ .x = p.rect(.browser).x + 20, .y = p.rect(.browser).y + 20 });
    try expect(p.app.desktop.front() == .playlist, "the browser doesn't come over the others");
    p.pause();
    const moved = playlist.Bar.init(p.rect(.playlist)).controls();
    const back: rl.Vector2 = .{ .x = moved.x + moved.width + 20, .y = p.rect(.playlist).y + 20 };
    p.drag(back, .{ .x = back.x + 200, .y = back.y }, .left);
    p.pause();
    p.click(try p.file(".."));
    p.frames(1);
    try expect(p.app.browser.location.?.len < deep, "and does once it is in front");
    p.pause();
    p.click(try p.file(".."));
    try expect(p.app.browser.location == null, "up from a library folder is the library");
    p.click(try p.file("probe"));

    // Resizing, closing and reopening.
    p.clickAt(.{ .x = p.rect(.channels).x + 40, .y = p.rect(.channels).y + 20 });
    const sized = p.rect(.channels);
    const corner = paint.middleOf(window.resizeGrip(sized));
    const narrower = @min(120, sized.width - theme.channels.min_width);
    const lower = @min(60, sized.height - theme.channels.min_height);
    p.drag(corner, .{ .x = corner.x - narrower, .y = corner.y - lower }, .left);
    try expect(p.rect(.channels).width == sized.width - narrower and p.rect(.channels).height == sized.height - lower, "a widget resizes by its corner");
    p.click(window.closeButton(p.rect(.channels)));
    p.frames(1);
    try expect(!p.app.desktop.isOpen(.channels), "the close button closes");
    p.click(bar.switchOf(.channels));
    p.frames(1);
    try expect(p.app.desktop.isOpen(.channels), "and the dock opens it again");

    if (shot) |path| try pictures(p, &project, bar, path);

    // Removing, and stopping.
    p.layOut();
    p.pause();
    p.click(p.row(0).name);
    p.frame(.{ .delete = true });
    try expect(list.items.len == 3, "Delete removes the selected channel"); // and the audio clip's
    p.frame(.{ .space = true });
    p.frames(10);
    try expect(p.app.playing, "space plays");
    p.frame(.{ .space = true });
    p.frames(30);
    try expect(!p.app.playing and p.app.tick == 0, "space stops and rewinds");
    p.peak = 0;
    p.frames(60);
    try expect(p.peak == 0, "stopped is silent");

    // More channels than fit scroll.
    for (0..20) |_| _ = try project.addChannel("filler", list.items[0].path, list.items[0].sample);
    p.app.dirty = true;
    p.mouse = paint.middleOf(channels.list(p.content(.channels)));
    p.frame(.{ .wheel = -100 });
    try expect(p.app.channels.scroll > 0, "the channels scroll");
    const last = p.row(list.items.len - 1).area;
    try expect(last.y + last.height <= p.rect(.channels).y + p.rect(.channels).height, "to the last row");

    try expect(p.app.message_len == 0, "nothing was reported as failing");

    try undoing(p, &project);
    try rendering(p, bar, shot);
    try settingsDialog(p, bar, shot);
    try saving(p, &project, bar, shot);
    try remembering(gpa, p);
    try layoutKept(p);
    // Last: it opens a project of its own.
    if (plugin_folder != null) try plugins(p, &project, bar, shot);
}

/// A project's file keeps where its widgets were, and opening it puts them back.
fn layoutKept(p: *Probe) !void {
    const path = projects_folder ++ "/layout.toonbank";
    p.layOut();
    p.app.desktop.close(.channels);
    p.frames(1);
    const there = p.rect(.playlist);
    try expect(p.app.saveProject(path), "the project saves");
    // Everything elsewhere, then the file again.
    p.app.desktop = .{};
    p.app.toggleWidget(.mixer);
    p.frames(1);
    p.app.openProject(path);
    try p.load();
    try expect(p.app.desktop.isOpen(.playlist) and !p.app.desktop.isOpen(.channels) and !p.app.desktop.isOpen(.mixer), "opening a project opens the widgets it was saved with");
    try expect(std.meta.eql(p.rect(.playlist), there), "where they were, as large as they were");
}

/// The channels' routing to the mixer, and the mixer's strips.
fn routing(p: *Probe, project: *core.project.Project, bar: dock.Layout, shot: ?[:0]const u8) !void {
    for (project.channels.items, 1..) |channel, i| try expect(channel.insert == i, "each channel starts on an insert of its own");
    p.frames(2);
    try expect(p.app.engine.graph.?.slots[project.channels.items[1].slot].insert == 2, "and the engine plays it there");
    try expect(channels.shownInserts(&p.app) == 3, "as many inserts show as channels");
    p.pause();
    p.click(p.row(1).insert);
    try expect(p.app.dropdownOpen(.channel_insert), "a channel's insert button lists the inserts");
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), channels.insertItem(core.graph.master)));
    try expect(project.channels.items[1].insert == 0 and project.channels.items[0].insert == 1, "a pick sends the channel there");
    p.pause();
    p.click(p.row(1).insert);
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), channels.insertItem(2)));
    try expect(project.channels.items[1].insert == 2, "and back to its own");

    // The mixer: open it, move insert 2's fader, pan and mute it.
    p.click(bar.switchOf(.mixer));
    p.frames(1);
    try expect(p.app.desktop.isOpen(.mixer) and p.app.desktop.front() == .mixer, "the dock opens the mixer");
    const content = p.content(.mixer);
    var buffer: [24]u8 = undefined;
    try expect(std.mem.eql(u8, mixer.insertName(&p.app, 2, &buffer), "snare"), "an insert is named after its channel");
    const strip: mixer.Strip = .init(content, 2, p.app.mixer.scroll);
    p.pause();
    const handle: rl.Vector2 = .{ .x = strip.fader.x + strip.fader.width / 2, .y = strip.fader.y + (1 - fader.unity) * (strip.fader.height - theme.mixer.handle_height) + 4 };
    p.drag(handle, .{ .x = handle.x, .y = handle.y + 30 }, .left);
    const volume = project.inserts[2].volume;
    try expect(volume < 1 and volume > 0, "dragging a fader down turns the insert down");
    try expect(p.app.engine.mixer.params[2].volume == volume, "without a new graph");
    p.pause();
    p.click(strip.mute);
    try expect(project.inserts[2].muted, "the light mutes the insert");
    p.pause();
    p.click(strip.mute);
    p.wheel(strip.pan, 2);
    try expect(!project.inserts[2].muted and project.inserts[2].pan > 0, "the knob pans it");
    p.pause();
    p.app.undo();
    p.app.undo();
    p.app.undo();
    p.app.undo();
    p.frames(2);
    try expect(std.meta.eql(project.inserts[2], core.graph.InsertParams{}), "and undo puts it all back");
    try expect(p.app.engine.mixer.params[2].volume == 1, "in the engine too");

    // Sends: the chosen insert's, in the panel beside the strips.
    p.pause();
    p.click(strip.name);
    try expect(p.app.mixer.selected == 2, "a strip's name chooses it");
    const panel: mixer.Panel = .of(content, &p.app, 2);
    p.click(panel.send(1));
    try expect(p.app.dropdownOpen(.mixer_send), "the panel's last row offers to send somewhere else");
    // The list leaves out the master (sent to already) and the insert itself: 1, then 3.
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), 1));
    p.frames(2);
    const route = project.routes[2];
    try expect(route.count == 2 and route.sends[1].target == 3, "a pick adds the send");
    try expect(p.app.engine.mixer.routes[2].count == 2, "and the engine sends there");
    p.pause();
    const level = mixer.Panel.level(panel.send(1));
    p.drag(paint.middleOf(level), .{ .x = level.x + 10, .y = level.y + 40 }, .left);
    try expect(project.routes[2].sends[1].level < 1, "dragging a send down turns it down");
    p.pause();
    p.click(mixer.Panel.remove(panel.send(0)));
    p.frames(2);
    try expect(project.routes[2].count == 1 and project.routes[2].sends[0].target == 3, "and the cross takes one away");
    try expect(!project.canSend(3, 2), "no send goes round in a loop");
    project.routes = core.graph.default_routes;
    p.frames(2);

    // Effects: add Toony Comp, open it, move a parameter, bypass it, take it out.
    p.click(mixer.Panel.of(content, &p.app, 2).effect(0));
    try expect(p.app.dropdownOpen(.mixer_effect), "the effects' last row offers effects");
    // The first menu with plugins starts the scan, in the background; the menu doesn't wait.
    try expect(plugin_folder == null or p.app.plugins.scanning(), "the plugin scan runs in the background");
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), 1));
    p.frames(2);
    const comp = project.effects[2][0].plugin;
    try expect(comp != null and comp.?.instance != null and std.mem.eql(u8, comp.?.name, "Toony Comp"), "a pick puts Toony Comp in");
    try expect(p.app.engine.mixer.effects[2][0].settings.plugin == comp, "and the engine runs it");
    var at: mixer.Panel = .of(content, &p.app, 2);
    p.click(mixer.Panel.name(at.effect(0)));
    p.frames(1);
    try expect(p.app.frontEffect() != null and p.app.desktop.front() == p.app.frontEffect(), "its name opens it in a widget of its own");
    // Its own editor, drawn by the plugin, meters and all, embedded in the widget.
    try expect(comp.?.instance.?.hasEditor(), "Toony Comp has an editor of its own");
    p.frames(2);
    try expect(p.app.plugin_windows.isOpen(comp.?) and p.app.message_len == 0 and p.fxw().view == .plugin, "which the widget shows first");
    const comp_size = p.app.plugin_windows.open.items[0].editor.size();
    try expect(comp_size.width == 680 and comp_size.height == 440, "at its designed size");
    const comp_rect = p.rect(p.fx());
    const room = App.desktopArea(width, height);
    try expect(comp_rect.width == @min(680, room.width) and comp_rect.height == @min(440 + theme.widget.title_height, room.height), "and the widget takes that size, or as much as there is");
    try expect(p.app.plugin_windows.open.items[0].show == .live, "shown live while nothing lies over it");
    p.app.desktop.raise(.mixer);
    p.frames(2);
    try expect(p.app.plugin_windows.open.items[0].show == .frozen, "and as a picture while the mixer does");
    p.app.desktop.raise(p.fx());
    p.frames(1);
    p.pause();
    p.click(effect_view.Bar.init(p.rect(p.fx())).parameters);
    p.frames(1);
    try expect(p.fxw().view == .parameters and p.app.plugin_windows.open.items[0].show == .hidden, "Parameters puts the editor away");
    const knobs: effect_view.Layout = .init(p.content(p.fx()));
    const threshold = comp.?.instance.?.value(0);
    p.pause();
    const slider = effect_view.Layout.paramSlider(knobs.param(0, 0));
    p.clickAt(.{ .x = slider.x + slider.width * 0.2, .y = slider.y + slider.height / 2 });
    p.frames(2);
    try expect(comp.?.instance.?.value(0) < threshold, "a slider turns the threshold down");
    try expect(p.app.engine.mixer.effects[2][0].settings.plugin == comp, "without a new graph");
    p.pause();
    p.click(effect_view.Bar.init(p.rect(p.fx())).power);
    try expect(!project.effects[2][0].enabled, "the light bypasses it");
    var heading: [64]u8 = undefined;
    const named = p.fxw().title(&p.app, &heading);
    try expect(std.mem.eql(u8, named.name, "Toony Comp") and std.mem.eql(u8, named.place, "snare"), "the widget names the effect and the insert");
    p.click(bar.switchOf(.mixer));
    p.click(bar.switchOf(.mixer));
    p.frames(1);
    at = .of(content, &p.app, 2);
    p.pause();
    p.click(mixer.Panel.remove(at.effect(0)));
    p.frames(2);
    try expect(project.effects[2][0].kind == .none and p.app.engine.mixer.effects[2][0].settings.kind == .none, "the cross takes it out");
    p.frames(1);
    try expect(p.fxw().valid(&p.app) == null, "and the widget has nothing left to show");
    p.app.desktop.raise(p.fx());
    p.frames(1);
    p.click(window.closeButton(p.rect(p.fx())));
    p.frames(1);
    try expect(p.app.frontEffect() == null and !p.app.plugin_windows.isOpen(comp.?), "its close button closes it, and the editor with it");

    // Our own reverb, a CLAP plugin linked in: offered as built in, its parameters in the widget.
    p.click(mixer.Panel.of(content, &p.app, 2).effect(0));
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), 2));
    p.frames(2);
    const reverb = project.effects[2][0];
    try expect(reverb.kind == .plugin and reverb.plugin.?.instance != null and std.mem.eql(u8, reverb.plugin.?.name, "Toony Reverb"), "the reverb is offered as built in, and starts");
    try expect(p.app.engine.mixer.effects[2][0].settings.plugin == reverb.plugin, "and the engine runs it");
    const sound = reverb.plugin.?.instance.?;
    try expect(sound.params().len == 9, "with its nine parameters");
    var text: [64]u8 = undefined;
    try expect(std.mem.eql(u8, sound.display(&text, 1, sound.value(1)), "2.50 s"), "shown in their units");
    p.click(mixer.Panel.name(mixer.Panel.of(content, &p.app, 2).effect(0)));
    p.frames(2);
    // Its own editor, like any plugin's, drawn by the plugin.
    try expect(sound.hasEditor() and p.app.plugin_windows.isOpen(reverb.plugin.?) and p.app.message_len == 0, "it opens on its own editor");
    const reverb_size = p.app.plugin_windows.open.items[0].editor.size();
    try expect(reverb_size.width == 680 and reverb_size.height == 440, "at the size it was designed at");
    p.pause();
    p.click(effect_view.Bar.init(p.rect(p.fx())).parameters);
    p.frames(1);
    const sliders: effect_view.Layout = .init(p.content(p.fx()));
    const track = effect_view.Layout.paramSlider(sliders.param(0, 0));
    const before = sound.value(0);
    p.pause();
    p.clickAt(.{ .x = track.x + track.width * 0.2, .y = track.y + track.height / 2 });
    p.frames(2);
    try expect(sound.value(0) != before and p.app.unsaved(), "a slider changes it");
    try picture(p, shot, "reverb");
    p.pause();
    p.click(effect_view.Bar.init(p.rect(p.fx())).plugin);
    p.frames(1);
    try expect(p.fxw().view == .plugin and p.app.plugin_windows.open.items[0].show == .live, "and Plugin brings its editor back");
    p.app.desktop.close(p.fx());
    p.frames(1);
    try expect(!p.app.plugin_windows.isOpen(reverb.plugin.?), "which closes with the widget");
    p.pause();
    p.click(mixer.Panel.remove(mixer.Panel.of(content, &p.app, 2).effect(0)));
    p.frames(2);
    try expect(project.effects[2][0].kind == .none, "and the cross takes it out");

    p.app.mixer.selected = 0;
    p.app.dirty = true;
    p.click(window.closeButton(p.rect(.mixer)));
    p.frames(2);
}

/// A VST 3 effect on an insert: added from the panel, its parameters in the effect widget, and
/// back from a saved project with its state. Only with `--plugins DIR`.
fn plugins(p: *Probe, project: *core.project.Project, bar: dock.Layout, shot: ?[:0]const u8) !void {
    p.click(bar.switchOf(.mixer));
    p.frames(1);
    const content = p.content(.mixer);
    const strip: mixer.Strip = .init(content, 1, p.app.mixer.scroll);
    p.click(strip.name);

    // The scan (started by the first "Add effect") describes each plugin in a process of its
    // own; bounded, as a plugin may take up to a minute.
    var waited: usize = 0;
    while (p.app.plugins.scanning() and waited < 120 * 60) : (waited += 1) {
        p.frames(1);
        std.Io.sleep(p.io, .fromMilliseconds(16), .awake) catch {};
    }
    try expect(!p.app.plugins.scanning(), "and ends");
    p.click(mixer.Panel.of(content, &p.app, 1).effect(0));
    const found = p.app.plugins.offers.items.len;
    try expect(found > 0, "the plugin folder's plugins are found");
    {
        // The next start has the list at once, and opens nothing that hasn't changed.
        var next: core.plugin.Host = .{ .gpa = project.gpa, .describer = "/proc/self/exe", .cache_path = plugin_cache };
        defer next.deinit();
        next.startScan(p.io, p.app.plugin_folders);
        try expect(next.offers.items.len == found, "the next start lists them from the cache, at once");
        var checks: usize = 0;
        while (next.scanning() and checks < 2000) : (checks += 1) {
            next.poll();
            std.Io.sleep(p.io, .fromMilliseconds(1), .awake) catch {};
        }
        try expect(!next.scanning() and next.offers.items.len == found, "and checks them quickly, in the background");
    }
    {
        const offered = p.app.dialog.dropdown;
        try expect(std.mem.eql(u8, offered.items[offered.count - 1].label(), "Rescan plugins"), "the list ends with a rescan");
        try picture(p, shot, "plugin-list");
        p.click(dropdown.List.row(offered.rect(width, height), offered.count - 1));
        try expect(p.app.plugins.scanning(), "which scans again");
        waited = 0;
        while (p.app.plugins.scanning() and waited < 120 * 60) : (waited += 1) {
            p.frames(1);
            std.Io.sleep(p.io, .fromMilliseconds(16), .awake) catch {};
        }
        try expect(p.app.plugins.offers.items.len == found, "and finds them all again");
        p.click(mixer.Panel.of(content, &p.app, 1).effect(0));
    }
    const list = p.app.dialog.dropdown;
    try expect(list.count > p.app.plugins.ownOffers().len, "and offered after our own");
    // After our own plugins.
    p.click(dropdown.List.row(list.rect(width, height), p.app.plugins.ownOffers().len));
    p.frames(2);
    const added = project.effects[1][0];
    try expect(added.kind == .plugin and added.plugin.?.instance != null, "a pick starts the plugin on the insert");
    try expect(p.app.engine.mixer.effects[1][0].settings.plugin == added.plugin, "and the engine runs it");
    const instance = added.plugin.?.instance.?;

    // Its parameters, in the effect widget.
    p.click(mixer.Panel.name(mixer.Panel.of(content, &p.app, 1).effect(0)));
    p.frames(1);
    try expect(p.app.desktop.front() == p.app.frontEffect(), "its name opens it");
    p.app.message_len = 0;
    p.frames(30);
    const has_editor = instance.hasEditor();
    if (has_editor) {
        try expect(p.app.plugin_windows.isOpen(added.plugin.?) and p.app.message_len == 0, "on the plugin's own editor, embedded, its timers running");
        const size = p.app.plugin_windows.open.items[0].editor.size();
        try expect(size.width >= 100 and size.height >= 100, "at the size the plugin asks");
        if (p.app.plugin_windows.canResize(added.plugin.?)) {
            // Its corner asks the plugin for another size, which the widget then takes.
            try expect(p.app.desktop.resizable(p.fx()), "a plugin that can take another size gets a corner to drag");
            const before_rect = p.rect(p.fx());
            const grip = paint.middleOf(window.resizeGrip(before_rect));
            p.drag(grip, .{ .x = grip.x - 120, .y = grip.y - 60 }, .left);
            p.frames(5);
            const after = p.app.plugin_windows.open.items[0].editor.size();
            const after_rect = p.rect(p.fx());
            try expect(after.width < size.width and after_rect.width == @as(f32, @floatFromInt(after.width)), "dragging it in makes the editor smaller, and the widget with it");
            try expect(after_rect.x == before_rect.x and after_rect.y == before_rect.y, "where it stands");
        }
        p.pause();
        p.click(effect_view.Bar.init(p.rect(p.fx())).parameters);
        p.frames(1);
    }
    try expect(p.fxw().view == .parameters or !has_editor, "and shows its parameters");
    const knobs: effect_view.Layout = .init(p.content(p.fx()));
    const first = for (instance.params()) |param| {
        if (param.shown) break param;
    } else return error.NoShownParameter;
    const before = instance.value(first.id);
    p.pause();
    const track = effect_view.Layout.paramSlider(knobs.param(0, 0));
    p.clickAt(.{ .x = track.x + track.width * 0.9, .y = track.y + track.height / 2 });
    p.frames(2);
    try expect(instance.value(first.id) != before, "a slider changes the plugin's parameter");

    // A search narrows the list.
    p.click(knobs.search());
    p.typeText("zzzz");
    try expect(p.fxw().filter.len == 4, "the search takes what is typed");
    p.frame(.{ .escape = true });
    p.frame(.{ .escape = true });
    try expect(p.fxw().filter.len == 0, "and Escape clears it");

    if (has_editor) {
        p.pause();
        p.click(effect_view.Bar.init(p.rect(p.fx())).plugin);
        p.frames(2);
    }
    p.click(bar.play);
    p.frames(20);
    try expect(p.app.playing, "and it plays");
    if (shot) |path| {
        var name: [512]u8 = undefined;
        const stem = path[0 .. path.len - std.fs.path.extension(path).len];
        p.picture = try std.fmt.bufPrintSentinel(&name, "{s}-plugin.png", .{stem}, 0);
        p.frame(.{});
    }
    p.click(bar.stop);

    // An edit in the plugin's own window goes on to its processor, and is something to save.
    try expect(p.app.saveProject(projects_folder ++ "/plugin.toonbank") and !p.app.unsaved(), "saved, nothing is left to save");
    // As a plugin does: its controller takes the value, then tells the host.
    instance.setValue(first.id, 0.25);
    switch (instance) {
        .vst3 => |i| _ = i.handler.vtbl.performEdit.?(&i.handler, first.id, 0.25),
        .vst2 => |i| i.recordEdit(first.id, 0.25),
        // A CLAP plugin says so in its next block.
        .clap => |i| _ = i.edit_queue.push(.{ .id = first.id, .value = 0.25 }),
    }
    p.frames(1);
    const left = switch (instance) {
        .vst3 => |i| i.handler.count,
        .vst2 => |i| i.edit_count,
        .clap => |i| @as(u32, @intFromBool(i.edit_queue.peek() != null)),
    };
    try expect(left == 0 and p.app.unsaved(), "an edit in its window reaches the processor and asks to be saved");

    // Saved and opened again, it comes back with its parameter where it was.
    const changed = instance.value(first.id);
    try expect(p.app.saveProject(projects_folder ++ "/plugin.toonbank"), "a project with a plugin saves");
    p.app.openProject(projects_folder ++ "/plugin.toonbank");
    try p.load();
    const back = project.effects[1][0].plugin.?;
    try expect(back.instance != null and back != added.plugin, "and opens with the plugin started again");
    p.frames(1);
    for (p.app.plugin_windows.open.items) |item| try expect(item.plugin == back, "the old plugin's editor closed with its project");
    try expect(@abs(back.instance.?.value(first.id) - changed) < 1e-6, "in the state it was saved in");
    p.app.desktop.close(p.fx());
    p.app.desktop.close(.mixer);
    try instruments(p, project, shot);
}

/// A channel played by a VST 3 instrument: added from the channels' title bar, its parameters
/// in the effect widget, its notes played, and back from a saved project.
fn instruments(p: *Probe, project: *core.project.Project, shot: ?[:0]const u8) !void {
    var has_instrument = false;
    for (p.app.plugins.offers.items) |offer| has_instrument = has_instrument or offer.class.kind == .instrument;
    if (!has_instrument) return;
    if (!p.app.desktop.isOpen(.channels)) p.app.toggleWidget(.channels);
    p.app.desktop.raise(.channels);
    p.frames(1);
    p.pause();
    const count = project.channels.items.len;
    p.click(channels.Bar.init(p.rect(.channels)).add);
    try expect(p.app.dropdownOpen(.channels_add), "the channels' Add button lists the instruments");
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), 0));
    p.frames(2);
    try expect(project.channels.items.len == count + 1, "a pick adds a channel");
    const index = project.channels.items.len - 1;
    const added = project.channels.items[index];
    try expect(added.plugin != null and added.plugin.?.instance != null and added.insert != 0, "played by the plugin, on an insert of its own");
    try expect(p.app.engine.graph.?.slots[added.slot].plugin == added.plugin, "and the engine plays it");

    // A note from the piano roll's keys, and steps.
    p.app.selected = index;
    _ = project.setStep(index, 0, true);
    _ = try project.addNote(index, .{ .tick = core.time.ppq, .length = core.time.ppq, .key = 64 });
    p.app.dirty = true;
    p.peak = 0;
    p.click(dock.Layout.init(width, height).play);
    p.frames(40);
    try expect(p.peak > 0, "its notes sound");
    p.click(dock.Layout.init(width, height).stop);
    p.frames(5);
    try expect(p.app.engine.instruments.count == 0, "and stop lets them all go");

    // Its editor, by a double click on its name.
    p.app.message_len = 0;
    p.mouse = paint.middleOf(p.row(index).name);
    p.pause();
    p.click(p.row(index).name);
    p.click(p.row(index).name);
    p.frames(1);
    try expect(p.app.desktop.front() == p.app.frontEffect() and p.fxw().channel(&p.app) != null, "a double click on its name opens it");
    p.frames(30);
    const plays = project.channels.items[index].plugin.?;
    try expect(!plays.instance.?.hasEditor() or (p.app.plugin_windows.isOpen(plays) and p.app.message_len == 0), "on its own editor");
    if (shot) |path| {
        var name: [512]u8 = undefined;
        const stem = path[0 .. path.len - std.fs.path.extension(path).len];
        p.picture = try std.fmt.bufPrintSentinel(&name, "{s}-instrument.png", .{stem}, 0);
        p.frame(.{});
    }

    try expect(p.app.saveProject(projects_folder ++ "/instrument.toonbank"), "a project with an instrument saves");
    p.app.openProject(projects_folder ++ "/instrument.toonbank");
    try p.load();
    const back = project.channels.items[index];
    try expect(back.plugin != null and back.plugin.?.instance != null, "and opens with its instrument started again");
    p.app.desktop.close(p.fx());
    if (plugin_shots) if (shot) |path| try pluginShots(p, project, path);
}

/// The plugins' own editors, shown for a moment so they draw, then kept as pictures. The
/// probe's window is never shown, so they show in windows of their own.
fn pluginShots(p: *Probe, project: *core.project.Project, path: [:0]const u8) !void {
    p.app.plugin_windows.hidden = false;
    defer p.app.plugin_windows.hidden = true;
    const stem = path[0 .. path.len - std.fs.path.extension(path).len];
    var instrument: ?usize = null;
    for (project.channels.items, 0..) |channel, i| if (channel.plugin) |plugin| if (plugin.instance != null) {
        instrument = i;
    };
    var effect_at: ?[2]usize = null;
    for (project.effects, 0..) |slots, i| for (slots, 0..) |slot, k| if (slot.plugin) |plugin| if (plugin.instance != null) {
        effect_at = .{ i, k };
    };
    for ([_][]const u8{ "editor-instrument", "editor-effect" }, 0..) |label, which| {
        const plugin = if (which == 0) blk: {
            const i = instrument orelse continue;
            p.app.openInstrument(i);
            break :blk project.channels.items[i].plugin.?;
        } else blk: {
            const at = effect_at orelse continue;
            p.app.openEffect(at[0], at[1]);
            break :blk project.effects[at[0]][at[1]].plugin.?;
        };
        // Real time for the plugin's timers and its window to draw.
        for (0..120) |_| {
            p.frames(1);
            std.Io.sleep(p.io, .fromMilliseconds(16), .awake) catch {};
        }
        var name: [512]u8 = undefined;
        const file = try std.fmt.bufPrintSentinel(&name, "{s}-{s}.png", .{ stem, label }, 0);
        p.app.plugin_windows.capture(plugin, file) catch |err| std.debug.print("probe: can't picture {s}: {s}\n", .{ plugin.name, @errorName(err) });
        p.app.desktop.close(p.fx());
        p.frames(2);
    }
}

/// One gesture, one step to undo.
fn undoing(p: *Probe, project: *core.project.Project) !void {
    // A fresh start for the history: a small project without the filler.
    while (project.channels.items.len > 2) project.removeChannel(2);
    p.app.dirty = true;
    p.layOut();
    p.pause();
    p.app.channels.scroll = 0;
    p.frames(2);

    const muted = project.channels.items[0].params.muted;
    p.click(p.row(0).mute);
    p.frames(1);
    p.frame(.{ .command = .undo });
    try expect(project.channels.items[0].params.muted == muted, "Ctrl+Z takes back a click");
    p.frame(.{ .command = .redo });
    try expect(project.channels.items[0].params.muted != muted, "and Ctrl+Y brings it again");
    p.frame(.{ .command = .undo });

    const gain = project.channels.items[0].params.gain;
    const slider = paint.middleOf(p.row(0).volume);
    p.pause();
    p.drag(slider, .{ .x = slider.x + 300, .y = slider.y }, .left);
    p.frames(1);
    p.frame(.{ .command = .undo });
    p.frames(2);
    try expect(project.channels.items[0].params.gain == gain, "so is a drag");
    try expect(p.app.engine.sampler.params[project.channels.items[0].slot].gain == gain, "and the engine hears the undo");

    p.pause();
    p.click(p.row(0).name);
    p.frame(.{ .delete = true });
    p.frames(2);
    try expect(project.channels.items.len == 1, "a channel goes");
    p.frame(.{ .command = .undo });
    p.frames(2);
    try expect(project.channels.items.len == 2 and project.channels.items[0].sample != null, "and comes back with its sample");
}

/// Runs frames until the render dialog has left `phase`, bounded.
fn awaitRender(p: *Probe, phase: dialogs.Render.Phase) !void {
    for (0..10_000) |_| {
        p.frame(.{});
        if (p.app.dialog != .render or p.app.dialog.render.phase != phase) return;
        try p.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.RenderStuck;
}

/// Line `line` of the Settings dialog, scrolled into view the way the user would.
fn settingsLine(p: *Probe, line: settings_dialog.Line) !Rect {
    for (0..100) |_| {
        const s = &p.app.dialog.settings;
        const area = settings_dialog.card(s.contentHeight(), width, height);
        const inner = settings_dialog.body(area);
        const at = settings_dialog.lineRect(area, s.lines(), s.find(line) orelse return error.NoSuchLine, s.scroll);
        if (at.y >= inner.y and at.y + at.height <= inner.y + inner.height) return at;
        p.mouse = paint.middleOf(inner);
        p.frame(.{ .wheel = if (at.y < inner.y) 1 else -1 });
    }
    return error.NeverInView;
}

fn readConfig(arena: std.mem.Allocator, io: std.Io) !core.config.File {
    return core.config.File.read(arena, io, config_path);
}

/// Settings: each change written to the config at once; the library, plugin folders and MIDI
/// inputs taken in while running.
fn settingsDialog(p: *Probe, bar: dock.Layout, shot: ?[:0]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(p.app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    std.Io.Dir.cwd().deleteFile(p.io, config_path) catch {};
    const samples = try std.Io.Dir.cwd().realPathFileAlloc(p.io, folder, a);
    p.app.midi_devices = .{};
    p.app.midi_devices.add("Midi-Bridge:JD-Xi: MIDI 1 (capture)");
    p.app.midi_devices.add("Midi-Bridge:Midi Through Port-0 (capture)");
    p.pause();
    p.click(bar.project);
    p.click(dialogs.menuItem(dialogs.menu(bar.area), .settings));
    try expect(p.app.dialog == .settings, "the menu opens Settings");
    p.frames(1);
    try picture(p, shot, "settings");

    // The library: a folder added, the same again refused, one taken out.
    p.click(try settingsLine(p, .{ .add = .library }));
    try expect(p.app.dialog.settings.editing == .library, "Add a folder becomes a field");
    p.typeText(samples);
    p.frame(.{ .enter = true });
    var file = try readConfig(a, p.io);
    try expect(file.library.len == 2 and std.mem.eql(u8, file.library[1], samples), "enter adds the folder to the config");
    try expect(p.app.dialog == .settings and p.app.dialog.settings.editing == null, "and Settings stays open");
    p.click(try settingsLine(p, .{ .add = .library }));
    p.typeText(samples);
    p.frame(.{ .enter = true });
    try expect(p.app.dialog.settings.problem_len > 0 and p.app.dialog.settings.editing == .library, "the same folder twice is refused");
    p.frame(.{ .escape = true });
    try expect(p.app.dialog == .settings and p.app.dialog.settings.editing == null, "escape leaves the field, not Settings");
    p.click(try settingsLine(p, .{ .add = .library }));
    p.typeText("/no/such/folder");
    p.frame(.{ .enter = true });
    try expect(p.app.dialog.settings.problem_len > 0, "a folder that isn't there is refused");
    try picture(p, shot, "settings-problem");
    p.frame(.{ .escape = true });
    p.click(settings_dialog.remove(try settingsLine(p, .{ .library = 0 })));
    file = try readConfig(a, p.io);
    try expect(file.library.len == 1 and std.mem.eql(u8, file.library[0], samples), "the cross takes a folder out");

    // Plugin folders are looked in at once.
    const before = p.app.plugin_folders.len;
    p.click(try settingsLine(p, .{ .add = .plugins }));
    p.typeText(samples);
    p.frame(.{ .enter = true });
    try expect(p.app.plugin_folders.len == before + 1, "a plugin folder is added to the scan");
    p.click(settings_dialog.remove(try settingsLine(p, .{ .plugin = 0 })));
    try expect(p.app.plugin_folders.len == before, "and taken out again");

    // MIDI: every device at first; one turned off keeps the others.
    p.app.midi_changed = false;
    p.click(try settingsLine(p, .{ .input = 0 }));
    const filter = p.app.midi_filter orelse return error.NoFilter;
    try expect(filter.len == 1 and std.mem.eql(u8, filter[0], "Midi Through Port-0"), "turning the JD-Xi off keeps Midi Through");
    try expect(p.app.midi_changed, "and the backend is told");
    p.click(try settingsLine(p, .{ .input = 0 }));
    try expect(p.app.midi_filter.?.len == 2, "on again, by its name");
    p.click(try settingsLine(p, .every_input));
    try expect(p.app.midi_filter == null and (try readConfig(a, p.io)).midi == null, "every device again");

    // Audio, at the next start.
    p.click(settings_dialog.option(try settingsLine(p, .buffer), 3));
    try expect((try readConfig(a, p.io)).buffer == 512, "the buffer is written");
    var choices: [3]u32 = undefined;
    if (settings_dialog.threadChoices(core.Workers.suggested(), &choices).len > 0) {
        p.click(settings_dialog.option(try settingsLine(p, .threads), 1));
        try expect((try readConfig(a, p.io)).threads == choices[0], "and the helper threads");
        p.click(settings_dialog.option(try settingsLine(p, .threads), 0));
        try expect((try readConfig(a, p.io)).threads == null, "Auto leaves them to the machine");
    }

    // The projects' folder, changed in place.
    p.click(try settingsLine(p, .projects));
    try expect(p.app.dialog.settings.editing == .projects, "a click on the projects' folder edits it");
    p.typeText("/elsewhere");
    p.frame(.{ .enter = true });
    try expect(std.mem.endsWith(u8, (try readConfig(a, p.io)).projects, "/elsewhere"), "typing on changes it");
    try picture(p, shot, "settings-changed");

    p.frame(.{ .escape = true });
    try expect(p.app.dialog == .none, "escape closes Settings");
    p.frame(.{ .command = .settings });
    try expect(p.app.dialog == .settings, "Ctrl+, opens it too");
    p.frames(1);
    const area = settings_dialog.card(p.app.dialog.settings.contentHeight(), width, height);
    p.click(settings_dialog.done(area));
    try expect(p.app.dialog == .none, "Done closes it");
    try expect(p.app.message_len == 0, "nothing in Settings failed");
    p.app.midi_devices = .{};
}

/// Rendering to WAV from the menu, and cancelling one.
fn rendering(p: *Probe, bar: dock.Layout, shot: ?[:0]const u8) !void {
    const menu = dialogs.menu(bar.area);
    const path = projects_folder ++ "/Renders/Untitled.wav";
    std.Io.Dir.cwd().deleteFile(p.io, path) catch {};
    p.pause();
    p.click(bar.project);
    p.click(dialogs.menuItem(menu, .render));
    try expect(p.app.dialog == .render, "the menu renders to WAV");
    const setup = dialogs.renderCard(.setup, width, height);
    p.click(dialogs.renderOption(setup, .format, 2));
    try expect(p.app.dialog.render.format == .float32, "a click picks the format");
    p.click(dialogs.renderOption(setup, .what, 0));
    try expect(p.app.dialog.render.mode == .song, "and what to render");
    p.click(dialogs.renderOption(setup, .what, 1));
    try picture(p, shot, "render");
    p.click(dialogs.choice(setup, 0));
    try expect(p.app.dialog == .render and p.app.dialog.render.phase == .rendering, "render starts it");
    p.frame(.{ .space = true });
    try expect(!p.app.playing, "nothing plays meanwhile");
    try picture(p, shot, "rendering");
    try awaitRender(p, .rendering);
    try expect(p.app.dialog == .render and p.app.dialog.render.phase == .done, "and it finishes");
    try expect(p.app.render == null and !p.app.engine.held, "the engine plays again");
    const stat = try std.Io.Dir.cwd().statFile(p.io, path, .{});
    try expect(stat.size > core.wav_writer.header_bytes, "into the file");
    try picture(p, shot, "rendered");
    p.frame(.{ .enter = true });
    try expect(p.app.dialog == .none, "enter closes it");

    p.frame(.{ .command = .render });
    try expect(p.app.dialog == .render, "Ctrl+R renders too");
    p.frames(1);
    p.frame(.{ .enter = true });
    try expect(p.app.dialog.render.replacing, "a taken name asks before replacing");
    p.frame(.{ .enter = true });
    try expect(p.app.dialog.render.phase == .rendering, "and enter again replaces it");
    p.frame(.{ .escape = true });
    try awaitRender(p, .rendering);
    try expect(p.app.dialog == .none and p.app.render == null, "escape cancels a render");
    p.frames(2);
    try expect(!p.app.engine.held, "and the engine plays again");
    _ = try std.Io.Dir.cwd().statFile(p.io, path, .{});
}

/// Saving, opening, and not losing changes by accident.
fn saving(p: *Probe, project: *core.project.Project, bar: dock.Layout, shot: ?[:0]const u8) !void {
    const menu = dialogs.menu(bar.area);
    const channels_count = project.channels.items.len;

    try expect(p.app.unsaved(), "edits count as unsaved");
    p.frame(.{ .command = .save });
    try expect(p.app.dialog == .save_as, "saving a new project asks for a name");
    p.frames(1);
    p.typeText("demo");
    const playing = p.app.playing;
    p.frame(.{ .space = true });
    p.frames(2);
    try expect(p.app.playing == playing, "a dialog takes the keys");
    try picture(p, shot, "save");
    p.frame(.{ .enter = true });
    try expect(p.app.dialog == .none and !p.app.unsaved(), "enter saves");
    try expect(std.mem.eql(u8, p.app.projectName(), "demo"), "under that name");
    _ = try std.Io.Dir.cwd().statFile(p.io, projects_folder ++ "/demo.toonbank", .{});

    p.wheel(bar.tempo, 2);
    p.frames(2);
    try expect(p.app.unsaved(), "a change shows");
    p.frame(.{ .command = .undo });
    p.pause();
    try expect(!p.app.unsaved(), "undoing back to the saved state clears it");
    p.frame(.{ .command = .redo });
    p.frame(.{ .command = .save });
    try expect(p.app.dialog == .none and !p.app.unsaved(), "saving again asks nothing");
    const tempo = project.bpm;

    p.frame(.{ .command = .save_as });
    p.frames(1);
    p.frame(.{ .enter = true });
    try expect(p.app.dialog == .save_as and p.app.dialog.save_as.replacing, "a taken name asks before replacing");
    p.frame(.{ .escape = true });
    try expect(p.app.dialog == .none, "escape cancels");

    // The menu, from the logo.
    p.click(bar.project);
    try expect(p.app.dialog == .menu, "the logo opens the menu");
    try picture(p, shot, "menu");
    p.clickAt(.{ .x = menu.x + menu.width + 40, .y = menu.y + 20 });
    try expect(p.app.dialog == .none, "a click elsewhere closes it");

    p.wheel(bar.tempo, 1);
    p.pause();
    p.click(bar.project);
    p.click(dialogs.menuItem(menu, .new));
    try expect(p.app.dialog == .unsaved, "a new project asks about unsaved changes");
    const card = dialogs.card(.unsaved, width, height);
    try picture(p, shot, "unsaved");
    p.click(dialogs.choice(card, 2));
    try expect(p.app.dialog == .none and project.channels.items.len == channels_count, "cancel keeps everything");
    p.frame(.{ .command = .new });
    p.frames(1);
    p.click(dialogs.choice(card, 1));
    p.frames(2);
    try expect(project.channels.items.len == 0 and project.clips.items.len == 0, "don't save starts over");
    try expect(!p.app.unsaved() and std.mem.eql(u8, p.app.projectName(), "Untitled"), "untitled");
    p.frame(.{ .command = .undo });
    try expect(project.channels.items.len == 0, "and there is no undo into the old project");

    p.app.message_len = 0;
    p.frame(.{ .command = .open });
    try expect(p.app.dialog == .open, "Ctrl+O lists the projects");
    p.frames(1);
    try picture(p, shot, "open");
    const list = dialogs.card(.open, width, height);
    p.mouse = paint.middleOf(dialogs.row(list, 0, 0));
    p.frame(.{ .left_pressed = true, .left_down = true });
    // The next frame shows it, and the one after opens it.
    if (shot == null) p.frame(.{}) else try picture(p, shot, "opening");
    try expect(p.app.dialog == .loading and p.app.dialog.loading.drawn and p.app.project_path == null, "opening says so on the screen first");
    p.frame(.{ .left_released = true });
    try p.load();
    try expect(p.app.dialog == .none and std.mem.eql(u8, p.app.projectName(), "demo"), "a click opens one");
    try expect(project.channels.items.len == channels_count and project.bpm == tempo, "as it was saved");
    for (project.channels.items) |channel| try expect(channel.sample != null, "with its samples");
    try expect(!p.app.unsaved() and p.app.message_len == 0, "and nothing unsaved or failing");

    // A sample that has gone leaves its channel, silent, in the project.
    const cwd = std.Io.Dir.cwd();
    const gone = projects_folder ++ "/gone.wav";
    try cwd.copyFile(folder ++ "/kick.wav", cwd, gone, p.io, .{});
    const absolute = try cwd.realPathFileAlloc(p.io, gone, project.gpa);
    defer project.gpa.free(absolute);
    _ = try project.addChannel("gone", absolute, null);
    p.app.dirty = true;
    p.pause();
    try expect(p.app.saveProject(projects_folder ++ "/demo.toonbank"), "saves with a missing sample");
    try cwd.deleteFile(p.io, gone);
    p.app.openProject(projects_folder ++ "/demo.toonbank");
    try p.load();
    const last = project.channels.items[project.channels.items.len - 1];
    try expect(last.sample == null and std.mem.eql(u8, last.path, absolute), "the channel stays and keeps its path");
    try expect(p.app.message_is_error and p.app.message_len > 0, "and it is reported");
    p.app.message_len = 0;

    // The next start opens it again.
    {
        var other: core.project.Project = try .init(project.gpa);
        defer other.deinit();
        var next: App = try .init(project.gpa, p.io, p.app.engine, &other, settings);
        defer next.deinit();
        try expect(next.reopenLast() and std.mem.eql(u8, next.projectName(), "demo"), "the last project opens at the next start");
        next.loader.forget();
    }

    try recovering(p, project, shot);

    // Quitting.
    p.app.request(.quit);
    try expect(p.app.quit, "nothing to save: quit at once");
    p.app.quit = false;
    p.wheel(bar.tempo, 1);
    p.pause();
    p.app.request(.quit);
    p.frames(1);
    try expect(!p.app.quit and p.app.dialog == .unsaved, "unsaved changes hold the window open");
    p.click(dialogs.choice(card, 0));
    try expect(p.app.quit and !p.app.unsaved(), "save, then quit");
    p.app.quit = false;
}

/// A run that ends without closing leaves its unsaved changes in the autosave, and the next
/// start offers them back.
fn recovering(p: *Probe, project: *core.project.Project, shot: ?[:0]const u8) !void {
    const gpa = project.gpa;
    const autosave = projects_folder ++ "/" ++ core.state.autosave_name;
    _ = p.app.startSession(false);
    const name = p.app.projectName();
    p.app.setTempo(project.bpm + 3);
    p.pause();
    const tempo = project.bpm;
    try expect(p.app.unsaved(), "an unsaved change");
    p.app.writeAutosave();
    _ = try std.Io.Dir.cwd().statFile(p.io, autosave, .{});
    // It crashes: nothing is cleaned up.
    p.app.running = false;

    var other: core.project.Project = try .init(gpa);
    defer other.deinit();
    var next: Probe = .{ .io = p.io, .app = try .init(gpa, p.io, p.app.engine, &other, settings) };
    defer next.app.deinit();
    next.app.ui.fonts = p.app.ui.fonts;
    const q = &next;
    try expect(q.app.startSession(true) and q.app.dialog == .recover, "the next start offers the autosave");
    try picture(q, shot, "recover");
    q.click(dialogs.choice(dialogs.card(.recover, width, height), 0));
    try q.load();
    try expect(other.bpm == tempo, "restore brings the unsaved change back");
    try expect(std.mem.eql(u8, q.app.projectName(), name) and q.app.unsaved(), "under the project's name, unsaved");
    q.app.request(.quit);
    q.frames(1);
    try expect(q.app.dialog == .unsaved, "and still asks before quitting");
    q.click(dialogs.choice(dialogs.card(.unsaved, width, height), 1));
    q.app.deinit();
    next.app = try .init(gpa, p.io, p.app.engine, &other, settings);
    try expect(std.Io.Dir.cwd().statFile(p.io, autosave, .{}) == error.FileNotFound, "a clean close throws the autosave away");
    try expect(!next.app.startSession(true), "and the next start asks nothing");
    // As it was before: the change undone for the tests after.
    p.frame(.{ .command = .undo });
    p.pause();
    try expect(!p.app.unsaved(), "the crashed run's change undone");
}

/// Which widgets were open comes back next time; where they were doesn't.
fn remembering(gpa: std.mem.Allocator, p: *Probe) !void {
    p.app.desktop = .{};
    p.pause();
    p.app.toggleWidget(.piano);
    p.app.toggleWidget(.channels);
    p.frames(1);

    var project: core.project.Project = try .init(gpa);
    defer project.deinit();
    var next: App = try .init(gpa, p.io, p.app.engine, &project, settings);
    defer next.deinit();
    try expect(next.desktop.isOpen(.piano) and next.desktop.isOpen(.playlist) and !next.desktop.isOpen(.channels), "the open widgets come back");
    try expect(next.desktop.isOpen(.browser), "and the browser always opens");
    try expect(next.desktop.windows.get(.piano).placed == null and next.desktop.tidy, "where they open is as always");
}

/// With `--shot x.png`, keeps x-`name`.png.
fn picture(p: *Probe, shot: ?[:0]const u8, name: []const u8) !void {
    const path = shot orelse return;
    var buffer: [512]u8 = undefined;
    const stem = path[0 .. path.len - std.fs.path.extension(path).len];
    p.picture = try std.fmt.bufPrintSentinel(&buffer, "{s}-{s}.png", .{ stem, name }, 0);
    p.frame(.{});
}

/// Widgets at the start, and opening them.
fn openings(p: *Probe, bar: dock.Layout) !void {
    const area = App.desktopArea(width, height);
    const margin = theme.desktop.margin;
    const taken = margin + theme.browser.width;
    const beside: Rect = .{ .x = taken, .y = area.y, .width = area.width - taken, .height = area.height };
    for (std.enums.values(WindowId)) |id| {
        try expect(p.app.desktop.isOpen(id) == (id == .browser or id == .channels or id == .playlist), "the browser, the playlist and the channels are open at the start");
    }
    const panel = p.rect(.browser);
    try expect(panel.x == margin and panel.height == area.height - 2 * margin, "the browser runs down the left");
    // The others lay themselves out beside it: the playlist above, the rest below.
    const upper = p.rect(.playlist);
    const lower = p.rect(.channels);
    try expect(upper.x >= panel.x + panel.width and upper.y + upper.height <= lower.y and lower.x == upper.x and lower.width == upper.width, "the playlist and the channels share the room beside it");
    try expect(upper.x + upper.width == area.x + area.width - margin and lower.y + lower.height == area.y + area.height - margin, "all of it");
    p.app.toggleWidget(.mixer);
    p.frames(1);
    const beside_it = p.rect(.mixer);
    // In the smallest window they can't all be as large as they must: they overlap there.
    if (width >= theme.window.width and height >= theme.window.height) try expect(beside_it.y == p.rect(.channels).y and beside_it.x > p.rect(.channels).x and p.rect(.playlist).y + p.rect(.playlist).height <= beside_it.y, "a widget that opens takes a place among them");
    p.app.toggleWidget(.mixer);
    p.frames(1);
    try expect(std.meta.eql(p.rect(.channels), lower), "and gives it back when it closes");
    // Moved by hand, they stay where they are put: as the rest of this goes.
    p.app.desktop.tidy = false;
    p.app.desktop.close(.playlist);
    p.app.desktop.windows.getPtr(.playlist).placed = null;
    p.app.desktop.windows.getPtr(.channels).placed = null;
    p.app.desktop.windows.getPtr(.mixer).placed = null;
    p.frames(1);
    const channels_at_start = p.rect(.channels);

    // The browser stays put.
    const title: rl.Vector2 = .{ .x = panel.x + 40, .y = panel.y + 20 };
    p.drag(title, .{ .x = title.x + 100, .y = title.y + 50 }, .left);
    p.pause();
    const corner = paint.middleOf(window.resizeGrip(panel));
    p.drag(corner, .{ .x = corner.x + 60, .y = corner.y - 60 }, .left);
    try expect(std.meta.eql(p.rect(.browser), panel), "the browser can't be moved or resized");
    p.click(window.closeButton(panel));
    p.app.toggleWidget(.browser);
    p.frames(1);
    try expect(p.app.desktop.isOpen(.browser), "nor closed");

    const toggle = bar.switchOf(.playlist);
    p.click(toggle);
    const first = p.rect(.playlist);
    try expect(p.app.desktop.front() == .playlist and centredIn(first, beside), "a widget opens on top, in the middle");
    p.pause();
    const grab: rl.Vector2 = .{ .x = first.x + 40, .y = first.y + 20 };
    p.drag(grab, .{ .x = grab.x - 100, .y = grab.y }, .left);
    try expect(p.rect(.playlist).x == first.x - 100, "and moves, over the browser too");
    p.click(window.closeButton(p.rect(.playlist)));
    p.frames(1);
    try expect(std.meta.eql(p.rect(.channels), channels_at_start), "closing one leaves the others alone");
    p.click(toggle);
    try expect(std.meta.eql(p.rect(.playlist), first), "and opening it again starts from the middle");
}

fn centredIn(r: Rect, area: Rect) bool {
    return @abs((r.x - area.x) - (area.x + area.width - r.x - r.width)) <= 1 and
        @abs((r.y - area.y) - (area.y + area.height - r.y - r.height)) <= 1;
}

/// The playlist, the piano roll and song mode.
fn arrange(p: *Probe, project: *core.project.Project, bar: dock.Layout) !void {
    p.layOut();
    p.pause();
    const clips = &project.clips;

    // Placing, moving, stretching and erasing clips, on whole bars.
    p.click(bar.snap);
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), 0));
    try expect(p.app.snap == 0, "the snap goes to bars");
    p.clickAt(p.onTrack(0.4, 0));
    try expect(clips.items.len == 1 and clips.items[0].start == 0 and clips.items[0].length == bar_ticks, "a click places the current pattern");
    p.pause();
    p.clickAt(p.onTrack(2.3, 1));
    try expect(clips.items.len == 2 and clips.items[1].start == 2 * bar_ticks, "on the bar before the click");
    p.pause();
    p.drag(p.onTrack(2.5, 1), p.onTrack(4.5, 0), .left);
    try expect(clips.items[1].start == 4 * bar_ticks and clips.items[1].track == 0, "a clip moves to another bar and track");
    p.pause();
    const end = p.onTrack(1, 0);
    p.drag(.{ .x = end.x - 4, .y = end.y }, p.onTrack(2, 0), .left);
    try expect(clips.items[0].length == 2 * bar_ticks, "a clip stretches by its right end");
    p.pause();
    p.clickAt(p.onTrack(3.4, 1));
    p.pause();
    const unwanted = p.onTrack(3.5, 1);
    p.drag(unwanted, .{ .x = unwanted.x + 20, .y = unwanted.y }, .right);
    try expect(clips.items.len == 2, "a right drag erases a clip");
    const layout = p.lanes();
    const header = p.app.playlist.header(layout, 0).light;
    p.click(header);
    try expect(project.muted_tracks[0], "a click on a track's light mutes it");
    p.click(header);
    p.click(layout.pattern(1, 0));
    try expect(project.current == 1, "the pattern list selects");
    p.click(layout.pattern(0, 0));

    // A double click opens the clip's pattern in the piano roll.
    p.pause();
    p.clickAt(p.onTrack(0.5, 0));
    p.clickAt(p.onTrack(0.5, 0));
    try expect(p.app.desktop.isOpen(.piano) and clips.items.len == 2, "double click opens the piano roll");
    p.click(window.closeButton(p.rect(.piano)));
    try playlistTools(p, project);
    p.pause();
    p.app.snap = snap.default;
    p.app.channels.scroll = 0;
    p.click(p.row(0).notes);
    p.frames(2);
    try expect(p.app.desktop.front() == .piano and p.app.selected == 0, "a channel's notes open it on that channel");

    // A controller plays the channel the piano roll shows, and its keys light up there.
    try expect(p.app.engine.midi_target == project.channels.items[0].slot, "a controller plays the selected channel");
    p.peak = 0;
    p.midi = .{ .note_on = .{ .key = 67, .velocity = 100 } };
    p.frames(2);
    try expect(p.peak > 0 and p.app.midi_keys[67], "a controller's key sounds and lights up");
    p.midi = .{ .note_off = 67 };
    p.frames(2);
    try expect(!p.app.midi_keys[67], "and goes dark when let go");

    // The dock's switch makes the computer keyboard a piano: Q is middle C, 2 its sharp.
    const keys_at = dock.Layout.init(width, height);
    const tool_before = p.app.piano.tool;
    p.click(keys_at.typing);
    try expect(p.app.typing, "the dock's keyboard switch turns typing notes on");
    p.peak = 0;
    p.frame(.{ .piano_down = input_keys.pianoBit(.q) | input_keys.pianoBit(.two) });
    p.frames(1);
    try expect(p.peak > 0 and p.app.midi_keys[60] and p.app.midi_keys[61], "Q and 2 play C and C# on the selected channel");
    var held_q: Input = .{ .piano_down = input_keys.pianoBit(.q) | input_keys.pianoBit(.comma) };
    held_q.typed[0] = 'p';
    held_q.typed_len = 1;
    p.frame(held_q);
    p.frames(1);
    try expect(p.app.midi_keys[60] and !p.app.midi_keys[61] and p.app.midi_keys[60], "letting go of 2 ends C#; the comma also plays C");
    try expect(p.app.piano.tool == tool_before, "and the tool letters are notes now");
    p.frame(.{ .piano_down = input_keys.pianoBit(.comma) });
    p.frames(1);
    try expect(p.app.midi_keys[60], "C sounds while either of its keys is down");
    p.frame(.{ .piano_down = input_keys.pianoBit(.comma), .ctrl = true });
    p.frames(1);
    try expect(!p.app.midi_keys[60], "Ctrl lets every key go, for a shortcut");
    p.frame(.{ .piano_down = input_keys.pianoBit(.z) });
    p.frames(1);
    try expect(p.app.midi_keys[48], "Z is the C below");
    p.click(keys_at.typing);
    p.frames(1);
    try expect(!p.app.typing and !p.app.midi_keys[48], "and the switch off lets it go");

    // The channel's steps are notes on C5 here; erasing them clears the steps.
    const steps_shown = project.notes(0).len;
    try expect(steps_shown > 0 and project.notes(0)[0].one_shot and project.notes(0)[0].key == 60, "steps are one-shot notes on C5");
    p.pause();
    p.drag(p.onKey(0, 60), p.onKey(4 * ppq - 10, 60), .right);
    try expect(project.notes(0).len == 0 and !project.step(0, 0), "erasing them in the piano roll clears the steps");

    // Drawing, moving, stretching, velocity and erasing.
    p.pause();
    p.peak = 0;
    p.mouse = p.onKey(ppq, 62);
    p.frame(.{ .left_pressed = true, .left_down = true });
    p.frames(3);
    try expect(project.notes(0).len == 1, "a click draws a note");
    try expect(project.notes(0)[0].tick == ppq and project.notes(0)[0].key == 62 and project.notes(0)[0].length == ppq / 4, "on the grid, a step long");
    try expect(p.peak > 0, "and sounds it");
    p.frame(.{ .left_released = true });
    p.pause();
    p.drag(p.onKey(ppq, 62), p.onKey(3 * ppq, 64), .left);
    try expect(project.notes(0)[0].tick == 3 * ppq and project.notes(0)[0].key == 64, "a note moves in time and pitch");
    p.pause();
    const note_end = p.onKey(3 * ppq + ppq / 4, 64);
    p.drag(.{ .x = note_end.x - 5, .y = note_end.y }, .{ .x = p.onKey(4 * ppq, 64).x - 2, .y = note_end.y }, .left);
    try expect(project.notes(0)[0].length == ppq, "a note stretches by its right end");
    const lane = p.roll().lane;
    p.pause();
    p.clickAt(.{ .x = p.onKey(3 * ppq, 64).x + 2, .y = lane.y + lane.height * 0.75 });
    try expect(@abs(project.notes(0)[0].velocity - 0.25) < 0.02, "the lane below sets velocity");
    // The lane's other parameters, and a right click putting one back.
    const stem_x = p.onKey(3 * ppq, 64).x + 2;
    p.click(p.roll().laneParam(&p.app.ui, p.app.piano.lane_param));
    try expect(p.app.dropdownOpen(.piano_lane), "the lane's button opens its list");
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), @backingInt(piano.LaneParam.pan)));
    p.frames(1);
    try expect(p.app.piano.lane_param == .pan, "a pick changes what the lane sets");
    p.clickAt(.{ .x = stem_x, .y = lane.y + lane.height * 0.2 });
    try expect(project.notes(0)[0].pan > 0.5, "up in the pan lane is right");
    p.pause();
    p.drag(.{ .x = stem_x, .y = lane.y + 4 }, .{ .x = stem_x, .y = lane.y + 4 }, .right);
    try expect(project.notes(0)[0].pan == 0, "a right click centres it again");
    p.pause();
    p.clickAt(.{ .x = stem_x, .y = lane.y + lane.height / 2 + 1 });
    try expect(project.notes(0)[0].pan == 0, "near the middle is the middle");
    p.click(p.roll().laneParam(&p.app.ui, p.app.piano.lane_param));
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), @backingInt(piano.LaneParam.fine_pitch)));
    p.frames(1);
    p.clickAt(.{ .x = stem_x, .y = lane.y + 1 });
    try expect(project.notes(0)[0].fine_pitch == 100 and project.notes(0)[0].velocity < 0.3, "the fine pitch lane goes to +100 cents, and leaves velocity be");
    p.pause();
    p.drag(.{ .x = stem_x, .y = lane.y + 4 }, .{ .x = stem_x, .y = lane.y + 4 }, .right);
    p.app.piano.lane_param = .velocity;

    // Ctrl and the wheel over the keys zoom them, keeping the key under the mouse.
    p.pause();
    const keys = p.roll().keys;
    const point: rl.Vector2 = .{ .x = keys.x + 10, .y = keys.y + keys.height / 2 };
    const key_before = p.app.piano.keyAt(p.roll().grid, point.y);
    const row_before = p.app.piano.key_height;
    const scroll_before = p.app.piano.scroll_y;
    p.mouse = point;
    p.frame(.{ .wheel = 2, .ctrl = true });
    try expect(p.app.piano.key_height > row_before and p.app.piano.keyAt(p.roll().grid, point.y) == key_before, "the keys zoom around the mouse");
    p.frame(.{ .wheel = -30, .ctrl = true });
    try expect(p.app.piano.key_height == theme.piano.key_min, "down to the smallest rows");
    p.app.piano.key_height = row_before;
    p.app.piano.scroll_y = scroll_before;
    p.clickAt(p.onKey(bar_ticks, 60));
    try expect(project.currentPattern().length() == 2 * bar_ticks, "a note past the bar lengthens the pattern");
    p.pause();
    p.drag(p.onKey(bar_ticks, 60), p.onKey(bar_ticks, 60), .right);
    try expect(project.notes(0).len == 1 and project.currentPattern().length() == bar_ticks, "right click erases a note");
    p.frame(.{ .delete = true });
    try expect(project.channels.items.len == 3, "Delete leaves channels alone while the piano roll is in front");
    const scrolled = p.app.piano.scroll_y;
    p.wheel(p.roll().grid, 2);
    try expect(p.app.piano.scroll_y < scrolled, "the wheel scrolls the keys");

    // The title bar moves the widget beside its controls, not on them.
    p.pause();
    const before = p.rect(.piano);
    const tool_at = paint.middleOf(piano.Bar.init(before).tools[0]);
    p.drag(tool_at, .{ .x = tool_at.x - 30, .y = tool_at.y + 20 }, .left);
    try expect(std.meta.eql(p.rect(.piano), before), "a press on a tool doesn't move the piano roll");
    p.pause();
    const gap: rl.Vector2 = .{ .x = piano.Bar.init(before).pattern.x + piano.Bar.init(before).pattern.width - 4, .y = before.y + 10 };
    p.drag(gap, .{ .x = gap.x - 30, .y = gap.y + 20 }, .left);
    try expect(p.rect(.piano).x == before.x - 30, "but the rest of its title bar does");
    p.app.desktop.windows.getPtr(.piano).placed = before;
    p.app.piano.tool = .draw;

    // The snap and channel dropdowns, the ruler and the folding lane.
    p.pause();
    p.click(bar.snap);
    try expect(p.app.dropdownOpen(.snap), "the dock's snap opens its list");
    const snap_list = p.app.dialog.dropdown.rect(width, height);
    try expect(p.app.dialog.dropdown.count == snap.settings.len, "with every setting the piano roll had");
    p.click(dropdown.List.row(snap_list, 2));
    p.frames(1);
    try expect(p.app.snap == 2 and p.app.piano.snap_index == 2 and p.app.playlist.snap_index == 2 and p.app.dialog == .none, "a pick sets the snap of both");
    p.click(bar.snap);
    p.clickAt(.{ .x = 2, .y = 2 });
    p.frames(1);
    try expect(p.app.dialog == .none and p.app.snap == 2, "a click elsewhere closes the list");
    p.wheel(bar.snap, -1);
    try expect(p.app.snap == 3, "the wheel goes finer");
    p.app.snap = snap.default;
    p.pause();
    p.click(piano.Bar.init(p.rect(.piano)).channel);
    try expect(p.app.dropdownOpen(.piano_channel), "the channel button opens its list");
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), 1));
    p.frames(1);
    try expect(p.app.selected == 1, "a pick switches channel");
    p.pause();
    p.click(piano.Bar.init(p.rect(.piano)).channel);
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), 0));
    p.frames(1);
    try expect(p.app.selected == 0, "and back");
    p.pause();
    const ruler = p.roll().ruler;
    p.clickAt(.{ .x = p.app.piano.xOf(p.roll().grid, 2 * ppq + ppq / 8), .y = ruler.y + ruler.height / 2 });
    p.frames(3);
    try expect(p.app.tick >= 2 * ppq and p.app.tick < 2 * ppq + ppq / 4, "a click on the ruler moves the playhead, on the snap");
    p.pause();
    const grid_before = p.roll().grid.height;
    p.click(p.roll().laneToggle());
    try expect(!p.app.piano.lane_open and p.roll().grid.height > grid_before, "the lane folds away and the grid grows");
    p.click(p.roll().laneToggle());
    try expect(p.app.piano.lane_open, "and comes back");
    try pianoTools(p, project);
    p.click(window.closeButton(p.rect(.piano)));

    // A WAV dropped on a track becomes an audio clip there, through a channel of its own.
    p.pause();
    const channels_before = project.channels.items.len;
    // Up from the folder "more", and back into it at the end.
    p.click(try p.file(".."));
    p.pause();
    p.drag(paint.middleOf(try p.file("stem.wav")), p.onTrack(1.5, 1), .left);
    try p.load();
    const stem = clips.items[clips.items.len - 1];
    try expect(stem.audio != null and stem.track == 1 and stem.start == bar_ticks + bar_ticks / 2, "a WAV dropped on a track becomes an audio clip there");
    const stem_channel = project.channels.items[project.channelIn(stem.audio.?).?];
    try expect(project.channels.items.len == channels_before + 1 and std.mem.eql(u8, stem_channel.name, "stem"), "with a channel of its own");
    try expect(stem.length == project.ticksOf(stem_channel.sample.?), "as long as the file");
    p.pause();
    const clips_before = clips.items.len;
    p.drag(paint.middleOf(try p.file("stem.wav")), p.onTrack(0.2, 2), .left);
    p.frames(1);
    try expect(clips.items.len == clips_before + 1 and project.channels.items.len == channels_before + 1 and !p.app.loader.busy(), "the same file again plays through the same channel, without loading again");
    p.pause();
    if (p.app.desktop.isOpen(.piano)) p.click(window.closeButton(p.rect(.piano)));
    p.clickAt(p.onTrack(0.4, 2));
    p.clickAt(p.onTrack(0.4, 2));
    try expect(!p.app.desktop.isOpen(.piano), "an audio clip has no pattern to open");
    p.pause();
    try playlistMenus(p, project);
    p.pause();
    p.click(try p.file("more"));

    // Song mode plays the playlist, and the ruler seeks in it.
    p.click(bar.song);
    p.frames(2);
    try expect(project.mode == .song and p.app.engine.graph.?.mode == .song, "the switch selects song mode");
    p.peak = 0;
    p.click(bar.play);
    p.frames(20);
    try expect(p.app.playing and p.peak > 0.05, "the song plays");
    p.pause();
    p.clickAt(.{ .x = p.onTrack(4.2, 0).x, .y = p.lanes().ruler.y + 8 });
    p.frames(3);
    try expect(p.app.tick >= 4 * bar_ticks and p.app.tick < 4.5 * bar_ticks, "a click on the ruler moves the playhead");
    p.click(bar.position);
    try expect(p.app.clock, "a click on the position shows minutes and seconds");
    p.pause();
    p.click(bar.position);
    try expect(!p.app.clock, "and another bars and beats");
    p.click(bar.stop);
    p.click(bar.pattern);
    p.frames(2);
    try expect(project.mode == .pattern and p.app.dialog == .none, "and the pattern's tile goes back to the pattern");
}

/// What a right click offers in the playlist and the channels, an audio clip's gain, and the trim
/// by a clip's start; undone again at the end.
fn playlistMenus(p: *Probe, project: *core.project.Project) !void {
    var before = try project.clone(p.app.gpa);
    defer before.deinit();
    const clips = &project.clips;
    const list = &project.channels;
    p.layOut();
    p.pause();
    core.clips.selectAll(clips.items, false);
    // Close enough for the stem's clip to show its gain.
    const zoom = p.app.playlist.bar_width;
    const tall = p.app.playlist.track_height;
    p.app.playlist.bar_width = 120;
    p.app.playlist.track_height = 30;
    defer p.app.playlist.bar_width = zoom;
    defer p.app.playlist.track_height = tall;

    // The stem on the third track.
    const audio = clips.items.len - 1;
    const stem = clips.items[audio];
    const tag = p.app.playlist.gainTag(&p.app, p.lanes().lanes, stem) orelse return error.NoGainTag;
    const grip = paint.middleOf(tag);
    p.drag(grip, .{ .x = grip.x, .y = grip.y - 30 }, .left);
    try expect(@abs(core.clips.decibels(clips.items[audio].gain) - 3) < 0.01 and clips.items[audio].start == stem.start, "a drag on an audio clip's gain sets it, and leaves the clip where it is");
    {
        const song = try project.compileAs(p.app.gpa, .song);
        defer song.destroy(p.app.gpa);
        try expect(song.clipGain(stem.audio.?, .{ .tick = stem.start, .length = stem.length, .offset = 0 }).? == clips.items[audio].gain, "which the song plays it at");
    }
    p.pause();
    p.doubleClick(tag);
    try expect(clips.items[audio].gain == 1, "a double click puts it back");
    p.pause();

    // Its fades, by the squares at the top of its waveform; and backwards, and as loud as it goes.
    const fade_in = paint.middleOf(p.app.playlist.fadeHandle(p.lanes().lanes, stem, .in) orelse return error.NoFadeHandle);
    p.drag(fade_in, .{ .x = fade_in.x + 30, .y = fade_in.y }, .left);
    try expect(clips.items[audio].fade_in == 30 * bar_ticks / 120 and clips.items[audio].start == stem.start and clips.items[audio].length == stem.length, "a drag on an audio clip's corner fades it in, and neither moves nor trims it");
    p.pause();
    const fade_out = paint.middleOf(p.app.playlist.fadeHandle(p.lanes().lanes, stem, .out).?);
    p.drag(fade_out, .{ .x = fade_out.x - 15, .y = fade_out.y }, .left);
    try expect(clips.items[audio].fade_out == 15 * bar_ticks / 120 and clips.items[audio].length == stem.length, "and out, from its other corner");
    p.pause();
    p.rightClickAt(p.onTrack(0.4, 2));
    p.click(p.item(@backingInt(playlist.ClipItem.reverse)));
    try expect(clips.items[audio].reverse, "Reverse plays an audio clip backwards");
    p.pause();
    p.rightClickAt(p.onTrack(0.4, 2));
    p.click(p.item(@backingInt(playlist.ClipItem.normalize)));
    try expect(clips.items[audio].gain != 1, "Normalize sets its gain by its loudest frame");
    p.pause();
    for (0..4) |_| p.frame(.{ .command = .undo });
    try expect(std.meta.eql(clips.items[audio], blk: {
        var same = stem;
        same.selected = clips.items[audio].selected;
        break :blk same;
    }), "and each is a step to undo");
    core.clips.selectAll(clips.items, false);
    p.pause();

    // A clip's menu: on the clip clicked, which it selects.
    const count = clips.items.len;
    p.rightClickAt(p.onTrack(0.4, 2));
    try expect(p.app.dropdownOpen(.playlist_clip) and clips.items[audio].selected, "a right click on a clip opens its menu and selects it");
    p.click(p.item(@backingInt(playlist.ClipItem.split)));
    try expect(clips.items.len == count + 1 and clips.items[count].offset > 0 and clips.items[count].end() == stem.end(), "Split here cuts the clip where the menu was asked for");
    p.pause();
    const channels_before = list.items.len;
    p.rightClickAt(p.onTrack(0.25, 2));
    p.click(p.item(@backingInt(playlist.ClipItem.make_unique)));
    const own = clips.items[audio].audio.?;
    try expect(list.items.len == channels_before + 1 and own != stem.audio.? and clips.items[count].audio.? == own, "make unique gives the selected audio clips a channel of their own");
    try expect(std.mem.eql(u8, list.items[project.channelIn(own).?].name, "stem #2"), "named after the one it came from");
    p.pause();
    p.rightClickAt(p.onTrack(0.25, 2));
    p.click(p.item(@backingInt(playlist.ClipItem.copy)));
    p.pause();

    // A lane's menu pastes where it was asked for.
    const pasted = clips.items.len;
    p.rightClickAt(p.onTrack(2.02, 3));
    try expect(p.app.dropdownOpen(.playlist_lane), "a right click on an empty place opens the lane's menu");
    p.click(p.item(@backingInt(playlist.LaneItem.paste)));
    try expect(clips.items.len == pasted + 2 and clips.items[pasted].start == 2 * bar_ticks and clips.items[pasted].track == 3, "Paste here puts the clipboard there");
    p.pause();
    p.rightClickAt(p.onTrack(0.1, 3));
    p.frame(.{ .escape = true });
    try expect(p.app.dialog == .none and clips.items.len == pasted + 2, "Escape closes a menu");

    // A clip's start trims, and its end stays.
    const first = clips.items[0];
    const left = p.onTrack(@as(f64, @floatFromInt(first.start)) / bar_ticks, first.track);
    p.pause();
    p.drag(.{ .x = left.x + 3, .y = left.y }, p.onTrack(@as(f64, @floatFromInt(first.start)) / bar_ticks + 1, first.track), .left);
    try expect(clips.items[0].start == first.start + bar_ticks and clips.items[0].end() == first.end(), "a clip trims by its left end");
    p.pause();

    // A track's name and a pattern have menus too.
    const name = p.app.playlist.header(p.lanes(), 3).name;
    p.rightClickAt(paint.middleOf(name));
    try expect(p.app.dropdownOpen(.playlist_track), "a right click on a track's name opens its menu");
    p.click(p.item(@backingInt(playlist.TrackItem.solo)));
    try expect(project.muted_tracks[0] and !project.muted_tracks[3], "which solos it");
    p.pause();
    const patterns = project.patterns.items.len;
    p.rightClickAt(paint.middleOf(p.lanes().pattern(0, 0)));
    try expect(p.app.dropdownOpen(.playlist_pattern), "a right click on a pattern opens its menu");
    p.click(p.item(@backingInt(playlist.PatternItem.duplicate)));
    try expect(project.patterns.items.len == patterns + 1 and project.current == patterns, "which copies it");
    p.pause();
    p.rightClickAt(paint.middleOf(p.lanes().pattern(patterns, 0)));
    p.click(p.item(@backingInt(playlist.PatternItem.delete)));
    try expect(project.patterns.items.len == patterns, "or deletes it");
    p.pause();
    p.rightClickAt(paint.middleOf(p.lanes().pattern(0, 0)));
    p.click(p.item(@backingInt(playlist.PatternItem.rename)));
    p.typeText("Intro");
    p.frame(.{ .enter = true });
    var named: [32]u8 = undefined;
    try expect(std.mem.eql(u8, project.patternName(0, &named), "Intro") and std.mem.eql(u8, project.patternName(1, &named), "Pattern 2"), "or names it");
    p.pause();

    // A file in the browser: a channel of it, without the double click.
    const files = list.items.len;
    p.rightClickAt(paint.middleOf(try p.file("stem.wav")));
    try expect(p.app.dropdownOpen(.browser_file), "a right click on a file opens its menu");
    p.click(p.item(@backingInt(browser.MenuItem.add)));
    try p.load();
    try expect(list.items.len == files + 1, "which adds it as a channel");
    p.pause();

    // Ctrl and a drag along the ruler set the part of the song that plays round.
    const was = project.mode;
    const ruler_y = p.lanes().ruler.y + 8;
    p.mouse = .{ .x = p.onTrack(1, 0).x, .y = ruler_y };
    p.frame(.{ .left_pressed = true, .left_down = true, .ctrl = true });
    p.mouse = .{ .x = p.onTrack(2, 0).x, .y = ruler_y };
    p.frame(.{ .left_down = true, .ctrl = true });
    p.frame(.{ .left_released = true });
    p.frames(2);
    try expect(project.loop != null and project.loop.?[0] == bar_ticks and project.loop.?[1] == 2 * bar_ticks, "Ctrl and a drag on the ruler loop a part of the song");
    try expect(p.app.engine.graph.?.start_tick == bar_ticks and p.app.engine.graph.?.loop_ticks == bar_ticks, "which is all the engine plays");
    p.pause();
    p.frame(.{ .left_pressed = true, .left_down = true, .ctrl = true });
    p.frame(.{ .left_released = true });
    try expect(project.loop == null, "and Ctrl and a click play all of it again");
    // The ruler's menu does the same without the key.
    p.rightClickAt(.{ .x = p.onTrack(1.3, 0).x, .y = ruler_y });
    try expect(p.app.dropdownOpen(.playlist_ruler), "a right click on the ruler opens its menu");
    p.click(p.item(@backingInt(playlist.RulerItem.loop_bar)));
    try expect(project.loop != null and project.loop.?[0] == bar_ticks and project.loop.?[1] == 2 * bar_ticks, "Loop this bar plays the bar under it round");
    p.pause();
    p.rightClickAt(.{ .x = p.onTrack(1.3, 0).x, .y = ruler_y });
    p.click(p.item(@backingInt(playlist.RulerItem.loop_all)));
    try expect(project.loop == null, "and Play all of it lets go of it");
    p.app.setMode(was);
    p.frames(2);
    p.pause();

    // F1 shows what the keys and the mouse do; the widgets arrange themselves side by side.
    p.frame(.{ .command = .help });
    try expect(p.app.dialog == .help, "F1 opens the keys and gestures");
    p.frame(.{ .escape = true });
    try expect(p.app.dialog == .none, "and Escape closes them");
    p.app.desktop.windows.getPtr(.playlist).placed = .{ .x = 300, .y = 40, .width = 700, .height = 300 };
    p.app.desktop.windows.getPtr(.channels).placed = .{ .x = 320, .y = 80, .width = 700, .height = 300 };
    p.frame(.{ .command = .arrange });
    const upper = p.rect(.playlist);
    const lower = p.rect(.channels);
    try expect(upper.y + upper.height <= lower.y and upper.x == lower.x and upper.width == lower.width, "Arrange lays the open widgets out without one over another");
    p.layOut();
    p.pause();

    // And a channel: a new name, and a copy.
    p.mouse = paint.middleOf(channels.list(p.content(.channels)));
    p.frame(.{ .wheel = 20 });
    const rack = list.items.len;
    p.rightClickAt(paint.middleOf(p.row(0).name));
    try expect(p.app.dropdownOpen(.channel_menu) and p.app.selected == 0, "a right click on a channel opens its menu");
    p.click(p.item(@backingInt(channels.MenuItem.rename)));
    p.typeText("!");
    p.frame(.{ .enter = true });
    try expect(std.mem.endsWith(u8, list.items[0].name, "!") and list.items.len == rack, "Rename takes a new name");
    p.pause();
    p.rightClickAt(paint.middleOf(p.row(0).name));
    p.click(p.item(@backingInt(channels.MenuItem.duplicate)));
    try expect(list.items.len == rack + 1 and list.items[rack].sample == list.items[0].sample and p.app.selected == rack, "Duplicate adds a copy with the same sample");
    p.pause();
    p.rightClickAt(paint.middleOf(p.row(0).name));
    p.click(p.item(@backingInt(channels.MenuItem.color)));
    try expect(p.app.dropdownOpen(.color), "Colour lists the colours");
    const colors = p.app.dialog.dropdown;
    p.click(colors.itemRect(colors.rect(width, height), 3));
    try expect(list.items[0].color.? == 2 and project.channelHue(list.items[0].slot) == 2, "and a pick gives the channel that colour");
    p.pause();
    // Held by its name and dragged down a row, a channel changes places with the next.
    const first_slot = list.items[0].slot;
    p.drag(paint.middleOf(p.row(0).name), paint.middleOf(p.row(1).name), .left);
    try expect(list.items[1].slot == first_slot and p.app.selected == 1, "a channel dragged past another takes its place");
    p.pause();
    p.drag(paint.middleOf(p.row(1).name), paint.middleOf(p.row(0).name), .left);
    try expect(list.items[0].slot == first_slot, "and back");
    p.pause();
    p.rightClickAt(paint.middleOf(p.row(0).name));
    p.click(p.item(@backingInt(channels.MenuItem.solo)));
    try expect(!list.items[0].params.muted and list.items[1].params.muted, "Solo mutes the others");
    p.pause();

    for (0..60) |_| {
        if (project.sameContent(&before)) break;
        p.frame(.{ .command = .undo });
    }
    try expect(project.sameContent(&before), "and all of it undoes");
    core.clips.selectAll(clips.items, false);
    p.app.selected = null;
}

/// The playlist's tools, its edit menu and its tracks' names; undone again at the end.
fn playlistTools(p: *Probe, project: *core.project.Project) !void {
    const clips = &project.clips;
    const patterns = project.patterns.items.len;
    const current = project.current;
    p.layOut();
    p.pause();
    const tools = playlist.Bar.init(p.rect(.playlist));

    // Select: a box selects what it touches; Edit makes the clips' patterns their own.
    p.click(tools.tools[@backingInt(piano.Tool.select)]);
    try expect(p.app.playlist.tool == .select, "the select tool");
    p.pause();
    p.drag(p.onTrack(5.5, 2), p.onTrack(0.2, 0), .left);
    try expect(clips.items[0].selected and clips.items[1].selected, "a box selects the clips it touches");
    p.click(tools.edit);
    try expect(p.app.dropdownOpen(.playlist_edit), "Edit opens its menu");
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), @backingInt(playlist.EditItem.make_unique)));
    try expect(project.patterns.items.len == patterns + 2 and clips.items[0].pattern != clips.items[1].pattern, "make unique gives each a pattern of its own");
    p.frame(.{ .command = .copy });
    p.frame(.{ .delete = true });
    try expect(clips.items.len == 0, "Delete removes the selection");
    p.frame(.{ .command = .paste });
    try expect(clips.items.len == 2 and clips.items[0].selected, "and Ctrl+V puts it back");

    // Slice cuts a clip in two; mute strokes over clips; a track takes a name.
    p.click(tools.tools[@backingInt(piano.Tool.slice)]);
    p.pause();
    p.clickAt(p.onTrack(1.0, 0));
    try expect(clips.items.len == 3, "slice cuts a clip in two");
    p.click(tools.tools[@backingInt(piano.Tool.mute)]);
    p.pause();
    p.drag(p.onTrack(0.5, 0), p.onTrack(4.5, 0), .left);
    var muted: usize = 0;
    for (clips.items) |clip| muted += @intFromBool(clip.muted);
    try expect(muted == 3, "mute strokes over clips");
    const name = p.app.playlist.header(p.lanes(), 2).name;
    p.click(name);
    p.click(name);
    p.typeText("Keys");
    p.frame(.{ .enter = true });
    try expect(std.mem.eql(u8, project.track_names[2].get(), "Keys"), "a double click names a track");
    p.frames(1);

    // Back to how it was.
    for (0..30) |_| {
        if (clips.items.len == 2 and project.patterns.items.len == patterns and project.track_names[2].len == 0 and !clips.items[0].muted) break;
        p.frame(.{ .command = .undo });
    }
    try expect(clips.items.len == 2 and project.patterns.items.len == patterns and project.track_names[2].len == 0, "and all of it undoes");
    core.clips.selectAll(clips.items, false);
    p.app.selectPattern(current);
    p.click(tools.tools[@backingInt(piano.Tool.draw)]);
}

/// The piano roll's tools, selection, clipboard and keys, on channel 0.
fn pianoTools(p: *Probe, project: *core.project.Project) !void {
    const notes = struct {
        fn count(pr: *core.project.Project, what: enum { all, selected, muted }) usize {
            var n: usize = 0;
            for (pr.notes(0)) |note| n += @intFromBool(switch (what) {
                .all => true,
                .selected => note.selected,
                .muted => note.muted,
            });
            return n;
        }
    };
    const bar_of = struct {
        fn tool(pr: *Probe, which: piano.Tool) Rect {
            return piano.Bar.init(pr.rect(.piano)).tools[@backingInt(which)];
        }
    };
    // Room for the rows used here, even in the smallest window.
    p.click(p.roll().laneToggle());
    p.app.piano.centred = false;
    p.pause();
    p.frame(.{ .command = .select_all });
    p.frame(.{ .delete = true });
    try expect(project.notes(0).len == 0, "Ctrl+A and Delete clear the piano roll");

    p.app.piano.last_length = ppq / 4;
    for ([_]u8{ 57, 59, 61 }, 0..) |key, i| {
        p.pause();
        p.clickAt(p.onKey(@intCast(i * ppq), key));
    }
    try expect(notes.count(project, .all) == 3, "the draw tool draws");

    p.click(bar_of.tool(p, .paint));
    try expect(p.app.piano.tool == .paint, "a tool button picks its tool");
    p.pause();
    p.drag(p.onKey(0, 64), p.onKey(2 * ppq, 64), .left);
    try expect(notes.count(project, .all) >= 5, "the paint tool lays a row of notes");
    p.click(bar_of.tool(p, .erase));
    p.pause();
    p.drag(p.onKey(0, 64), p.onKey(3 * ppq, 64), .left);
    try expect(notes.count(project, .all) == 3, "the erase tool erases with the left button");

    p.click(bar_of.tool(p, .select));
    p.pause();
    const corner = p.onKey(0, 62);
    p.drag(.{ .x = corner.x, .y = corner.y - 6 }, p.onKey(3 * ppq, 56), .left);
    try expect(notes.count(project, .selected) == 3, "the select tool selects with a box");
    p.frame(.{ .arrow = .up });
    p.frame(.{ .arrow = .right });
    try expect(project.notes(0)[0].key == 58 and project.notes(0)[0].tick == ppq / 4, "the arrows move the selection on the snap");
    p.frame(.{ .arrow = .up, .shift = true });
    try expect(project.notes(0)[0].key == 70, "and by octaves with Shift");
    p.frame(.{ .arrow = .down, .shift = true });

    p.frame(.{ .command = .copy });
    p.frame(.{ .command = .paste });
    try expect(notes.count(project, .all) == 6 and notes.count(project, .selected) == 3, "copy and paste, the copy selected");
    p.frame(.{ .command = .duplicate });
    try expect(notes.count(project, .all) == 9 and project.notes(0)[6].tick == ppq / 4 + 3 * ppq, "duplicate puts the copy just after");
    p.frame(.{ .delete = true });
    p.frame(.{ .delete = true }); // the pasted copies are no longer selected
    try expect(notes.count(project, .all) == 6, "Delete takes the selection away");
    p.frame(.{ .escape = true });
    try expect(notes.count(project, .selected) == 0, "Escape deselects");

    p.click(bar_of.tool(p, .mute));
    p.pause();
    p.clickAt(p.onKey(ppq / 4, 58));
    try expect(notes.count(project, .muted) == 2, "the mute tool mutes the notes it touches");
    p.pause();
    p.clickAt(p.onKey(ppq / 4, 58));
    try expect(notes.count(project, .muted) == 0, "and unmutes muted ones");

    p.typeText("p");
    try expect(p.app.piano.tool == .draw, "a tool's letter picks it");
    p.app.piano.last_length = ppq;
    p.pause();
    p.clickAt(p.onKey(6 * ppq, 57));
    p.typeText("c");
    p.pause();
    p.clickAt(p.onKey(6 * ppq + ppq / 2, 57));
    try expect(notes.count(project, .all) == 8, "the slice tool cuts a note in two");

    p.pause();
    p.click(piano.Bar.init(p.rect(.piano)).edit);
    try expect(p.app.dropdownOpen(.piano_edit), "the edit button opens its menu");
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), @backingInt(piano.EditItem.select_all)));
    p.frames(1);
    try expect(notes.count(project, .selected) == 8, "the menu does what the keys do");

    // The tools: chop from the menu, glue with Ctrl+G, flip with Alt+F twice.
    const before = notes.count(project, .all);
    p.pause();
    p.click(piano.Bar.init(p.rect(.piano)).edit);
    p.click(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), @backingInt(piano.EditItem.chop)));
    p.frames(1);
    try expect(notes.count(project, .all) > before and notes.count(project, .selected) == notes.count(project, .all), "chop cuts the selection into steps");
    p.frame(.{ .ctrl = true, .command = .glue });
    try expect(notes.count(project, .all) <= before, "glue joins them again");
    const first_tick = project.notes(0)[0].tick;
    p.frame(.{ .alt = true, .alt_letter = 'f' });
    try expect(project.notes(0)[0].tick != first_tick, "Alt+F flips the selection");
    p.frame(.{ .alt = true, .alt_letter = 'f' });
    try expect(project.notes(0)[0].tick == first_tick, "and back");
    p.pause();
    p.frame(.{ .escape = true });

    // The play tool, held, sounds the channel's notes under the mouse, as keys do.
    p.typeText("y");
    try expect(p.app.piano.tool == .play, "Y picks the play tool");
    p.pause();
    const heard = project.notes(0)[0];
    // A row above the note: what counts is where along the bar the mouse is.
    const row: u8 = heard.key + 3;
    p.mouse = p.onKey(heard.tick + heard.length / 2, row);
    p.frame(.{ .left_down = true, .left_pressed = true });
    p.frame(.{ .left_down = true });
    try expect(p.app.piano.listening[heard.key] != null and p.app.midi_keys[heard.key], "the play tool sounds the note under the mouse, at any height");
    p.mouse = p.onKey(14 * ppq, row);
    p.frame(.{ .left_down = true });
    p.frame(.{ .left_down = true });
    try expect(p.app.piano.listening[heard.key] == null and !p.app.midi_keys[heard.key], "and lets it go when the mouse leaves it");
    p.mouse = p.onKey(heard.tick + heard.length / 2, row);
    p.frame(.{ .left_down = true });
    p.frame(.{ .left_released = true });
    p.frames(1);
    try expect(std.mem.allEqual(?u32, &p.app.piano.listening, null) and !p.app.midi_keys[heard.key], "and all of it when the button goes up");
    try expect(!p.app.playing, "without playing the pattern");

    p.typeText("p");
    p.click(p.roll().laneToggle());
}

/// Pictures of a small arrangement playing: the window as it starts, and with the piano roll.
fn pictures(p: *Probe, project: *core.project.Project, bar: dock.Layout, path: [:0]const u8) !void {
    project.clips.clearRetainingCapacity();
    project.current = 1;
    for (project.channels.items, 0..) |_, i| _ = project.setStep(i, i * 2, true);
    // A bass line on the second channel, under the melody as ghosts.
    for ([_]u8{ 57, 57, 62, 55 }, 0..) |key, i| _ = try project.addNote(1, .{ .tick = @as(u32, @intCast(i)) * bar_ticks / 2, .length = ppq, .key = key });
    const melody = [_][3]u32{ .{ 0, 3, 53 }, .{ 3, 3, 53 }, .{ 6, 4, 56 }, .{ 10, 2, 58 }, .{ 12, 4, 53 }, .{ 16, 3, 51 }, .{ 19, 3, 51 }, .{ 22, 6, 54 }, .{ 28, 4, 56 } };
    for (melody, 0..) |note, i| {
        _ = try project.addNote(0, .{
            .tick = note[0] * (ppq / 4),
            .length = note[1] * (ppq / 4),
            .key = @intCast(note[2] + 7),
            .velocity = 0.5 + 0.06 * @as(f32, @floatFromInt(i % 8)),
        });
    }
    for ([_]core.project.Clip{
        .{ .pattern = 0, .track = 0, .start = 0, .length = 4 * bar_ticks },
        .{ .pattern = 0, .track = 0, .start = 4 * bar_ticks, .length = 2 * bar_ticks },
        .{ .pattern = 1, .track = 1, .start = bar_ticks, .length = 4 * bar_ticks },
        .{ .pattern = 1, .track = 2, .start = 4 * bar_ticks, .length = 2 * bar_ticks, .muted = true },
        .{ .pattern = 1, .track = 2, .start = 6 * bar_ticks, .length = 2 * bar_ticks, .selected = true },
        .{ .pattern = 0, .track = 3, .start = 6 * bar_ticks, .length = 2 * bar_ticks, .selected = true },
    }) |clip| _ = try project.addClip(clip);
    // The stem dropped earlier, as an audio clip.
    for (project.channels.items) |channel| if (std.mem.eql(u8, channel.name, "stem")) {
        _ = try project.addAudioClip(channel.name, channel.path, channel.sample.?, 3, 0);
    };
    project.track_names[0].set("Drums");
    project.track_names[1].set("Melody");
    p.app.dirty = true;
    // As the app starts.
    p.app.desktop = .{};
    p.pause();
    p.click(p.row(0).name);
    p.click(bar.play);
    p.frames(30);
    var start_buffer: [512]u8 = undefined;
    p.picture = try std.fmt.bufPrintSentinel(&start_buffer, "{s}-start.png", .{path[0 .. path.len - std.fs.path.extension(path).len]}, 0);
    p.frame(.{});
    p.click(bar.stop);

    p.layOut();
    p.pause();
    if (p.app.browser.location == null) p.click(try p.file("probe"));
    p.pause();
    p.click(try p.file("snare.wav"));
    try p.load();
    p.click(p.row(0).name);
    p.click(bar.song);
    p.frames(2);
    p.click(bar.play);
    p.frames(90);
    p.mouse = paint.middleOf(p.row(0).volume);
    p.frames(2);
    p.picture = path;
    p.frame(.{});
    core.clips.selectAll(project.clips.items, false);
    {
        // The colours a pattern can take.
        p.mouse = paint.middleOf(p.lanes().pattern(1, 0));
        p.frames(1);
        p.app.pickColor(.{ .pattern = 1 });
        var colors_buffer: [512]u8 = undefined;
        p.picture = try std.fmt.bufPrintSentinel(&colors_buffer, "{s}-colors.png", .{path[0 .. path.len - std.fs.path.extension(path).len]}, 0);
        p.frame(.{});
        p.frame(.{ .escape = true });
    }
    {
        p.frame(.{ .command = .help });
        var help_buffer: [512]u8 = undefined;
        p.picture = try std.fmt.bufPrintSentinel(&help_buffer, "{s}-help.png", .{path[0 .. path.len - std.fs.path.extension(path).len]}, 0);
        p.frame(.{});
        p.frame(.{ .escape = true });
    }
    {
        var cursors_buffer: [512]u8 = undefined;
        @import("ui/cursor.zig").save(try std.fmt.bufPrintSentinel(&cursors_buffer, "{s}-cursors.png", .{path[0 .. path.len - std.fs.path.extension(path).len]}, 0));
    }
    // A clip's menu, on the stem with a gain of its own.
    {
        p.click(bar.stop);
        const zoom = p.app.playlist.bar_width;
        p.app.playlist.bar_width = 150;
        defer p.app.playlist.bar_width = zoom;
        const last = project.clips.items.len - 1;
        if (project.clips.items[last].audio != null) {
            _ = core.clips.setGain(&project.clips.items[last], -4.5);
            project.clips.items[last].fade_in = project.clips.items[last].length / 5;
            project.clips.items[last].fade_out = project.clips.items[last].length / 3;
            p.app.dirty = true;
            p.frames(2);
            // And a part of the song set to play round.
            project.loop = .{ bar_ticks, 3 * bar_ticks };
            p.app.dirty = true;
            p.frames(2);
            var loop_buffer: [512]u8 = undefined;
            p.picture = try std.fmt.bufPrintSentinel(&loop_buffer, "{s}-loop.png", .{path[0 .. path.len - std.fs.path.extension(path).len]}, 0);
            p.frame(.{});
            project.loop = null;
            p.app.dirty = true;
            p.rightClickAt(p.onTrack(0.5, 3));
            p.mouse = paint.middleOf(p.item(@backingInt(playlist.ClipItem.split)));
            var menu_buffer: [512]u8 = undefined;
            p.picture = try std.fmt.bufPrintSentinel(&menu_buffer, "{s}-clip.png", .{path[0 .. path.len - std.fs.path.extension(path).len]}, 0);
            p.frame(.{});
            p.frame(.{ .escape = true });
            _ = core.clips.setGain(&project.clips.items[last], 0);
            project.clips.items[last].fade_in = 0;
            project.clips.items[last].fade_out = 0;
            core.clips.selectAll(project.clips.items, false);
        }
    }
    project.track_names = @splat(.{});

    p.click(bar.stop);
    p.click(bar.pattern);
    p.click(p.row(0).notes);
    p.frames(2);
    p.app.piano.centred = false;
    // A selection and a muted note, to be seen.
    for (project.notes(0)[5..8]) |*note| note.selected = true;
    project.notes(0)[3].muted = true;
    p.app.dirty = true;
    p.click(bar.play);
    p.frames(40);
    p.mouse = p.onKey(ppq, 70);
    p.frames(2);
    var name_buffer: [512]u8 = undefined;
    const stem = path[0 .. path.len - std.fs.path.extension(path).len];
    p.picture = try std.fmt.bufPrintSentinel(&name_buffer, "{s}-piano.png", .{stem}, 0);
    p.frame(.{});
    // The pan lane.
    for (project.notes(0), 0..) |*note, i| note.pan = @as(f32, @floatFromInt(@as(i32, @intCast(i % 5)) - 2)) * 0.3;
    p.app.piano.lane_param = .pan;
    p.picture = try std.fmt.bufPrintSentinel(&name_buffer, "{s}-pan.png", .{stem}, 0);
    p.frame(.{});
    p.app.piano.lane_param = .velocity;
    p.click(bar.stop);
    // With the channel list open.
    p.click(piano.Bar.init(p.rect(.piano)).channel);
    p.mouse = paint.middleOf(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), 1));
    p.picture = try std.fmt.bufPrintSentinel(&name_buffer, "{s}-dropdown.png", .{stem}, 0);
    p.frame(.{});
    p.frame(.{ .escape = true });
    // And the pattern list, from the lit pattern's tile.
    p.click(bar.pattern);
    p.mouse = paint.middleOf(p.app.dialog.dropdown.itemRect(p.app.dialog.dropdown.rect(width, height), 0));
    p.picture = try std.fmt.bufPrintSentinel(&name_buffer, "{s}-patterns.png", .{stem}, 0);
    p.frame(.{});
    p.frame(.{ .escape = true });
    // And the snap list.
    p.click(bar.snap);
    p.mouse = paint.middleOf(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), 8));
    p.picture = try std.fmt.bufPrintSentinel(&name_buffer, "{s}-snap.png", .{stem}, 0);
    p.frame(.{});
    p.frame(.{ .escape = true });
    // And the edit menu.
    p.click(piano.Bar.init(p.rect(.piano)).edit);
    p.mouse = paint.middleOf(dropdown.List.row(p.app.dialog.dropdown.rect(width, height), @backingInt(piano.EditItem.strum)));
    p.picture = try std.fmt.bufPrintSentinel(&name_buffer, "{s}-edit.png", .{stem}, 0);
    p.frame(.{});
    p.frame(.{ .escape = true });
    p.click(window.closeButton(p.rect(.piano)));

    // The routing and the mixer, playing: each channel on an insert of its own.
    for (project.channels.items, 0..) |*channel, i| channel.insert = @intCast(i + 1);
    project.inserts[2].volume = 0.5;
    project.inserts[3].pan = -0.4;
    _ = project.addSend(1, 3);
    project.routes[1].sends[1].level = 0.4;
    p.app.addPluginEffect(1, p.app.plugins.ownOffers()[0]);
    p.app.addPluginEffect(1, p.app.plugins.ownOffers()[1]);
    p.app.selected = 1;
    p.app.dirty = true;
    p.click(bar.play);
    p.frames(30);
    p.picture = try std.fmt.bufPrintSentinel(&name_buffer, "{s}-routing.png", .{stem}, 0);
    p.frame(.{});
    p.click(bar.switchOf(.mixer));
    p.app.mixer.selected = 1;
    p.frames(20);
    p.picture = try std.fmt.bufPrintSentinel(&name_buffer, "{s}-mixer.png", .{stem}, 0);
    p.frame(.{});
    p.app.openEffect(1, 0);
    p.frames(2);
    p.picture = try std.fmt.bufPrintSentinel(&name_buffer, "{s}-effect.png", .{stem}, 0);
    p.frame(.{});
    p.click(window.closeButton(p.rect(p.fx())));
    // The editor closes in the frame after its widget.
    p.frames(1);
    p.click(bar.stop);
    p.click(window.closeButton(p.rect(.mixer)));
    project.inserts = @splat(.{});
    project.routes = core.graph.default_routes;
    for (project.effects) |slots| for (slots) |slot| if (slot.plugin) |plugin| plugin.release(project.gpa);
    project.effects = @splat(@splat(.{}));
    project.current = 0;
    p.app.dirty = true;
}

/// Plugins side by side, each in a widget of its own; the one behind shows a picture.
fn pluginWidgets(p: *Probe, project: *core.project.Project) !void {
    const own = p.app.plugins.ownOffers();
    p.app.addPluginEffect(2, own[0]);
    p.app.addPluginEffect(2, own[1]);
    p.frames(2);
    try expect(project.effects[2][0].plugin != null and project.effects[2][1].plugin != null, "two of our plugins on an insert");
    p.app.openEffect(2, 0);
    p.frames(1);
    const first = p.fx();
    p.app.openEffect(2, 1);
    p.frames(2);
    const second = p.fx();
    try expect(first != second and p.app.desktop.isOpen(first) and p.app.desktop.isOpen(second), "each opens in a widget of its own");
    try expect(p.app.plugin_windows.open.items.len == 2, "both editors open");
    try expect(!p.app.desktop.resizable(second), "ours keep their size: no corner to drag");
    const back = for (p.app.plugin_windows.open.items) |item| {
        if (item.plugin == project.effects[2][0].plugin.?) break item;
    } else return error.NoEditor;
    try expect(back.show == .frozen, "the one behind, covered, is a picture");
    p.app.openEffect(2, 0);
    p.frames(1);
    try expect(p.fx() == first and p.app.desktop.isOpen(second), "opening it again brings its own widget to the front");
    for (0..desktop.max_effects + 1) |_| {
        p.app.openEffect(2, 0);
        p.app.openEffect(2, 1);
    }
    var open: usize = 0;
    for (0..desktop.max_effects) |i| open += @intFromBool(p.app.desktop.isOpen(.effect(i)));
    try expect(open == 2, "and never in a second one");
    p.app.desktop.close(first);
    p.app.desktop.close(second);
    p.frames(1);
    try expect(p.app.plugin_windows.open.items.len == 0, "closing them closes their editors");
    project.removeEffect(2, 1);
    project.removeEffect(2, 0);
    p.app.dirty = true;
    p.frames(2);
}

/// Synthetic drum hits, so the probe needs nobody's files.
fn makeSamples(io: std.Io) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, folder ++ "/more");
    try writeHit(io, folder ++ "/kick.wav", .{ .seconds = 0.25, .hertz = 55, .noise = 0 });
    try writeHit(io, folder ++ "/snare.wav", .{ .seconds = 0.18, .hertz = 190, .noise = 0.7 });
    try writeHit(io, folder ++ "/hat.wav", .{ .seconds = 0.05, .hertz = 0, .noise = 1 });
    try writeHit(io, folder ++ "/more/clap.wav", .{ .seconds = 0.12, .hertz = 0, .noise = 1 });
    try writeHit(io, folder ++ "/stem.wav", .{ .seconds = 2, .hertz = 220, .noise = 0.2 });
}

const Hit = struct { seconds: f32, hertz: f32, noise: f32 };

fn writeHit(io: std.Io, path: []const u8, hit: Hit) !void {
    const rate = 44100;
    // Up to two seconds.
    var buffer: [44 + 4 * rate]u8 = undefined;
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
