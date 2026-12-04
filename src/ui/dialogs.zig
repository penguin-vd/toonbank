//! What lies over everything else: the project menu, saving under a name, opening, and asking
//! about unsaved changes. While one is up, only it reacts. Each reports what the user chose;
//! the app does it.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("theme.zig");
const paint = @import("paint.zig");
const text = @import("text.zig");
const button = @import("components/button.zig");
const TextField = @import("components/text_field.zig").TextField;
const dropdown = @import("components/dropdown.zig");
const tab = @import("components/tab.zig");
const Ui = @import("ui.zig").Ui;
pub const SettingsDialog = @import("settings_dialog.zig").SettingsDialog;

const Rect = rl.Rectangle;
const extension = core.project_file.extension;
const Format = core.wav_writer.Format;
const Mode = core.project.Mode;
const metrics = theme.dialog;

/// What waits for unsaved changes to be dealt with.
pub const Action = enum { new, open, quit };

pub const MenuItem = enum {
    new,
    open,
    save,
    save_as,
    render,
    settings,
    undo,
    redo,
    arrange,
    help,

    fn label(self: MenuItem) [:0]const u8 {
        return switch (self) {
            .new => "New project",
            .open => "Open\u{2026}",
            .save => "Save",
            .save_as => "Save as\u{2026}",
            .render => "Render to WAV\u{2026}",
            .settings => "Settings\u{2026}",
            .undo => "Undo",
            .redo => "Redo",
            .arrange => "Arrange the widgets",
            .help => "Keys and gestures",
        };
    }

    fn keys(self: MenuItem) [:0]const u8 {
        return switch (self) {
            .new => "Ctrl+N",
            .open => "Ctrl+O",
            .save => "Ctrl+S",
            .save_as => "Ctrl+Shift+S",
            .render => "Ctrl+R",
            .settings => "Ctrl+,",
            .undo => "Ctrl+Z",
            .redo => "Ctrl+Y",
            .arrange => "",
            .help => "F1",
        };
    }
};

pub const Choice = union(enum) {
    none,
    close,
    menu: MenuItem,
    /// A path to save to. Valid until the dialog closes.
    save: []const u8,
    /// A project to open. Valid until the dialog closes.
    open: []const u8,
    /// From the unsaved changes question.
    save_first: Action,
    discard: Action,
    /// An item of a dropdown's list.
    pick: usize,
    /// Render to the path the render dialog holds.
    render,
    /// Stop the render under way.
    cancel_render,
    /// From the crash question.
    restore,
    discard_autosave,
};

pub const SaveAs = struct {
    /// Where projects go. Owned.
    folder: []const u8,
    name: TextField = .{ .icon = false },
    /// What to do once saved.
    then: ?Action = null,
    /// The name is taken, and the user has been told: saving again replaces it.
    replacing: bool = false,
    problem: ?[:0]const u8 = null,
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,
};

pub const Open = struct {
    /// Holds the folder and the files.
    arena: std.heap.ArenaAllocator,
    folder: []const u8,
    /// Newest first.
    files: []const File = &.{},
    failure: ?anyerror = null,
    search: TextField = .{},
    scroll: f32 = 0,
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,

    const File = struct {
        name: []const u8,
        modified: i96,

        fn newer(_: void, a: File, b: File) bool {
            return a.modified > b.modified;
        }
    };

    /// Lists the projects in `folder`; a folder that isn't there yet has none.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, folder: []const u8) !Open {
        var self: Open = .{ .arena = .init(gpa), .folder = "" };
        errdefer self.arena.deinit();
        self.folder = try self.arena.allocator().dupe(u8, folder);
        self.list(io) catch |err| switch (err) {
            error.FileNotFound => {},
            else => self.failure = err,
        };
        return self;
    }

    fn list(self: *Open, io: std.Io) !void {
        const arena = self.arena.allocator();
        var files: std.ArrayList(File) = .empty;
        var dir = try std.Io.Dir.cwd().openDir(io, self.folder, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, extension) or entry.name[0] == '.') continue;
            const stat = dir.statFile(io, entry.name, .{}) catch continue;
            if (stat.kind != .file) continue;
            try files.append(arena, .{ .name = try arena.dupe(u8, entry.name), .modified = stat.mtime.nanoseconds });
        }
        std.mem.sort(File, files.items, {}, File.newer);
        self.files = files.items;
    }

    /// The `n`th file the search lets through.
    pub fn visible(self: *const Open, n: usize) ?File {
        var seen: usize = 0;
        for (self.files) |file| {
            if (std.ascii.findIgnoreCase(file.name, self.search.text()) == null) continue;
            if (seen == n) return file;
            seen += 1;
        }
        return null;
    }
};

