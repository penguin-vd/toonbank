//! Plugins' own windows: a plain X11 window each, in which the plugin's editor embeds itself.
//! They live beside raylib's window, on a display connection of their own, and close with the
//! window manager's close button, when asked, or when their plugin leaves the project.
//! UI thread.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const x = @import("x11");

const Plugin = core.plugin.Plugin;
const Editor = core.editor.Editor;

const Open = struct {
    plugin: *Plugin,
    editor: Editor,
    window: x.Window,
};

pub const Windows = struct {
    gpa: std.mem.Allocator,
    display: ?*x.Display = null,
    close_atom: x.Atom = 0,
    open: std.ArrayList(Open) = .empty,
    /// For the probe: made but never shown.
    hidden: bool = false,

    pub fn deinit(self: *Windows) void {
        while (self.open.items.len > 0) self.closeAt(self.open.items.len - 1);
        self.open.deinit(self.gpa);
        if (self.display) |display| _ = x.XCloseDisplay(display);
    }

    pub fn isOpen(self: *const Windows, plugin: *const Plugin) bool {
        for (self.open.items) |item| if (item.plugin == plugin) return true;
        return false;
    }

    /// Opens `plugin`'s editor in a window titled `title`, or closes it if it is open.
    pub fn toggle(self: *Windows, plugin: *Plugin, title: []const u8) !void {
        for (self.open.items, 0..) |item, i| if (item.plugin == plugin) return self.closeAt(i);
        const instance = plugin.instance orelse return error.NotLoaded;
        const display = self.display orelse blk: {
            const opened = x.XOpenDisplay(null) orelse return error.NoDisplay;
            self.display = opened;
            self.close_atom = x.XInternAtom(opened, "WM_DELETE_WINDOW", 0);
            break :blk opened;
        };
        const editor = try Editor.open(self.gpa, instance);
        errdefer editor.close(self.gpa);
        const size = editor.size();
        const screen = x.XDefaultScreen(display);
        const window = x.XCreateSimpleWindow(display, x.XDefaultRootWindow(display), 0, 0, size.width, size.height, 0, x.XBlackPixel(display, screen), x.XBlackPixel(display, screen));
        errdefer _ = x.XDestroyWindow(display, window);
        var name: [128]u8 = undefined;
        const n = @min(title.len, name.len - 1);
        @memcpy(name[0..n], title[0..n]);
        name[n] = 0;
        _ = x.XStoreName(display, window, &name);
        fixSize(display, window, size);
        var protocols = [_]x.Atom{self.close_atom};
        _ = x.XSetWMProtocols(display, window, &protocols, 1);
        if (!self.hidden) _ = x.XMapWindow(display, window);
        _ = x.XSync(display, 0);
        try editor.attach(window);
        try self.open.append(self.gpa, .{ .plugin = plugin.retain(), .editor = editor, .window = window });
        _ = x.XFlush(display);
    }

    /// Writes what `plugin`'s window shows to the PNG at `path`. For the probe's pictures: the
    /// window must be on screen.
    pub fn capture(self: *Windows, plugin: *const Plugin, path: [:0]const u8) !void {
        const display = self.display orelse return error.NotOpen;
        const item = for (self.open.items) |item| {
            if (item.plugin == plugin) break item;
        } else return error.NotOpen;
        _ = x.XSync(display, 0);
        var attributes: x.XWindowAttributes = undefined;
        if (x.XGetWindowAttributes(display, item.window, &attributes) == 0) return error.NoWindow;
        if (attributes.map_state != x.IsViewable) return error.NotShown;
        // What the editor covers, inside what the window got.
        const wanted = item.editor.size();
        const size: core.editor.Size = .{ .width = @min(wanted.width, @as(u32, @intCast(attributes.width))), .height = @min(wanted.height, @as(u32, @intCast(attributes.height))) };
        // A failed request mustn't end the program: Xlib's default handler would.
        const before = x.XSetErrorHandler(ignoreError);
        defer _ = x.XSetErrorHandler(before);
        const image = x.XGetImage(display, item.window, 0, 0, size.width, size.height, ~@as(c_ulong, 0), x.ZPixmap);
        _ = x.XSync(display, 0);
        if (image == null) return error.NoImage;
        defer _ = image.*.f.destroy_image.?(image);
        if (image.*.bits_per_pixel != 32) return error.UnknownPixels;
        const w: usize = size.width;
        const h: usize = size.height;
        const pixels = try self.gpa.alloc(u8, w * h * 4);
        defer self.gpa.free(pixels);
        for (0..h) |row| {
            const from = image.*.data + row * @as(usize, @intCast(image.*.bytes_per_line));
            for (0..w) |col| {
                const bgra = from[col * 4 ..][0..4];
                const to = pixels[(row * w + col) * 4 ..][0..4];
                to.* = .{ bgra[2], bgra[1], bgra[0], 255 };
            }
        }
        const picture: rl.Image = .{ .data = pixels.ptr, .width = @intCast(w), .height = @intCast(h), .mipmaps = 1, .format = .uncompressed_r8g8b8a8 };
        if (!rl.exportImage(picture, path)) return error.WriteFailed;
    }

    /// Tells the window manager the window is this size and no other: a tiling one then lets
    /// it float at that size rather than stretch it.
    fn fixSize(display: *x.Display, window: x.Window, size: core.editor.Size) void {
        var hints: x.XSizeHints = .{
            .flags = x.PMinSize | x.PMaxSize,
            .min_width = @intCast(size.width),
            .min_height = @intCast(size.height),
            .max_width = @intCast(size.width),
            .max_height = @intCast(size.height),
        };
        x.XSetWMNormalHints(display, window, &hints);
    }

    fn ignoreError(_: ?*x.Display, _: [*c]x.XErrorEvent) callconv(.c) c_int {
        return 0;
    }

    fn closeAt(self: *Windows, i: usize) void {
        const item = self.open.orderedRemove(i);
        item.editor.close(self.gpa);
        if (self.display) |display| {
            _ = x.XDestroyWindow(display, item.window);
            _ = x.XFlush(display);
        }
        item.plugin.release(self.gpa);
    }

    /// Turns the plugins' run loop, takes the windows' events and the plugins' size requests,
    /// and closes the windows whose plugin `keep` says is gone.
    pub fn update(self: *Windows, keep: anytype) void {
        core.editor.turnRunLoop();
        const display = self.display orelse return;
        while (x.XPending(display) > 0) {
            var event: x.XEvent = undefined;
            _ = x.XNextEvent(display, &event);
            if (event.type != x.ClientMessage) continue;
            const message = event.xclient;
            if (@as(x.Atom, @bitCast(message.data.l[0])) != self.close_atom) continue;
            for (self.open.items, 0..) |item, i| if (item.window == message.window) {
                self.closeAt(i);
                break;
            };
        }
        var i: usize = 0;
        while (i < self.open.items.len) {
            const item = self.open.items[i];
            if (!keep.has(item.plugin)) {
                self.closeAt(i);
                continue;
            }
            item.editor.idle();
            if (item.editor.takeResize()) |size| {
                fixSize(display, item.window, size);
                _ = x.XResizeWindow(display, item.window, size.width, size.height);
                item.editor.resized(size);
            }
            i += 1;
        }
        _ = x.XFlush(display);
    }
};
