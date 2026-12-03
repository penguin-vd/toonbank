//! The browser widget: the library's folders and the samples in them, a filter, and the last one
//! auditioned. Click to hear a file, double-click or drag it into the channels to use it. Listing
//! a folder happens here on the UI thread; decoding doesn't.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const text = @import("../text.zig");
const icons = @import("../icons.zig");
const TextField = @import("../components/text_field.zig").TextField;
const scrollbar = @import("../components/scrollbar.zig");
const Ui = @import("../ui.zig").Ui;

const Rect = rl.Rectangle;
const Fonts = text.Fonts;
const metrics = theme.browser;

/// Where the library's folders come from.
pub const Source = union(enum) {
    /// The config file, read each time the library is shown, so an edit needs no restart.
    config: struct { path: []const u8, home: []const u8 },
    /// Given on the command line, or by the probe.
    folders: []const []const u8,
};

pub const Entry = struct {
    name: [:0]const u8,
    folder: bool,
    /// A library folder's full path.
    target: ?[:0]const u8 = null,
    /// A library folder that isn't there.
    missing: bool = false,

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
    /// Let go after dragging; where is for the caller to see.
    drop: []const u8,
    /// A right click on a file: `Browser.menuPath` is what its menu is about.
    menu,
};

/// What a right click on a file offers, in order.
pub const MenuItem = enum { add, clip, replace };

// Layout within the widget's content, pure so the probe can click it.

pub fn search(content: Rect) Rect {
    return .{ .x = content.x + metrics.pad, .y = content.y, .width = content.width - 2 * metrics.pad, .height = metrics.search_height };
}

fn caption(content: Rect) Rect {
    const above = search(content);
    return .{ .x = above.x + theme.space.s, .y = above.y + above.height + theme.space.xs, .width = above.width - theme.space.l, .height = metrics.caption_height };
}

fn previewArea(content: Rect) Rect {
    return .{
        .x = content.x + metrics.pad,
        .y = content.y + content.height - metrics.preview_height,
        .width = content.width - 2 * metrics.pad,
        .height = metrics.preview_height,
    };
}

pub fn list(content: Rect, has_preview: bool) Rect {
    const above = caption(content);
    const top = above.y + above.height;
    const below: f32 = if (has_preview) metrics.preview_height else metrics.pad;
    return .{
        .x = content.x + metrics.pad,
        .y = top,
        .width = content.width - 2 * metrics.pad,
        .height = @max(0, content.y + content.height - below - top),
    };
}

/// The `i`th line shown, `scroll` pixels down the list.
pub fn line(content: Rect, i: usize, scroll: f32, has_preview: bool) Rect {
    const area = list(content, has_preview);
    return .{
        .x = area.x,
        .y = area.y + @as(f32, @floatFromInt(i)) * metrics.row_height - scroll,
        .width = area.width,
        .height = metrics.row_height,
    };
}

/// The last file auditioned, copied so nothing here holds on to the sample.
const Preview = struct {
    name_buffer: [128]u8 = undefined,
    name_len: usize = 0,
    seconds: f64,
    sample_rate: u32,
    channels: u16,
    /// The loudest sample in each slice of the file.
    peaks: [256]f32,
};

