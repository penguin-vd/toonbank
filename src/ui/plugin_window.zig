//! Plugins' own editors, embedded in toonbank's window: each in a plain X11 window of ours (the
//! holder), a child of raylib's window, laid over the content of the widget that shows it. An
//! X11 child always lies over what raylib draws, so while something of ours covers the plugin
//! the holder is taken off the screen and the widget draws a picture of it instead, taken as it
//! went. They live on a display connection of their own. An editor stays open while a widget
//! places it every frame, and closes in the first frame none does, or when its plugin leaves
//! the project. UI thread.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const x = @import("x11");
const theme = @import("theme.zig");

const Plugin = core.plugin.Plugin;
const Editor = core.editor.Editor;
pub const Size = core.editor.Size;

/// How a widget shows an editor this frame.
pub const Show = enum {
    /// The plugin itself, which takes the mouse and draws as it likes.
    live,
    /// Something lies over it: a picture of it, drawn by the widget.
    frozen,
    /// Not shown, but kept open: the widget shows something else for now.
    hidden,
};

const Open = struct {
    plugin: *Plugin,
    editor: Editor,
    holder: x.Window,
    /// What a widget asked for this frame, and where: in the main window's pixels.
    placed: bool = true,
    show: Show = .hidden,
    rect: rl.Rectangle = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    /// What the holder is now.
    mapped: bool = false,
    at: [4]c_int = .{ 0, 0, 0, 0 },
    /// The picture shown while it is frozen.
    picture: ?rl.Texture2D = null,
};

