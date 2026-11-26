//! A plugin's own window, as the VST 3 interfaces see it: the plugin's view, embedded in a
//! window of ours by its X11 id; the frame it asks to resize through; and the run loop it hangs
//! its timers and file descriptors on, which the UI thread turns every frame. A VST2 editor
//! (`vst2.Editor`) embeds the same way and is idled every frame instead; a CLAP one
//! (`clap.Editor`) too, its timers and descriptors turned with VST 3's. No X11 here: the
//! window itself is the UI's (`ui/plugin_window.zig`). UI thread only.

const std = @import("std");
const c = @import("vst3");
const vst3 = @import("vst3.zig");
const vst2 = @import("vst2.zig");
const clap = @import("clap.zig");
const plugin = @import("plugin.zig");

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
    clap.turn();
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

/// A plugin's own editor, of either format.
pub const Editor = union(plugin.Format) {
    vst3: *View,
    vst2: *vst2.Editor,
    clap: *clap.Editor,

    /// The plugin's editor, if it has one that embeds in an X11 window.
    pub fn open(gpa: std.mem.Allocator, instance: plugin.Instance) !Editor {
        return switch (instance) {
            .vst3 => |i| .{ .vst3 = try View.open(gpa, i) },
            .vst2 => |i| .{ .vst2 = try vst2.Editor.open(gpa, i) },
            .clap => |i| .{ .clap = try clap.Editor.open(gpa, i) },
        };
    }

    /// The size the editor wants now.
    pub fn size(self: Editor) Size {
        return switch (self) {
            .vst3 => |e| e.size(),
            inline .vst2, .clap => |e| blk: {
                const s = e.size();
                break :blk .{ .width = s.width, .height = s.height };
            },
        };
    }

    /// Embeds the editor in the X11 window `window`.
    pub fn attach(self: Editor, window: usize) !void {
        return switch (self) {
            inline else => |e| e.attach(window),
        };
    }

    /// A size the plugin asked for since the last call, which the window should take.
    pub fn takeResize(self: Editor) ?Size {
        return switch (self) {
            .vst3 => |e| e.takeResize(),
            inline .vst2, .clap => |e| if (e.takeResize()) |s| .{ .width = s.width, .height = s.height } else null,
        };
    }

    /// Whether the editor can take another size than its own.
    pub fn canResize(self: Editor) bool {
        return switch (self) {
            inline .vst3, .clap => |e| e.canResize(),
            .vst2 => false,
        };
    }

    /// The size nearest `wanted` the editor can take.
    pub fn adjust(self: Editor, wanted: Size) Size {
        return switch (self) {
            .vst3 => |e| e.adjust(wanted),
            .clap => |e| blk: {
                const s = e.adjust(.{ .width = wanted.width, .height = wanted.height });
                break :blk .{ .width = s.width, .height = s.height };
            },
            .vst2 => self.size(),
        };
    }

    /// Tells the editor the window now has `to`.
    pub fn resized(self: Editor, to: Size) void {
        switch (self) {
            .vst3 => |e| e.resized(to),
            inline .vst2, .clap => |e| e.resized(.{ .width = to.width, .height = to.height }),
        }
    }

    /// Every UI frame: a VST2 editor draws and runs its timers when the host says so.
    pub fn idle(self: Editor) void {
        switch (self) {
            .vst3, .clap => {},
            .vst2 => |e| e.idle(),
        }
    }

    /// Before the instance goes, and before the window does.
    pub fn close(self: Editor, gpa: std.mem.Allocator) void {
        switch (self) {
            inline else => |e| e.close(gpa),
        }
    }
};

/// A VST 3 plugin's view.
const View = struct {
    view: *c.struct_Steinberg_IPlugView,
    frame: Frame = .{},
    attached: bool = false,

    /// The plugin's view, if it has one that embeds in an X11 window.
    fn open(gpa: std.mem.Allocator, instance: *vst3.Instance) !*View {
        const controller = instance.controller orelse return error.NoEditor;
        const view = controller.*.lpVtbl.*.createView.?(controller, "editor") orelse return error.NoEditor;
        errdefer _ = view.*.lpVtbl.*.release.?(view);
        if (view.*.lpVtbl.*.isPlatformTypeSupported.?(view, c.Steinberg_kPlatformTypeX11EmbedWindowID) != ok) return error.NoX11Editor;
        const self = try gpa.create(View);
        self.* = .{ .view = view };
        return self;
    }

    /// The size the view wants now.
    fn size(self: *View) Size {
        var rect: c.struct_Steinberg_ViewRect = .{};
        if (self.view.*.lpVtbl.*.getSize.?(self.view, &rect) != ok) return .{ .width = 400, .height = 300 };
        return .{ .width = @intCast(@max(1, rect.right - rect.left)), .height = @intCast(@max(1, rect.bottom - rect.top)) };
    }

    /// Embeds the view in the X11 window `window`.
    fn attach(self: *View, window: usize) !void {
        _ = self.view.*.lpVtbl.*.setFrame.?(self.view, @ptrCast(&self.frame));
        if (self.view.*.lpVtbl.*.attached.?(self.view, @ptrFromInt(window), c.Steinberg_kPlatformTypeX11EmbedWindowID) != ok) {
            _ = self.view.*.lpVtbl.*.setFrame.?(self.view, null);
            return error.AttachFailed;
        }
        self.attached = true;
    }

    /// A size the plugin asked for since the last call, which the window should take.
    fn takeResize(self: *View) ?Size {
        if (!self.frame.asked) return null;
        self.frame.asked = false;
        const r = self.frame.wanted;
        return .{ .width = @intCast(@max(1, r.right - r.left)), .height = @intCast(@max(1, r.bottom - r.top)) };
    }

    fn canResize(self: *View) bool {
        return self.view.*.lpVtbl.*.canResize.?(self.view) == ok;
    }

    fn adjust(self: *View, wanted: Size) Size {
        var rect: c.struct_Steinberg_ViewRect = .{ .right = @intCast(wanted.width), .bottom = @intCast(wanted.height) };
        if (self.view.*.lpVtbl.*.checkSizeConstraint.?(self.view, &rect) != ok) return self.size();
        return .{ .width = @intCast(@max(1, rect.right - rect.left)), .height = @intCast(@max(1, rect.bottom - rect.top)) };
    }

    /// Tells the view the window now has `to`.
    fn resized(self: *View, to: Size) void {
        var rect: c.struct_Steinberg_ViewRect = .{ .right = @intCast(to.width), .bottom = @intCast(to.height) };
        _ = self.view.*.lpVtbl.*.onSize.?(self.view, &rect);
    }

    /// Before the instance goes, and before the window does.
    fn close(self: *View, gpa: std.mem.Allocator) void {
        if (self.attached) _ = self.view.*.lpVtbl.*.removed.?(self.view);
        _ = self.view.*.lpVtbl.*.setFrame.?(self.view, null);
        _ = self.view.*.lpVtbl.*.release.?(self.view);
        gpa.destroy(self);
    }
};
