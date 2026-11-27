//! Hosting CLAP plugins: `.clap` files, each a shared library with one or more plugins.
//!
//! A `Module` is a loaded `.clap` with its plugin factory; each `Instance` is one plugin, made,
//! initialised and activated for a sample rate and a largest block. CLAP has no separate
//! controller: the host keeps the parameter values the UI shows (`values`) and sends changes
//! to the plugin as events in its next block; edits in the plugin's own window come back as
//! events from that block, through a queue to the UI thread. A plugin's timers, file
//! descriptors and main-thread callbacks are turned every UI frame (`turn`).
//!
//! Everything here runs on the UI thread except `Instance.process` and `queueChange`, which
//! belong to the audio thread: they never allocate, lock or wait.

const std = @import("std");
const c = @import("clap");
const types = @import("types.zig");
const SpscQueue = @import("../util/spsc.zig").SpscQueue;

pub const Class = types.Class;
pub const Param = types.Param;
pub const Note = types.Note;
pub const Edit = types.Edit;
pub const Transport = types.Transport;

pub const max_block = 256;
pub const max_changes = 64;
pub const max_events = 512;
/// Audio ports used each way; a plugin's others get silence or go unheard.
const max_ports = 8;
/// Channels used each way, over all ports.
const max_channels = 16;

const version: c.clap_version_t = .{ .major = 1, .minor = 2, .revision = 10 };
const beat_factor: f64 = @floatFromInt(@as(i64, 1) << 31);

const ext = struct {
    const params = "clap.params";
    const state = "clap.state";
    const gui = "clap.gui";
    const audio_ports = "clap.audio-ports";
    const note_ports = "clap.note-ports";
    const timer_support = "clap.timer-support";
    const posix_fd_support = "clap.posix-fd-support";
    const thread_check = "clap.thread-check";
    const log = "clap.log";
    const latency = "clap.latency";
};
const factory_id = "clap.plugin-factory";
const window_api = "x11";

fn ext_(plugin: *const c.clap_plugin_t, comptime T: type, id: [:0]const u8) ?*const T {
    const found = plugin.get_extension.?(plugin, id) orelse return null;
    return @ptrCast(@alignCast(found));
}

/// The class id toonbank keeps for the CLAP plugin `id`: the first 16 bytes of its SHA-256, so
/// a project names a CLAP plugin as it names a VST 3 one.
pub fn cidOf(id: []const u8) [16]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(id, &digest, .{});
    return digest[0..16].*;
}

fn kindOf(descriptor: *const c.clap_plugin_descriptor_t) types.Kind {
    var kind: types.Kind = .other;
    var i: usize = 0;
    const features = descriptor.features orelse return .effect;
    while (features[i]) |feature| : (i += 1) {
        const name = std.mem.span(feature);
        if (std.mem.eql(u8, name, "instrument")) return .instrument;
        if (std.mem.eql(u8, name, "audio-effect")) kind = .effect;
    }
    return kind;
}

// The host's side, shared by every instance.

/// The UI thread: the one that loaded the first module.
var main_thread: ?std.Thread.Id = null;
/// Set while the audio thread is inside a plugin.
threadlocal var in_audio: bool = false;

/// Every instance made, so their timers and callbacks can be turned. UI thread.
var live: ?*Instance = null;

fn of(host: [*c]const c.clap_host_t) ?*Instance {
    if (host == null) return null;
    return @ptrCast(@alignCast(host.*.host_data orelse return null));
}

fn getExtension(_: [*c]const c.clap_host_t, id: [*c]const u8) callconv(.c) ?*const anyopaque {
    if (id == null) return null;
    const name = std.mem.span(id);
    const table = .{
        .{ ext.params, &host_params },
        .{ ext.state, &host_state },
        .{ ext.gui, &host_gui },
        .{ ext.audio_ports, &host_audio_ports },
        .{ ext.note_ports, &host_note_ports },
        .{ ext.timer_support, &host_timers },
        .{ ext.posix_fd_support, &host_fds },
        .{ ext.thread_check, &host_thread_check },
        .{ ext.log, &host_log },
        .{ ext.latency, &host_latency },
    };
    inline for (table) |entry| if (std.mem.eql(u8, name, entry[0])) return @ptrCast(entry[1]);
    return null;
}

fn requestRestart(_: [*c]const c.clap_host_t) callconv(.c) void {}
fn requestProcess(_: [*c]const c.clap_host_t) callconv(.c) void {}
fn requestCallback(host: [*c]const c.clap_host_t) callconv(.c) void {
    const self = of(host) orelse return;
    self.callback.store(true, .release);
}

const host_params: c.clap_host_params_t = .{
    .rescan = struct {
        fn f(host: [*c]const c.clap_host_t, flags: c.clap_param_rescan_flags) callconv(.c) void {
            const self = of(host) orelse return;
            if (in_audio) return;
            if (flags & (c.CLAP_PARAM_RESCAN_VALUES | c.CLAP_PARAM_RESCAN_ALL) != 0) self.readValues();
        }
    }.f,
    .clear = struct {
        fn f(_: [*c]const c.clap_host_t, _: c.clap_id, _: c.clap_param_clear_flags) callconv(.c) void {}
    }.f,
    // The plugin is always processing, so its next block flushes.
    .request_flush = struct {
        fn f(_: [*c]const c.clap_host_t) callconv(.c) void {}
    }.f,
};

const host_state: c.clap_host_state_t = .{
    .mark_dirty = struct {
        fn f(host: [*c]const c.clap_host_t) callconv(.c) void {
            const self = of(host) orelse return;
            self.dirty.store(true, .release);
        }
    }.f,
};

