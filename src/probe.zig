//! `zig build probe [-- --shot ui.png] [--size 980x480]`: the real UI in a hidden window, driven by made-up mouse
//! and keyboard input, with the engine run by hand instead of by a sound card. Fails on a broken
//! interaction or a leak. `--shot` keeps a picture of the window with a pattern playing.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const App = @import("ui/app.zig").App;
const Settings = @import("ui/app.zig").Settings;
const Input = @import("ui/input.zig").Input;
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
const dialogs = @import("ui/dialogs.zig");

const Rect = rl.Rectangle;
const WindowId = desktop.WindowId;
const ppq = core.time.ppq;
const bar_ticks = core.time.bar_ticks;
const sample_rate = 48000;
const block = sample_rate / 60;
const folder = ".zig-cache/probe";
const projects_folder = ".zig-cache/probe-projects";
const state_path = projects_folder ++ "/state.json";
const settings: Settings = .{
    .library = .{ .folders = &.{folder} },
    .projects = .{ .folder = projects_folder },
    .state_path = state_path,
    .home = "/nonexistent",
};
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

    // Nothing from an earlier run: no saved projects, no remembered widgets.
    try std.Io.Dir.cwd().deleteTree(init.io, projects_folder);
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

    /// Browser, playlist and channels side by side, for checks that need them all in view.
    fn layOut(self: *Probe) void {
        const margin = theme.desktop.margin;
        const area = App.desktopArea(width, height);
        const tall = area.height - 2 * margin;
        const x = margin + theme.browser.width + margin;
        const across = area.width - margin - x;
        const upper = @min(@round(tall * 0.5), tall - margin - theme.channels.min_height);
        var windows: desktop.Desktop = .{ .order = .{ .browser, .playlist, .piano, .channels } };
        windows.windows.set(.browser, .{ .open = true });
        windows.windows.set(.playlist, .{ .open = true, .placed = .{ .x = x, .y = margin, .width = across, .height = upper } });
        windows.windows.set(.channels, .{ .open = true, .placed = .{ .x = x, .y = margin + upper + margin, .width = across, .height = tall - upper - margin } });
        self.app.desktop = windows;
    }

    fn step(self: *Probe, channel: usize, s: usize) Rect {
        return self.row(channel).step(s);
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
        return .init(self.content(.piano));
    }

    /// A point on the piano roll, just into `tick` on `key`'s row.
    fn onKey(self: *Probe, tick: u32, key: u8) rl.Vector2 {
        const grid = self.roll().grid;
        return .{
            .x = self.app.piano.xOf(grid, tick) + 2,
            .y = self.app.piano.yOf(grid, key) + theme.piano.key_height / 2,
        };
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

    var probe: Probe = .{ .io = io, .app = try .init(gpa, io, engine, &project, settings) };
    defer probe.app.deinit();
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

    p.click(bar.stop);
    p.frames(2);
    try arrange(p, &project, bar);

    // Widgets: move one over the other; only the top one hears the mouse.
    p.layOut();
    p.pause();
    const home = p.rect(.playlist);
    const grab: rl.Vector2 = .{ .x = home.x + 150, .y = home.y + 20 };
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
    const back: rl.Vector2 = .{ .x = p.rect(.playlist).x + 150, .y = p.rect(.playlist).y + 20 };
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
    p.clickAt(.{ .x = p.rect(.channels).x + p.rect(.channels).width - 100, .y = p.rect(.channels).y + 20 });
    const sized = p.rect(.channels);
    const corner = paint.middleOf(window.resizeGrip(sized));
    const narrower = @min(120, sized.width - theme.channels.min_width);
    const lower = @min(60, sized.height - theme.channels.min_height);
    p.drag(corner, .{ .x = corner.x - narrower, .y = corner.y - lower }, .left);
    try expect(p.rect(.channels).width == sized.width - narrower and p.rect(.channels).height == sized.height - lower, "a widget resizes by its corner");
    p.click(window.closeButton(p.rect(.channels)));
    p.frames(1);
    try expect(!p.app.desktop.isOpen(.channels), "the close button closes");
    p.click(bar.switches[@backingInt(WindowId.channels)]);
    p.frames(1);
    try expect(p.app.desktop.isOpen(.channels), "and the dock opens it again");

    if (shot) |path| try pictures(p, &project, bar, path);

    // Removing, and stopping.
    p.layOut();
    p.pause();
    p.click(p.row(0).name);
    p.frame(.{ .delete = true });
    try expect(list.items.len == 2, "Delete removes the selected channel");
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
    try saving(p, &project, bar, shot);
    try remembering(gpa, p);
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

    const lit = project.step(0, 1);
    p.click(p.step(0, 1));
    p.frames(1);
    p.frame(.{ .command = .undo });
    try expect(project.step(0, 1) == lit, "Ctrl+Z takes back a click");
    p.frame(.{ .command = .redo });
    try expect(project.step(0, 1) != lit, "and Ctrl+Y brings it again");

    var before: usize = 0;
    for (0..16) |s| before += @intFromBool(project.step(1, s));
    p.drag(paint.middleOf(p.step(1, 0)), paint.middleOf(p.step(1, 15)), .left);
    p.frames(1);
    p.frame(.{ .command = .undo });
    var after: usize = 0;
    for (0..16) |s| after += @intFromBool(project.step(1, s));
    try expect(after == before, "a whole stroke is one step");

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
    p.click(bar.project());
    try expect(p.app.dialog == .menu, "the logo opens the menu");
    try picture(p, shot, "menu");
    p.clickAt(.{ .x = menu.x + menu.width + 40, .y = menu.y + 20 });
    try expect(p.app.dialog == .none, "a click elsewhere closes it");

    p.wheel(bar.tempo, 1);
    p.pause();
    p.click(bar.project());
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
    p.click(dialogs.row(list, 0, 0));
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

/// Which widgets were open comes back next time; where they were doesn't.
fn remembering(gpa: std.mem.Allocator, p: *Probe) !void {
    p.app.desktop = .{};
    p.pause();
    p.app.toggleWidget(.playlist);
    p.app.toggleWidget(.channels);
    p.app.toggleWidget(.browser);
    p.frames(1);

    var project: core.project.Project = try .init(gpa);
    defer project.deinit();
    var next: App = try .init(gpa, p.io, p.app.engine, &project, settings);
    defer next.deinit();
    try expect(next.desktop.isOpen(.playlist) and !next.desktop.isOpen(.channels), "the open widgets come back");
    try expect(next.desktop.isOpen(.browser), "and the browser always opens");
    try expect(next.desktop.windows.get(.playlist).placed == null, "where they open is as always");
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
        try expect(p.app.desktop.isOpen(id) == (id == .browser or id == .channels), "the browser and the channels are open at the start");
    }
    const panel = p.rect(.browser);
    try expect(panel.x == margin and panel.height == area.height - 2 * margin, "the browser runs down the left");
    const channels_at_start = p.rect(.channels);
    try expect(centredIn(channels_at_start, beside) and channels_at_start.x >= panel.x + panel.width, "the channels sit beside it");

    // The browser stays put.
    const title: rl.Vector2 = .{ .x = panel.x + 40, .y = panel.y + 20 };
    p.drag(title, .{ .x = title.x + 100, .y = title.y + 50 }, .left);
    p.pause();
    const corner = paint.middleOf(window.resizeGrip(panel));
    p.drag(corner, .{ .x = corner.x + 60, .y = corner.y - 60 }, .left);
    try expect(std.meta.eql(p.rect(.browser), panel), "the browser can't be moved or resized");
    p.click(window.closeButton(panel));
    p.frames(1);
    try expect(!p.app.desktop.isOpen(.browser) and std.meta.eql(p.rect(.channels), channels_at_start), "closing it moves nothing");
    p.click(bar.switches[@backingInt(WindowId.browser)]);
    p.frames(1);
    try expect(p.app.desktop.isOpen(.browser) and std.meta.eql(p.rect(.channels), channels_at_start), "nor does opening it");

    const toggle = bar.switches[@backingInt(WindowId.playlist)];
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

    // Without the browser, the middle is the whole window's.
    p.click(window.closeButton(panel));
    p.click(bar.switches[@backingInt(WindowId.piano)]);
    p.frames(1);
    try expect(centredIn(p.rect(.piano), area), "the whole window's middle while the browser is closed");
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

    // Placing, moving, stretching and erasing clips.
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
    p.drag(unwanted, unwanted, .right);
    try expect(clips.items.len == 2, "right click erases a clip");
    const layout = p.lanes();
    const header: Rect = .{ .x = layout.headers.x, .y = layout.headers.y, .width = layout.headers.width, .height = theme.playlist.track_height };
    p.click(header);
    try expect(project.muted_tracks[0], "a click on a track mutes it");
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
    p.pause();
    p.click(p.row(0).piano);
    p.frames(2);
    try expect(p.app.desktop.front() == .piano and p.app.selected == 0, "a channel's button opens it on that channel");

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
    p.drag(p.onKey(ppq, 62), p.onKey(3 * ppq, 65), .left);
    try expect(project.notes(0)[0].tick == 3 * ppq and project.notes(0)[0].key == 65, "a note moves in time and pitch");
    p.pause();
    const note_end = p.onKey(3 * ppq + ppq / 4, 65);
    p.drag(.{ .x = note_end.x - 5, .y = note_end.y }, .{ .x = p.onKey(4 * ppq, 65).x - 2, .y = note_end.y }, .left);
    try expect(project.notes(0)[0].length == ppq, "a note stretches by its right end");
    const lane = p.roll().velocity;
    p.pause();
    p.clickAt(.{ .x = p.onKey(3 * ppq, 65).x + 2, .y = lane.y + lane.height * 0.75 });
    try expect(@abs(project.notes(0)[0].velocity - 0.25) < 0.02, "the lane below sets velocity");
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
    p.click(window.closeButton(p.rect(.piano)));

    // Song mode plays the playlist, and the ruler seeks in it.
    p.click(bar.mode);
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
    p.click(bar.stop);
    p.click(bar.mode);
    p.frames(2);
    try expect(project.mode == .pattern, "and back to the pattern");
}

