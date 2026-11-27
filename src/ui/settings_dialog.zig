//! Settings: the config file's folders, MIDI inputs, buffer, helper threads and Wine, edited in
//! place. Each change is written to the file at once and told to the app, which applies what it
//! can while running; the buffer, the threads and Wine wait for the next start.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("theme.zig");
const paint = @import("paint.zig");
const text = @import("text.zig");
const icons = @import("icons.zig");
const button = @import("components/button.zig");
const tab = @import("components/tab.zig");
const window = @import("components/window.zig");
const TextField = @import("components/text_field.zig").TextField;
const Ui = @import("ui.zig").Ui;

const Rect = rl.Rectangle;
const config = core.config;
const Devices = core.midi.Devices;
const metrics = theme.settings;

pub const Section = enum {
    library,
    projects,
    plugins,
    midi,
    audio,
    wine,

    fn title(self: Section) []const u8 {
        return switch (self) {
            .library => "Library",
            .projects => "Projects",
            .plugins => "Plugins",
            .midi => "MIDI inputs",
            .audio => "Audio",
            .wine => "Windows plugins",
        };
    }
};

pub const Line = union(enum) {
    heading: Section,
    /// A library folder, by its place in the file.
    library: usize,
    projects,
    /// The folders plugins are always looked for in.
    standard_plugins,
    /// A plugin folder of the user's.
    plugin: usize,
    /// Adds a folder to the library or the plugins; a field while one is typed.
    add: Section,
    /// A MIDI input, by its place in `Inputs`.
    input: usize,
    every_input,
    buffer,
    threads,
    wine,

    fn height(self: Line) f32 {
        return switch (self) {
            .heading => metrics.heading,
            .buffer, .threads => metrics.option_row,
            else => metrics.row,
        };
    }
};

/// Which line is a field now.
pub const Editing = enum { library, projects, plugins, wine };

/// What changed, for the app to apply.
pub const Change = enum { none, close, library, plugins, midi, rescan, written };

/// What the app knows that the file doesn't.
pub const Context = struct {
    devices: *const Devices,
    plugins_found: usize,
    scanning: bool,
    /// What `Auto` comes to here.
    suggested_threads: usize,
};

/// The buffer sizes offered, in frames at 48 kHz.
pub const buffers = [_]u32{ 64, 128, 256, 512, 1024 };

/// The MIDI inputs to show: the devices there are, then the filter's entries that match none of
/// them (a controller that isn't plugged in now).
pub const Inputs = struct {
    pub const max = Devices.max + 16;
    names: [max][]const u8 = undefined,
    /// The port, for a device that is there.
    ports: [max]?[]const u8 = undefined,
    count: usize = 0,

    pub fn of(devices: *const Devices, filter: ?[]const []const u8) Inputs {
        var self: Inputs = .{};
        for (0..devices.count) |i| {
            const port = devices.port(i);
            self.names[self.count] = core.midi.deviceName(port);
            self.ports[self.count] = port;
            self.count += 1;
        }
        for (filter orelse &.{}) |entry| {
            if (self.count == max) break;
            const matched = for (0..devices.count) |i| {
                if (config.wantsMidi(&.{entry}, devices.port(i))) break true;
            } else false;
            if (matched or entry.len == 0) continue;
            self.names[self.count] = entry;
            self.ports[self.count] = null;
            self.count += 1;
        }
        return self;
    }

    pub fn on(self: *const Inputs, filter: ?[]const []const u8, i: usize) bool {
        const port = self.ports[i] orelse return true;
        return config.wantsMidi(filter, port);
    }
};