const host_gui: c.clap_host_gui_t = .{
    .resize_hints_changed = struct {
        fn f(_: [*c]const c.clap_host_t) callconv(.c) void {}
    }.f,
    .request_resize = struct {
        fn f(host: [*c]const c.clap_host_t, width: u32, height: u32) callconv(.c) bool {
            const self = of(host) orelse return false;
            self.wanted = .{ .width = @max(1, width), .height = @max(1, height) };
            return true;
        }
    }.f,
    .request_show = struct {
        fn f(_: [*c]const c.clap_host_t) callconv(.c) bool {
            return false;
        }
    }.f,
    .request_hide = struct {
        fn f(_: [*c]const c.clap_host_t) callconv(.c) bool {
            return false;
        }
    }.f,
    .closed = struct {
        fn f(_: [*c]const c.clap_host_t, _: bool) callconv(.c) void {}
    }.f,
};

const host_audio_ports: c.clap_host_audio_ports_t = .{
    .is_rescan_flag_supported = struct {
        fn f(_: [*c]const c.clap_host_t, _: u32) callconv(.c) bool {
            return false;
        }
    }.f,
    .rescan = struct {
        fn f(_: [*c]const c.clap_host_t, _: u32) callconv(.c) void {}
    }.f,
};

const host_note_ports: c.clap_host_note_ports_t = .{
    .supported_dialects = struct {
        fn f(_: [*c]const c.clap_host_t) callconv(.c) u32 {
            return c.CLAP_NOTE_DIALECT_CLAP | c.CLAP_NOTE_DIALECT_MIDI;
        }
    }.f,
    .rescan = struct {
        fn f(_: [*c]const c.clap_host_t, _: u32) callconv(.c) void {}
    }.f,
};

const host_latency: c.clap_host_latency_t = .{
    .changed = struct {
        fn f(_: [*c]const c.clap_host_t) callconv(.c) void {}
    }.f,
};

const host_thread_check: c.clap_host_thread_check_t = .{
    .is_main_thread = struct {
        fn f(_: [*c]const c.clap_host_t) callconv(.c) bool {
            return !in_audio and main_thread != null and std.Thread.getCurrentId() == main_thread.?;
        }
    }.f,
    .is_audio_thread = struct {
        fn f(_: [*c]const c.clap_host_t) callconv(.c) bool {
            return in_audio;
        }
    }.f,
};

const host_log: c.clap_host_log_t = .{
    .log = struct {
        fn f(_: [*c]const c.clap_host_t, severity: c.clap_log_severity, message: [*c]const u8) callconv(.c) void {
            // Never from the audio thread; only what the user may need to know.
            if (in_audio or message == null) return;
            if (severity == c.CLAP_LOG_ERROR or severity == c.CLAP_LOG_FATAL or severity == c.CLAP_LOG_HOST_MISBEHAVING) {
                std.log.warn("plugin: {s}", .{std.mem.span(message)});
            }
        }
    }.f,
};

// Timers and file descriptors, turned on the UI thread.

const max_handlers = 64;
const Timer = struct { instance: *Instance, id: c.clap_id, every: u64, next: u64 };
const Watch = struct { instance: *Instance, fd: c_int, flags: c.clap_posix_fd_flags_t };
var timers: [max_handlers]Timer = undefined;
var timer_count: usize = 0;
var next_timer: c.clap_id = 1;
var watches: [max_handlers]Watch = undefined;
var watch_count: usize = 0;

fn nowMs() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

const host_timers: c.clap_host_timer_support_t = .{
    .register_timer = struct {
        fn f(host: [*c]const c.clap_host_t, period: u32, id: [*c]c.clap_id) callconv(.c) bool {
            const self = of(host) orelse return false;
            if (timer_count == max_handlers or id == null) return false;
            const every = @max(period, 10);
            timers[timer_count] = .{ .instance = self, .id = next_timer, .every = every, .next = nowMs() + every };
            timer_count += 1;
            id.* = next_timer;
            next_timer += 1;
            return true;
        }
    }.f,
    .unregister_timer = struct {
        fn f(host: [*c]const c.clap_host_t, id: c.clap_id) callconv(.c) bool {
            const self = of(host) orelse return false;
            var i: usize = 0;
            while (i < timer_count) {
                if (timers[i].instance == self and timers[i].id == id) {
                    timer_count -= 1;
                    timers[i] = timers[timer_count];
                    return true;
                } else i += 1;
            }
            return false;
        }
    }.f,
};

const host_fds: c.clap_host_posix_fd_support_t = .{
    .register_fd = struct {
        fn f(host: [*c]const c.clap_host_t, fd: c_int, flags: c.clap_posix_fd_flags_t) callconv(.c) bool {
            const self = of(host) orelse return false;
            if (watch_count == max_handlers) return false;
            watches[watch_count] = .{ .instance = self, .fd = fd, .flags = flags };
            watch_count += 1;
            return true;
        }
    }.f,
    .modify_fd = struct {
        fn f(host: [*c]const c.clap_host_t, fd: c_int, flags: c.clap_posix_fd_flags_t) callconv(.c) bool {
            const self = of(host) orelse return false;
            for (watches[0..watch_count]) |*w| if (w.instance == self and w.fd == fd) {
                w.flags = flags;
                return true;
            };
            return false;
        }
    }.f,
    .unregister_fd = struct {
        fn f(host: [*c]const c.clap_host_t, fd: c_int) callconv(.c) bool {
            const self = of(host) orelse return false;
            var i: usize = 0;
            while (i < watch_count) {
                if (watches[i].instance == self and watches[i].fd == fd) {
                    watch_count -= 1;
                    watches[i] = watches[watch_count];
                    return true;
                } else i += 1;
            }
            return false;
        }
    }.f,
};

fn forget(self: *Instance) void {
    var i: usize = 0;
    while (i < timer_count) {
        if (timers[i].instance == self) {
            timer_count -= 1;
            timers[i] = timers[timer_count];
        } else i += 1;
    }
    i = 0;
    while (i < watch_count) {
        if (watches[i].instance == self) {
            watch_count -= 1;
            watches[i] = watches[watch_count];
        } else i += 1;
    }
}

