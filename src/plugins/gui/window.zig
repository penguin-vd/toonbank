//! A plugin's own window on X11: a child of the window the host gives (CLAP's `set_parent`),
//! drawn from the canvas's pixels and read for the mouse. It has its own connection to the X
//! server, turned by the host's timer on the main thread.
//!
//! libX11 is loaded when the first window opens, not linked: toonbank's core and our `.clap`
//! stay free of it until a window is wanted.

const std = @import("std");
const x = @import("x11");
const widgets = @import("widgets.zig");

/// The Xlib functions used, found in libX11 at run time.
const Xlib = struct {
    library: std.DynLib,
    XOpenDisplay: *const @TypeOf(x.XOpenDisplay),
    XCloseDisplay: *const @TypeOf(x.XCloseDisplay),
    XDefaultScreen: *const @TypeOf(x.XDefaultScreen),
    XDefaultVisual: *const @TypeOf(x.XDefaultVisual),
    XDefaultDepth: *const @TypeOf(x.XDefaultDepth),
    XDefaultGC: *const @TypeOf(x.XDefaultGC),
    XCreateSimpleWindow: *const @TypeOf(x.XCreateSimpleWindow),
    XDestroyWindow: *const @TypeOf(x.XDestroyWindow),
    XSelectInput: *const @TypeOf(x.XSelectInput),
    XMapWindow: *const @TypeOf(x.XMapWindow),
    XUnmapWindow: *const @TypeOf(x.XUnmapWindow),
    XPending: *const @TypeOf(x.XPending),
    XNextEvent: *const @TypeOf(x.XNextEvent),
    XCreateImage: *const @TypeOf(x.XCreateImage),
    XPutImage: *const @TypeOf(x.XPutImage),
    XFlush: *const @TypeOf(x.XFlush),

    fn load() !Xlib {
        var self: Xlib = undefined;
        self.library = std.DynLib.open("libX11.so.6") catch return error.NoX11;
        errdefer self.library.close();
        const info = @typeInfo(Xlib).@"struct";
        inline for (info.field_names, info.field_types) |name, T| {
            if (comptime std.mem.eql(u8, name, "library")) continue;
            @field(self, name) = self.library.lookup(T, name) orelse return error.NoX11;
        }
        return self;
    }
};

/// Loaded once, kept for the life of the program: a plugin's windows come and go.
var xlib: ?Xlib = null;

/// Two clicks this close in time make a double-click.
const double_click_ms = 400;

pub const Window = struct {
    display: *x.Display,
    window: x.Window,
    gc: x.GC,
    image: *x.XImage,
    width: u32,
    height: u32,
    input: widgets.Input = .{},
    last_click: x.Time = 0,
    /// Something happened that the next frame should draw.
    damaged: bool = true,

    /// A window of `width` by `height` inside the host's `parent`, showing `pixels` (which must
    /// outlive it).
    pub fn open(parent: usize, width: u32, height: u32, pixels: []u32) !Window {
        if (xlib == null) xlib = try Xlib.load();
        const l = &xlib.?;
        const display = l.XOpenDisplay(null) orelse return error.NoDisplay;
        errdefer _ = l.XCloseDisplay(display);
        const screen = l.XDefaultScreen(display);
        if (l.XDefaultDepth(display, screen) < 24) return error.UnsupportedDisplay;
        const window = l.XCreateSimpleWindow(display, @intCast(parent), 0, 0, width, height, 0, 0, 0x1a1a1a);
        if (window == 0) return error.NoWindow;
        errdefer _ = l.XDestroyWindow(display, window);
        _ = l.XSelectInput(display, window, x.ExposureMask | x.ButtonPressMask | x.ButtonReleaseMask | x.PointerMotionMask | x.LeaveWindowMask);
        const image = l.XCreateImage(display, l.XDefaultVisual(display, screen), 24, x.ZPixmap, 0, @ptrCast(pixels.ptr), width, height, 32, @intCast(width * 4)) orelse return error.NoImage;
        _ = l.XFlush(display);
        return .{ .display = display, .window = window, .gc = l.XDefaultGC(display, screen), .image = image, .width = width, .height = height };
    }

    pub fn close(self: *Window) void {
        const l = &xlib.?;
        // The pixels are the canvas's, not the image's to free.
        self.image.data = null;
        if (self.image.f.destroy_image) |destroy| _ = destroy(self.image);
        _ = l.XDestroyWindow(self.display, self.window);
        _ = l.XCloseDisplay(self.display);
    }

    pub fn show(self: *Window) void {
        _ = xlib.?.XMapWindow(self.display, self.window);
        _ = xlib.?.XFlush(self.display);
        self.damaged = true;
    }

    pub fn hide(self: *Window) void {
        _ = xlib.?.XUnmapWindow(self.display, self.window);
        _ = xlib.?.XFlush(self.display);
    }

    /// Takes what the X server says: the mouse, and what needs drawing again.
    pub fn poll(self: *Window) void {
        const l = &xlib.?;
        while (l.XPending(self.display) > 0) {
            var event: x.XEvent = undefined;
            _ = l.XNextEvent(self.display, &event);
            switch (event.type) {
                x.Expose => self.damaged = true,
                x.MotionNotify => {
                    self.input.x = @floatFromInt(event.xmotion.x);
                    self.input.y = @floatFromInt(event.xmotion.y);
                    self.input.fine = event.xmotion.state & x.ShiftMask != 0;
                    self.damaged = true;
                },
                x.ButtonPress => {
                    const b = event.xbutton;
                    self.input.x = @floatFromInt(b.x);
                    self.input.y = @floatFromInt(b.y);
                    self.input.fine = b.state & x.ShiftMask != 0;
                    switch (b.button) {
                        1 => {
                            self.input.double = b.time -% self.last_click < double_click_ms;
                            self.last_click = if (self.input.double) 0 else b.time;
                            self.input.down = true;
                            self.input.pressed = true;
                        },
                        4 => self.input.wheel += 1,
                        5 => self.input.wheel -= 1,
                        else => {},
                    }
                    self.damaged = true;
                },
                x.ButtonRelease => if (event.xbutton.button == 1) {
                    self.input.down = false;
                    self.input.released = true;
                    self.damaged = true;
                },
                x.LeaveNotify => if (!self.input.down) {
                    self.input.x = -1;
                    self.input.y = -1;
                    self.damaged = true;
                },
                else => {},
            }
        }
    }

    /// Shows the pixels as they are now.
    pub fn present(self: *Window) void {
        const l = &xlib.?;
        _ = l.XPutImage(self.display, self.window, self.gc, self.image, 0, 0, 0, 0, self.width, self.height);
        _ = l.XFlush(self.display);
    }
};