pub const SettingsDialog = struct {
    gpa: std.mem.Allocator,
    /// Holds the file and every edit's lists.
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    home: []const u8,
    file: config.File,
    editing: ?Editing = null,
    field: TextField = .{ .icon = false },
    scroll: f32 = 0,
    lines_buffer: [64 + Inputs.max]Line = undefined,
    lines_len: usize = 0,
    problem_buffer: [160]u8 = undefined,
    problem_len: usize = 0,

    /// Reads the config file at `path`.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, path: []const u8, home: []const u8) !SettingsDialog {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const file = try config.File.read(a, io, path);
        return .{ .gpa = gpa, .arena = arena, .path = try a.dupe(u8, path), .home = try a.dupe(u8, home), .file = file };
    }

    pub fn deinit(self: *SettingsDialog) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn lines(self: *const SettingsDialog) []const Line {
        return self.lines_buffer[0..self.lines_len];
    }

    /// Where `line` is among the lines, if there.
    pub fn find(self: *const SettingsDialog, line: Line) ?usize {
        for (self.lines(), 0..) |at, n| if (std.meta.eql(at, line)) return n;
        return null;
    }

    /// Lists the lines for what the file holds now and the devices there are.
    pub fn layOut(self: *SettingsDialog, devices: *const Devices) void {
        var n: usize = 0;
        const put = struct {
            fn put(s: *SettingsDialog, at: *usize, line: Line) void {
                if (at.* == s.lines_buffer.len) return;
                s.lines_buffer[at.*] = line;
                at.* += 1;
            }
        }.put;
        put(self, &n, .{ .heading = .library });
        for (0..self.file.library.len) |i| put(self, &n, .{ .library = i });
        put(self, &n, .{ .add = .library });
        put(self, &n, .{ .heading = .projects });
        put(self, &n, .projects);
        put(self, &n, .{ .heading = .plugins });
        put(self, &n, .standard_plugins);
        for (0..self.file.plugins.len) |i| put(self, &n, .{ .plugin = i });
        put(self, &n, .{ .add = .plugins });
        put(self, &n, .{ .heading = .midi });
        const inputs: Inputs = .of(devices, self.file.midi);
        for (0..inputs.count) |i| put(self, &n, .{ .input = i });
        put(self, &n, .every_input);
        put(self, &n, .{ .heading = .audio });
        put(self, &n, .buffer);
        put(self, &n, .threads);
        put(self, &n, .{ .heading = .wine });
        put(self, &n, .wine);
        self.lines_len = n;
    }

    pub fn contentHeight(self: *const SettingsDialog) f32 {
        var total: f32 = 0;
        for (self.lines()) |line| total += line.height();
        return total;
    }

    fn problem(self: *const SettingsDialog) ?[]const u8 {
        return if (self.problem_len == 0) null else self.problem_buffer[0..self.problem_len];
    }

    fn say(self: *SettingsDialog, comptime fmt: []const u8, args: anytype) void {
        self.problem_len = text.format(&self.problem_buffer, fmt, args).len;
    }

    fn write(self: *SettingsDialog, io: std.Io) bool {
        self.file.write(self.gpa, io, self.path) catch |err| {
            self.say("Can't write {s}: {s}", .{ self.path, @errorName(err) });
            return false;
        };
        self.problem_len = 0;
        return true;
    }

    fn startEditing(self: *SettingsDialog, ui: *Ui, which: Editing) void {
        self.editing = which;
        self.problem_len = 0;
        switch (which) {
            .projects => self.field.set(self.file.projects),
            .wine => self.field.set(self.file.wine orelse ""),
            .library, .plugins => self.field.clear(),
        }
        ui.focus = .{ .kind = .name };
    }

    /// Takes what was typed: a folder that is there for the library and the plugins, any folder
    /// for projects, a file or nothing for Wine. Returns what changed, or `none` with a problem.
    fn commit(self: *SettingsDialog, io: std.Io) Change {
        const which = self.editing orelse return .none;
        const a = self.arena.allocator();
        var typed = std.mem.trim(u8, self.field.text(), " ");
        while (typed.len > 1 and typed[typed.len - 1] == '/') typed = typed[0 .. typed.len - 1];
        if (typed.len == 0 and which == .wine) {
            self.file.wine = null;
            self.editing = null;
            return if (self.write(io)) .written else .none;
        }
        if (typed.len == 0) {
            self.editing = null;
            return .none;
        }
        const full = config.expand(a, typed, self.home) catch return .none;
        const stat = std.Io.Dir.cwd().statFile(io, full, .{});
        const kind: ?std.Io.File.Kind = if (stat) |found| found.kind else |_| null;
        const stored = config.shorten(a, full, self.home) catch return .none;
        switch (which) {
            .library, .plugins => {
                if (kind != .directory) {
                    self.say("There is no folder at {s}.", .{full});
                    return .none;
                }
                const list = if (which == .library) &self.file.library else &self.file.plugins;
                for (list.*) |entry| if (std.mem.eql(u8, entry, stored)) {
                    self.say("{s} is in the list already.", .{stored});
                    return .none;
                };
                const longer = a.alloc([]const u8, list.len + 1) catch return .none;
                @memcpy(longer[0..list.len], list.*);
                longer[list.len] = stored;
                list.* = longer;
            },
            .projects => {
                if (kind != null and kind != .directory) {
                    self.say("{s} is a file, not a folder.", .{full});
                    return .none;
                }
                self.file.projects = stored;
            },
            .wine => {
                if (kind != .file) {
                    self.say("There is no file at {s}.", .{full});
                    return .none;
                }
                self.file.wine = stored;
            },
        }
        self.editing = null;
        if (!self.write(io)) return .none;
        return switch (which) {
            .library => .library,
            .plugins => .plugins,
            .projects, .wine => .written,
        };
    }

    fn removeFrom(self: *SettingsDialog, list: *[]const []const u8, i: usize) void {
        const shorter = self.arena.allocator().alloc([]const u8, list.len - 1) catch return;
        @memcpy(shorter[0..i], list.*[0..i]);
        @memcpy(shorter[i..], list.*[i + 1 ..]);
        list.* = shorter;
    }

    /// Turns input `i` on or off. With every device on, turning one off keeps the others there
    /// are; one turned on is added by its name.
    fn toggleInput(self: *SettingsDialog, inputs: *const Inputs, devices: *const Devices, i: usize) void {
        const a = self.arena.allocator();
        var kept: std.ArrayList([]const u8) = .empty;
        if (self.file.midi) |filter| {
            if (inputs.on(filter, i)) {
                // Off: without the entries that pick it.
                for (filter) |entry| {
                    const picks = if (inputs.ports[i]) |port| config.wantsMidi(&.{entry}, port) else std.mem.eql(u8, entry, inputs.names[i]);
                    if (!picks) kept.append(a, entry) catch return;
                }
            } else {
                kept.appendSlice(a, filter) catch return;
                kept.append(a, inputs.names[i]) catch return;
            }
        } else for (0..devices.count) |d| {
            if (d != i) kept.append(a, core.midi.deviceName(devices.port(d))) catch return;
        }
        self.file.midi = kept.items;
    }

    /// Every device, or only those there are now.
    fn toggleEvery(self: *SettingsDialog, devices: *const Devices) void {
        if (self.file.midi != null) {
            self.file.midi = null;
            return;
        }
        const a = self.arena.allocator();
        const names = a.alloc([]const u8, devices.count) catch return;
        for (names, 0..) |*name, d| name.* = core.midi.deviceName(devices.port(d));
        self.file.midi = names;
    }
};