/// Fires the plugins' due timers, their ready file descriptors and the main-thread callbacks
/// they asked for. Call every frame on the UI thread. Handlers may (un)register others while
/// called, so each list is read again as it goes.
pub fn turn() void {
    var polls: [max_handlers]std.c.pollfd = undefined;
    const n = watch_count;
    for (watches[0..n], polls[0..n]) |w, *p| {
        var events: i16 = 0;
        if (w.flags & c.CLAP_POSIX_FD_READ != 0) events |= std.c.POLL.IN;
        if (w.flags & c.CLAP_POSIX_FD_WRITE != 0) events |= std.c.POLL.OUT;
        p.* = .{ .fd = w.fd, .events = events, .revents = 0 };
    }
    if (n > 0 and std.c.poll(&polls, @intCast(n), 0) > 0) {
        for (polls[0..n]) |p| {
            if (p.revents == 0) continue;
            const w = for (watches[0..watch_count]) |w| {
                if (w.fd == p.fd) break w;
            } else continue;
            var flags: c.clap_posix_fd_flags_t = 0;
            if (p.revents & std.c.POLL.IN != 0) flags |= c.CLAP_POSIX_FD_READ;
            if (p.revents & std.c.POLL.OUT != 0) flags |= c.CLAP_POSIX_FD_WRITE;
            if (p.revents & (std.c.POLL.ERR | std.c.POLL.HUP) != 0) flags |= c.CLAP_POSIX_FD_ERROR;
            const support = w.instance.fd_support orelse continue;
            support.on_fd.?(w.instance.plugin, w.fd, flags);
        }
    }
    const now = nowMs();
    var i: usize = 0;
    while (i < timer_count) : (i += 1) {
        const timer = &timers[i];
        if (timer.next > now) continue;
        timer.next = now + timer.every;
        const instance = timer.instance;
        const support = instance.timer_support orelse continue;
        support.on_timer.?(instance.plugin, timer.id);
    }
    var at = live;
    while (at) |instance| : (at = instance.next) {
        if (instance.callback.swap(false, .acq_rel)) instance.plugin.on_main_thread.?(instance.plugin);
    }
}

// Modules and the plugins in them.

pub const Module = struct {
    /// Null for one linked into toonbank.
    library: ?std.DynLib,
    entry: *const c.clap_plugin_entry_t,
    factory: *const c.clap_plugin_factory_t,
    classes: std.ArrayList(Class) = .empty,
    /// The instances still open on it.
    users: u32 = 0,
    /// Its host is gone: it closes with its last instance.
    orphaned: bool = false,

    /// Loads the `.clap` at `path` and lists its plugins. Runs the plugin's code: trust the
    /// folder.
    pub fn open(gpa: std.mem.Allocator, path: []const u8) !*Module {
        const z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(z);
        var library = std.DynLib.openZ(z) catch {
            if (std.c.dlerror()) |why| std.log.warn("can't load {s}: {s}", .{ path, why });
            return error.NotAPlugin;
        };
        errdefer library.close();
        const entry = library.lookup(*const c.clap_plugin_entry_t, "clap_entry") orelse return error.NoEntry;
        return fromEntry(gpa, library, entry, z);
    }

    /// The plugins of an entry linked into toonbank: our own.
    pub fn openLinked(gpa: std.mem.Allocator, entry: *const c.clap_plugin_entry_t, name: []const u8) !*Module {
        const z = try gpa.dupeSentinel(u8, name, 0);
        defer gpa.free(z);
        return fromEntry(gpa, null, entry, z);
    }

    fn fromEntry(gpa: std.mem.Allocator, library: ?std.DynLib, entry: *const c.clap_plugin_entry_t, path: [:0]const u8) !*Module {
        if (main_thread == null) main_thread = std.Thread.getCurrentId();
        if (entry.clap_version.major < 1) return error.TooOld;
        if (!entry.init.?(path.ptr)) return error.InitFailed;
        errdefer entry.deinit.?();
        const found = entry.get_factory.?(factory_id) orelse return error.NoFactory;
        const factory: *const c.clap_plugin_factory_t = @ptrCast(@alignCast(found));
        const self = try gpa.create(Module);
        errdefer gpa.destroy(self);
        self.* = .{ .library = library, .entry = entry, .factory = factory };
        errdefer self.classes.deinit(gpa);
        const count = factory.get_plugin_count.?(factory);
        for (0..count) |i| {
            const descriptor = factory.get_plugin_descriptor.?(factory, @intCast(i));
            if (descriptor == null or descriptor.*.id == null or descriptor.*.name == null) continue;
            try self.classes.append(gpa, .named(cidOf(std.mem.span(descriptor.*.id)), std.mem.span(descriptor.*.name), kindOf(descriptor)));
        }
        return self;
    }

    /// The plugin id of the class `cid` names.
    fn idOf(self: *Module, cid: [16]u8) ?[*:0]const u8 {
        const count = self.factory.get_plugin_count.?(self.factory);
        for (0..count) |i| {
            const descriptor = self.factory.get_plugin_descriptor.?(self.factory, @intCast(i)) orelse continue;
            const id = descriptor.*.id orelse continue;
            if (std.mem.eql(u8, &cidOf(std.mem.span(id)), &cid)) return id;
        }
        return null;
    }

    /// Only once no instance is left.
    pub fn close(self: *Module, gpa: std.mem.Allocator) void {
        std.debug.assert(self.users == 0);
        self.entry.deinit.?();
        if (self.library) |*library| library.close();
        self.classes.deinit(gpa);
        gpa.destroy(self);
    }
};

pub const Size = struct { width: u32, height: u32 };