pub const Browser = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    source: Source,
    /// The folder shown, absolute and owned; null shows the library's folders.
    location: ?[:0]u8 = null,
    /// The length of the library folder `location` is in: going up from there shows the library.
    root_len: usize = 0,
    /// ".." first, except in the library.
    entries: []const Entry = &.{},
    /// Holds `entries` and `shown`.
    arena: std.heap.ArenaAllocator,
    /// The entries the filter lets through.
    shown: []usize = &.{},
    shown_len: usize = 0,
    filter: TextField = .{},
    preview: ?Preview = null,
    /// Why the folder shows nothing, if it couldn't be read.
    failure: ?anyerror = null,
    scroll: f32 = 0,
    selected: ?usize = null,
    /// The file whose menu is open.
    menu: ?usize = null,
    /// The file under a held mouse button, and whether it has been pulled away.
    held: ?usize = null,
    dragging: bool = false,
    path_buffer: [std.fs.max_path_bytes]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, source: Source) Browser {
        var browser: Browser = .{ .gpa = gpa, .io = io, .source = source, .arena = .init(gpa) };
        browser.read();
        return browser;
    }

    pub fn deinit(self: *Browser) void {
        if (self.location) |path| self.gpa.free(path);
        self.arena.deinit();
        self.* = undefined;
    }

    /// The file being dragged, for the label that follows the mouse.
    pub fn draggedName(self: *const Browser) ?[:0]const u8 {
        return if (self.dragging) self.entries[self.held.?].name else null;
    }

    /// The path of the file being dragged.
    pub fn draggedPath(self: *Browser) ?[]const u8 {
        return if (self.dragging) self.fullPath(self.held.?) else null;
    }

    /// The entries shown, as indices into `entries`.
    pub fn visible(self: *const Browser) []const usize {
        return self.shown[0..self.shown_len];
    }

    pub fn setPreview(self: *Browser, name: []const u8, sample: core.sample.Sample) void {
        var preview: Preview = .{
            .seconds = sample.seconds(),
            .sample_rate = sample.sample_rate,
            .channels = sample.channels,
            .peaks = undefined,
        };
        preview.name_len = @min(name.len, preview.name_buffer.len);
        @memcpy(preview.name_buffer[0..preview.name_len], name[0..preview.name_len]);
        const frames = sample.frames();
        for (&preview.peaks, 0..) |*peak, i| {
            const from = i * frames / preview.peaks.len;
            // At least one frame, so a very short sample still draws.
            const to = @min(frames, @max(from + 1, (i + 1) * frames / preview.peaks.len));
            peak.* = 0;
            if (from >= to) continue;
            for (sample.left[from..to], sample.right[from..to]) |l, r| peak.* = @max(peak.*, @abs(l), @abs(r));
        }
        self.preview = preview;
    }

    fn open(self: *Browser, entry: Entry) void {
        const next: ?[:0]u8 = self.follow(entry) catch |err| {
            self.failure = err;
            return;
        };
        if (self.location) |path| self.gpa.free(path);
        self.location = next;
        self.filter.clear();
        self.read();
    }

    /// Where clicking the folder `entry` leads.
    fn follow(self: *Browser, entry: Entry) !?[:0]u8 {
        if (entry.target) |target| {
            const path = try self.gpa.dupeSentinel(u8, target, 0);
            self.root_len = path.len;
            return path;
        }
        const here = self.location.?;
        if (!std.mem.eql(u8, entry.name, "..")) return try std.fs.path.joinZ(self.gpa, &.{ here, entry.name });
        if (here.len <= self.root_len) return null;
        return try self.gpa.dupeSentinel(u8, std.fs.path.dirname(here) orelse return null, 0);
    }

    /// Reads the library's folders again, if it shows them.
    pub fn reloadLibrary(self: *Browser) void {
        if (self.location == null) self.read();
    }

    fn read(self: *Browser) void {
        _ = self.arena.reset(.retain_capacity);
        self.entries = &.{};
        self.shown = &.{};
        self.shown_len = 0;
        self.scroll = 0;
        self.selected = null;
        self.held = null;
        self.dragging = false;
        self.failure = null;
        const listed = if (self.location) |path| self.readFolder(path) else self.readLibrary();
        listed catch |err| {
            self.failure = err;
        };
        self.shown = self.arena.allocator().alloc(usize, self.entries.len) catch |err| {
            self.failure = err;
            return;
        };
        self.refilter();
    }

    /// The library's folders, in the order given.
    fn readLibrary(self: *Browser) !void {
        var config: ?core.config.Config = null;
        defer if (config) |*c| c.deinit();
        const folders = switch (self.source) {
            .folders => |folders| folders,
            .config => |from| blk: {
                config = try core.config.Config.load(self.gpa, self.io, from.path, from.home);
                break :blk config.?.library;
            },
        };
        const arena = self.arena.allocator();
        const entries = try arena.alloc(Entry, folders.len);
        for (entries, folders) |*entry, folder| {
            var missing = false;
            const target = std.Io.Dir.cwd().realPathFileAlloc(self.io, folder, arena) catch blk: {
                missing = true;
                break :blk try arena.dupeSentinel(u8, folder, 0);
            };
            const base = std.fs.path.basename(target);
            entry.* = .{
                .name = try arena.dupeSentinel(u8, if (base.len > 0) base else target, 0),
                .folder = true,
                .target = target,
                .missing = missing,
            };
        }
        self.entries = entries;
    }

    fn readFolder(self: *Browser, path: []const u8) !void {
        const arena = self.arena.allocator();
        var entries: std.ArrayList(Entry) = .empty;
        try entries.append(arena, .{ .name = "..", .folder = true });
        // The way out stays, whatever happens to the rest.
        self.entries = entries.items;

        var dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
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
        std.mem.sort(Entry, entries.items[1..], {}, Entry.lessThan);
        self.entries = entries.items;
    }

    fn refilter(self: *Browser) void {
        const wanted = self.filter.text();
        self.shown_len = 0;
        for (self.entries, 0..) |entry, i| {
            // The way up always shows.
            if (!std.mem.eql(u8, entry.name, "..") and std.ascii.findIgnoreCase(entry.name, wanted) == null) continue;
            self.shown[self.shown_len] = i;
            self.shown_len += 1;
        }
        self.scroll = 0;
    }

    fn fullPath(self: *Browser, i: usize) ?[]const u8 {
        const here = self.location orelse return self.entries[i].target;
        return std.fmt.bufPrint(&self.path_buffer, "{s}/{s}", .{
            std.mem.trimEnd(u8, here, "/"), self.entries[i].name,
        }) catch null;
    }

    /// The path of the file whose menu was opened, if it is still listed.
    pub fn menuPath(self: *Browser) ?[]const u8 {
        const i = self.menu orelse return null;
        if (i >= self.entries.len or self.entries[i].folder) return null;
        return self.fullPath(i);
    }

    pub fn frame(self: *Browser, ui: *Ui, content: Rect) Action {
        if (self.filter.frame(ui, .{ .kind = .search }, search(content), "Search this folder")) self.refilter();

        const above = caption(content);
        if (self.location) |path| {
            const folder = std.fs.path.basename(path);
            ui.fonts.drawIn(.label, if (folder.len > 0) folder else "/", above, theme.color.soft, .left);
            if (ui.over(above)) ui.tooltip("{s}", .{path});
        } else {
            ui.fonts.drawIn(.label, "Library", above, theme.color.soft, .left);
            if (ui.over(above)) switch (self.source) {
                .config => |from| ui.tooltip("Folders come from {s}", .{from.path}),
                .folders => ui.tooltip("Folders given on the command line", .{}),
            };
        }

        const action = self.interact(ui, content);
        self.drawList(ui, content);
        if (self.preview) |*preview| drawPreview(ui, content, preview);
        return action;
    }

    fn interact(self: *Browser, ui: *Ui, content: Rect) Action {
        const area = list(content, self.preview != null);
        if (ui.over(area)) {
            const height = @as(f32, @floatFromInt(self.shown_len)) * metrics.row_height;
            self.scroll = std.math.clamp(
                self.scroll - ui.input.wheel * metrics.scroll_rows * metrics.row_height,
                0,
                @max(0, height - area.height),
            );
        }

        scrollbar.frame(ui, .{ .kind = .scroll, .index = 7 }, scrollbar.outside(area, .right), &self.scroll, area.height, @as(f32, @floatFromInt(self.shown_len)) * metrics.row_height);

        if (self.held) |held| {
            if (ui.input.left_down) {
                const mouse = ui.input.mouse;
                const moved = @abs(mouse.x - ui.grab.x) + @abs(mouse.y - ui.grab.y);
                if (moved > theme.feel.drag_threshold) self.dragging = true;
                return .none;
            }
            const dragged = self.dragging;
            self.held = null;
            self.dragging = false;
            if (dragged) if (self.fullPath(held)) |path| return .{ .drop = path };
            return .none;
        }

        if (ui.input.right_pressed and ui.over(area)) {
            for (self.visible(), 0..) |i, n| {
                if (self.entries[i].folder or !ui.over(line(content, n, self.scroll, self.preview != null))) continue;
                self.selected = i;
                self.menu = i;
                return .menu;
            }
        }
        if (!ui.pressed(area)) return .none;
        for (self.visible(), 0..) |i, n| {
            if (!ui.over(line(content, n, self.scroll, self.preview != null))) continue;
            const entry = self.entries[i];
            if (entry.folder) {
                self.open(entry);
                return .none;
            }
            self.selected = i;
            const path = self.fullPath(i) orelse return .none;
            if (ui.doubleClick(.{ .kind = .file, .index = @intCast(i) })) return .{ .add = path };
            self.held = i;
            ui.grab = ui.input.mouse;
            return .{ .preview = path };
        }
        return .none;
    }

    fn drawList(self: *Browser, ui: *Ui, content: Rect) void {
        const area = list(content, self.preview != null);
        ui.pushClip(area);
        defer ui.popClip();
        if (self.failure) |err| {
            var buffer: [128]u8 = undefined;
            const what = if (self.location != null) "this folder" else "the config file";
            const message = text.format(&buffer, "Can't read {s}: {s}", .{ what, @errorName(err) });
            ui.fonts.drawIn(.label, message, line(content, self.shown_len, self.scroll, self.preview != null), theme.color.alert, .left);
        }
        for (self.visible(), 0..) |i, n| {
            const entry = self.entries[i];
            const row = line(content, n, self.scroll, self.preview != null);
            if (row.y + row.height < area.y or row.y > area.y + area.height) continue;
            const picked = self.selected == i;
            if (picked) {
                paint.rounded(row, theme.radius.small, theme.color.hover);
            } else if (ui.over(row)) {
                paint.rounded(row, theme.radius.small, theme.color.raised);
            }
            const size = metrics.icon;
            const icon_area: Rect = .{ .x = row.x + theme.space.s, .y = row.y + (row.height - size) / 2, .width = size, .height = size };
            const color = if (entry.missing) theme.color.alert else if (entry.folder or picked) theme.color.accent else theme.color.soft;
            if (ui.over(row)) if (entry.target) |target| {
                ui.tooltip("{s}{s}", .{ target, if (entry.missing) " (not found)" else "" });
            };
            icons.draw(if (entry.folder) .folder else .sound, icon_area, color);
            ui.fonts.drawIn(.body, entry.name, .{
                .x = icon_area.x + size + theme.space.s,
                .y = row.y,
                .width = row.width - size - 3 * theme.space.s,
                .height = row.height,
            }, if (entry.missing) theme.color.soft else theme.color.text, .left);
        }
    }

    fn drawPreview(ui: *Ui, content: Rect, preview: *const Preview) void {
        const area = paint.inset(previewArea(content), theme.space.s);
        const title_height = Fonts.height(.strong);
        var buffer: [48]u8 = undefined;
        const length = text.format(&buffer, "{d:.2} s", .{preview.seconds});
        const length_width = ui.fonts.width(.caption, length);
        const title: Rect = .{ .x = area.x, .y = area.y, .width = area.width, .height = title_height };
        ui.fonts.drawIn(.caption, length, title, theme.color.soft, .right);
        var name_area = title;
        name_area.width -= length_width + theme.space.s;
        ui.fonts.drawIn(.strong, preview.name_buffer[0..preview.name_len], name_area, theme.color.text, .left);

        const wave: Rect = .{ .x = area.x, .y = title.y + title.height + theme.space.xs, .width = area.width, .height = metrics.waveform_height };
        const middle = wave.y + wave.height / 2;
        const columns: usize = @intFromFloat(@max(0, wave.width));
        for (0..columns) |x| {
            const peak = preview.peaks[x * preview.peaks.len / columns];
            const half = @max(0.5, @min(1, peak) * wave.height / 2);
            paint.fill(.{ .x = wave.x + @as(f32, @floatFromInt(x)), .y = middle - half, .width = 1, .height = 2 * half }, theme.color.accent);
        }

        const kilohertz = @as(f32, @floatFromInt(preview.sample_rate)) / 1000;
        const info = text.format(&buffer, "{d} kHz \u{b7} {s}", .{ kilohertz, if (preview.channels > 1) "stereo" else "mono" });
        ui.fonts.draw(.caption, info, area.x, wave.y + wave.height + theme.space.xs, theme.color.soft);
    }
};
