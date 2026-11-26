//! A plugin's own window, as the VST 3 interfaces see it: the plugin's view, embedded in a
//! window of ours by its X11 id; the frame it asks to resize through; and the run loop it hangs
//! its timers and file descriptors on, which the UI thread turns every frame. No X11 here: the
//! window itself is the UI's (`ui/plugin_window.zig`). UI thread only.

const std = @import("std");
const c = @import("vst3");
const vst3 = @import("vst3.zig");

const ok = c.Steinberg_kResultOk;
const max_handlers = 32;

fn same(a: [*c]const u8, b: [16]u8) bool {
    return std.mem.eql(u8, a[0..16], &b);
}

fn fixedRef(_: ?*anyopaque) callconv(.c) c.Steinberg_uint32 {
    return 1;
}

fn nowMs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// What plugins on Linux wait on: file descriptors to watch and timers to fire, all on the
/// UI thread. One for the whole program.
const RunLoop = extern struct {
    vtbl: *const c.struct_Steinberg_Linux_IRunLoopVtbl = &vtable,
    fds: [max_handlers]Watch = undefined,
    fd_count: u32 = 0,
    timers: [max_handlers]Timer = undefined,
    timer_count: u32 = 0,

    const Watch = extern struct { handler: *c.struct_Steinberg_Linux_IEventHandler, fd: c_int };
    const Timer = extern struct { handler: *c.struct_Steinberg_Linux_ITimerHandler, every: u64, next: u64 };

    const vtable: c.struct_Steinberg_Linux_IRunLoopVtbl = .{
        .queryInterface = query,
        .addRef = fixedRef,
        .release = fixedRef,
        .registerEventHandler = registerEventHandler,
        .unregisterEventHandler = unregisterEventHandler,
        .registerTimer = registerTimer,
        .unregisterTimer = unregisterTimer,
    };

    fn query(this: ?*anyopaque, iid: [*c]const u8, obj: [*c]?*anyopaque) callconv(.c) c.Steinberg_tresult {
        if (same(iid, c.Steinberg_FUnknown_iid) or same(iid, c.Steinberg_Linux_IRunLoop_iid)) {
            obj.* = this;
            return ok;
        }
        obj.* = null;
        return c.Steinberg_kNoInterface;
    }

    fn of(this: ?*anyopaque) *RunLoop {
        return @ptrCast(@alignCast(this));
    }

    fn registerEventHandler(this: ?*anyopaque, handler: [*c]c.struct_Steinberg_Linux_IEventHandler, fd: c.Steinberg_Linux_FileDescriptor) callconv(.c) c.Steinberg_tresult {
        const self = of(this);
        if (handler == null or self.fd_count == max_handlers) return c.Steinberg_kResultFalse;
        self.fds[self.fd_count] = .{ .handler = handler, .fd = fd };
        self.fd_count += 1;
        return ok;
    }

    fn unregisterEventHandler(this: ?*anyopaque, handler: [*c]c.struct_Steinberg_Linux_IEventHandler) callconv(.c) c.Steinberg_tresult {
        const self = of(this);
        var i: u32 = 0;
        while (i < self.fd_count) {
            if (self.fds[i].handler == handler) {
                self.fd_count -= 1;
                self.fds[i] = self.fds[self.fd_count];
            } else i += 1;
        }
        return ok;
    }

    fn registerTimer(this: ?*anyopaque, handler: [*c]c.struct_Steinberg_Linux_ITimerHandler, ms: c.Steinberg_Linux_TimerInterval) callconv(.c) c.Steinberg_tresult {
        const self = of(this);
        if (handler == null or self.timer_count == max_handlers) return c.Steinberg_kResultFalse;
        const every = @max(ms, 1);
        self.timers[self.timer_count] = .{ .handler = handler, .every = every, .next = nowMs() + every };
        self.timer_count += 1;
        return ok;
    }

    fn unregisterTimer(this: ?*anyopaque, handler: [*c]c.struct_Steinberg_Linux_ITimerHandler) callconv(.c) c.Steinberg_tresult {
        const self = of(this);
        var i: u32 = 0;
        while (i < self.timer_count) {
            if (self.timers[i].handler == handler) {
                self.timer_count -= 1;
                self.timers[i] = self.timers[self.timer_count];
            } else i += 1;
        }
        return ok;
    }

    /// Calls the handlers whose descriptor is ready and the timers that are due. Handlers may
    /// (un)register others while called, so each is looked up again.
    fn turn(self: *RunLoop) void {
        var polls: [max_handlers]std.c.pollfd = undefined;
        const n = self.fd_count;
        for (self.fds[0..n], polls[0..n]) |watch, *p| p.* = .{ .fd = watch.fd, .events = std.c.POLL.IN, .revents = 0 };
        if (n > 0 and std.c.poll(&polls, n, 0) > 0) {
            for (polls[0..n]) |p| {
                if (p.revents == 0) continue;
                const watch = for (self.fds[0..self.fd_count]) |w| {
                    if (w.fd == p.fd) break w;
                } else continue;
                watch.handler.lpVtbl.*.onFDIsSet.?(watch.handler, watch.fd);
            }
        }
        const now = nowMs();
        var i: u32 = 0;
        while (i < self.timer_count) : (i += 1) {
            const timer = &self.timers[i];
            if (timer.next > now) continue;
            timer.next = now + timer.every;
            const handler = timer.handler;
            handler.lpVtbl.*.onTimer.?(handler);
        }
    }
};