/// Rendering the song or a pattern to a WAV file: its settings, then how far it is, then what
/// came of it. The app runs the render.
pub const Render = struct {
    /// Where renders go. Owned.
    folder: []const u8,
    name: TextField = .{ .icon = false },
    mode: Mode,
    /// The current pattern, counted from 0.
    pattern: usize,
    /// Its name, if it has one.
    pattern_name: core.project.TrackName = .{},

    format: Format = .pcm24,
    ring_out: bool = true,
    /// Lengths of the song and the pattern, without a ring-out.
    song_seconds: f64,
    pattern_seconds: f64,
    bpm: f64,
    sample_rate: u32,
    phase: Phase = .setup,
    replacing: bool = false,
    problem: ?[:0]const u8 = null,
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    /// While it renders, 0 to 1.
    progress: f32 = 0,
    /// Once done: the file's length and how much of it rang out, and its loudest sample.
    seconds: f64 = 0,
    tail_seconds: f64 = 0,
    peak: f32 = 0,
    failure: ?anyerror = null,

    pub const Phase = enum { setup, rendering, done, failed };

    pub fn path(self: *const Render) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    pub fn shownName(self: *const Render) []const u8 {
        return std.fs.path.stem(self.path());
    }

    pub fn length(self: *const Render) f64 {
        return if (self.mode == .song) self.song_seconds else self.pattern_seconds;
    }
};

/// A project about to open: shown for a frame first, as opening holds the window while its
/// plugins start.
pub const Loading = struct {
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    /// It has been on the screen: the next frame opens it.
    drawn: bool = false,
    /// An autosave being restored: the project it belongs to (empty for one without a file),
    /// which it becomes, unsaved.
    restore: bool = false,
    restore_buffer: [std.fs.max_path_bytes]u8 = undefined,
    restore_len: usize = 0,

    pub fn path(self: *const Loading) []const u8 {
        return self.path_buffer[0..self.path_len];
    }
};

/// After a crash: an autosave was left. Restore it, or throw it away.
pub const Recover = struct {
    /// The project it belongs to; empty for one without a file.
    of_buffer: [std.fs.max_path_bytes]u8 = undefined,
    of_len: usize = 0,
    /// How long ago it was written.
    minutes: u64 = 0,

    pub fn of(self: *const Recover) []const u8 {
        return self.of_buffer[0..self.of_len];
    }
};

/// The option rows of the render dialog.
pub const RenderRow = enum { what, format, end };

pub const Dialog = union(enum) {
    none,
    menu,
    /// A widget's dropdown list.
    dropdown: dropdown.List,
    /// What the keys and the mouse do, to read.
    help,
    save_as: SaveAs,
    open: Open,
    unsaved: Action,
    render: Render,
    loading: Loading,
    recover: Recover,
    settings: SettingsDialog,

    pub fn deinit(self: *Dialog, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .save_as => |*save| gpa.free(save.folder),
            .render => |*render| gpa.free(render.folder),
            .open => |*open| open.arena.deinit(),
            .settings => |*settings| settings.deinit(),
            else => {},
        }
        self.* = .none;
    }
};

