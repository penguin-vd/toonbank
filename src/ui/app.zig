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
const input_zig = @import("input.zig");
const Input = input_zig.Input;
const dialogs = @import("dialogs.zig");
const settings_dialog = @import("settings_dialog.zig");
const dropdown = @import("components/dropdown.zig");
const snap = @import("components/snap.zig");
const desktop_zig = @import("desktop.zig");
const dock_zig = @import("dock.zig");
const browser_zig = @import("views/browser.zig");
const channels_zig = @import("views/channels.zig");
const playlist_zig = @import("views/playlist.zig");
const Playlist = playlist_zig.Playlist;
const Piano = @import("views/piano.zig").Piano;
const Mixer = @import("views/mixer.zig").Mixer;
const Effect = @import("views/effect.zig").Effect;
const plugin_window = @import("plugin_window.zig");

const Rect = rl.Rectangle;
const Project = core.project.Project;
const Loader = core.loader.Loader;
const ChannelParams = core.graph.ChannelParams;
const InsertParams = core.graph.InsertParams;
const History = core.history.History;
const WindowId = desktop_zig.WindowId;

/// How hard the computer keyboard plays, as a controller's velocity.
const typing_velocity = 100;

/// What the backend says about itself, for the dock.
pub const Audio = struct {
    sample_rate: u32,
    buffer_size: u32,
    xruns: u32,
    /// Percent of the time available.
    dsp_load: f32,
    gone: bool,
};

/// Where projects are saved and opened: as the config file says, read each time, or a folder
/// given outright.
pub const ProjectsFolder = union(enum) {
    config: []const u8,
    folder: []const u8,
};

pub const Settings = struct {
    library: browser_zig.Source,
    projects: ProjectsFolder,
    /// Where which widgets are open, and the project's file, are remembered; null forgets them.
    state_path: ?[]const u8 = null,
    home: []const u8,
    /// Where plugins are looked for.
    plugins: []const []const u8 = &.{},
    /// The config's plugin folders, looked in too; Settings changes them.
    extra_plugins: []const []const u8 = &.{},
    /// The config file Settings edits; null has no Settings.
    config_path: ?[]const u8 = null,
    /// The config's MIDI filter at the start (`config.File.midi`).
    midi: ?[]const []const u8 = null,
    /// Make plugins' editors without showing them: for the probe.
    hidden_plugin_windows: bool = false,
    /// Where the plugin scan's results are kept between runs; null keeps none.
    plugin_cache: ?[]const u8 = null,
};