/// The plain range of a parameter, which the host shows as 0 to 1.
const Range = struct {
    min: f64,
    max: f64,
    stepped: bool,
    cookie: ?*anyopaque,

    fn plain(self: Range, normalized: f64) f64 {
        const v = self.min + std.math.clamp(normalized, 0, 1) * (self.max - self.min);
        return if (self.stepped) @round(v) else v;
    }

    fn normal(self: Range, plain_value: f64) f64 {
        if (self.max <= self.min) return 0;
        return std.math.clamp((plain_value - self.min) / (self.max - self.min), 0, 1);
    }
};

const Event = extern union {
    header: c.clap_event_header_t,
    note: c.clap_event_note_t,
    param: c.clap_event_param_value_t,
    midi: c.clap_event_midi_t,
};

pub const Instance = struct {
    module: *Module,
    plugin: *const c.clap_plugin_t = undefined,
    host: c.clap_host_t,
    params: []Param = &.{},
    ranges: []Range = &.{},
    /// Parameter id to its index in `params`.
    index: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// What the UI shows of each parameter, 0 to 1, by index. UI thread.
    values: []f64 = &.{},
    params_ext: ?*const c.clap_plugin_params_t = null,
    state_ext: ?*const c.clap_plugin_state_t = null,
    gui: ?*const c.clap_plugin_gui_t = null,
    timer_support: ?*const c.clap_plugin_timer_support_t = null,
    fd_support: ?*const c.clap_plugin_posix_fd_support_t = null,
    /// Notes go to it as CLAP notes, else as MIDI.
    clap_notes: bool = true,
    /// It takes MIDI too: how the pitch wheel and controllers reach it.
    midi_dialect: bool = false,
    has_notes: bool = false,
    /// The edits made in its own window, which come out of its blocks.
    edit_queue: SpscQueue(Edit, 256) = .{},
    /// The edits taken from the queue, for the host. UI thread.
    edits: [max_changes]Edit = undefined,
    /// It asked for `on_main_thread`.
    callback: std.atomic.Value(bool) = .init(false),
    /// Its state changed inside it.
    dirty: std.atomic.Value(bool) = .init(false),
    /// A size its window asked for.
    wanted: ?Size = null,
    gui_open: bool = false,
    next: ?*Instance = null,
    sample_rate: f64,

    // The audio thread's.
    started: bool = false,
    /// It wouldn't activate again after a `reset`: it is left alone.
    inactive: bool = false,
    steady: i64 = 0,
    inputs: [max_ports]c.clap_audio_buffer_t = undefined,
    outputs: [max_ports]c.clap_audio_buffer_t = undefined,
    input_count: u32 = 0,
    output_count: u32 = 0,
    in_pointers: [max_channels][*c]f32 = undefined,
    out_pointers: [max_channels][*c]f32 = undefined,
    /// The buffers behind the pointers. Owned.
    buffers: []f32 = &.{},
    changes: [max_changes]Edit = undefined,
    change_count: u32 = 0,
    events: [max_events]Event = undefined,
    event_count: u32 = 0,
    transport: c.clap_event_transport_t = undefined,
    in_events: c.clap_input_events_t = undefined,
    out_events: c.clap_output_events_t = undefined,

    /// Makes plugin `cid` of `module` and readies it for stereo at `sample_rate`.
    pub fn create(gpa: std.mem.Allocator, module: *Module, cid: [16]u8, sample_rate: f64) !*Instance {
        const id = module.idOf(cid) orelse return error.NoSuchClass;
        const self = try gpa.create(Instance);
        errdefer gpa.destroy(self);
        self.* = .{
            .module = module,
            .sample_rate = sample_rate,
            .host = .{
                .clap_version = version,
                .host_data = self,
                .name = "toonbank",
                .vendor = "toonbank",
                .url = "",
                .version = "0.1",
                .get_extension = getExtension,
                .request_restart = requestRestart,
                .request_process = requestProcess,
                .request_callback = requestCallback,
            },
        };
        self.in_events = .{ .ctx = self, .size = eventCount, .get = eventAt };
        self.out_events = .{ .ctx = self, .try_push = pushEvent };
        const made = module.factory.create_plugin.?(module.factory, &self.host, id);
        if (made == null) return error.CreateFailed;
        const plugin: *const c.clap_plugin_t = made;
        self.plugin = plugin;
        if (!plugin.init.?(plugin)) {
            plugin.destroy.?(plugin);
            return error.InitFailed;
        }
        errdefer {
            forget(self);
            plugin.destroy.?(plugin);
        }
        self.params_ext = ext_(plugin, c.clap_plugin_params_t, ext.params);
        self.state_ext = ext_(plugin, c.clap_plugin_state_t, ext.state);
        self.gui = ext_(plugin, c.clap_plugin_gui_t, ext.gui);
        self.timer_support = ext_(plugin, c.clap_plugin_timer_support_t, ext.timer_support);
        self.fd_support = ext_(plugin, c.clap_plugin_posix_fd_support_t, ext.posix_fd_support);

        try self.readPorts(gpa);
        errdefer gpa.free(self.buffers);
        try self.readParams(gpa);
        errdefer self.freeParams(gpa);

        if (!plugin.activate.?(plugin, sample_rate, 1, max_block)) return error.ActivateFailed;
        module.users += 1;
        self.next = live;
        live = self;
        return self;
    }

    fn readPorts(self: *Instance, gpa: std.mem.Allocator) !void {
        var channels: [2][max_ports]u32 = @splat(@splat(0));
        var counts: [2]u32 = .{ 0, 0 };
        if (ext_(self.plugin, c.clap_plugin_audio_ports_t, ext.audio_ports)) |ports| {
            for ([_]bool{ true, false }, 0..) |is_input, side| {
                const count = @min(ports.count.?(self.plugin, is_input), max_ports);
                var total: u32 = 0;
                for (0..count) |i| {
                    var info: c.clap_audio_port_info_t = undefined;
                    if (!ports.get.?(self.plugin, @intCast(i), is_input, &info)) continue;
                    const n = @min(info.channel_count, max_channels - total);
                    channels[side][counts[side]] = n;
                    counts[side] += 1;
                    total += n;
                }
            }
        }
        var total_channels: usize = 0;
        for (channels) |side| for (side) |n| {
            total_channels += n;
        };
        self.buffers = try gpa.alloc(f32, total_channels * max_block);
        @memset(self.buffers, 0);
        var next_buffer: usize = 0;
        for (0..2) |side| {
            const pointers = if (side == 0) &self.in_pointers else &self.out_pointers;
            const buffers = if (side == 0) &self.inputs else &self.outputs;
            var used: usize = 0;
            for (0..counts[side]) |p| {
                const n = channels[side][p];
                for (0..n) |k| {
                    pointers[used + k] = self.buffers[next_buffer * max_block ..].ptr;
                    next_buffer += 1;
                }
                buffers[p] = .{ .data32 = pointers[used..].ptr, .data64 = null, .channel_count = n, .latency = 0, .constant_mask = 0 };
                used += n;
            }
        }
        self.input_count = counts[0];
        self.output_count = counts[1];

        if (ext_(self.plugin, c.clap_plugin_note_ports_t, ext.note_ports)) |ports| {
            var info: c.clap_note_port_info_t = undefined;
            if (ports.count.?(self.plugin, true) > 0 and ports.get.?(self.plugin, 0, true, &info)) {
                self.has_notes = true;
                self.clap_notes = info.supported_dialects & c.CLAP_NOTE_DIALECT_CLAP != 0 or info.supported_dialects & c.CLAP_NOTE_DIALECT_MIDI == 0;
                self.midi_dialect = info.supported_dialects & c.CLAP_NOTE_DIALECT_MIDI != 0;
            }
        }
    }

    fn readParams(self: *Instance, gpa: std.mem.Allocator) !void {
        const params = self.params_ext orelse return;
        const count = params.count.?(self.plugin);
        var list: std.ArrayList(Param) = try .initCapacity(gpa, count);
        defer list.deinit(gpa);
        var ranges: std.ArrayList(Range) = try .initCapacity(gpa, count);
        defer ranges.deinit(gpa);
        for (0..count) |i| {
            var info: c.clap_param_info_t = undefined;
            if (!params.get_info.?(self.plugin, @intCast(i), &info)) continue;
            const range: Range = .{
                .min = info.min_value,
                .max = info.max_value,
                .stepped = info.flags & c.CLAP_PARAM_IS_STEPPED != 0,
                .cookie = info.cookie,
            };
            const name = std.mem.trim(u8, std.mem.sliceTo(&info.name, 0), " ");
            var param: Param = .{
                .id = info.id,
                .name = undefined,
                .name_len = @min(name.len, 64),
                .default = range.normal(info.default_value),
                .steps = if (range.stepped) @intFromFloat(@max(0, @min(info.max_value - info.min_value, 1 << 20))) else 0,
                .shown = info.flags & (c.CLAP_PARAM_IS_HIDDEN | c.CLAP_PARAM_IS_READONLY) == 0,
            };
            @memcpy(param.name[0..param.name_len], name[0..param.name_len]);
            list.appendAssumeCapacity(param);
            ranges.appendAssumeCapacity(range);
        }
        const n = list.items.len;
        var index: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        errdefer index.deinit(gpa);
        try index.ensureTotalCapacity(gpa, @intCast(n));
        for (list.items, 0..) |param, i| index.putAssumeCapacity(param.id, @intCast(i));
        const values = try gpa.alloc(f64, n);
        errdefer gpa.free(values);
        for (values, list.items) |*v, param| v.* = param.default;
        const owned_params = try list.toOwnedSlice(gpa);
        errdefer gpa.free(owned_params);
        self.ranges = try ranges.toOwnedSlice(gpa);
        self.params = owned_params;
        self.values = values;
        self.index = index;
        self.readValues();
    }

    fn freeParams(self: *Instance, gpa: std.mem.Allocator) void {
        gpa.free(self.params);
        gpa.free(self.ranges);
        gpa.free(self.values);
        self.index.deinit(gpa);
    }

    /// Takes every parameter's value from the plugin. UI thread.
    fn readValues(self: *Instance) void {
        const params = self.params_ext orelse return;
        for (self.params, self.ranges, self.values) |param, range, *v| {
            var plain: f64 = 0;
            if (params.get_value.?(self.plugin, param.id, &plain)) v.* = range.normal(plain);
        }
    }

    pub fn destroy(self: *Instance, gpa: std.mem.Allocator) void {
        const plugin = self.plugin;
        if (self.gui_open) if (self.gui) |gui| gui.destroy.?(plugin);
        var link = &live;
        while (link.*) |at| : (link = &at.next) if (at == self) {
            link.* = self.next;
            break;
        };
        forget(self);
        if (self.started) {
            // No block runs any more: the graphs playing it are gone.
            in_audio = true;
            plugin.stop_processing.?(plugin);
            in_audio = false;
        }
        if (!self.inactive) plugin.deactivate.?(plugin);
        plugin.destroy.?(plugin);
        self.freeParams(gpa);
        gpa.free(self.buffers);
        self.module.users -= 1;
        gpa.destroy(self);
    }

    fn indexOf(self: *const Instance, id: u32) ?usize {
        return if (self.index.get(id)) |i| i else null;
    }

    /// The edits made in the plugin's own window since the last call. UI thread.
    pub fn takeEdits(self: *Instance) []const Edit {
        var n: usize = 0;
        while (n < max_changes) {
            const e = self.edit_queue.pop() orelse break;
            if (self.indexOf(e.id)) |i| self.values[i] = e.value;
            self.edits[n] = e;
            n += 1;
        }
        return self.edits[0..n];
    }

    pub fn hasEditor(self: *Instance) bool {
        const gui = self.gui orelse return false;
        return gui.is_api_supported.?(self.plugin, window_api, false);
    }

    /// Whether the plugin's state changed inside it since the last call. UI thread.
    pub fn takeDirty(self: *Instance) bool {
        return self.dirty.swap(false, .acq_rel);
    }

    /// The parameter's value as the UI shows it, 0 to 1. UI thread.
    pub fn value(self: *Instance, id: u32) f64 {
        return if (self.indexOf(id)) |i| self.values[i] else 0;
    }

    /// Shows the value now; the plugin hears it through `queueChange`. UI thread.
    pub fn setValue(self: *Instance, id: u32, normalized: f64) void {
        if (self.indexOf(id)) |i| self.values[i] = std.math.clamp(normalized, 0, 1);
    }

    /// How the plugin shows `normalized`, with its unit. UI thread.
    pub fn display(self: *Instance, buffer: []u8, id: u32, normalized: f64) []const u8 {
        const i = self.indexOf(id) orelse return buffer[0..0];
        const plain = self.ranges[i].plain(normalized);
        if (self.params_ext) |params| if (buffer.len > 1) {
            @memset(buffer, 0);
            if (params.value_to_text.?(self.plugin, id, plain, buffer.ptr, @intCast(buffer.len - 1))) {
                return std.mem.trim(u8, std.mem.sliceTo(buffer, 0), " ");
            }
        };
        return std.fmt.bufPrint(buffer, "{d:.2}", .{plain}) catch buffer[0..0];
    }

    /// The plugin's state as bytes, owned by the caller. UI thread.
    pub fn saveState(self: *Instance, gpa: std.mem.Allocator) ![]u8 {
        const state = self.state_ext orelse return error.NoState;
        var sink: Sink = .{ .gpa = gpa };
        errdefer sink.bytes.deinit(gpa);
        const stream: c.clap_ostream_t = .{ .ctx = &sink, .write = Sink.write };
        if (!state.save.?(self.plugin, &stream) or sink.failed) return error.NoState;
        return sink.bytes.toOwnedSlice(gpa);
    }

    /// Restores a state `saveState` gave. UI thread.
    pub fn loadState(self: *Instance, bytes: []const u8) !void {
        const state = self.state_ext orelse return error.NoState;
        var source: Source = .{ .bytes = bytes };
        const stream: c.clap_istream_t = .{ .ctx = &source, .read = Source.read };
        if (!state.load.?(self.plugin, &stream)) return error.BadState;
        self.readValues();
    }

    // The audio thread.

    /// A parameter change for the next block.
    pub fn queueChange(self: *Instance, id: u32, normalized: f64) void {
        for (self.changes[0..self.change_count]) |*e| if (e.id == id) {
            e.value = normalized;
            return;
        };
        if (self.change_count == max_changes) return;
        self.changes[self.change_count] = .{ .id = id, .value = normalized };
        self.change_count += 1;
    }

    fn eventCount(list: [*c]const c.clap_input_events_t) callconv(.c) u32 {
        const self: *Instance = @ptrCast(@alignCast(list.*.ctx));
        return self.event_count;
    }

    fn eventAt(list: [*c]const c.clap_input_events_t, index: u32) callconv(.c) [*c]const c.clap_event_header_t {
        const self: *Instance = @ptrCast(@alignCast(list.*.ctx));
        if (index >= self.event_count) return null;
        return &self.events[index].header;
    }

    /// What the plugin says during a block: parameter edits in its own window go to the UI.
    fn pushEvent(list: [*c]const c.clap_output_events_t, event: [*c]const c.clap_event_header_t) callconv(.c) bool {
        const self: *Instance = @ptrCast(@alignCast(list.*.ctx));
        if (event == null) return false;
        const header = event.*;
        if (header.space_id != c.CLAP_CORE_EVENT_SPACE_ID or header.type != c.CLAP_EVENT_PARAM_VALUE) return true;
        const change: *const c.clap_event_param_value_t = @ptrCast(@alignCast(event));
        const i = self.indexOf(change.param_id) orelse return true;
        _ = self.edit_queue.push(.{ .id = change.param_id, .value = self.ranges[i].normal(change.value) });
        return true;
    }

    fn add(self: *Instance, event: Event) void {
        if (self.event_count == max_events) return;
        self.events[self.event_count] = event;
        self.event_count += 1;
    }

    fn follow(self: *Instance, transport: Transport) void {
        var flags: u32 = c.CLAP_TRANSPORT_HAS_TEMPO | c.CLAP_TRANSPORT_HAS_BEATS_TIMELINE |
            c.CLAP_TRANSPORT_HAS_SECONDS_TIMELINE | c.CLAP_TRANSPORT_HAS_TIME_SIGNATURE;
        if (transport.playing) flags |= c.CLAP_TRANSPORT_IS_PLAYING;
        if (transport.loop_beats > 0) flags |= c.CLAP_TRANSPORT_IS_LOOP_ACTIVE;
        const seconds = @as(f64, @floatFromInt(transport.frame)) / self.sample_rate;
        const seconds_per_beat = 60 / transport.bpm;
        self.transport = .{
            .header = .{ .size = @sizeOf(c.clap_event_transport_t), .time = 0, .space_id = c.CLAP_CORE_EVENT_SPACE_ID, .type = c.CLAP_EVENT_TRANSPORT, .flags = 0 },
            .flags = flags,
            .song_pos_beats = @intFromFloat(@round(transport.beats * beat_factor)),
            .song_pos_seconds = @intFromFloat(@round(seconds * beat_factor)),
            .tempo = transport.bpm,
            .tempo_inc = 0,
            .loop_start_beats = 0,
            .loop_end_beats = @intFromFloat(@round(transport.loop_beats * beat_factor)),
            .loop_start_seconds = 0,
            .loop_end_seconds = @intFromFloat(@round(transport.loop_beats * seconds_per_beat * beat_factor)),
            .bar_start = @intFromFloat(@round(transport.bar_start * beat_factor)),
            .bar_number = @intFromFloat(@floor(transport.bar_start / @as(f64, @floatFromInt(@max(1, transport.bar_beats))))),
            .tsig_num = @intCast(@max(1, transport.bar_beats)),
            .tsig_denom = 4,
        };
    }

    /// Forgets what it plays and its tails: deactivated and activated again. UI thread, while
    /// no block runs it; the next block starts it processing again.
    pub fn reset(self: *Instance) void {
        const plugin = self.plugin;
        if (self.started) {
            in_audio = true;
            plugin.stop_processing.?(plugin);
            in_audio = false;
            self.started = false;
        }
        if (!self.inactive) plugin.deactivate.?(plugin);
        self.inactive = !plugin.activate.?(plugin, self.sample_rate, 1, max_block);
        if (self.inactive) std.log.err("a CLAP plugin didn't activate again", .{});
    }

    /// Runs `left` and `right` through the plugin in place, with `notes` for an instrument.
    pub fn process(self: *Instance, left: []f32, right: []f32, notes: []const Note, transport: Transport) void {
        std.debug.assert(left.len <= max_block and right.len == left.len);
        if (self.inactive) return;
        in_audio = true;
        defer in_audio = false;
        const plugin = self.plugin;
        if (!self.started) self.started = plugin.start_processing.?(plugin);
        const frames = left.len;
        self.follow(transport);

        self.event_count = 0;
        for (self.changes[0..self.change_count]) |e| {
            const i = self.indexOf(e.id) orelse continue;
            const range = self.ranges[i];
            self.add(.{ .param = .{
                .header = .{ .size = @sizeOf(c.clap_event_param_value_t), .time = 0, .space_id = c.CLAP_CORE_EVENT_SPACE_ID, .type = c.CLAP_EVENT_PARAM_VALUE, .flags = 0 },
                .param_id = e.id,
                .cookie = range.cookie,
                .note_id = -1,
                .port_index = -1,
                .channel = -1,
                .key = -1,
                .value = range.plain(e.value),
            } });
        }
        self.change_count = 0;
        if (self.has_notes) for (notes) |note| {
            const time: u32 = @min(note.offset, @as(u32, @intCast(frames -| 1)));
            if (note.control != null) {
                // A plugin of only CLAP notes has no wheel to move.
                if (self.midi_dialect) self.add(.{ .midi = .{
                    .header = .{ .size = @sizeOf(c.clap_event_midi_t), .time = time, .space_id = c.CLAP_CORE_EVENT_SPACE_ID, .type = c.CLAP_EVENT_MIDI, .flags = 0 },
                    .port_index = 0,
                    .data = note.midi(),
                } });
            } else if (self.clap_notes) {
                self.add(.{ .note = .{
                    .header = .{ .size = @sizeOf(c.clap_event_note_t), .time = time, .space_id = c.CLAP_CORE_EVENT_SPACE_ID, .type = if (note.on) c.CLAP_EVENT_NOTE_ON else c.CLAP_EVENT_NOTE_OFF, .flags = 0 },
                    .note_id = -1,
                    .port_index = 0,
                    .channel = 0,
                    .key = note.key & 0x7f,
                    .velocity = note.velocity,
                } });
            } else {
                self.add(.{ .midi = .{
                    .header = .{ .size = @sizeOf(c.clap_event_midi_t), .time = time, .space_id = c.CLAP_CORE_EVENT_SPACE_ID, .type = c.CLAP_EVENT_MIDI, .flags = 0 },
                    .port_index = 0,
                    .data = note.midi(),
                } });
            }
        };

        for (self.inputs[0..self.input_count], 0..) |port, p| {
            for (0..port.channel_count) |k| {
                const to = port.data32[k][0..frames];
                if (p != 0) {
                    @memset(to, 0);
                } else if (port.channel_count == 1) {
                    for (to, left, right) |*t, l, r| t.* = 0.5 * (l + r);
                } else switch (k) {
                    0 => @memcpy(to, left),
                    1 => @memcpy(to, right),
                    else => @memset(to, 0),
                }
            }
        }
        for (self.outputs[0..self.output_count]) |port| {
            for (0..port.channel_count) |k| @memset(port.data32[k][0..frames], 0);
        }

        const block: c.clap_process_t = .{
            .steady_time = self.steady,
            .frames_count = @intCast(frames),
            .transport = &self.transport,
            .audio_inputs = if (self.input_count > 0) &self.inputs else null,
            .audio_outputs = if (self.output_count > 0) &self.outputs else null,
            .audio_inputs_count = self.input_count,
            .audio_outputs_count = self.output_count,
            .in_events = &self.in_events,
            .out_events = &self.out_events,
        };
        const status = if (self.started) plugin.process.?(plugin, &block) else c.CLAP_PROCESS_ERROR;
        self.steady += @intCast(frames);

        if (self.output_count == 0) return;
        if (status == c.CLAP_PROCESS_ERROR) {
            @memset(left, 0);
            @memset(right, 0);
            return;
        }
        const main = self.outputs[0];
        if (main.channel_count == 0) return;
        @memcpy(left, main.data32[0][0..frames]);
        @memcpy(right, main.data32[if (main.channel_count > 1) 1 else 0][0..frames]);
    }
};