/// What isn't on a button: the keys, and what the mouse does where. In two columns.
const help = [2][]const [2][:0]const u8{
    &.{
        .{ "", "Everywhere" },
        .{ "Space", "Play and stop" },
        .{ "Home", "Back to the start" },
        .{ "Right click", "A menu about what it is on" },
        .{ "Double-click", "A knob, fader or slider back to where it starts" },
        .{ "Wheel", "Turns the knob or slider under the mouse" },
        .{ "Ctrl+Z, Ctrl+Y", "Undo and redo" },
        .{ "Q 2 W 3 E, Z S X", "With the dock's keyboard on: play notes" },
        .{ "", "Channels" },
        .{ "Drag a name", "Moves the channel up or down the rack" },
        .{ "Drop a file on one", "Replaces its sample" },
        .{ "Delete", "Removes the selected channel" },
        .{ "", "Piano roll" },
        .{ "P B E C D T Y", "Draw, paint, select, slice, erase, mute, play" },
        .{ "Right click, drag", "Erases notes; on no note, the edit menu" },
        .{ "Ctrl+wheel", "Zooms: time over the notes, height over the keys" },
        .{ "Arrows", "Move the selection; with Shift, further" },
    },
    &.{
        .{ "", "Playlist" },
        .{ "P B E C D T", "Draw, paint, select, slice, erase, mute" },
        .{ "Right drag", "Erases clips" },
        .{ "Drag a clip's end", "Stretches it; its start trims it" },
        .{ "Alt, slicing", "Cuts right there, off the snap" },
        .{ "Ctrl+E", "Splits at the playhead" },
        .{ "Ctrl+B", "Duplicates the selection after itself" },
        .{ "Drag the ruler", "Moves the playhead" },
        .{ "Ctrl+drag the ruler", "Plays that part round; Ctrl+click, all of it" },
        .{ "Ctrl+wheel", "Zooms time; over the track names, their height" },
        .{ "Shift+wheel", "Scrolls through time" },
        .{ "", "Audio clips" },
        .{ "Drag the dB", "Up or down: the clip's own gain" },
        .{ "Drag a top corner", "Sideways: a fade in or out" },
        .{ "Right click", "Reverse, normalize, make unique, and more" },
        .{ "Drop a WAV on a track", "Makes one" },
    },
};

pub fn helpCard(width: f32, height: f32) Rect {
    const rows: f32 = @floatFromInt(@max(help[0].len, help[1].len));
    const tall = theme.widget.title_height + rows * metrics.help_row + theme.space.m + metrics.button_height + metrics.pad;
    const wide = @min(metrics.help_width, width - 2 * theme.desktop.margin);
    return .{ .x = @round((width - wide) / 2), .y = @round(@max(0, height - tall) / 2), .width = wide, .height = tall };
}

pub fn drawHelp(ui: *Ui, area: Rect) Choice {
    drawCard(ui, area, "Keys and gestures");
    const inner = body(area);
    const column = (inner.width - theme.space.l) / 2;
    for (help, 0..) |lines, c| {
        const x = inner.x + @as(f32, @floatFromInt(c)) * (column + theme.space.l);
        for (lines, 0..) |line, n| {
            const at: Rect = .{ .x = x, .y = inner.y + @as(f32, @floatFromInt(n)) * metrics.help_row, .width = column, .height = metrics.help_row };
            // A line without keys names what the ones below it are about.
            if (line[0].len == 0) {
                ui.fonts.drawIn(.strong, line[1], at, theme.color.text, .left);
                continue;
            }
            ui.fonts.drawIn(.label, line[0], .{ .x = at.x, .y = at.y, .width = metrics.help_keys, .height = at.height }, theme.color.text, .left);
            ui.fonts.drawIn(.label, line[1], .{ .x = at.x + metrics.help_keys, .y = at.y, .width = at.width - metrics.help_keys, .height = at.height }, theme.color.soft, .left);
        }
    }
    if (button.labelled(ui, choice(area, 0), .accent, "Close") or ui.input.enter or ui.input.escape) return .close;
    return .none;
}

/// What the pattern a render is of is called.
fn patternLabel(render: *const Render, buffer: []u8) []const u8 {
    return if (render.pattern_name.len > 0) render.pattern_name.get() else text.format(buffer, "Pattern {d}", .{render.pattern + 1});
}

// Layout, pure so the probe can click it.

/// Above the dock's left end.
pub fn menu(dock: Rect) Rect {
    const items = std.enums.values(MenuItem).len;
    const height = @as(f32, items) * metrics.row_height + 2 * theme.space.xs;
    return .{ .x = dock.x, .y = dock.y - height - theme.space.s, .width = metrics.menu_width, .height = height };
}