var run_loop: RunLoop = .{};

/// Fires the plugins' timers and file handlers. Call every frame on the UI thread.
pub fn turnRunLoop() void {
    run_loop.turn();
}

/// What the view sees of the window it lives in: it asks for a size, and finds the run loop.
const Frame = extern struct {
    vtbl: *const c.struct_Steinberg_IPlugFrameVtbl = &vtable,
    /// The size the plugin asked for, until the window takes it.
    wanted: c.struct_Steinberg_ViewRect = .{},
    asked: bool = false,

    const vtable: c.struct_Steinberg_IPlugFrameVtbl = .{
        .queryInterface = query,
        .addRef = fixedRef,
        .release = fixedRef,
        .resizeView = resizeView,
    };

    fn query(this: ?*anyopaque, iid: [*c]const u8, obj: [*c]?*anyopaque) callconv(.c) c.Steinberg_tresult {
        if (same(iid, c.Steinberg_FUnknown_iid) or same(iid, c.Steinberg_IPlugFrame_iid)) {
            obj.* = this;
            return ok;
        }
        if (same(iid, c.Steinberg_Linux_IRunLoop_iid)) {
            obj.* = &run_loop;
            return ok;
        }
        obj.* = null;
        return c.Steinberg_kNoInterface;
    }

    fn resizeView(this: ?*anyopaque, _: [*c]c.struct_Steinberg_IPlugView, size: [*c]c.struct_Steinberg_ViewRect) callconv(.c) c.Steinberg_tresult {
        const self: *Frame = @ptrCast(@alignCast(this));
        if (size == null) return c.Steinberg_kInvalidArgument;
        self.wanted = size.*;
        self.asked = true;
        return ok;
    }
};

pub const Size = struct { width: u32, height: u32 };

pub const Editor = struct {
    view: *c.struct_Steinberg_IPlugView,
    frame: Frame = .{},
    attached: bool = false,

    /// The plugin's view, if it has one that embeds in an X11 window.
    pub fn open(gpa: std.mem.Allocator, instance: *vst3.Instance) !*Editor {
        const controller = instance.controller orelse return error.NoEditor;
        const view = controller.*.lpVtbl.*.createView.?(controller, "editor") orelse return error.NoEditor;
        errdefer _ = view.*.lpVtbl.*.release.?(view);
        if (view.*.lpVtbl.*.isPlatformTypeSupported.?(view, c.Steinberg_kPlatformTypeX11EmbedWindowID) != ok) return error.NoX11Editor;
        const self = try gpa.create(Editor);
        self.* = .{ .view = view };
        return self;
    }

    /// The size the view wants now.
    pub fn size(self: *Editor) Size {
        var rect: c.struct_Steinberg_ViewRect = .{};
        if (self.view.*.lpVtbl.*.getSize.?(self.view, &rect) != ok) return .{ .width = 400, .height = 300 };
        return .{ .width = @intCast(@max(1, rect.right - rect.left)), .height = @intCast(@max(1, rect.bottom - rect.top)) };
    }

    /// Embeds the view in the X11 window `window`.
    pub fn attach(self: *Editor, window: usize) !void {
        _ = self.view.*.lpVtbl.*.setFrame.?(self.view, @ptrCast(&self.frame));
        if (self.view.*.lpVtbl.*.attached.?(self.view, @ptrFromInt(window), c.Steinberg_kPlatformTypeX11EmbedWindowID) != ok) {
            _ = self.view.*.lpVtbl.*.setFrame.?(self.view, null);
            return error.AttachFailed;
        }
        self.attached = true;
    }

    /// A size the plugin asked for since the last call, which the window should take.
    pub fn takeResize(self: *Editor) ?Size {
        if (!self.frame.asked) return null;
        self.frame.asked = false;
        const r = self.frame.wanted;
        return .{ .width = @intCast(@max(1, r.right - r.left)), .height = @intCast(@max(1, r.bottom - r.top)) };
    }

    /// Tells the view the window now has `to`.
    pub fn resized(self: *Editor, to: Size) void {
        var rect: c.struct_Steinberg_ViewRect = .{ .right = @intCast(to.width), .bottom = @intCast(to.height) };
        _ = self.view.*.lpVtbl.*.onSize.?(self.view, &rect);
    }

    /// Before the instance goes, and before the window does.
    pub fn close(self: *Editor, gpa: std.mem.Allocator) void {
        if (self.attached) _ = self.view.*.lpVtbl.*.removed.?(self.view);
        _ = self.view.*.lpVtbl.*.setFrame.?(self.view, null);
        _ = self.view.*.lpVtbl.*.release.?(self.view);
        gpa.destroy(self);
    }
};