/// Helper thread counts to pick from besides Auto: one, about half and all that suit this
/// machine.
pub fn threadChoices(suggested: usize, out: *[3]u32) []const u32 {
    var n: usize = 0;
    const candidates = [_]usize{ 1, (suggested + 1) / 2 -| 1, suggested };
    for (candidates) |count| {
        if (count == 0 or count > suggested) continue;
        if (n > 0 and out[n - 1] >= count) continue;
        out[n] = @intCast(count);
        n += 1;
    }
    return out[0..n];
}

// Layout, pure so the probe can click it.

fn footerHeight() f32 {
    return metrics.footer_gap + theme.dialog.button_height + theme.dialog.pad;
}

/// In the middle of the window, as tall as the rows need or as the window allows.
pub fn card(content_height: f32, width: f32, height: f32) Rect {
    const wide = @min(metrics.width, width - 2 * metrics.margin);
    const tall = @min(theme.widget.title_height + content_height + footerHeight(), height - 2 * metrics.margin);
    return .{ .x = @round((width - wide) / 2), .y = @round((height - tall) / 2), .width = wide, .height = tall };
}

/// Where the rows scroll.
pub fn body(area: Rect) Rect {
    return .{
        .x = area.x + theme.dialog.pad,
        .y = area.y + theme.widget.title_height,
        .width = area.width - 2 * theme.dialog.pad,
        .height = area.height - theme.widget.title_height - footerHeight(),
    };
}

