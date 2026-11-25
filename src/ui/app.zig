//! The window. UI thread: it owns the project, learns about the engine only through the event
//! queue and changes it only through commands. No audio device here, so the probe can run it.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("theme.zig");
const paint = @import("paint.zig");
const text = @import("text.zig");
const window = @import("components/window.zig");
const Ui = @import("ui.zig").Ui;
const Input = @import("input.zig").Input;
const desktop_zig = @import("desktop.zig");
const dock_zig = @import("dock.zig");
const browser_zig = @import("views/browser.zig");
const channels_zig = @import("views/channels.zig");
const Playlist = @import("views/playlist.zig").Playlist;
const Piano = @import("views/piano.zig").Piano;

const Rect = rl.Rectangle;
const Project = core.project.Project;
const Loader = core.loader.Loader;
const ChannelParams = core.graph.ChannelParams;

/// What the backend says about itself, for the dock.
pub const Audio = struct {
    sample_rate: u32,
    buffer_size: u32,
    xruns: u32,
    /// Percent of the time available.
    dsp_load: f32,
    gone: bool,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    engine: *core.Engine,
    project: *Project,
    loader: Loader,

    ui: Ui = .{},
    desktop: desktop_zig.Desktop = .{},
    dock: dock_zig.Dock = .{},
    browser: browser_zig.Browser,
    channels: channels_zig.Channels = .{},
    playlist: Playlist = .{},
    piano: Piano = .{},
    audio: ?Audio = null,

    // The engine's last report.
    playing: bool = false,
    tick: f64 = 0,

    /// The project changed in a way that needs a new graph.
    dirty: bool = true,
    /// A slot to audition once the engine has the graph that holds its sample.
    pending_audition: ?u8 = null,
    /// A seek to make once the engine has the graph it is meant for.
    pending_seek: ?u32 = null,

    selected: ?usize = null,

    /// Something that went wrong, shown for a while.
    message_buffer: [256]u8 = undefined,
    message_len: usize = 0,
    message_seconds: f32 = 0,

    /// Set `ui.fonts` before the first frame.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, engine: *core.Engine, project: *Project, library: browser_zig.Source) App {
        return .{
            .gpa = gpa,
            .engine = engine,
            .project = project,
            .loader = .{ .gpa = gpa, .io = io },
            .browser = .init(gpa, io, library),
        };
    }

    /// Leaves the engine's graphs alone: stop the backend, then `Engine.releaseGraphs`.
    pub fn deinit(self: *App) void {
        self.loader.deinit();
        self.browser.deinit();
        self.* = undefined;
    }

    /// The area the widgets float in: the window above the dock.
    pub fn desktopArea(width: f32, height: f32) Rect {
        return .{ .x = 0, .y = 0, .width = width, .height = dock_zig.Layout.init(width, height).area.y };
    }

    /// One frame: takes in what happened, handles the input, draws, and sends what changed.
    /// Call between raylib's begin and end of drawing.
    pub fn frame(self: *App, input: Input, width: f32, height: f32) void {
        const ui = &self.ui;
        ui.begin(input);
        self.takeEvents();
        self.takeLoads();
        self.keys();

        const dock = dock_zig.Layout.init(width, height);
        const area = desktopArea(width, height);
        // Only the topmost thing under the mouse reacts. A held widget keeps it.
        const under: ?desktop_zig.WindowId = if (self.desktop.grab) |grab|
            grab.id
        else if (rl.checkCollisionPointRec(input.mouse, dock.area))
            null
        else
            self.desktop.topAt(input.mouse, area);
        ui.pointer = if (under) |id|
            .{ .window = id }
        else if (rl.checkCollisionPointRec(input.mouse, dock.area))
            .dock
        else
            .none;
        self.desktop.update(ui, area, under);

        rl.clearBackground(theme.color.ground);
        var action: browser_zig.Action = .none;
        for (self.desktop.order) |id| {
            if (!self.desktop.isOpen(id)) continue;
            const rect = self.desktop.rect(id, area);
            ui.layer = .{ .window = id };
            if (window.frame(ui, rect, id.title())) self.desktop.close(id);
            const content = window.content(rect);
            switch (id) {
                .browser, .channels => {
                    ui.pushClip(content);
                    defer ui.popClip();
                    if (id == .browser) action = self.browser.frame(ui, content) else self.channels.frame(self, content);
                },
                // These put controls in their title bar too, and clip their own parts.
                .playlist => self.playlist.frame(self, rect),
                .piano => self.piano.frame(self, rect),
            }
            if (!id.fixed()) window.grip(ui, rect, if (self.desktop.grab) |grab| grab.id == id else false);
        }
        ui.layer = .dock;
        self.dock.frame(self, dock);
        ui.layer = .none;

        self.browserAction(action, area);
        self.drawDrag();
        self.drawMessage(width, dock.area.y);
        ui.drawTooltip(width, height);

        self.flush();
        ui.end();
    }

    /// Changes a channel's knobs without a new graph.
    pub fn setParams(self: *App, index: usize, params: ChannelParams) void {
        const channel = &self.project.channels.items[index];
        channel.params = params;
        self.sendOrRebuild(.{ .set_params = .{ .slot = channel.slot, .params = params } });
    }

    pub fn setTempo(self: *App, bpm: f64) void {
        self.project.bpm = bpm;
        self.sendOrRebuild(.{ .set_tempo = bpm });
    }

    /// Past the last pattern is the last one.
    pub fn selectPattern(self: *App, index: usize) void {
        const clamped = @min(index, self.project.patterns.items.len - 1);
        if (clamped == self.project.current) return;
        self.project.current = clamped;
        self.dirty = true;
    }

    pub fn addPattern(self: *App) void {
        self.project.addPattern() catch |err| return self.fail("Can't add a pattern: {s}", .{@errorName(err)});
        self.dirty = true;
    }

    pub fn setMode(self: *App, mode: core.project.Mode) void {
        if (self.project.mode == mode) return;
        self.project.mode = mode;
        self.dirty = true;
    }

    /// Moves the playhead, after any change of graph on its way.
    pub fn seek(self: *App, tick: u32) void {
        self.pending_seek = tick;
    }

    pub fn toggleWidget(self: *App, id: desktop_zig.WindowId) void {
        self.desktop.toggle(id);
        // What is on disk, and in the config file, may have changed since it was last open.
        if (id == .browser and self.desktop.isOpen(id)) self.browser.refresh();
    }

    /// Brings the piano roll forward, on channel `index` if given.
    pub fn openPiano(self: *App, index: ?usize) void {
        if (index) |i| self.selected = i;
        if (self.desktop.isOpen(.piano)) self.desktop.raise(.piano) else self.desktop.toggle(.piano);
    }

    /// The channel the piano roll shows: the selected one, else the first.
    pub fn pianoChannel(self: *const App) ?usize {
        if (self.project.channels.items.len == 0) return null;
        return @min(self.selected orelse 0, self.project.channels.items.len - 1);
    }

    pub fn selectAndAudition(self: *App, index: usize) void {
        self.selected = index;
        self.pending_audition = self.project.channels.items[index].slot;
    }

    pub fn togglePlay(self: *App) void {
        self.send(if (self.playing) .stop else .play);
    }

    pub fn send(self: *App, command: core.messages.Command) void {
        // Only full if the audio thread has stopped taking commands.
        if (!self.engine.commands.push(command)) self.fail("The audio engine isn't responding", .{});
    }

    pub fn fail(self: *App, comptime fmt: []const u8, args: anytype) void {
        const message = text.format(&self.message_buffer, fmt, args);
        self.message_len = message.len;
        self.message_seconds = theme.toast.seconds;
        std.log.warn("{s}", .{message});
    }

    /// For a change the next graph carries too.
    fn sendOrRebuild(self: *App, command: core.messages.Command) void {
        if (!self.engine.commands.push(command)) self.dirty = true;
    }

    fn takeEvents(self: *App) void {
        var peak: [2]f32 = .{ 0, 0 };
        while (self.engine.events.pop()) |event| switch (event) {
            .status => |status| {
                self.playing = status.playing;
                self.tick = status.tick;
                for (&peak, status.peak) |*p, x| p.* = @max(p.*, x);
            },
            .graph_retired => |graph| graph.destroy(self.gpa),
        };
        for (&self.dock.meters, peak) |*meter, p| meter.update(p, self.ui.input.dt);
    }

    fn takeLoads(self: *App) void {
        self.message_seconds -= self.ui.input.dt;
        while (self.loader.poll()) |result| {
            defer self.gpa.free(result.path);
            const file = std.fs.path.basename(result.path);
            const sample = result.sample catch |err| {
                self.fail("Can't load {s}: {s}", .{ file, @errorName(err) });
                continue;
            };
            defer sample.release(self.gpa);
            self.use(std.fs.path.stem(file), sample, result.purpose) catch |err| {
                self.fail("Can't use {s}: {s}", .{ file, @errorName(err) });
            };
        }
    }

    fn use(self: *App, name: []const u8, sample: *core.sample.Shared, purpose: core.loader.Purpose) !void {
        switch (purpose) {
            .preview => {
                self.project.setPreview(sample);
                self.browser.setPreview(name, sample.sample);
                self.pending_audition = core.graph.preview_slot;
            },
            .add => self.selected = try self.project.addChannel(name, sample),
            .replace => |slot| {
                // The channel may be gone by the time its sample has decoded.
                const index = for (self.project.channels.items, 0..) |channel, i| {
                    if (channel.slot == slot) break i;
                } else return;
                try self.project.setSample(index, name, sample);
                self.selectAndAudition(index);
            },
        }
        self.dirty = true;
    }

    fn keys(self: *App) void {
        // A text field is taking them.
        if (self.ui.focus.kind != .none) return;
        const in = self.ui.input;
        if (in.space) self.togglePlay();
        if (in.home) self.seek(0);
        // Delete belongs to the channels only while they are in front.
        if (in.delete and self.desktop.front() == .channels) if (self.selected) |index| {
            self.project.removeChannel(index);
            self.selected = null;
            self.dirty = true;
        };
    }

    fn browserAction(self: *App, action: browser_zig.Action, area: Rect) void {
        const path, const purpose: core.loader.Purpose = switch (action) {
            .none => return,
            .preview => |path| .{ path, .preview },
            .add => |path| .{ path, .add },
            // Dropped on a channel: replace its sample. Elsewhere in the widget: a new channel.
            .drop => |path| blk: {
                const mouse = self.ui.input.mouse;
                if (self.desktop.topAt(mouse, area) != .channels) return;
                const content = window.content(self.desktop.rect(.channels, area));
                if (!rl.checkCollisionPointRec(mouse, channels_zig.list(content))) return;
                for (self.project.channels.items, 0..) |channel, i| {
                    const row: channels_zig.Row = .init(content, i, self.channels.scroll);
                    if (rl.checkCollisionPointRec(mouse, row.area)) break :blk .{ path, .{ .replace = channel.slot } };
                }
                break :blk .{ path, .add };
            },
        };
        self.loader.request(path, purpose) catch |err| self.fail("Can't load: {s}", .{@errorName(err)});
    }

    /// The name of a file being dragged, beside the mouse.
    fn drawDrag(self: *App) void {
        const name = self.browser.draggedName() orelse return;
        const mouse = self.ui.input.mouse;
        const area: Rect = .{
            .x = mouse.x + theme.tooltip.offset,
            .y = mouse.y,
            .width = self.ui.fonts.width(.label, name) + 2 * theme.tooltip.pad,
            .height = theme.tooltip.height,
        };
        paint.shadow(area, theme.radius.control);
        paint.rounded(area, theme.radius.control, theme.color.hover);
        self.ui.fonts.drawIn(.label, name, area, theme.color.text, .centre);
        self.ui.tooltip_len = 0;
    }

    fn drawMessage(self: *App, width: f32, bottom: f32) void {
        if (self.message_seconds <= 0) return;
        const message = self.message_buffer[0..self.message_len :0];
        const w = @min(width - 2 * theme.desktop.margin, self.ui.fonts.width(.body, message) + 2 * theme.toast.pad);
        const area: Rect = .{
            .x = @round((width - w) / 2),
            .y = bottom - theme.toast.height - theme.desktop.margin,
            .width = w,
            .height = theme.toast.height,
        };
        paint.shadow(area, theme.radius.control);
        paint.rounded(area, theme.radius.control, theme.color.raised);
        self.ui.fonts.drawIn(.body, message, paint.inset(area, theme.space.xs), theme.color.alert, .centre);
    }

    /// Sends the graph if the project needs one, then what waits for it.
    fn flush(self: *App) void {
        if (self.dirty) {
            const graph = self.project.compile(self.gpa) catch |err| {
                return self.fail("Can't update the audio: {s}", .{@errorName(err)});
            };
            // A full queue means the audio thread is behind: try again next frame.
            if (!self.engine.commands.push(.{ .set_graph = graph })) return graph.destroy(self.gpa);
            self.dirty = false;
        }
        if (self.pending_seek) |tick| {
            if (self.engine.commands.push(.{ .seek = tick })) self.pending_seek = null;
        }
        if (self.pending_audition) |slot| {
            if (self.engine.commands.push(.{ .audition = .{ .slot = slot } })) self.pending_audition = null;
        }
    }
};