pub const Windows = struct {
    gpa: std.mem.Allocator,
    display: ?*x.Display = null,
    /// The window the holders are children of: raylib's. Null puts them on the root as windows
    /// of their own, for the probe, whose own window is never shown.
    host: ?x.Window = null,
    open: std.ArrayList(Open) = .empty,
    /// For the probe: made but never shown.
    hidden: bool = false,

    pub fn deinit(self: *Windows) void {
        while (self.open.items.len > 0) self.closeAt(self.open.items.len - 1);
        self.open.deinit(self.gpa);
        if (self.display) |display| _ = x.XCloseDisplay(display);
    }

    fn find(self: *Windows, plugin: *const Plugin) ?*Open {
        for (self.open.items) |*item| if (item.plugin == plugin) return item;
        return null;
    }

    pub fn isOpen(self: *Windows, plugin: *const Plugin) bool {
        return self.find(plugin) != null;
    }

    /// Opens `plugin`'s editor, off the screen, if it isn't open; returns the size it wants.
    pub fn ensure(self: *Windows, plugin: *Plugin) !Size {
        if (self.find(plugin)) |item| {
            item.placed = true;
            return item.editor.size();
        }
        const instance = plugin.instance orelse return error.NotLoaded;
        const display = self.display orelse blk: {
            const opened = x.XOpenDisplay(null) orelse return error.NoDisplay;
            self.display = opened;
            break :blk opened;
        };
        const editor = try Editor.open(self.gpa, instance);
        errdefer editor.close(self.gpa);
        const size = editor.size();
        const parent = self.host orelse x.XDefaultRootWindow(display);
        const ground = theme.color.widget;
        const pixel = (@as(c_ulong, ground.r) << 16) | (@as(c_ulong, ground.g) << 8) | ground.b;
        const holder = x.XCreateSimpleWindow(display, parent, 0, 0, size.width, size.height, 0, pixel, pixel);
        errdefer _ = x.XDestroyWindow(display, holder);
        _ = x.XSync(display, 0);
        try editor.attach(holder);
        try self.open.append(self.gpa, .{ .plugin = plugin.retain(), .editor = editor, .holder = holder, .at = .{ 0, 0, @intCast(size.width), @intCast(size.height) } });
        _ = x.XFlush(display);
        return size;
    }

    /// Shows `plugin`'s open editor over `rect` this frame, in `show`'s way. Frozen, it returns
    /// the picture to draw, if one could be taken.
    pub fn place(self: *Windows, plugin: *const Plugin, rect: rl.Rectangle, show: Show) ?rl.Texture2D {
        const item = self.find(plugin) orelse return null;
        item.placed = true;
        item.rect = rect;
        if (show == .frozen and item.show == .live and item.mapped) self.takePicture(item);
        item.show = show;
        return if (show == .frozen) item.picture else null;
    }

    /// What is on the screen of the holder, as the picture shown while it is frozen. Only a
    /// holder on the screen has one; else the last stays.
    fn takePicture(self: *Windows, item: *Open) void {
        const pixels = self.grab(self.gpa, item, null) catch return;
        defer self.gpa.free(pixels.data);
        const picture: rl.Image = .{ .data = pixels.data.ptr, .width = @intCast(pixels.width), .height = @intCast(pixels.height), .mipmaps = 1, .format = .uncompressed_r8g8b8a8 };
        const texture = rl.loadTextureFromImage(picture) catch return;
        if (item.picture) |old| rl.unloadTexture(old);
        item.picture = texture;
    }

    const Pixels = struct { data: []u8, width: usize, height: usize };

    /// The holder's pixels, RGBA, as much as covers the editor, or at most `limit`.
    fn grab(self: *Windows, gpa: std.mem.Allocator, item: *const Open, limit: ?Size) !Pixels {
        const display = self.display orelse return error.NotOpen;
        _ = x.XSync(display, 0);
        var attributes: x.XWindowAttributes = undefined;
        if (x.XGetWindowAttributes(display, item.holder, &attributes) == 0) return error.NoWindow;
        if (attributes.map_state != x.IsViewable) return error.NotShown;
        const wanted = limit orelse item.editor.size();
        const w: u32 = @min(wanted.width, @as(u32, @intCast(attributes.width)));
        const h: u32 = @min(wanted.height, @as(u32, @intCast(attributes.height)));
        if (w == 0 or h == 0) return error.NoImage;
        // A failed request mustn't end the program: Xlib's default handler would.
        const before = x.XSetErrorHandler(ignoreError);
        defer _ = x.XSetErrorHandler(before);
        const image = x.XGetImage(display, item.holder, 0, 0, w, h, ~@as(c_ulong, 0), x.ZPixmap);
        _ = x.XSync(display, 0);
        if (image == null) return error.NoImage;
        defer _ = image.*.f.destroy_image.?(image);
        if (image.*.bits_per_pixel != 32) return error.UnknownPixels;
        const pixels = try gpa.alloc(u8, @as(usize, w) * h * 4);
        for (0..h) |row| {
            const from = image.*.data + row * @as(usize, @intCast(image.*.bytes_per_line));
            for (0..w) |col| {
                const bgra = from[col * 4 ..][0..4];
                const to = pixels[(row * w + col) * 4 ..][0..4];
                to.* = .{ bgra[2], bgra[1], bgra[0], 255 };
            }
        }
        return .{ .data = pixels, .width = w, .height = h };
    }

    /// Writes what `plugin`'s editor shows to the PNG at `path`. For the probe's pictures: the
    /// editor must be on the screen.
    pub fn capture(self: *Windows, plugin: *const Plugin, path: [:0]const u8) !void {
        const item = self.find(plugin) orelse return error.NotOpen;
        const pixels = try self.grab(self.gpa, item, null);
        defer self.gpa.free(pixels.data);
        const picture: rl.Image = .{ .data = pixels.data.ptr, .width = @intCast(pixels.width), .height = @intCast(pixels.height), .mipmaps = 1, .format = .uncompressed_r8g8b8a8 };
        if (!rl.exportImage(picture, path)) return error.WriteFailed;
    }

    fn ignoreError(_: ?*x.Display, _: [*c]x.XErrorEvent) callconv(.c) c_int {
        return 0;
    }

    fn closeAt(self: *Windows, i: usize) void {
        const item = self.open.orderedRemove(i);
        item.editor.close(self.gpa);
        if (item.picture) |picture| rl.unloadTexture(picture);
        if (self.display) |display| {
            _ = x.XDestroyWindow(display, item.holder);
            _ = x.XFlush(display);
        }
        item.plugin.release(self.gpa);
    }

    /// After the widgets have drawn: turns the plugins' run loop and passes on their size
    /// requests, puts each holder where its widget placed it, on or off the screen, and closes
    /// the editors no widget placed or whose plugin `keep` says is gone.
    pub fn update(self: *Windows, keep: anytype) void {
        core.editor.turnRunLoop();
        const display = self.display orelse return;
        // Events on a connection nobody reads pile up.
        while (x.XPending(display) > 0) {
            var event: x.XEvent = undefined;
            _ = x.XNextEvent(display, &event);
        }
        var i: usize = 0;
        while (i < self.open.items.len) {
            const item = &self.open.items[i];
            if (!item.placed or !keep.has(item.plugin)) {
                self.closeAt(i);
                continue;
            }
            item.placed = false;
            item.editor.idle();
            if (item.editor.takeResize()) |size| item.editor.resized(size);
            const want_mapped = item.show == .live and !self.hidden and item.rect.width >= 1 and item.rect.height >= 1;
            if (want_mapped) {
                const at = [4]c_int{
                    @intFromFloat(@round(item.rect.x)),
                    @intFromFloat(@round(item.rect.y)),
                    @intFromFloat(@max(1, @round(item.rect.width))),
                    @intFromFloat(@max(1, @round(item.rect.height))),
                };
                if (!std.mem.eql(c_int, &at, &item.at)) {
                    _ = x.XMoveResizeWindow(display, item.holder, at[0], at[1], @intCast(at[2]), @intCast(at[3]));
                    item.at = at;
                }
                if (!item.mapped) _ = x.XMapRaised(display, item.holder);
            } else if (item.mapped) _ = x.XUnmapWindow(display, item.holder);
            item.mapped = want_mapped;
            i += 1;
        }
        _ = x.XFlush(display);
    }
};