/// Where a plugin writes its state.
const Sink = struct {
    gpa: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    failed: bool = false,

    fn write(stream: [*c]const c.clap_ostream_t, buffer: ?*const anyopaque, size: u64) callconv(.c) i64 {
        const self: *Sink = @ptrCast(@alignCast(stream.*.ctx));
        const from: [*]const u8 = @ptrCast(buffer orelse return -1);
        self.bytes.appendSlice(self.gpa, from[0..@intCast(size)]) catch {
            self.failed = true;
            return -1;
        };
        return @intCast(size);
    }
};

/// Where a plugin reads its state from.
const Source = struct {
    bytes: []const u8,
    position: usize = 0,

    fn read(stream: [*c]const c.clap_istream_t, buffer: ?*anyopaque, size: u64) callconv(.c) i64 {
        const self: *Source = @ptrCast(@alignCast(stream.*.ctx));
        const to: [*]u8 = @ptrCast(buffer orelse return -1);
        const n = @min(@as(usize, @intCast(size)), self.bytes.len - self.position);
        @memcpy(to[0..n], self.bytes[self.position..][0..n]);
        self.position += n;
        return @intCast(n);
    }
};

/// A plugin's own editor, embedded in an X11 window. UI thread.
pub const Editor = struct {
    instance: *Instance,

    pub fn open(gpa: std.mem.Allocator, instance: *Instance) !*Editor {
        const gui = instance.gui orelse return error.NoEditor;
        if (instance.gui_open) return error.AlreadyOpen;
        if (!gui.is_api_supported.?(instance.plugin, window_api, false)) return error.NoX11Editor;
        if (!gui.create.?(instance.plugin, window_api, false)) return error.NoEditor;
        instance.gui_open = true;
        const self = gpa.create(Editor) catch |err| {
            gui.destroy.?(instance.plugin);
            instance.gui_open = false;
            return err;
        };
        self.* = .{ .instance = instance };
        return self;
    }

    /// The size the editor wants now.
    pub fn size(self: *Editor) Size {
        var width: u32 = 0;
        var height: u32 = 0;
        if (!self.instance.gui.?.get_size.?(self.instance.plugin, &width, &height) or width == 0 or height == 0) return .{ .width = 400, .height = 300 };
        return .{ .width = width, .height = height };
    }

    /// Embeds the editor in the X11 window `window`.
    pub fn attach(self: *Editor, window: usize) !void {
        const gui = self.instance.gui.?;
        var parent: c.clap_window_t = .{ .api = window_api };
        parent.unnamed_0.x11 = window;
        if (!gui.set_parent.?(self.instance.plugin, &parent)) return error.AttachFailed;
        _ = gui.show.?(self.instance.plugin);
    }

    pub fn takeResize(self: *Editor) ?Size {
        defer self.instance.wanted = null;
        return self.instance.wanted;
    }

    pub fn canResize(self: *Editor) bool {
        return self.instance.gui.?.can_resize.?(self.instance.plugin);
    }

    /// The size nearest `wanted` the editor can take.
    pub fn adjust(self: *Editor, wanted: Size) Size {
        var width = wanted.width;
        var height = wanted.height;
        if (!self.instance.gui.?.adjust_size.?(self.instance.plugin, &width, &height) or width == 0 or height == 0) return self.size();
        return .{ .width = width, .height = height };
    }

    /// Tells the editor the window now has `to`.
    pub fn resized(self: *Editor, to: Size) void {
        const gui = self.instance.gui.?;
        if (gui.can_resize.?(self.instance.plugin)) _ = gui.set_size.?(self.instance.plugin, to.width, to.height);
    }

    pub fn close(self: *Editor, gpa: std.mem.Allocator) void {
        if (self.instance.gui_open) {
            const gui = self.instance.gui.?;
            _ = gui.hide.?(self.instance.plugin);
            gui.destroy.?(self.instance.plugin);
        }
        self.instance.gui_open = false;
        gpa.destroy(self);
    }
};

