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
const Ui = @import("ui.zig").Ui;

const Rect = rl.Rectangle;
const extension = core.project_file.extension;
const metrics = theme.dialog;

/// What waits for unsaved changes to be dealt with.
pub const Action = enum { new, open, quit };

pub const MenuItem = enum {
    new,
    open,
    save,
    save_as,
    undo,
    redo,

    fn label(self: MenuItem) [:0]const u8 {
        return switch (self) {
            .new => "New project",
            .open => "Open\u{2026}",
            .save => "Save",
            .save_as => "Save as\u{2026}",
            .undo => "Undo",
            .redo => "Redo",
        };
    }

    fn keys(self: MenuItem) [:0]const u8 {
        return switch (self) {
            .new => "Ctrl+N",
            .open => "Ctrl+O",
            .save => "Ctrl+S",
            .save_as => "Ctrl+Shift+S",
            .undo => "Ctrl+Z",
            .redo => "Ctrl+Y",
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

pub const Dialog = union(enum) {
    none,
    menu,
    /// A widget's dropdown list.
    dropdown: dropdown.List,
    save_as: SaveAs,
    open: Open,
    unsaved: Action,

    pub fn deinit(self: *Dialog, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .save_as => |*save| gpa.free(save.folder),
            .open => |*open| open.arena.deinit(),
            else => {},
        }
        self.* = .none;
    }
};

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
        .none, .menu, .dropdown => 0,
    };
    const tall = theme.widget.title_height + inner + metrics.pad;
    return .{
        .x = @round((width - metrics.width) / 2),
        .y = @round((height - tall) / 2),
        .width = metrics.width,
        .height = tall,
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

pub fn drawMenu(ui: *Ui, area: Rect, can_undo: bool, can_redo: bool) Choice {
    paint.shadow(area, theme.radius.widget);
    paint.rounded(area, theme.radius.widget, theme.color.raised);
    for (std.enums.values(MenuItem)) |item| {
        const line = menuItem(area, item);
        const possible = switch (item) {
            .undo => can_undo,
            .redo => can_redo,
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