pub fn menuItem(area: Rect, item: MenuItem) Rect {
    return .{
        .x = area.x + theme.space.xs,
        .y = area.y + theme.space.xs + @as(f32, @floatFromInt(@backingInt(item))) * metrics.row_height,
        .width = area.width - 2 * theme.space.xs,
        .height = metrics.row_height,
    };
}

/// A dialog's card, in the middle of the window.
pub fn card(dialog: std.meta.Tag(Dialog), width: f32, height: f32) Rect {
    const inner: f32 = switch (dialog) {
        .save_as => metrics.line + metrics.field_height + metrics.line + metrics.button_height,
        .open => metrics.field_height + theme.space.s + metrics.list_rows * metrics.row_height + metrics.line,
        .unsaved => 2 * metrics.line + metrics.button_height,
        .loading => metrics.line,
        .recover => 2 * metrics.line + metrics.button_height,
        .none, .menu, .dropdown, .render, .settings, .help => 0,
    };
    const tall = theme.widget.title_height + inner + metrics.pad;
    return .{
        .x = @round((width - metrics.width) / 2),
        .y = @round((height - tall) / 2),
        .width = metrics.width,
        .height = tall,
    };
}

/// The render dialog's card, as tall as its phase needs.
pub fn renderCard(phase: Render.Phase, width: f32, height: f32) Rect {
    const rows: f32 = @floatFromInt(std.enums.values(RenderRow).len);
    const inner: f32 = switch (phase) {
        .setup => metrics.line + metrics.field_height + theme.space.m + rows * metrics.option_row + metrics.line,
        .rendering => metrics.line + progressGap() + metrics.line,
        .done => 3 * metrics.line,
        .failed => 2 * metrics.line,
    };
    const tall = theme.widget.title_height + inner + theme.space.xs + metrics.button_height + metrics.pad;
    return .{
        .x = @round((width - metrics.width) / 2),
        .y = @round((height - tall) / 2),
        .width = metrics.width,
        .height = tall,
    };
}

/// The bar and the room around it.
fn progressGap() f32 {
    return theme.space.s + metrics.bar_height + theme.space.l;
}

/// The name field of the render dialog.
pub fn renderField(area: Rect) Rect {
    const inner = body(area);
    return .{ .x = inner.x, .y = inner.y + metrics.line, .width = inner.width, .height = metrics.field_height };
}

/// Option `n` of `row` in the render dialog.
pub fn renderOption(area: Rect, which: RenderRow, n: usize) Rect {
    const name = renderField(area);
    const top = name.y + name.height + theme.space.m + @as(f32, @floatFromInt(@backingInt(which))) * metrics.option_row;
    return .{
        .x = name.x + metrics.option_label + @as(f32, @floatFromInt(n)) * (metrics.option_width + metrics.option_gap),
        .y = top + (metrics.option_row - metrics.option_height) / 2,
        .width = metrics.option_width,
        .height = metrics.option_height,
    };
}

fn body(area: Rect) Rect {
    return .{
        .x = area.x + metrics.pad,
        .y = area.y + theme.widget.title_height,
        .width = area.width - 2 * metrics.pad,
        .height = area.height - theme.widget.title_height - metrics.pad,
    };
}

/// The name field of "save as", or the search of "open".
pub fn field(dialog: std.meta.Tag(Dialog), area: Rect) Rect {
    const inner = body(area);
    const down: f32 = if (dialog == .save_as) metrics.line else 0;
    return .{ .x = inner.x, .y = inner.y + down, .width = inner.width, .height = metrics.field_height };
}

/// Buttons sit along the bottom, counted from the right.
pub fn choice(area: Rect, from_right: usize) Rect {
    const step: f32 = metrics.button_width + theme.space.s;
    return .{
        .x = area.x + area.width - metrics.pad - metrics.button_width - @as(f32, @floatFromInt(from_right)) * step,
        .y = area.y + area.height - metrics.pad - metrics.button_height,
        .width = metrics.button_width,
        .height = metrics.button_height,
    };
}

fn list(area: Rect) Rect {
    const above = field(.open, area);
    return .{ .x = above.x, .y = above.y + above.height + theme.space.s, .width = above.width, .height = metrics.list_rows * metrics.row_height };
}