test "a CLAP id becomes a class id that stays the same" {
    const a = cidOf("org.surge-synth-team.surge-xt");
    try std.testing.expectEqualSlices(u8, &a, &cidOf("org.surge-synth-team.surge-xt"));
    try std.testing.expect(!std.mem.eql(u8, &a, &cidOf("org.surge-synth-team.surge-xt-fx")));
}

test "a parameter's plain range, shown from 0 to 1" {
    const range: Range = .{ .min = -24, .max = 24, .stepped = false, .cookie = null };
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), range.normal(0), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 12), range.plain(0.75), 1e-12);
    const steps: Range = .{ .min = 0, .max = 3, .stepped = true, .cookie = null };
    try std.testing.expectEqual(@as(f64, 2), steps.plain(0.6));
}

test "loads a plugin, lists its parameters, runs audio through it and keeps its state" {
    // Only with a plugin to try: TOONBANK_TEST_CLAP=/path/to/Plugin.clap.
    const gpa = std.testing.allocator;
    const path = std.mem.span(std.c.getenv("TOONBANK_TEST_CLAP") orelse return error.SkipZigTest);
    const module = try Module.open(gpa, path);
    defer module.close(gpa);
    try std.testing.expect(module.classes.items.len > 0);
    const class = module.classes.items[0];
    const instance = try Instance.create(gpa, module, class.cid, 48000);
    defer instance.destroy(gpa);

    var left: [max_block]f32 = undefined;
    var right: [max_block]f32 = undefined;
    var energy: f32 = 0;
    for (0..400) |block| {
        for (&left, &right, 0..) |*l, *r, i| {
            const t: f32 = @floatFromInt(block * max_block + i);
            l.* = 0.5 * @sin(t * 0.05);
            r.* = l.*;
        }
        const play = [_]Note{.{ .offset = 0, .key = 60, .velocity = 0.8, .on = true }};
        if (class.kind == .instrument) {
            @memset(&left, 0);
            @memset(&right, 0);
        }
        instance.process(&left, &right, if (class.kind == .instrument and block == 4) &play else &.{}, .{ .playing = true, .frame = block * max_block });
        for (left) |x| {
            try std.testing.expect(std.math.isFinite(x));
            energy += x * x;
        }
        turn();
    }
    try std.testing.expect(energy > 0);

    const state = try instance.saveState(gpa);
    defer gpa.free(state);
    try instance.loadState(state);
    if (instance.params.len > 0) {
        var buffer: [64]u8 = undefined;
        const first = instance.params[0];
        _ = instance.display(&buffer, first.id, instance.value(first.id));
        instance.setValue(first.id, 0.25);
        try std.testing.expectApproxEqAbs(@as(f64, 0.25), instance.value(first.id), 1e-12);
    }
}