/// Pictures of a small arrangement playing: the window as it starts, and with the piano roll.
fn pictures(p: *Probe, project: *core.project.Project, bar: dock.Layout, path: [:0]const u8) !void {
    project.clips.clearRetainingCapacity();
    project.current = 1;
    for (project.channels.items, 0..) |_, i| _ = project.setStep(i, i * 2, true);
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
        .{ .pattern = 1, .track = 2, .start = 4 * bar_ticks, .length = 2 * bar_ticks },
    }) |clip| _ = try project.addClip(clip);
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
    p.click(bar.mode);
    p.frames(2);
    p.click(bar.play);
    p.frames(90);
    p.mouse = paint.middleOf(p.row(0).volume);
    p.frames(2);
    p.picture = path;
    p.frame(.{});

    p.click(bar.stop);
    p.click(bar.mode);
    p.click(p.row(0).piano);
    p.frames(2);
    p.app.piano.centred = false;
    p.click(bar.play);
    p.frames(40);
    p.mouse = p.onKey(ppq, 70);
    p.frames(2);
    var name_buffer: [512]u8 = undefined;
    const stem = path[0 .. path.len - std.fs.path.extension(path).len];
    p.picture = try std.fmt.bufPrintSentinel(&name_buffer, "{s}-piano.png", .{stem}, 0);
    p.frame(.{});
    p.click(bar.stop);
    p.click(window.closeButton(p.rect(.piano)));
    project.current = 0;
    p.app.dirty = true;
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