pub fn row(area: Rect, n: usize, scroll: f32) Rect {
    const rows = list(area);
    return .{ .x = rows.x, .y = rows.y + @as(f32, @floatFromInt(n)) * metrics.row_height - scroll, .width = rows.width, .height = metrics.row_height };
}

// Drawing and choosing.

pub fn drawMenu(ui: *Ui, area: Rect, can_undo: bool, can_redo: bool, has_settings: bool) Choice {
    paint.shadow(area, theme.radius.widget);
    paint.rounded(area, theme.radius.widget, theme.color.raised);
    for (std.enums.values(MenuItem)) |item| {
        const line = menuItem(area, item);
        const possible = switch (item) {
            .undo => can_undo,
            .redo => can_redo,
            .settings => has_settings,
            else => true,
        };
        if (possible and ui.over(line)) paint.rounded(line, theme.radius.control, theme.color.hover);
        const label = paint.inset(line, theme.space.s);
        ui.fonts.drawIn(.body, item.label(), label, if (possible) theme.color.text else theme.color.soft, .left);
        ui.fonts.drawIn(.label, item.keys(), label, theme.color.soft, .right);
        if (possible and ui.pressed(line)) return .{ .menu = item };
    }
    return .none;
}

fn drawCard(ui: *Ui, area: Rect, title: []const u8) void {
    paint.shadow(area, theme.radius.widget);
    paint.rounded(area, theme.radius.widget, theme.color.widget);
    ui.fonts.drawIn(.title, title, .{
        .x = area.x + metrics.pad,
        .y = area.y,
        .width = area.width - 2 * metrics.pad,
        .height = theme.widget.title_height,
    }, theme.color.text, .left);
}

pub fn drawUnsaved(ui: *Ui, area: Rect, action: Action, name: []const u8) Choice {
    drawCard(ui, area, "Unsaved changes");
    var buffer: [256]u8 = undefined;
    const question = text.format(&buffer, "Save the changes to {s} first?", .{name});
    const inner = body(area);
    ui.fonts.drawIn(.body, question, .{ .x = inner.x, .y = inner.y, .width = inner.width, .height = metrics.line }, theme.color.text, .left);
    if (button.labelled(ui, choice(area, 0), .accent, "Save")) return .{ .save_first = action };
    if (button.labelled(ui, choice(area, 1), .raised, "Don't save")) return .{ .discard = action };
    if (button.labelled(ui, choice(area, 2), .raised, "Cancel") or ui.input.escape) return .close;
    return .none;
}

pub fn drawSaveAs(ui: *Ui, io: std.Io, area: Rect, save: *SaveAs) Choice {
    drawCard(ui, area, "Save project");
    const inner = body(area);
    var buffer: [std.fs.max_path_bytes + 16]u8 = undefined;
    ui.fonts.drawIn(.label, text.format(&buffer, "In {s}", .{save.folder}), .{
        .x = inner.x,
        .y = inner.y,
        .width = inner.width,
        .height = metrics.line,
    }, theme.color.soft, .left);

    const escape = ui.input.escape;
    const enter = ui.input.enter;
    const name_area = field(.save_as, area);
    // Escape closes the dialog, so the field mustn't swallow it.
    if (escape) return .close;
    if (save.name.frame(ui, .{ .kind = .name }, name_area, "Name")) {
        save.replacing = false;
        save.problem = null;
    }
    const message: Rect = .{ .x = inner.x, .y = name_area.y + name_area.height, .width = inner.width, .height = metrics.line };
    if (save.problem) |problem| ui.fonts.drawIn(.label, problem, message, theme.color.warn, .left);

    if (button.labelled(ui, choice(area, 1), .raised, "Cancel")) return .close;
    const confirmed = button.labelled(ui, choice(area, 0), .accent, if (save.replacing) "Replace" else "Save");
    if (!confirmed and !enter) return .none;

    const name = std.mem.trim(u8, save.name.text(), " ");
    if (name.len == 0 or name[0] == '.' or std.mem.findScalar(u8, name, '/') != null) {
        save.problem = "A name can't be empty, start with a dot or hold a slash.";
        return .none;
    }
    const ending = if (std.mem.endsWith(u8, name, extension)) "" else extension;
    const path = std.fmt.bufPrint(&save.path_buffer, "{s}/{s}{s}", .{ save.folder, name, ending }) catch {
        save.problem = "That name is too long.";
        return .none;
    };
    const taken = if (std.Io.Dir.cwd().statFile(io, path, .{})) |_| true else |_| false;
    if (taken and !save.replacing) {
        save.replacing = true;
        save.problem = "A project with this name exists.";
        // Enter again, or the button, goes through; the name field keeps the keys.
        ui.focus = .{ .kind = .name };
        return .none;
    }
    return .{ .save = path };
}

