//! The file browser: folders and the samples in them. Click to hear one, double-click or drag it
//! into the rack to use it. Listing a folder happens here on the UI thread; decoding doesn't.

const std = @import("std");
const rl = @import("raylib");
const widgets = @import("widgets.zig");
const Ui = @import("input.zig").Ui;
const layout_zig = @import("layout.zig");
const Layout = layout_zig.Layout;

pub const Entry = struct {
    name: [:0]const u8,
    folder: bool,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        if (a.folder != b.folder) return a.folder;
        return std.ascii.lessThanIgnoreCase(a.name, b.name);
    }
};

/// What the user did with a file. Paths are valid until the next frame.
pub const Action = union(enum) {
    none,
    preview: []const u8,
    add: []const u8,
    /// Let go outside the browser.
    drop: []const u8,
};

pub const Browser = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The folder shown, absolute. Owned.
    path: [:0]u8,
    /// ".." first unless at the root.
    entries: []const Entry = &.{},
    /// Holds `entries`.
    arena: std.heap.ArenaAllocator,
    /// Why the folder shows nothing, if it couldn't be read.
    failure: ?anyerror = null,
    scroll: f32 = 0,
    selected: ?usize = null,
    /// The file under a held mouse button, and whether it has been pulled away.
    held: ?usize = null,
    dragging: bool = false,
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,

    const drag_distance = 6;

    pub fn init(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Browser {
        const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, path, gpa);
        var browser: Browser = .{ .gpa = gpa, .io = io, .path = absolute, .arena = .init(gpa) };
        browser.list();
        return browser;
    }

    pub fn deinit(self: *Browser) void {
        self.gpa.free(self.path);
        self.arena.deinit();
        self.* = undefined;
    }

    /// The file being dragged, for the label that follows the mouse.
    pub fn draggedName(self: *const Browser) ?[:0]const u8 {
        return if (self.dragging) self.entries[self.held.?].name else null;
    }

    fn open(self: *Browser, entry: Entry) void {
        const new = if (std.mem.eql(u8, entry.name, ".."))
            self.gpa.dupeSentinel(u8, std.fs.path.dirname(self.path) orelse return, 0)
        else
            std.fs.path.joinZ(self.gpa, &.{ self.path, entry.name });
        const path = new catch |err| {
            self.failure = err;
            return;
        };
        self.gpa.free(self.path);
        self.path = path;
        self.list();
    }

    fn list(self: *Browser) void {
        _ = self.arena.reset(.retain_capacity);
        self.entries = &.{};
        self.scroll = 0;
        self.selected = null;
        self.held = null;
        self.dragging = false;
        self.failure = null;
        self.read() catch |err| {
            self.failure = err;
        };
    }

    fn read(self: *Browser) !void {
        const arena = self.arena.allocator();
        var entries: std.ArrayList(Entry) = .empty;
        const has_parent = std.fs.path.dirname(self.path) != null;
        if (has_parent) try entries.append(arena, .{ .name = "..", .folder = true });
        // The way out stays, whatever happens to the rest.
        self.entries = entries.items;

        var dir = try std.Io.Dir.cwd().openDir(self.io, self.path, .{ .iterate = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |found| {
            if (found.name.len == 0 or found.name[0] == '.') continue;
            const kind = if (found.kind != .sym_link) found.kind else blk: {
                const target = dir.statFile(self.io, found.name, .{}) catch continue;
                break :blk target.kind;
            };
            const folder = kind == .directory;
            if (!folder and !(kind == .file and std.ascii.endsWithIgnoreCase(found.name, ".wav"))) continue;
            try entries.append(arena, .{ .name = try arena.dupeSentinel(u8, found.name, 0), .folder = folder });
        }
        const rest = entries.items[@intFromBool(has_parent)..];
        std.mem.sort(Entry, rest, {}, Entry.lessThan);
        self.entries = entries.items;
    }

    fn fullPath(self: *Browser, i: usize) ?[]const u8 {
        return std.fmt.bufPrint(&self.path_buffer, "{s}/{s}", .{
            std.mem.trimEnd(u8, self.path, "/"), self.entries[i].name,
        }) catch null;
    }

    pub fn frame(self: *Browser, ui: *Ui, layout: Layout) Action {
        const action = self.interact(ui, layout);
        self.draw(ui, layout);
        return action;
    }

    fn interact(self: *Browser, ui: *Ui, layout: Layout) Action {
        const area = layout.files();
        const mouse = ui.input.mouse;

        if (ui.over(area)) {
            const content = @as(f32, @floatFromInt(self.entries.len)) * layout_zig.file_height;
            self.scroll = std.math.clamp(
                self.scroll - ui.input.wheel * 3 * layout_zig.file_height,
                0,
                @max(0, content - area.height),
            );
        }

        if (self.held) |held| {
            if (ui.input.left_down) {
                const moved = @abs(mouse.x - ui.grab.x) + @abs(mouse.y - ui.grab.y);
                if (moved > drag_distance) self.dragging = true;
                return .none;
            }
            const dropped = self.dragging and !ui.over(layout.browser());
            self.held = null;
            self.dragging = false;
            if (dropped) if (self.fullPath(held)) |path| return .{ .drop = path };
            return .none;
        }

        if (!ui.clicked(area)) return .none;
        for (self.entries, 0..) |entry, i| {
            if (!ui.over(layout.file(i, self.scroll))) continue;
            if (entry.folder) {
                self.open(entry);
                return .none;
            }
            self.selected = i;
            const path = self.fullPath(i) orelse return .none;
            if (ui.doubleClick(.{ .kind = .file, .index = @intCast(i) })) return .{ .add = path };
            self.held = i;
            ui.grab = mouse;
            return .{ .preview = path };
        }
        return .none;
    }

    fn draw(self: *Browser, ui: *Ui, layout: Layout) void {
        const whole = layout.browser();
        rl.drawRectangleRec(whole, widgets.panel_dark);
        widgets.beginClip(whole);
        defer widgets.endClip();

        // The end of a long path says more than its start.
        const width: f32 = @floatFromInt(rl.measureText(self.path, 10));
        const x = whole.x + @min(10, whole.width - 10 - width);
        widgets.text(self.path, x, whole.y + 12, 10, widgets.dim);
        if (x < whole.x + 10) {
            rl.drawRectangleRec(.{ .x = whole.x, .y = whole.y + 8, .width = 28, .height = 18 }, widgets.panel_dark);
            widgets.text("...", whole.x + 10, whole.y + 12, 10, widgets.dim);
        }

        const area = layout.files();
        widgets.beginClip(area);
        if (self.failure) |err| {
            var buffer: [128]u8 = undefined;
            widgets.text(widgets.format(&buffer, "can't read: {s}", .{@errorName(err)}), 10, area.y + 30, 10, widgets.alert);
        }
        for (self.entries, 0..) |entry, i| {
            const line = layout.file(i, self.scroll);
            if (line.y + line.height < area.y or line.y > area.y + area.height) continue;
            if (self.selected == i) {
                rl.drawRectangleRec(line, widgets.hover);
            } else if (ui.over(line) and ui.over(area)) {
                rl.drawRectangleRec(line, widgets.panel);
            }
            if (entry.folder) {
                rl.drawRectangleRec(.{ .x = line.x + 10, .y = line.y + 7, .width = 5, .height = 2 }, widgets.accent);
                rl.drawRectangleRec(.{ .x = line.x + 10, .y = line.y + 9, .width = 12, .height = 7 }, widgets.accent);
            }
            widgets.text(entry.name, line.x + 28, line.y + 6, 10, widgets.bright);
        }
    }
};