pub fn lineRect(area: Rect, all: []const Line, n: usize, scroll: f32) Rect {
    const inner = body(area);
    var y = inner.y - scroll;
    for (all[0..n]) |line| y += line.height();
    return .{ .x = inner.x, .y = y, .width = inner.width, .height = all[n].height() };
}

pub fn done(area: Rect) Rect {
    return .{
        .x = area.x + area.width - theme.dialog.pad - theme.dialog.button_width,
        .y = area.y + area.height - theme.dialog.pad - theme.dialog.button_height,
        .width = theme.dialog.button_width,
        .height = theme.dialog.button_height,
    };
}

/// The dot of a MIDI input's row.
pub fn toggle(line: Rect) Rect {
    return .{ .x = line.x + metrics.row_pad, .y = line.y + (line.height - metrics.toggle) / 2, .width = metrics.toggle, .height = metrics.toggle };
}

/// The cross at a removable row's end.
pub fn remove(line: Rect) Rect {
    return .{ .x = line.x + line.width - metrics.row_pad - metrics.toggle, .y = line.y + (line.height - metrics.toggle) / 2, .width = metrics.toggle, .height = metrics.toggle };
}

/// Option `n` of a buffer or threads row.
pub fn option(line: Rect, n: usize) Rect {
    const h = theme.dialog.option_height;
    return .{
        .x = line.x + metrics.row_pad + metrics.option_label + @as(f32, @floatFromInt(n)) * (metrics.option_width + theme.dialog.option_gap),
        .y = line.y + (line.height - h) / 2,
        .width = metrics.option_width,
        .height = h,
    };
}

/// "Rescan" in the plugins' heading.
pub fn rescan(heading: Rect, fonts: *const text.Fonts) Rect {
    const w = fonts.width(.body, "Rescan");
    return .{ .x = heading.x + heading.width - w, .y = heading.y, .width = w, .height = heading.height };
}

// Drawing and choosing.

pub fn draw(ui: *Ui, io: std.Io, area: Rect, self: *SettingsDialog, context: Context) Change {
    const closed = window.frame(ui, area, "Settings", true);

    // Escape lets go of a field first, then closes; Enter takes the field or closes.
    if (ui.input.escape) {
        if (self.editing == null) return .close;
        self.editing = null;
        self.problem_len = 0;
        ui.focus = .none;
        ui.input.escape = false;
    } else if (ui.input.enter and self.editing != null) {
        const change = self.commit(io);
        if (self.editing == null) ui.focus = .none else ui.focus = .{ .kind = .name };
        if (change != .none) {
            self.layOut(context.devices);
            return change;
        }
        ui.input.enter = false;
    } else if (ui.input.enter) return .close;

    if (closed) return .close;

    const inner = body(area);
    const overflow = @max(0, self.contentHeight() - inner.height);
    if (ui.over(inner)) self.scroll -= ui.input.wheel * metrics.row;
    self.scroll = std.math.clamp(self.scroll, 0, overflow);

    const change = drawLines(ui, io, area, self, context);
    if (change != .none) self.layOut(context.devices);

    // The bottom line: where it is kept, or what went wrong.
    const bottom = done(area);
    const note: Rect = .{ .x = inner.x, .y = bottom.y, .width = bottom.x - inner.x - theme.space.s, .height = bottom.height };
    var buffer: [std.fs.max_path_bytes + 16]u8 = undefined;
    if (self.problem()) |message| {
        ui.fonts.drawIn(.label, message, note, theme.color.warn, .left);
    } else {
        const shown = config.shorten(self.arena.allocator(), self.path, self.home) catch self.path;
        ui.fonts.drawIn(.label, text.format(&buffer, "Kept in {s}", .{shown}), note, theme.color.soft, .left);
    }
    if (button.labelled(ui, bottom, .accent, "Done")) return .close;
    return change;
}