pub fn drawOpen(ui: *Ui, area: Rect, open: *Open) Choice {
    drawCard(ui, area, "Open project");
    if (ui.input.escape) return .close;
    if (open.search.frame(ui, .{ .kind = .name }, field(.open, area), "Search")) open.scroll = 0;

    const rows = list(area);
    var count: usize = 0;
    while (open.visible(count) != null) count += 1;
    if (ui.over(rows)) open.scroll -= ui.input.wheel * metrics.row_height;
    const height = @as(f32, @floatFromInt(count)) * metrics.row_height;
    open.scroll = std.math.clamp(open.scroll, 0, @max(0, height - rows.height));

    var chosen: Choice = .none;
    ui.pushClip(rows);
    for (0..count) |n| {
        const line = row(area, n, open.scroll);
        const file = open.visible(n).?;
        if (ui.over(line)) paint.rounded(line, theme.radius.small, theme.color.hover);
        const name = file.name[0 .. file.name.len - extension.len];
        ui.fonts.drawIn(.body, name, paint.inset(line, theme.space.s), theme.color.text, .left);
        const enter_first = n == 0 and ui.input.enter;
        if (ui.pressed(line) or enter_first) {
            if (std.fmt.bufPrint(&open.path_buffer, "{s}/{s}", .{ open.folder, file.name })) |path| {
                chosen = .{ .open = path };
            } else |_| {}
        }
    }
    if (count == 0) {
        var buffer: [64]u8 = undefined;
        const nothing = if (open.failure) |err|
            text.format(&buffer, "Can't read the folder: {s}", .{@errorName(err)})
        else if (open.files.len == 0) "No projects yet." else "Nothing matches.";
        ui.fonts.drawIn(.body, nothing, row(area, 0, 0), theme.color.soft, .centre);
    }
    ui.popClip();
    ui.fonts.drawIn(.label, open.folder, .{ .x = rows.x, .y = rows.y + rows.height, .width = rows.width, .height = metrics.line }, theme.color.soft, .left);
    return chosen;
}

/// `seconds` as m:ss.
fn clock(buffer: []u8, seconds: f64) [:0]const u8 {
    const whole: u64 = @intFromFloat(@max(0, @round(seconds)));
    return text.format(buffer, "{d}:{d:0>2}", .{ whole / 60, whole % 60 });
}