/// What a colour is being chosen for: a channel by its slot, or a pattern.
pub const ColorTarget = union(enum) { channel: u8, pattern: usize };

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    settings: Settings,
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
    mixer: Mixer = .{},
    /// The playlist's and the piano roll's grid, set in the dock.
    snap: usize = snap.default,
    /// The dock shows the position in minutes and seconds rather than bars and beats.
    clock: bool = false,
    /// The plugin widgets, by `WindowId.effectIndex`.
    effects: [desktop_zig.max_effects]Effect = @splat(.{}),
    plugins: core.plugin.Host,
    plugin_windows: plugin_window.Windows,
    /// A plugin's parameter changed since the project was saved: plugins keep their own state,
    /// outside the undo history.
    plugins_edited: bool = false,
    audio: ?Audio = null,
    /// `settings.plugins` and the extra folders. Owned, in `folders_arena`.
    plugin_folders: []const []const u8 = &.{},
    folders_arena: std.heap.ArenaAllocator,
    /// The MIDI inputs to connect, as the config's `midi`. Owned, in `midi_arena`.
    midi_filter: ?[]const []const u8 = null,
    midi_arena: std.heap.ArenaAllocator,
    /// Settings changed `midi_filter`: the backend should look at the connections again.
    midi_changed: bool = false,
    /// The controllers there are, as the backend last saw them.
    midi_devices: core.midi.Devices = .{},

    history: History,
    /// The file the project came from or went to. Owned.
    project_path: ?[]u8 = null,
    /// An edit the history hasn't recorded yet, and when and how it was last added to.
    edited: bool = false,
    edit_time: f64 = 0,
    edit_by_wheel: bool = false,
    dialog: dialogs.Dialog = .none,
    /// The mouse's shape as last set.
    cursors: @import("cursor.zig").Cursors = .{},
    /// What the open list of colours is for.
    color_target: ColorTarget = .{ .pattern = 0 },
    /// What was chosen in a dropdown, until its owner takes it.
    picked: ?struct { owner: dropdown.Owner, index: usize } = null,
    /// The user is done: close the window.
    quit: bool = false,
    /// A render to WAV under way, while the render dialog is up.
    render: ?*core.offline.Export = null,
    /// The engine has been told to hold for a render, which starts once it says it does.
    render_waiting: bool = false,

    /// `startSession` was called: the state file says toonbank is running, and unsaved changes
    /// are copied to the autosave.
    running: bool = false,
    /// The autosave holds unsaved changes, of `autosave_of` (owned; null without a file).
    autosaved: bool = false,
    autosave_of: ?[]u8 = null,
    /// The history's state the autosave holds, and when it was last looked at.
    autosaved_id: ?u64 = null,
    autosave_time: f64 = 0,
    /// Which widgets were open when last written down, one bit each.
    remembered: u16 = 0,

    // The engine's last report.
    playing: bool = false,
    tick: f64 = 0,
    /// Keys held on a controller.
    midi_keys: [128]bool = @splat(false),
    /// The computer keyboard plays notes (the dock's switch), as a controller does.
    typing: bool = false,
    /// Which of `input.piano_keys` are sounding, as `Input.piano_down`.
    typing_held: u64 = 0,
    /// The slot the engine was last told a controller plays: null before it was told.
    midi_target: ??u8 = null,

    /// The project changed in a way that needs a new graph.
    dirty: bool = true,
    /// A slot to audition once the engine has the graph that holds its sample.
    pending_audition: ?u8 = null,
    /// A seek to make once the engine has the graph it is meant for.
    pending_seek: ?u32 = null,

    selected: ?usize = null,
    /// Where the widgets float this frame.
    area: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },

    /// Something to tell, shown for a while.
    message_is_error: bool = true,
    message_buffer: [256]u8 = undefined,
    message_len: usize = 0,
    message_seconds: f32 = 0,

    /// Set `ui.fonts` before the first frame.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, engine: *core.Engine, project: *Project, settings: Settings) !App {
        var self: App = .{
            .gpa = gpa,
            .io = io,
            .settings = settings,
            .engine = engine,
            .project = project,
            .history = try .init(gpa, project),
            .loader = .{ .gpa = gpa, .io = io },
            .browser = .init(gpa, io, settings.library),
            .plugins = .{ .gpa = gpa, .cache_path = settings.plugin_cache },
            .plugin_windows = .{ .gpa = gpa, .hidden = settings.hidden_plugin_windows },
            .folders_arena = .init(gpa),
            .midi_arena = .init(gpa),
        };
        errdefer self.folders_arena.deinit();
        errdefer self.midi_arena.deinit();
        try self.setPluginFolders(settings.extra_plugins);
        try self.setMidiFilter(settings.midi);
        self.recallWidgets();
        return self;
    }

    /// Leaves the engine's graphs alone: stop the backend, then `Engine.releaseGraphs`.
    pub fn deinit(self: *App) void {
        self.cursors.deinit();
        // A clean close: what wasn't saved was given up.
        if (self.running) {
            self.running = false;
            self.dropAutosave();
            self.writeState();
        }
        if (self.autosave_of) |of| self.gpa.free(of);
        if (self.render) |job| {
            job.cancel.store(true, .monotonic);
            job.deinit();
        }
        self.loader.deinit();
        self.browser.deinit();
        self.piano.deinit(self.gpa);
        self.playlist.deinit(self.gpa);
        self.history.deinit();
        self.dialog.deinit(self.gpa);
        if (self.project_path) |path| self.gpa.free(path);
        self.folders_arena.deinit();
        self.midi_arena.deinit();
        // The windows first: their editors go before their plugins can.
        self.plugin_windows.deinit();
        self.plugins.deinit();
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
        self.followRender();
        // A project whose "Opening" has been on the screen for a frame opens now.
        if (self.dialog == .loading and self.dialog.loading.drawn) {
            const loading = self.dialog.loading;
            self.dialog.deinit(self.gpa);
            self.openProject(loading.path());
            // A restored autosave becomes the project it was of, with its changes unsaved.
            if (loading.restore and self.project_path != null) {
                self.gpa.free(self.project_path.?);
                self.project_path = if (loading.restore_len > 0) self.gpa.dupe(u8, loading.restore_buffer[0..loading.restore_len]) catch null else null;
                self.history.saved = std.math.maxInt(u64);
                self.writeState();
            }
        }
        self.takeLoads();
        if (self.dialog == .settings) self.dialog.settings.layOut(&self.midi_devices);
        // A menu or dialog that was up as the frame began takes the keys and the mouse.
        const modal = self.dialog != .none;
        if (!modal) self.keys();
        self.typingKeys(modal);
        const dock = dock_zig.Layout.init(width, height);
        const area = desktopArea(width, height);
        self.area = area;
        self.desktop.keepTidy(area);
        // A plugin's editor sizes its widget.
        for (&self.effects, 0..) |*shown, i| shown.fit(self, .effect(i));
        const over_dock = rl.checkCollisionPointRec(input.mouse, dock.area);
        // Only the topmost thing under the mouse reacts. A held widget keeps it.
        const under: ?WindowId = if (modal)
            null
        else if (self.desktop.grab) |grab|
            grab.id
        else if (over_dock)
            null
        else
            self.desktop.topAt(input.mouse, area);
        ui.pointer = if (modal)
            if (rl.checkCollisionPointRec(input.mouse, self.overlayRect(dock, width, height))) .overlay else .none
        else if (under) |id|
            .{ .window = id }
        else if (over_dock)
            .dock
        else
            .none;
        if (!modal) self.desktop.update(ui, area, under);

        rl.clearBackground(theme.color.ground);
        var action: browser_zig.Action = .none;
        for (self.desktop.order) |id| {
            if (!self.desktop.isOpen(id)) continue;
            const rect = self.desktop.rect(id, area);
            ui.layer = .{ .window = id };
            // A plugin widget names its plugin itself.
            const title = if (id.effectIndex() != null) "" else id.title();
            if (window.frame(ui, rect, title, !id.fixed())) self.desktop.close(id);
            const content = window.content(rect);
            switch (id) {
                .browser, .mixer => {
                    ui.pushClip(content);
                    defer ui.popClip();
                    switch (id) {
                        .browser => action = self.browser.frame(ui, content),
                        else => self.mixer.frame(self, content),
                    }
                },
                // These put controls in their title bar too, and clip their own parts.
                .channels => self.channels.frame(self, rect),
                .playlist => self.playlist.frame(self, rect),
                .piano => self.piano.frame(self, rect),
                else => self.effects[id.effectIndex().?].frame(self, rect, id),
            }
            if (self.desktop.resizable(id)) window.grip(ui, rect, if (self.desktop.grab) |grab| grab.id == id else false);
        }
        ui.layer = .dock;
        self.dock.frame(self, dock);
        ui.layer = .none;

        self.browserAction(action, area);
        if (self.takePick(.color)) |n| self.setColor(n);
        if (self.takePick(.browser_file)) |n| self.browserItem(@fromBackingInt(@intCast(n)));
        self.drawDrag();
        self.drawMessage(width, dock.area.y);
        self.overlay(modal, dock, width, height);
        ui.drawTooltip(width, height);

        self.settle();
        self.autosave();
        self.flush();
        self.plugin_windows.update(self, input.left_pressed or input.right_pressed);
        // A plugin list that is open picks by index: the new list waits for it to close.
        if (self.dialog != .dropdown) self.plugins.poll();
        self.passPluginEdits();
        self.rememberWidgets();
        self.cursors.show(ui.cursor);
        ui.end();
    }

    // The project and its history.

    pub fn projectName(self: *const App) []const u8 {
        const path = self.project_path orelse return "Untitled";
        return std.fs.path.stem(path);
    }

    /// Whether there are changes that haven't been saved.
    pub fn unsaved(self: *const App) bool {
        if (self.history.present.id != self.history.saved or self.plugins_edited) return true;
        // Only an edit still under way needs the long comparison.
        return self.edited and !self.history.present.project.sameContent(self.project);
    }

    /// Opens a dropdown's list; what is picked comes back through `takePick`.
    pub fn openDropdown(self: *App, list: dropdown.List) void {
        self.dialog.deinit(self.gpa);
        self.dialog = .{ .dropdown = list };
        self.picked = null;
    }

    /// Whether `owner`'s list is up.
    pub fn dropdownOpen(self: *const App, owner: dropdown.Owner) bool {
        return switch (self.dialog) {
            .dropdown => |*list| list.owner == owner,
            else => false,
        };
    }

    /// The item picked from `owner`'s list, once.
    pub fn takePick(self: *App, owner: dropdown.Owner) ?usize {
        const picked = self.picked orelse return null;
        if (picked.owner != owner) return null;
        self.picked = null;
        return picked.index;
    }

    pub fn openMenu(self: *App) void {
        self.dialog.deinit(self.gpa);
        self.dialog = .menu;
    }

    /// Asks about unsaved changes first, then does `action`.
    pub fn request(self: *App, action: dialogs.Action) void {
        self.record();
        self.dialog.deinit(self.gpa);
        if (self.unsaved()) self.dialog = .{ .unsaved = action } else self.perform(action);
    }

    pub fn newProject(self: *App) void {
        var fresh = Project.init(self.gpa) catch |err| return self.fail("Can't start a project: {s}", .{@errorName(err)});
        self.replaceProject(&fresh, null);
    }

    /// Opens the project at `path`; its samples load in the background.
    pub fn openProject(self: *App, path: []const u8) void {
        var loaded = core.project_file.load(self.gpa, self.io, path, self.settings.home) catch |err| {
            return self.fail("Can't open {s}: {s}", .{ std.fs.path.basename(path), @errorName(err) });
        };
        self.replaceProject(&loaded, path);
        self.placeWidgets();
        self.makePlugins();
        for (self.project.channels.items, 0..) |channel, i| {
            if (channel.plugin != null) continue;
            // One load serves every channel using the file.
            const asked = for (self.project.channels.items[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.path, channel.path)) break true;
            } else false;
            if (!asked) self.loader.request(channel.path, .restore) catch |err| {
                self.fail("Can't load {s}: {s}", .{ channel.name, @errorName(err) });
            };
        }
    }

    /// Saves to `path`, which becomes the project's file. Says whether it worked.
    pub fn saveProject(self: *App, path: []const u8) bool {
        self.record();
        self.keepWidgets();
        const owned = self.gpa.dupe(u8, path) catch return false;
        core.project_file.save(self.gpa, self.io, self.project, owned, self.settings.home) catch |err| {
            self.fail("Can't save {s}: {s}", .{ std.fs.path.basename(owned), @errorName(err) });
            self.gpa.free(owned);
            return false;
        };
        if (self.project_path) |old| self.gpa.free(old);
        self.project_path = owned;
        self.history.markSaved();
        self.plugins_edited = false;
        self.dropAutosave();
        self.writeState();
        self.notify("Saved {s}", .{self.projectName()});
        return true;
    }

    pub fn undo(self: *App) void {
        const done = self.history.undo(self.project) catch |err| return self.fail("Can't undo: {s}", .{@errorName(err)});
        if (done) self.restored() else self.notify("Nothing to undo", .{});
    }

    pub fn redo(self: *App) void {
        const done = self.history.redo(self.project) catch |err| return self.fail("Can't redo: {s}", .{@errorName(err)});
        if (done) self.restored() else self.notify("Nothing to redo", .{});
    }

    /// Saves to the project's file, or asks for a name; then does `then`.
    fn saveCommand(self: *App, then: ?dialogs.Action) void {
        const path = self.project_path orelse return self.askName(then);
        // Not the field itself: saving frees and replaces it.
        if (self.saveProject(path)) if (then) |action| self.perform(action);
    }

    fn askName(self: *App, then: ?dialogs.Action) void {
        const folder = self.projectsFolder() orelse return;
        self.dialog.deinit(self.gpa);
        self.dialog = .{ .save_as = .{ .folder = folder, .then = then } };
        if (self.project_path != null) self.dialog.save_as.name.set(self.projectName());
        self.ui.focus = .{ .kind = .name };
    }

    fn perform(self: *App, action: dialogs.Action) void {
        switch (action) {
            .new => self.newProject(),
            .open => {
                const folder = self.projectsFolder() orelse return;
                defer self.gpa.free(folder);
                self.dialog.deinit(self.gpa);
                const open = dialogs.Open.init(self.gpa, self.io, folder) catch |err| {
                    return self.fail("Can't list projects: {s}", .{@errorName(err)});
                };
                self.dialog = .{ .open = open };
                self.ui.focus = .{ .kind = .name };
            },
            .quit => self.quit = true,
        }
    }

    /// Owned by the caller.
    fn projectsFolder(self: *App) ?[]u8 {
        switch (self.settings.projects) {
            .folder => |folder| return self.gpa.dupe(u8, folder) catch null,
            .config => |path| {
                var config = core.config.Config.load(self.gpa, self.io, path, self.settings.home) catch |err| {
                    self.fail("Can't read {s}: {s}", .{ path, @errorName(err) });
                    return null;
                };
                defer config.deinit();
                return self.gpa.dupe(u8, config.projects) catch null;
            },
        }
    }

    /// Takes over `next`, leaving it empty.
    fn replaceProject(self: *App, next: *Project, path: ?[]const u8) void {
        const owned = if (path) |p| self.gpa.dupe(u8, p) catch null else null;
        self.history.reset(next) catch |err| {
            self.fail("Can't open the project: {s}", .{@errorName(err)});
            next.deinit();
            if (owned) |p| self.gpa.free(p);
            return;
        };
        self.send(.stop);
        self.loader.forget();
        self.piano.release(self);
        self.project.deinit();
        self.project.* = next.*;
        if (self.project_path) |old| self.gpa.free(old);
        self.project_path = owned;
        self.writeState();
        self.plugins_edited = false;
        self.selected = null;
        self.piano.reset();
        self.playlist.reset();
        self.channels = .{};
        self.pending_audition = null;
        self.pending_seek = null;
        self.edited = false;
        self.dirty = true;
    }

    /// Settles the view on a project undo or redo has changed.
    fn restored(self: *App) void {
        self.piano.release(self);
        self.playlist.drag = null;
        if (self.selected) |i| {
            if (i >= self.project.channels.items.len) self.selected = null;
        }
        self.edited = false;
        self.dirty = true;
    }

    /// Notes that the project may have changed.
    pub fn touch(self: *App) void {
        self.edited = true;
        self.edit_time = self.ui.input.time;
        self.edit_by_wheel = self.ui.input.wheel != 0;
    }

    /// Records an edit once it is complete: the buttons are up, and a turning wheel has stopped.
    fn settle(self: *App) void {
        if (self.dirty) self.touch();
        const in = self.ui.input;
        if (!self.edited or in.left_down or in.right_down) return;
        if (self.edit_by_wheel and in.time - self.edit_time < theme.feel.wheel_settle_seconds) return;
        self.record();
    }

    fn record(self: *App) void {
        self.history.commit(self.project) catch |err| self.fail("Can't remember that edit: {s}", .{@errorName(err)});
        self.edited = false;
    }

    // Menus and dialogs.

    fn overlayRect(self: *const App, dock: dock_zig.Layout, width: f32, height: f32) Rect {
        return switch (self.dialog) {
            .menu => dialogs.menu(dock.area),
            .dropdown => |*list| list.rect(width, height),
            .help => dialogs.helpCard(width, height),
            .render => |*render| dialogs.renderCard(render.phase, width, height),
            .settings => |*settings| settings_dialog.card(settings.contentHeight(), width, height),
            else => dialogs.card(self.dialog, width, height),
        };
    }

    /// Draws the menu or dialog and acts on the choice made. One opened this frame doesn't react
    /// until the next.
    fn overlay(self: *App, modal: bool, dock: dock_zig.Layout, width: f32, height: f32) void {
        if (self.dialog == .none) return;
        const ui = &self.ui;
        const area = self.overlayRect(dock, width, height);
        if (self.dialog != .menu and self.dialog != .dropdown) {
            paint.fill(.{ .x = 0, .y = 0, .width = width, .height = height }, paint.faded(theme.color.ground, theme.dialog.dim));
        }
        // Anything said about widgets below doesn't apply now.
        ui.tooltip_len = 0;
        // The mouse is only on this layer once the frame has begun with it up.
        ui.layer = .overlay;
        defer ui.layer = .none;
        const choice: dialogs.Choice = switch (self.dialog) {
            .none => unreachable,
            .menu => blk: {
                const picked = dialogs.drawMenu(ui, area, self.history.past.items.len > 0 or self.unsavedEdit(), self.history.future.items.len > 0, self.settings.config_path != null);
                if (picked != .none or !modal) break :blk picked;
                const outside = ui.input.left_pressed and !rl.checkCollisionPointRec(ui.input.mouse, area);
                break :blk if (outside or ui.input.escape) .close else .none;
            },
            .dropdown => |*list| blk: {
                if (list.draw(ui, area)) |n| if (modal) break :blk .{ .pick = n };
                const outside = (ui.input.left_pressed or ui.input.right_pressed) and !rl.checkCollisionPointRec(ui.input.mouse, area);
                break :blk if (modal and (outside or ui.input.escape)) .close else .none;
            },
            .help => if (modal) dialogs.drawHelp(ui, area) else .none,
            .unsaved => |action| dialogs.drawUnsaved(ui, area, action, self.projectName()),
            .save_as => |*save| if (modal) dialogs.drawSaveAs(ui, self.io, area, save) else .none,
            .open => |*open| if (modal) dialogs.drawOpen(ui, area, open) else .none,
            .render => |*render| if (modal) dialogs.drawRender(ui, self.io, area, render) else .none,
            .loading => |*loading| blk: {
                dialogs.drawLoading(ui, area, loading);
                break :blk .none;
            },
            .recover => |*recover| if (modal) dialogs.drawRecover(ui, area, recover) else .none,
            .settings => |*settings| blk: {
                const change = settings_dialog.draw(ui, self.io, area, settings, .{
                    .devices = &self.midi_devices,
                    .plugins_found = self.plugins.offers.items.len,
                    .scanning = self.plugins.scanner != null,
                    .suggested_threads = core.Workers.suggested(),
                });
                if (modal) self.applySettings(change);
                break :blk .none;
            },
        };
        self.choose(choice);
    }

    fn unsavedEdit(self: *const App) bool {
        return self.edited and !self.history.present.project.sameContent(self.project);
    }

    fn choose(self: *App, choice: dialogs.Choice) void {
        switch (choice) {
            .none => {},
            .close => self.dialog.deinit(self.gpa),
            .menu => |item| {
                self.dialog.deinit(self.gpa);
                self.shortcut(switch (item) {
                    .new => .new,
                    .open => .open,
                    .save => .save,
                    .save_as => .save_as,
                    .render => .render,
                    .settings => .settings,
                    .undo => .undo,
                    .redo => .redo,
                    .arrange => .arrange,
                    .help => .help,
                });
            },
            // The paths live in the dialog: use them before closing it.
            .save => |path| {
                const then = self.dialog.save_as.then;
                if (!self.saveProject(path)) return;
                self.dialog.deinit(self.gpa);
                if (then) |action| self.perform(action);
            },
            .open => |path| {
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const kept = buffer[0..path.len];
                @memcpy(kept, path);
                self.dialog.deinit(self.gpa);
                self.openLater(kept);
            },
            .pick => |n| {
                self.picked = .{ .owner = self.dialog.dropdown.owner, .index = n };
                self.dialog.deinit(self.gpa);
            },
            .save_first => |action| {
                self.dialog.deinit(self.gpa);
                self.saveCommand(action);
            },
            .discard => |action| {
                self.dialog.deinit(self.gpa);
                self.perform(action);
            },
            .render => self.startRender(),
            .cancel_render => self.cancelRender(),
            .restore => {
                const recover = self.dialog.recover;
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const path = self.autosavePath(&buffer) orelse return self.dialog.deinit(self.gpa);
                self.openLater(path);
                if (self.dialog != .loading) return;
                const loading = &self.dialog.loading;
                loading.restore = true;
                loading.restore_len = recover.of_len;
                @memcpy(loading.restore_buffer[0..recover.of_len], recover.of());
            },
            .discard_autosave => {
                self.dialog.deinit(self.gpa);
                self.dropAutosave();
                _ = self.reopenLastLater();
            },
        }
    }

    // Settings.

    pub fn openSettings(self: *App) void {
        const path = self.settings.config_path orelse return;
        const opened = settings_dialog.SettingsDialog.init(self.gpa, self.io, path, self.settings.home) catch |err| {
            return self.fail("Can't read {s}: {s}", .{ path, @errorName(err) });
        };
        self.dialog.deinit(self.gpa);
        self.dialog = .{ .settings = opened };
        self.dialog.settings.layOut(&self.midi_devices);
    }

    /// Takes in what Settings changed and wrote; the rest waits for the next start.
    fn applySettings(self: *App, change: settings_dialog.Change) void {
        switch (change) {
            .none, .written => {},
            .close => self.dialog.deinit(self.gpa),
            .library => self.browser.reloadLibrary(),
            .rescan => self.rescanPlugins(),
            .plugins => {
                const file = self.dialog.settings.file;
                var arena: std.heap.ArenaAllocator = .init(self.gpa);
                defer arena.deinit();
                const folders = arena.allocator().alloc([]const u8, file.plugins.len) catch return;
                for (folders, file.plugins) |*out, entry| out.* = core.config.expand(arena.allocator(), entry, self.settings.home) catch return;
                self.setPluginFolders(folders) catch |err| return self.fail("Can't change the plugin folders: {s}", .{@errorName(err)});
                self.rescanPlugins();
            },
            .midi => self.setMidiFilter(self.dialog.settings.file.midi) catch |err| {
                self.fail("Can't change the MIDI inputs: {s}", .{@errorName(err)});
            },
        }
    }

    /// The standard folders and `extra`, which is copied.
    fn setPluginFolders(self: *App, extra: []const []const u8) !void {
        var next: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer next.deinit();
        const a = next.allocator();
        const all = try a.alloc([]const u8, self.settings.plugins.len + extra.len);
        for (all[0..self.settings.plugins.len], self.settings.plugins) |*out, folder| out.* = try a.dupe(u8, folder);
        for (all[self.settings.plugins.len..], extra) |*out, folder| out.* = try a.dupe(u8, folder);
        self.folders_arena.deinit();
        self.folders_arena = next;
        self.plugin_folders = all;
    }

    /// Copies `filter`; the backend connects by it from the next frame.
    fn setMidiFilter(self: *App, filter: ?[]const []const u8) !void {
        var next: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer next.deinit();
        const copy: ?[]const []const u8 = if (filter) |entries| blk: {
            const a = next.allocator();
            const out = try a.alloc([]const u8, entries.len);
            for (out, entries) |*to, from| to.* = try a.dupe(u8, from);
            break :blk out;
        } else null;
        self.midi_arena.deinit();
        self.midi_arena = next;
        self.midi_filter = copy;
        self.midi_changed = true;
    }

    // Autosave and crash recovery.

    /// Notes in the state file that toonbank runs. If the last run didn't close properly and
    /// left an autosave, it is kept, and with `offer` the user is asked about it. Says whether
    /// they are.
    pub fn startSession(self: *App, offer: bool) bool {
        self.running = true;
        defer self.writeState();
        const state_path = self.settings.state_path orelse return false;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const last = core.state.load(arena.allocator(), self.io, state_path) orelse return false;
        if (!last.running or !last.autosaved) return false;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.autosavePath(&buffer) orelse return false;
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return false;
        // Kept until the user chooses, should this run end badly too.
        self.autosaved = true;
        if (last.autosave_of) |of| self.autosave_of = self.gpa.dupe(u8, of) catch null;
        if (!offer) return false;
        var recover: dialogs.Recover = .{};
        if (last.autosave_of) |of| if (of.len <= recover.of_buffer.len) {
            @memcpy(recover.of_buffer[0..of.len], of);
            recover.of_len = of.len;
        };
        const now = std.Io.Clock.real.now(self.io).nanoseconds;
        const age: i96 = @max(0, now - stat.mtime.nanoseconds);
        recover.minutes = @intCast(@divFloor(age, 60 * std.time.ns_per_s));
        self.dialog.deinit(self.gpa);
        self.dialog = .{ .recover = recover };
        return true;
    }

    fn autosavePath(self: *const App, buffer: []u8) ?[]const u8 {
        const state_path = self.settings.state_path orelse return null;
        return std.fmt.bufPrint(buffer, "{s}/{s}", .{ std.fs.path.dirname(state_path) orelse ".", core.state.autosave_name }) catch null;
    }

    /// Every `autosave_seconds`, copies unsaved changes to the autosave.
    fn autosave(self: *App) void {
        if (!self.running) return;
        const now = self.ui.input.time;
        if (now - self.autosave_time < core.state.autosave_seconds) return;
        self.autosave_time = now;
        switch (self.dialog) {
            .render, .loading, .recover => return,
            else => {},
        }
        if (self.render != null or !self.unsaved()) return;
        if (self.autosaved_id == self.history.present.id and !self.plugins_edited) return;
        self.writeAutosave();
    }

    /// Copies the project as it is to the autosave, now.
    /// Notes in the project where its widgets are, for the file.
    fn keepWidgets(self: *App) void {
        var places: std.EnumArray(core.project.Widget, core.project.WidgetPlace) = .initFill(.{});
        inline for (comptime std.enums.values(core.project.Widget)) |widget| {
            const at = self.desktop.windows.get(@field(WindowId, @tagName(widget)));
            // Laid out by themselves, they will be again wherever the project opens.
            places.set(widget, .{ .open = at.open, .at = if (self.desktop.tidy) null else if (at.placed) |r| .{ r.x, r.y, r.width, r.height } else null });
        }
        self.project.widgets = places;
    }

    /// Puts the widgets where the opened project's file had them.
    fn placeWidgets(self: *App) void {
        const places = self.project.widgets orelse return;
        inline for (comptime std.enums.values(core.project.Widget)) |widget| {
            const id = @field(WindowId, @tagName(widget));
            const place = places.get(widget);
            if (place.open != self.desktop.isOpen(id)) self.desktop.toggle(id);
            self.desktop.windows.getPtr(id).placed = if (place.at) |at| .{ .x = at[0], .y = at[1], .width = at[2], .height = at[3] } else null;
            // Put somewhere by hand when it was saved: left there.
            if (place.at != null) self.desktop.tidy = false;
        }
    }

    pub fn writeAutosave(self: *App) void {
        self.keepWidgets();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = self.autosavePath(&buffer) orelse return;
        core.project_file.save(self.gpa, self.io, self.project, path, self.settings.home) catch |err| {
            return std.log.warn("can't autosave to {s}: {s}", .{ path, @errorName(err) });
        };
        self.autosaved = true;
        self.autosaved_id = self.history.present.id;
        if (self.autosave_of) |of| self.gpa.free(of);
        self.autosave_of = if (self.project_path) |p| self.gpa.dupe(u8, p) catch null else null;
        self.writeState();
    }

    /// Throws the autosave away: its changes were saved, or given up.
    fn dropAutosave(self: *App) void {
        if (!self.autosaved) return;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        if (self.autosavePath(&buffer)) |path| std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
        self.autosaved = false;
        self.autosaved_id = null;
        if (self.autosave_of) |of| self.gpa.free(of);
        self.autosave_of = null;
        self.writeState();
    }

    // Rendering to WAV.

    /// Asks what to render, and where.
    pub fn askRender(self: *App) void {
        const projects = self.projectsFolder() orelse return;
        defer self.gpa.free(projects);
        const folder = std.fs.path.join(self.gpa, &.{ projects, "Renders" }) catch return;
        const project = self.project;
        const seconds_per_tick = 60 / (project.bpm * core.time.ppq);
        self.dialog.deinit(self.gpa);
        self.dialog = .{ .render = .{
            .folder = folder,
            .mode = project.mode,
            .pattern = project.current,
            .pattern_name = project.currentPattern().name,
            .song_seconds = @as(f64, @floatFromInt(project.songLength())) * seconds_per_tick,
            .pattern_seconds = @as(f64, @floatFromInt(project.currentPattern().length())) * seconds_per_tick,
            .bpm = project.bpm,
            .sample_rate = self.engine.sample_rate,
        } };
        self.dialog.render.name.set(self.projectName());
        self.ui.focus = .{ .kind = .name };
    }

    /// Stops playback and holds the engine: the render plays the same plugins.
    fn startRender(self: *App) void {
        self.send(.hold);
        self.render_waiting = true;
        self.dialog.render.phase = .rendering;
        self.dialog.render.progress = 0;
    }

    fn cancelRender(self: *App) void {
        if (self.render) |job| {
            // Its end is seen by `followRender`.
            job.cancel.store(true, .monotonic);
            return;
        }
        if (self.render_waiting) {
            self.render_waiting = false;
            self.send(.unhold);
        }
        self.dialog.deinit(self.gpa);
    }

    /// Starts the render once the engine holds.
    fn beginRender(self: *App) void {
        if (!self.render_waiting) return;
        self.render_waiting = false;
        if (self.dialog != .render) return self.send(.unhold);
        const dialog = &self.dialog.render;
        // From silence, as if the song had never played.
        self.resetPlugins();
        self.render = core.offline.Export.start(self.gpa, self.io, self.project, dialog.mode, self.engine.sample_rate, dialog.path(), .{
            .format = dialog.format,
            .ring_out = dialog.ring_out,
            .threads = core.Workers.suggested(),
        }) catch |err| {
            dialog.phase = .failed;
            dialog.failure = err;
            self.send(.unhold);
            return;
        };
    }

    /// Shows how far the render is and, once it is done, what came of it.
    fn followRender(self: *App) void {
        const job = self.render orelse return;
        const shown = if (self.dialog == .render) &self.dialog.render else null;
        if (shown) |dialog| dialog.progress = job.progress();
        if (!job.done()) return;
        const rate: f64 = @floatFromInt(job.sample_rate);
        const result = job.result;
        const seconds = @as(f64, @floatFromInt(job.length + job.tail)) / rate;
        const tail_seconds = @as(f64, @floatFromInt(job.tail)) / rate;
        const peak = job.peak;
        job.deinit();
        self.render = null;
        // What the render left in them mustn't sound when playback starts again.
        self.resetPlugins();
        self.send(.unhold);
        const dialog = shown orelse return;
        if (result) |_| {
            dialog.phase = .done;
            dialog.seconds = seconds;
            dialog.tail_seconds = tail_seconds;
            dialog.peak = peak;
        } else |err| switch (err) {
            error.Canceled => self.dialog.deinit(self.gpa),
            else => {
                dialog.phase = .failed;
                dialog.failure = err;
            },
        }
    }

    /// Every plugin of the project forgets what it played. Only while the engine holds.
    fn resetPlugins(self: *App) void {
        for (self.project.channels.items) |channel| {
            if (channel.plugin) |plugin| if (plugin.instance) |instance| instance.reset();
        }
        for (self.project.effects) |slots| for (slots) |settings| {
            if (settings.plugin) |plugin| if (plugin.instance) |instance| instance.reset();
        };
    }

    fn shortcut(self: *App, which: input_zig.Command) void {
        switch (which) {
            .new => self.request(.new),
            .open => self.request(.open),
            .save => self.saveCommand(null),
            .save_as => self.askName(null),
            .render => self.askRender(),
            .settings => self.openSettings(),
            .undo => self.undo(),
            .redo => self.redo(),
            .help => {
                self.dialog.deinit(self.gpa);
                self.dialog = .help;
            },
            .arrange => self.desktop.arrange(self.area),
            // Editing belongs to the piano roll or the playlist while it is in front.
            .select_all, .cut, .copy, .paste, .duplicate, .glue, .split => if (self.ui.focus.kind == .none) switch (self.desktop.front() orelse return) {
                .piano => self.piano.command(self, which),
                .playlist => self.playlist.command(self, which),
                else => {},
            },
        }
    }

    // Which widgets were open.

    fn openWidgets(self: *const App) u16 {
        var bits: u16 = 0;
        for (std.enums.values(WindowId)) |id| {
            if (id.remembered() and self.desktop.isOpen(id)) bits |= @as(u16, 1) << @backingInt(id);
        }
        return bits;
    }

    /// Reopens the floating widgets that were open last time. The browser always opens.
    fn recallWidgets(self: *App) void {
        defer self.remembered = self.openWidgets();
        const path = self.settings.state_path orelse return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const state = core.state.load(arena.allocator(), self.io, path) orelse return;
        self.typing = state.typing;
        for (std.enums.values(WindowId)) |id| {
            if (id.fixed() or !id.remembered()) continue;
            const was = for (state.open) |name| {
                if (std.mem.eql(u8, name, @tagName(id))) break true;
            } else false;
            if (was != self.desktop.isOpen(id)) self.desktop.toggle(id);
        }
    }

    /// Opens the project at `path` after a frame that says so: opening holds the window while
    /// the plugins start.
    pub fn openLater(self: *App, path: []const u8) void {
        self.dialog.deinit(self.gpa);
        var loading: dialogs.Loading = .{};
        if (path.len > loading.path_buffer.len) return self.fail("That path is too long", .{});
        @memcpy(loading.path_buffer[0..path.len], path);
        loading.path_len = path.len;
        self.dialog = .{ .loading = loading };
    }

    /// The project that was open last time, if its file is still there, opened after a frame
    /// that says so. Says whether there is one.
    pub fn reopenLastLater(self: *App) bool {
        const path = self.settings.state_path orelse return false;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const state = core.state.load(arena.allocator(), self.io, path) orelse return false;
        const last = state.project orelse return false;
        std.Io.Dir.cwd().access(self.io, last, .{}) catch return false;
        self.openLater(last);
        return true;
    }

    /// Opens the project that was open last time, if its file is still there. Says whether it did.
    pub fn reopenLast(self: *App) bool {
        const path = self.settings.state_path orelse return false;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const state = core.state.load(arena.allocator(), self.io, path) orelse return false;
        const last = state.project orelse return false;
        std.Io.Dir.cwd().access(self.io, last, .{}) catch return false;
        self.openProject(last);
        return self.project_path != null;
    }

    fn rememberWidgets(self: *App) void {
        const now = self.openWidgets();
        if (now == self.remembered) return;
        self.remembered = now;
        self.writeState();
    }

    fn writeState(self: *App) void {
        const path = self.settings.state_path orelse return;
        var names: [std.enums.values(WindowId).len][]const u8 = undefined;
        var count: usize = 0;
        for (std.enums.values(WindowId)) |id| {
            if (!id.remembered() or !self.desktop.isOpen(id)) continue;
            names[count] = @tagName(id);
            count += 1;
        }
        core.state.save(self.gpa, self.io, path, .{
            .open = names[0..count],
            .project = self.project_path,
            .running = self.running,
            .autosaved = self.autosaved,
            .autosave_of = self.autosave_of,
            .typing = self.typing,
        }) catch |err| {
            std.log.warn("can't write {s}: {s}", .{ path, @errorName(err) });
        };
    }

    /// Changes an insert's fader, pan or mute without a new graph.
    pub fn setInsert(self: *App, index: usize, params: InsertParams) void {
        self.project.inserts[index] = params;
        self.touch();
        self.sendOrRebuild(.{ .set_insert = .{ .index = @intCast(index), .params = params } });
    }

    /// Changes a send's level without a new graph.
    pub fn setSend(self: *App, insert: usize, which: usize, level: f32) void {
        self.project.routes[insert].sends[which].level = level;
        self.touch();
        self.sendOrRebuild(.{ .set_send = .{ .insert = @intCast(insert), .send = @intCast(which), .level = level } });
    }

    pub fn addSend(self: *App, insert: usize, target: u8) void {
        if (self.project.addSend(insert, target)) self.dirty = true;
    }

    pub fn removeSend(self: *App, insert: usize, which: usize) void {
        self.project.removeSend(insert, which);
        self.dirty = true;
    }

    /// Changes an effect's knobs or switch without a new graph.
    pub fn setEffect(self: *App, insert: usize, slot: usize, settings: core.effect.Settings) void {
        self.project.effects[insert][slot] = settings;
        self.touch();
        self.sendOrRebuild(.{ .set_effect = .{ .insert = @intCast(insert), .slot = @intCast(slot), .settings = settings } });
    }

    /// Shows an effect's knobs in the effect widget, on top.
    pub fn openEffect(self: *App, insert: usize, slot: usize) void {
        self.showPlugin(.{ .target = .{ .insert = insert, .slot = slot } });
    }

    /// Shows a plugin in a widget of its own, on top: the one that shows it already, else a
    /// closed one, else the one furthest back.
    fn showPlugin(self: *App, wanted: Effect) void {
        const index = for (self.effects, 0..) |shown, i| {
            if (self.desktop.isOpen(.effect(i)) and shown.same(wanted)) return self.desktop.raise(.effect(i));
        } else for (0..self.effects.len) |i| {
            if (!self.desktop.isOpen(.effect(i))) break i;
        } else for (self.desktop.order) |id| {
            if (id.effectIndex()) |i| break i;
        } else unreachable;
        self.effects[index] = wanted;
        const id: WindowId = .effect(index);
        if (self.desktop.isOpen(id)) self.desktop.raise(id) else self.desktop.toggle(id);
    }

    /// Whether a plugin widget shows the effect in `slot` of `insert`.
    pub fn showsEffect(self: *const App, insert: usize, slot: usize) bool {
        for (self.effects, 0..) |shown, i| {
            if (!self.desktop.isOpen(.effect(i))) continue;
            const at = shown.valid(self) orelse continue;
            if (at.insert == insert and at.slot == slot) return true;
        }
        return false;
    }

    /// The plugin widget in front of the others, if one is open.
    pub fn frontEffect(self: *const App) ?WindowId {
        var i: usize = self.desktop.order.len;
        while (i > 0) {
            i -= 1;
            const id = self.desktop.order[i];
            if (id.effectIndex() != null and self.desktop.isOpen(id)) return id;
        }
        return null;
    }

    /// Lists the plugins in the plugin folders, the first time it is asked: in the background,
    /// each described in a process of its own (see `core.plugin.Host.describer`).
    /// Opens every plugin file again, in the background.
    pub fn rescanPlugins(self: *App) void {
        self.plugins.rescan(self.io, self.plugin_folders);
    }

    pub fn scanPlugins(self: *App) void {
        self.plugins.startScan(self.io, self.plugin_folders);
    }

    /// Puts the plugin `offer` names in the insert's first empty slot.
    pub fn addPluginEffect(self: *App, insert: usize, offer: core.plugin.Offer) void {
        const plugin = core.plugin.Plugin.create(self.gpa, offer.bundle, offer.class.cid, offer.class.label()) catch |err| {
            return self.fail("Can't add {s}: {s}", .{ offer.class.label(), @errorName(err) });
        };
        self.plugins.instantiate(plugin, @floatFromInt(self.engine.sample_rate)) catch |err| {
            plugin.release(self.gpa);
            return self.fail("Can't start {s}: {s}", .{ offer.class.label(), @errorName(err) });
        };
        if (self.project.addPlugin(insert, plugin)) self.dirty = true;
    }

    /// Passes the edits made in plugins' own windows to their processors.
    fn passPluginEdits(self: *App) void {
        for (self.project.channels.items) |channel| {
            const instance = (channel.plugin orelse continue).instance orelse continue;
            if (instance.takeDirty()) self.plugins_edited = true;
            for (instance.takeEdits()) |e| {
                self.send(.{ .set_instrument_param = .{ .slot = channel.slot, .id = e.id, .value = e.value } });
                self.plugins_edited = true;
            }
        }
        for (self.project.effects, 0..) |slots, i| for (slots, 0..) |settings, k| {
            const instance = (settings.plugin orelse continue).instance orelse continue;
            if (instance.takeDirty()) self.plugins_edited = true;
            for (instance.takeEdits()) |e| {
                self.send(.{ .set_plugin_param = .{ .insert = @intCast(i), .slot = @intCast(k), .id = e.id, .value = e.value } });
                self.plugins_edited = true;
            }
        };
    }

    /// Whether `plugin` plays in the project: a plugin's window closes once it doesn't.
    pub fn has(self: *const App, plugin: *const core.plugin.Plugin) bool {
        for (self.project.channels.items) |channel| if (channel.plugin == plugin) return true;
        for (self.project.effects) |slots| for (slots) |settings| if (settings.plugin == plugin) return true;
        return false;
    }

    /// Whether something lies over `area` of widget `id`: a widget in front of it, or a menu or
    /// dialog. A plugin's editor there must not be shown then, as it would lie over them.
    pub fn covers(self: *const App, id: WindowId, area: Rect) bool {
        if (self.dialog != .none) return true;
        const at = std.mem.findScalar(WindowId, &self.desktop.order, id) orelse return false;
        for (self.desktop.order[at + 1 ..]) |other| {
            if (!self.desktop.isOpen(other)) continue;
            if (rl.checkCollisionRecs(self.desktop.rect(other, self.area), area)) return true;
        }
        return false;
    }

    /// Starts the project's plugins that aren't running; one that can't stays silent.
    fn makePlugins(self: *App) void {
        for (self.project.channels.items) |channel| {
            const plugin = channel.plugin orelse continue;
            if (plugin.instance != null) continue;
            self.plugins.instantiate(plugin, @floatFromInt(self.engine.sample_rate)) catch |err| {
                self.fail("Can't start {s}: {s}", .{ plugin.name, @errorName(err) });
            };
        }
        for (self.project.effects) |slots| for (slots) |settings| {
            const plugin = settings.plugin orelse continue;
            if (plugin.instance != null) continue;
            self.plugins.instantiate(plugin, @floatFromInt(self.engine.sample_rate)) catch |err| {
                self.fail("Can't start {s}: {s}", .{ plugin.name, @errorName(err) });
            };
        };
    }

    /// Changes a plugin's parameter: its controller now, its processor at the next block. Not
    /// part of the undo history: the plugin keeps it.
    pub fn setPluginParam(self: *App, insert: usize, slot: usize, id: u32, value: f64) void {
        const plugin = self.project.effects[insert][slot].plugin orelse return;
        const instance = plugin.instance orelse return;
        instance.setValue(id, value);
        self.plugins_edited = true;
        self.send(.{ .set_plugin_param = .{ .insert = @intCast(insert), .slot = @intCast(slot), .id = id, .value = value } });
    }

    pub fn removeEffect(self: *App, insert: usize, slot: usize) void {
        self.project.removeEffect(insert, slot);
        self.dirty = true;
    }

    /// Sends a channel into another mixer insert.
    pub fn route(self: *App, index: usize, insert: u8) void {
        const channel = &self.project.channels.items[index];
        if (channel.insert == insert) return;
        channel.insert = insert;
        self.dirty = true;
    }

    /// Changes a channel's knobs without a new graph.
    pub fn setParams(self: *App, index: usize, params: ChannelParams) void {
        const channel = &self.project.channels.items[index];
        channel.params = params;
        self.touch();
        self.sendOrRebuild(.{ .set_params = .{ .slot = channel.slot, .params = params } });
    }

    pub fn setTempo(self: *App, bpm: f64) void {
        self.project.bpm = bpm;
        self.touch();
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
    }

    /// Brings the piano roll forward, on channel `index` if given.
    pub fn openPiano(self: *App, index: ?usize) void {
        if (index) |i| self.selected = i;
        if (self.desktop.isOpen(.piano)) self.desktop.raise(.piano) else self.desktop.toggle(.piano);
    }

    /// Lists the colours `target` can have, at the mouse: the one it has by itself first.
    pub fn pickColor(self: *App, target: ColorTarget) void {
        self.color_target = target;
        var list: dropdown.List = .context(.color, self.ui.input.mouse);
        list.columns = theme.dropdown.color_columns;
        list.swatches = true;
        list.picture = .{ .context = self, .draw = drawSwatch };
        const own: ?u8, const hues: usize = switch (target) {
            .channel => |slot| .{ if (self.project.channelIn(slot)) |i| self.project.channels.items[i].color else null, theme.color.channels.len },
            .pattern => |index| .{ self.project.patterns.items[index].color, theme.color.channels.len + 1 },
        };
        list.current = if (own) |hue| @as(usize, hue) + 1 else 0;
        list.add("Its own", .{});
        for (0..hues) |_| list.add("", .{});
        self.openDropdown(list);
    }

    /// The colour of item `n` of the list `pickColor` opened.
    fn drawSwatch(context: *const anyopaque, n: usize, area: Rect) void {
        const self: *const App = @ptrCast(@alignCast(context));
        const shown = switch (self.color_target) {
            .channel => |slot| theme.channelColor(if (n == 0) slot else n - 1),
            .pattern => |index| theme.patternColor(if (n == 0) index else n - 1),
        };
        paint.rounded(area, theme.radius.small, shown);
    }

    fn setColor(self: *App, n: usize) void {
        const hue: ?u8 = if (n == 0) null else @intCast(n - 1);
        switch (self.color_target) {
            .channel => |slot| self.project.channels.items[self.project.channelIn(slot) orelse return].color = hue,
            .pattern => |index| if (index < self.project.patterns.items.len) {
                self.project.patterns.items[index].color = hue;
            },
        }
        self.touch();
    }

    /// Selects channel `index` and brings the channels forward.
    pub fn showChannel(self: *App, index: usize) void {
        self.selected = index;
        if (self.desktop.isOpen(.channels)) self.desktop.raise(.channels) else self.desktop.toggle(.channels);
    }

    /// Mutes every channel but `index`; if that is how they are already, unmutes them all.
    pub fn soloChannel(self: *App, index: usize) void {
        var soloed = true;
        for (self.project.channels.items, 0..) |channel, i| {
            if (channel.params.muted != (i != index)) soloed = false;
        }
        for (0..self.project.channels.items.len) |i| {
            var params = self.project.channels.items[i].params;
            const muted = !soloed and i != index;
            if (params.muted == muted) continue;
            params.muted = muted;
            self.setParams(i, params);
        }
    }

    /// Adds a copy of sample channel `index` below the rack, and selects it.
    pub fn copyChannel(self: *App, index: usize) void {
        self.selected = self.project.copyChannel(index) catch |err| return self.fail("Can't copy the channel: {s}", .{@errorName(err)});
        self.dirty = true;
    }

    pub fn removeChannel(self: *App, index: usize) void {
        self.project.removeChannel(index);
        self.selected = null;
        self.dirty = true;
    }

    /// The channel the piano roll shows: the selected one, else the first.
    pub fn pianoChannel(self: *const App) ?usize {
        if (self.project.channels.items.len == 0) return null;
        return @min(self.selected orelse 0, self.project.channels.items.len - 1);
    }

    /// Selects a channel and plays its sample; a plugin's channel is only selected, as a held
    /// note of it would sound on.
    pub fn selectAndAudition(self: *App, index: usize) void {
        self.selected = index;
        const channel = self.project.channels.items[index];
        if (channel.plugin == null) self.pending_audition = channel.slot;
    }

    /// Adds a channel played by the plugin instrument `offer` names, and selects it.
    pub fn addInstrumentChannel(self: *App, offer: core.plugin.Offer) void {
        const plugin = core.plugin.Plugin.create(self.gpa, offer.bundle, offer.class.cid, offer.class.label()) catch |err| {
            return self.fail("Can't add {s}: {s}", .{ offer.class.label(), @errorName(err) });
        };
        self.plugins.instantiate(plugin, @floatFromInt(self.engine.sample_rate)) catch |err| {
            plugin.release(self.gpa);
            return self.fail("Can't start {s}: {s}", .{ offer.class.label(), @errorName(err) });
        };
        const index = self.project.addInstrument(plugin) catch |err| {
            return self.fail("Can't add {s}: {s}", .{ offer.class.label(), @errorName(err) });
        };
        self.selected = index;
        self.dirty = true;
    }

    /// Shows a plugin channel's parameters in the effect widget, on top.
    pub fn openInstrument(self: *App, index: usize) void {
        self.showPlugin(.{ .instrument = self.project.channels.items[index].slot });
    }

    /// Changes a parameter of the plugin playing a channel; not part of the undo history.
    pub fn setInstrumentParam(self: *App, slot: u8, id: u32, value: f64) void {
        for (self.project.channels.items) |channel| {
            if (channel.slot != slot) continue;
            const instance = (channel.plugin orelse return).instance orelse return;
            instance.setValue(id, value);
            self.plugins_edited = true;
            self.send(.{ .set_instrument_param = .{ .slot = slot, .id = id, .value = value } });
        }
    }

    pub fn togglePlay(self: *App) void {
        self.send(if (self.playing) .stop else .play);
    }

    pub fn send(self: *App, command: core.messages.Command) void {
        // Only full if the audio thread has stopped taking commands.
        if (!self.engine.commands.push(command)) self.fail("The audio engine isn't responding", .{});
    }

    pub fn fail(self: *App, comptime fmt: []const u8, args: anytype) void {
        self.say(true, fmt, args);
        std.log.warn("{s}", .{self.message_buffer[0..self.message_len]});
    }

    /// Good news, or none: not an error.
    pub fn notify(self: *App, comptime fmt: []const u8, args: anytype) void {
        self.say(false, fmt, args);
    }

    fn say(self: *App, is_error: bool, comptime fmt: []const u8, args: anytype) void {
        const message = text.format(&self.message_buffer, fmt, args);
        self.message_len = message.len;
        self.message_seconds = theme.toast.seconds;
        self.message_is_error = is_error;
    }

    /// For a change the next graph carries too.
    fn sendOrRebuild(self: *App, command: core.messages.Command) void {
        if (!self.engine.commands.push(command)) self.dirty = true;
    }

    fn takeEvents(self: *App) void {
        var peak: [2]f32 = .{ 0, 0 };
        var inserts: [core.graph.insert_count][2]f32 = @splat(.{ 0, 0 });
        while (self.engine.events.pop()) |event| switch (event) {
            .status => |status| {
                self.playing = status.playing;
                self.tick = status.tick;
                for (&peak, status.peak) |*p, x| p.* = @max(p.*, x);
                for (&inserts, status.inserts) |*pair, x| {
                    pair[0] = @max(pair[0], x[0]);
                    pair[1] = @max(pair[1], x[1]);
                }
            },
            .graph_retired => |graph| graph.destroy(self.gpa),
            .midi_key => |key| self.midi_keys[key.key] = key.on,
            .midi_keys_up => self.midi_keys = @splat(false),
            .held => self.beginRender(),
        };
        for (&self.dock.meters, peak) |*meter, p| meter.update(p, self.ui.input.dt);
        self.mixer.update(inserts, self.ui.input.dt);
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
            self.use(std.fs.path.stem(file), result.path, sample, result.purpose) catch |err| {
                self.fail("Can't use {s}: {s}", .{ file, @errorName(err) });
            };
        }
    }

    fn use(self: *App, name: []const u8, path: []const u8, sample: *core.sample.Shared, purpose: core.loader.Purpose) !void {
        switch (purpose) {
            .preview => {
                self.project.setPreview(sample);
                self.browser.setPreview(name, sample.sample);
                self.pending_audition = core.graph.preview_slot;
            },
            .add => self.selected = try self.project.addChannel(name, path, sample),
            .clip => |at| _ = try self.project.addAudioClip(name, path, sample, at.track, at.start),
            // An opened project's sample: no edit, so the whole history gets it too.
            .restore => {
                _ = self.project.fillSample(path, sample);
                self.history.fillSample(path, sample);
            },
            .replace => |slot| {
                // The channel may be gone by the time its sample has decoded.
                const index = for (self.project.channels.items, 0..) |channel, i| {
                    if (channel.slot == slot) break i;
                } else return;
                try self.project.setSample(index, name, path, sample);
                self.selectAndAudition(index);
            },
        }
        self.dirty = true;
    }

    fn keys(self: *App) void {
        const in = self.ui.input;
        // Not in the middle of a drag.
        if (in.command) |which| if (!in.left_down and !in.right_down) self.shortcut(which);
        // A text field is taking the rest.
        if (self.ui.focus.kind != .none) return;
        if (in.space) self.togglePlay();
        if (in.home) self.seek(0);
        // Delete belongs to the channels only while they are in front.
        if (in.delete and self.desktop.front() == .channels) if (self.selected) |index| self.removeChannel(index);
        if (self.desktop.front() == .piano) self.piano.keyboard(self);
        if (self.desktop.front() == .playlist) self.playlist.keyboard(self);
    }

    /// The computer keyboard as a piano while `typing` is on: its notes go where a controller's
    /// do. A text field, a dialog, Ctrl or Alt let them all go.
    fn typingKeys(self: *App, modal: bool) void {
        const in = self.ui.input;
        const want: u64 = if (self.typing and !modal and self.ui.focus.kind == .none and !in.ctrl and !in.alt) in.piano_down else 0;
        const changed = want ^ self.typing_held;
        for (input_zig.piano_keys, 0..) |pair, i| {
            const bit = @as(u64, 1) << @intCast(i);
            if (changed & bit == 0) continue;
            const key: u8 = input_zig.piano_base + pair[1];
            // Two keys on one note (Q and the comma) sound it once.
            const sounding = soundingNote(self.typing_held, key);
            self.typing_held ^= bit;
            if (want & bit != 0) {
                if (!sounding) self.send(.{ .live = .{ .note_on = .{ .key = key, .velocity = typing_velocity } } });
            } else if (!soundingNote(self.typing_held, key)) {
                self.send(.{ .live = .{ .note_off = key } });
            }
        }
    }

    /// Whether any of the computer keyboard's keys in `held` plays `key`.
    fn soundingNote(held: u64, key: u8) bool {
        for (input_zig.piano_keys, 0..) |pair, i| {
            if (held & (@as(u64, 1) << @intCast(i)) != 0 and input_zig.piano_base + pair[1] == key) return true;
        }
        return false;
    }

    pub fn toggleTyping(self: *App) void {
        self.typing = !self.typing;
        self.writeState();
    }

    fn browserAction(self: *App, action: browser_zig.Action, area: Rect) void {
        const path, const purpose: core.loader.Purpose = switch (action) {
            .none => return,
            .menu => {
                var list: dropdown.List = .context(.browser_file, self.ui.input.mouse);
                list.width = theme.dropdown.widest;
                const replaces = if (self.selected) |i| self.project.channels.items[i].plugin == null else false;
                for (std.enums.values(browser_zig.MenuItem)) |item| list.add(switch (item) {
                    .add => "Add as a channel",
                    .clip => "Place on the playlist at the playhead",
                    .replace => "Replace the selected channel's sample",
                }, .{ .enabled = item != .replace or replaces });
                return self.openDropdown(list);
            },
            .preview => |path| .{ path, .preview },
            .add => |path| .{ path, .add },
            // Dropped on a channel: replace its sample. Elsewhere in the widget: a new channel.
            // On a playlist track: an audio clip.
            .drop => |path| blk: {
                const mouse = self.ui.input.mouse;
                if (self.desktop.topAt(mouse, area) == .playlist) {
                    const lanes = playlist_zig.Layout.init(window.content(self.desktop.rect(.playlist, area))).lanes;
                    if (!rl.checkCollisionPointRec(mouse, lanes)) return;
                    const at = self.playlist.landing(lanes, mouse);
                    // A file a channel already has needn't load again.
                    for (self.project.channels.items) |channel| {
                        if (channel.plugin != null or !std.mem.eql(u8, channel.path, path)) continue;
                        const sample = channel.sample orelse continue;
                        _ = self.project.addAudioClip(channel.name, path, sample, at.track, at.start) catch |err| {
                            return self.fail("Can't add a clip: {s}", .{@errorName(err)});
                        };
                        self.dirty = true;
                        return;
                    }
                    break :blk .{ path, .{ .clip = .{ .track = at.track, .start = at.start } } };
                }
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

    fn browserItem(self: *App, item: browser_zig.MenuItem) void {
        const path = self.browser.menuPath() orelse return;
        const purpose: core.loader.Purpose = switch (item) {
            .add => .add,
            // On the first track with nothing on it, from the bar the playhead is in.
            .clip => blk: {
                var used: [core.project.max_tracks]bool = @splat(false);
                for (self.project.clips.items) |clip| used[clip.track] = true;
                const track = std.mem.findScalar(bool, &used, false) orelse 0;
                const start = @as(u32, @intFromFloat(@max(0, self.tick))) / core.time.bar_ticks * core.time.bar_ticks;
                break :blk .{ .clip = .{ .track = @intCast(track), .start = if (self.project.mode == .song) start else 0 } };
            },
            .replace => .{ .replace = self.project.channels.items[self.selected orelse return].slot },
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
        if (self.message_seconds <= 0 or self.message_len == 0) return;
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
        const color = if (self.message_is_error) theme.color.alert else theme.color.text;
        self.ui.fonts.drawIn(.body, message, paint.inset(area, theme.space.xs), color, .centre);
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
        // A controller plays the channel the piano roll shows.
        const target: ?u8 = if (self.pianoChannel()) |i| self.project.channels.items[i].slot else null;
        if (self.midi_target == null or self.midi_target.? != target) {
            if (self.engine.commands.push(.{ .set_midi_target = target })) self.midi_target = target;
        }
    }
};