fn drawLines(ui: *Ui, io: std.Io, area: Rect, self: *SettingsDialog, context: Context) Change {
    const inner = body(area);
    ui.pushClip(inner);
    defer ui.popClip();
    const inputs: Inputs = .of(context.devices, self.file.midi);
    var buffer: [std.fs.max_path_bytes + 64]u8 = undefined;
    for (self.lines(), 0..) |line, n| {
        const rect = lineRect(area, self.lines(), n, self.scroll);
        if (rect.y + rect.height < inner.y or rect.y > inner.y + inner.height) continue;
        const padded: Rect = .{ .x = rect.x + metrics.row_pad, .y = rect.y, .width = rect.width - 2 * metrics.row_pad, .height = rect.height };
        switch (line) {
            .heading => |section| {
                const words: Rect = .{ .x = rect.x, .y = rect.y + theme.space.s, .width = rect.width, .height = rect.height - theme.space.s };
                ui.fonts.drawIn(.strong, section.title(), words, theme.color.text, .left);
                switch (section) {
                    .library => ui.fonts.drawIn(.body, "the browser\u{2019}s folders", words, theme.color.soft, .right),
                    .audio => ui.fonts.drawIn(.body, "at the next start", words, theme.color.soft, .right),
                    .wine => ui.fonts.drawIn(.body, "yabridge, at the next start", words, theme.color.soft, .right),
                    .plugins => {
                        if (context.scanning) {
                            ui.fonts.drawIn(.body, "Scanning\u{2026}", words, theme.color.soft, .right);
                        } else {
                            const link = rescan(words, ui.fonts);
                            ui.fonts.drawIn(.body, "Rescan", link, if (ui.over(link)) theme.color.text else theme.color.soft, .left);
                            const found = text.format(&buffer, "{d} found \u{b7} ", .{context.plugins_found});
                            ui.fonts.drawIn(.body, found, .{ .x = words.x, .y = words.y, .width = link.x - words.x, .height = words.height }, theme.color.soft, .right);
                            if (ui.pressed(link)) return .rescan;
                        }
                    },
                    .projects, .midi => {},
                }
            },
            .library, .plugin => {
                const list = if (line == .library) &self.file.library else &self.file.plugins;
                const i = if (line == .library) line.library else line.plugin;
                const cross = remove(rect);
                if (ui.over(rect)) paint.rounded(rect, theme.radius.control, theme.color.raised);
                ui.fonts.drawIn(.body, list.*[i], .{ .x = padded.x, .y = rect.y, .width = cross.x - padded.x - theme.space.s, .height = rect.height }, theme.color.text, .left);
                if (button.icon(ui, cross, .ghost, .close, metrics.remove_icon)) {
                    self.removeFrom(list, i);
                    if (!self.write(io)) return .none;
                    return if (line == .library) .library else .plugins;
                }
            },
            .add => |section| {
                const which: Editing = if (section == .library) .library else .plugins;
                if (self.editing == which) {
                    _ = self.field.frame(ui, .{ .kind = .name }, rect, "Type a folder's path, then Enter");
                    continue;
                }
                const hovered = ui.over(rect);
                if (hovered) paint.rounded(rect, theme.radius.control, theme.color.raised);
                const colour = if (hovered) theme.color.text else theme.color.soft;
                icons.draw(.plus, paint.centred(.{ .x = padded.x, .y = rect.y, .width = metrics.add_icon, .height = rect.height }, metrics.add_icon, metrics.add_icon), colour);
                ui.fonts.drawIn(.body, "Add a folder", .{ .x = padded.x + metrics.add_icon + theme.space.s, .y = rect.y, .width = padded.width, .height = rect.height }, colour, .left);
                if (ui.pressed(rect)) self.startEditing(ui, which);
            },
            .projects, .wine => {
                const which: Editing = if (line == .projects) .projects else .wine;
                if (self.editing == which) {
                    _ = self.field.frame(ui, .{ .kind = .name }, rect, if (line == .wine) "Wine's path; empty for the system's" else "A folder's path");
                    continue;
                }
                const hovered = ui.over(rect);
                if (hovered) paint.rounded(rect, theme.radius.control, theme.color.raised);
                const value = if (line == .projects) self.file.projects else self.file.wine orelse "The system\u{2019}s Wine";
                const set = line == .projects or self.file.wine != null;
                const hint_width = ui.fonts.width(.body, "Change");
                ui.fonts.drawIn(.body, value, .{ .x = padded.x, .y = rect.y, .width = padded.width - hint_width - theme.space.s, .height = rect.height }, if (set) theme.color.text else theme.color.soft, .left);
                ui.fonts.drawIn(.body, "Change", padded, if (hovered) theme.color.text else theme.color.soft, .right);
                if (ui.pressed(rect)) self.startEditing(ui, which);
            },
            .standard_plugins => {
                const hint_width = ui.fonts.width(.body, "always");
                ui.fonts.drawIn(.body, "~/.vst3, ~/.vst, ~/.clap and /usr/lib, /usr/local/lib", .{ .x = padded.x, .y = rect.y, .width = padded.width - hint_width - theme.space.s, .height = rect.height }, theme.color.soft, .left);
                ui.fonts.drawIn(.body, "always", padded, theme.color.soft, .right);
            },
            .input, .every_input => {
                const on = if (line == .input) inputs.on(self.file.midi, line.input) else self.file.midi == null;
                const dot = toggle(rect);
                const hovered = ui.over(rect);
                if (hovered) paint.rounded(rect, theme.radius.control, theme.color.raised);
                const middle = paint.middleOf(dot);
                paint.circle(middle.x, middle.y, metrics.dot / 2, if (on) theme.color.meter else theme.color.hover);
                const words: Rect = .{ .x = dot.x + dot.width + theme.space.s, .y = rect.y, .width = padded.x + padded.width - dot.x - dot.width - theme.space.s, .height = rect.height };
                const name = if (line == .input) shownDevice(&buffer, inputs.names[line.input]) else "Every device, also ones plugged in later";
                ui.fonts.drawIn(.body, name, words, if (on) theme.color.text else theme.color.soft, .left);
                if (line == .input and inputs.ports[line.input] == null) ui.fonts.drawIn(.body, "not plugged in", words, theme.color.soft, .right);
                if (ui.pressed(rect)) {
                    if (line == .input) self.toggleInput(&inputs, context.devices, line.input) else self.toggleEvery(context.devices);
                    if (!self.write(io)) return .none;
                    return .midi;
                }
            },
            .buffer, .threads => {
                const label: Rect = .{ .x = padded.x, .y = rect.y, .width = metrics.option_label, .height = rect.height };
                ui.fonts.drawIn(.body, if (line == .buffer) "Buffer" else "Helper threads", label, theme.color.soft, .left);
                if (line == .buffer) {
                    for (buffers, 0..) |frames, i| {
                        if (tab.draw(ui, option(rect, i), self.file.buffer == frames, text.format(&buffer, "{d}", .{frames}))) {
                            self.file.buffer = frames;
                            return if (self.write(io)) .written else .none;
                        }
                    }
                    if (self.file.buffer) |frames| {
                        ui.fonts.drawIn(.body, text.format(&buffer, "{d:.1} ms", .{@as(f64, @floatFromInt(frames)) / 48.0}), padded, theme.color.soft, .right);
                    } else ui.fonts.drawIn(.body, "PipeWire\u{2019}s own", padded, theme.color.soft, .right);
                } else {
                    if (tab.draw(ui, option(rect, 0), self.file.threads == null, "Auto")) {
                        self.file.threads = null;
                        return if (self.write(io)) .written else .none;
                    }
                    var choices: [3]u32 = undefined;
                    for (threadChoices(context.suggested_threads, &choices), 1..) |count, i| {
                        if (tab.draw(ui, option(rect, i), self.file.threads == count, text.format(&buffer, "{d}", .{count}))) {
                            self.file.threads = count;
                            return if (self.write(io)) .written else .none;
                        }
                    }
                    if (self.file.threads == null) ui.fonts.drawIn(.body, text.format(&buffer, "{d} on this PC", .{context.suggested_threads}), padded, theme.color.soft, .right);
                }
            },
        }
    }
    return .none;
}

/// "JD-Xi: MIDI 1" as "JD-Xi · MIDI 1".
fn shownDevice(buffer: []u8, name: []const u8) []const u8 {
    const at = std.mem.find(u8, name, ": ") orelse return name;
    return text.format(buffer, "{s} \u{b7} {s}", .{ name[0..at], name[at + 2 ..] });
}