pub fn drawRender(ui: *Ui, io: std.Io, area: Rect, render: *Render) Choice {
    var title_buffer: [256]u8 = undefined;
    const title: []const u8 = switch (render.phase) {
        .setup => "Render to WAV",
        .rendering => text.format(&title_buffer, "Rendering {s}", .{render.shownName()}),
        .done => text.format(&title_buffer, "Rendered {s}", .{render.shownName()}),
        .failed => text.format(&title_buffer, "Couldn't render {s}", .{render.shownName()}),
    };
    drawCard(ui, area, title);
    const inner = body(area);
    const lines = struct {
        fn at(rect: Rect, n: f32) Rect {
            return .{ .x = rect.x, .y = rect.y + n * metrics.line, .width = rect.width, .height = metrics.line };
        }
    };
    var buffer: [std.fs.max_path_bytes + 64]u8 = undefined;
    var other: [64]u8 = undefined;
    var more: [64]u8 = undefined;
    switch (render.phase) {
        .setup => return drawRenderSetup(ui, io, area, render),
        .rendering => {
            const what = if (render.mode == .song) "Song" else patternLabel(render, &other);
            ui.fonts.drawIn(.body, text.format(&buffer, "{s}, {s}", .{ what, render.format.label() }), lines.at(inner, 0), theme.color.text, .left);
            const done = clock(&other, render.progress * render.length());
            const total = clock(&more, render.length());
            ui.fonts.drawIn(.body, text.format(&buffer, "{s} of {s}", .{ done, total }), lines.at(inner, 0), theme.color.soft, .right);
            const bar: Rect = .{ .x = inner.x, .y = inner.y + metrics.line + theme.space.s, .width = inner.width, .height = metrics.bar_height };
            paint.rounded(bar, metrics.bar_height / 2, theme.color.hover);
            if (render.progress > 0) paint.rounded(.{ .x = bar.x, .y = bar.y, .width = @max(metrics.bar_height, bar.width * render.progress), .height = bar.height }, metrics.bar_height / 2, theme.color.text);
            const note = lines.at(inner, 1);
            ui.fonts.drawIn(.body, "Playback stops while it renders.", .{ .x = note.x, .y = note.y + progressGap(), .width = note.width, .height = note.height }, theme.color.soft, .left);
            if (button.labelled(ui, choice(area, 0), .raised, "Cancel") or ui.input.escape) return .cancel_render;
        },
        .done => {
            const length = clock(&other, render.seconds);
            const summary = if (render.tail_seconds >= 0.05)
                text.format(&buffer, "{s}, with {d:.1} s of ring-out", .{ length, render.tail_seconds })
            else
                text.format(&buffer, "{s}", .{length});
            ui.fonts.drawIn(.body, summary, lines.at(inner, 0), theme.color.text, .left);
            const db = if (render.peak > 0) 20 * std.math.log10(render.peak) else -std.math.inf(f32);
            const clipped = render.peak > 1 and render.format != .float32;
            const peak = if (std.math.isInf(db)) "Silent" else text.format(&more, "Peak {s}{d:.1} dB", .{ if (db > 0) "+" else "", db });
            ui.fonts.drawIn(.body, peak, lines.at(inner, 0), if (clipped) theme.color.warn else theme.color.soft, .right);
            ui.fonts.drawIn(.label, render.path(), lines.at(inner, 1), theme.color.soft, .left);
            if (clipped) {
                ui.fonts.drawIn(.body, text.format(&buffer, "Above 0 dB: it clips in {s}.", .{render.format.label()}), lines.at(inner, 2), theme.color.warn, .left);
            }
            if (button.labelled(ui, choice(area, 0), .accent, "Done") or ui.input.escape or ui.input.enter) return .close;
        },
        .failed => {
            const why = render.failure orelse error.Unknown;
            ui.fonts.drawIn(.body, text.format(&buffer, "Error: {s}", .{@errorName(why)}), lines.at(inner, 0), theme.color.warn, .left);
            ui.fonts.drawIn(.label, render.path(), lines.at(inner, 1), theme.color.soft, .left);
            if (button.labelled(ui, choice(area, 0), .accent, "Close") or ui.input.escape or ui.input.enter) return .close;
        },
    }
    return .none;
}

fn drawRenderSetup(ui: *Ui, io: std.Io, area: Rect, render: *Render) Choice {
    const inner = body(area);
    var buffer: [std.fs.max_path_bytes + 16]u8 = undefined;
    ui.fonts.drawIn(.label, text.format(&buffer, "In {s}", .{render.folder}), .{ .x = inner.x, .y = inner.y, .width = inner.width, .height = metrics.line }, theme.color.soft, .left);

    const escape = ui.input.escape;
    const enter = ui.input.enter;
    if (escape) return .close;
    const name_area = renderField(area);
    if (render.name.frame(ui, .{ .kind = .name }, name_area, "Name")) {
        render.replacing = false;
        render.problem = null;
    }

    var pattern_buffer: [32]u8 = undefined;
    const pattern = patternLabel(render, &pattern_buffer);
    for (std.enums.values(RenderRow)) |which| {
        const first = renderOption(area, which, 0);
        const label = switch (which) {
            .what => "What",
            .format => "Format",
            .end => "End",
        };
        ui.fonts.drawIn(.body, label, .{ .x = inner.x, .y = first.y, .width = metrics.option_label, .height = first.height }, theme.color.soft, .left);
        switch (which) {
            .what => for ([_]Mode{ .song, .pattern }, 0..) |mode, n| {
                if (tab.draw(ui, renderOption(area, which, n), render.mode == mode, if (mode == .song) "Song" else pattern)) render.mode = mode;
            },
            .format => for (std.enums.values(Format), 0..) |format, n| {
                if (tab.draw(ui, renderOption(area, which, n), render.format == format, format.label())) render.format = format;
            },
            .end => for ([_]bool{ true, false }, 0..) |ring, n| {
                if (tab.draw(ui, renderOption(area, which, n), render.ring_out == ring, if (ring) "Ring out" else "Cut")) render.ring_out = ring;
            },
        }
    }

    const last = renderOption(area, .end, 0);
    const message: Rect = .{ .x = inner.x, .y = last.y + last.height + (metrics.option_row - metrics.option_height) / 2, .width = inner.width, .height = metrics.line };
    if (render.problem) |problem| {
        ui.fonts.drawIn(.label, problem, message, theme.color.warn, .left);
    } else {
        var length: [16]u8 = undefined;
        const rate = @as(f64, @floatFromInt(render.sample_rate)) / 1000;
        ui.fonts.drawIn(.label, text.format(&buffer, "{s} at {d:.0} BPM, {d} kHz", .{ clock(&length, render.length()), render.bpm, rate }), message, theme.color.soft, .left);
    }

    if (button.labelled(ui, choice(area, 1), .raised, "Cancel")) return .close;
    const confirmed = button.labelled(ui, choice(area, 0), .accent, if (render.replacing) "Replace" else "Render");
    if (!confirmed and !enter) return .none;

    const name = std.mem.trim(u8, render.name.text(), " ");
    if (name.len == 0 or name[0] == '.' or std.mem.findScalar(u8, name, '/') != null) {
        render.problem = "A name can't be empty, start with a dot or hold a slash.";
        return .none;
    }
    const ending = if (std.ascii.endsWithIgnoreCase(name, ".wav")) "" else ".wav";
    const written = std.fmt.bufPrint(&render.path_buffer, "{s}/{s}{s}", .{ render.folder, name, ending }) catch {
        render.problem = "That name is too long.";
        return .none;
    };
    render.path_len = written.len;
    const taken = if (std.Io.Dir.cwd().statFile(io, written, .{})) |_| true else |_| false;
    if (taken and !render.replacing) {
        render.replacing = true;
        render.problem = "A file with this name exists.";
        ui.focus = .{ .kind = .name };
        return .none;
    }
    return .render;
}

pub fn drawLoading(ui: *Ui, area: Rect, loading: *Loading) void {
    var buffer: [std.fs.max_path_bytes + 16]u8 = undefined;
    const name = std.fs.path.stem(loading.path());
    drawCard(ui, area, text.format(&buffer, "Opening {s}", .{name}));
    const inner = body(area);
    ui.fonts.drawIn(.body, "Loading its samples and starting its plugins\u{2026}", .{ .x = inner.x, .y = inner.y, .width = inner.width, .height = metrics.line }, theme.color.soft, .left);
    loading.drawn = true;
}

pub fn drawRecover(ui: *Ui, area: Rect, recover: *const Recover) Choice {
    drawCard(ui, area, "toonbank didn't close properly");
    const inner = body(area);
    var buffer: [std.fs.max_path_bytes + 64]u8 = undefined;
    const name = if (recover.of_len == 0) "an untitled project" else std.fs.path.stem(recover.of());
    const age = if (recover.minutes == 0)
        text.format(&buffer, "Changes to {s} were autosaved less than a minute ago.", .{name})
    else
        text.format(&buffer, "Changes to {s} were autosaved {d} min ago.", .{ name, recover.minutes });
    ui.fonts.drawIn(.body, age, .{ .x = inner.x, .y = inner.y, .width = inner.width, .height = metrics.line }, theme.color.text, .left);
    ui.fonts.drawIn(.body, "Restore them, or throw them away?", .{ .x = inner.x, .y = inner.y + metrics.line, .width = inner.width, .height = metrics.line }, theme.color.soft, .left);
    if (button.labelled(ui, choice(area, 0), .accent, "Restore") or ui.input.enter) return .restore;
    if (button.labelled(ui, choice(area, 1), .raised, "Discard")) return .discard_autosave;
    return .none;
}
