//! What turns one of our own plugins into a CLAP plugin. A plugin declares what it is, its
//! parameters and its sound, and this gives the rest: the entry and factory, the parameters
//! extension (values, text both ways, flush), state, a stereo audio port each way, and a
//! process that applies parameter changes on their exact frames.
//!
//! A plugin type `P` has:
//! - `pub const info: Info`
//! - `pub const params: []const Param`, its ids as given
//! - `pub fn init(gpa, sample_rate, values) !P` and `pub fn deinit(*P, gpa)`, on activation
//! - `pub fn set(*P, index, value)`: a parameter in its own units, never mid-block
//! - `pub fn reset(*P)` and `pub fn process(*P, left, right)`, in place, never allocating
//! - optionally `pub const View`, its window: `width`, `height`, `accent`, a `State` it keeps,
//!   and `draw(*gui.Ui, values, *State, meters)`; the framework opens it in the host's window
//!   (CLAP's gui extension, X11), turns it on the host's timer, and sends its knobs' moves to
//!   the host as parameter events with gestures, as any plugin's own window does
//! - optionally `pub const meter_count` and `pub fn readMeters(*P) [meter_count]f32`: levels
//!   for its window (peaks, gain reduction), each the highest since the last read, 0 or more;
//!   the framework reads them after every block and hands the window the highest since its
//!   last frame, without a lock
//!
//! The same code runs linked into toonbank (through its CLAP host, without `dlopen`) and as a
//! `.clap` file for other hosts (`src/clap_export.zig`).

const std = @import("std");
const c = @import("clap");
const SpscQueue = @import("../util/spsc.zig").SpscQueue;
const gui = struct {
    const font = @import("gui/font.zig");
    const widgets = @import("gui/widgets.zig");
    const window = @import("gui/window.zig");
};

pub const Info = struct {
    /// Reverse-DNS, as CLAP asks: "nl.toonbank.reverb".
    id: [:0]const u8,
    name: [:0]const u8,
    description: [:0]const u8 = "",
    /// CLAP's feature words: "audio-effect", "reverb", "stereo", ...
    features: []const [*:0]const u8,
};

pub const Unit = enum {
    none,
    percent,
    seconds,
    ms,
    hertz,
    db,
    /// Decibels up or down: a plus sign when up.
    gain,
    /// A compressor's ratio: "4.0:1".
    ratio,
};

/// A parameter, in its own units (seconds, Hz, a share from 0 to 1 shown as a percentage).
pub const Param = struct {
    id: u32,
    name: [:0]const u8,
    min: f64,
    max: f64,
    default: f64,
    unit: Unit = .none,
    /// The slider moves through the range by ratio (times, frequencies) rather than by step.
    log: bool = false,

    /// The plain value the host sees: the value itself, or a position from 0 to 1 when `log`.
    pub fn plainOf(self: Param, value: f64) f64 {
        if (!self.log) return std.math.clamp(value, self.min, self.max);
        const v = std.math.clamp(value, self.min, self.max);
        return @log(v / self.min) / @log(self.max / self.min);
    }

    pub fn valueOf(self: Param, plain: f64) f64 {
        if (!self.log) return std.math.clamp(plain, self.min, self.max);
        return self.min * std.math.pow(f64, self.max / self.min, std.math.clamp(plain, 0, 1));
    }

    /// Where a knob for it stands at `value`: 0 to 1, by ratio when `log`.
    pub fn position(self: Param, value: f64) f64 {
        if (self.log) return self.plainOf(value);
        if (self.max <= self.min) return 0;
        return (std.math.clamp(value, self.min, self.max) - self.min) / (self.max - self.min);
    }

    /// The value a knob for it gives at `at` (0 to 1).
    pub fn valueAt(self: Param, at: f64) f64 {
        if (self.log) return self.valueOf(at);
        return self.min + std.math.clamp(at, 0, 1) * (self.max - self.min);
    }

    fn plainMin(self: Param) f64 {
        return if (self.log) 0 else self.min;
    }

    fn plainMax(self: Param) f64 {
        return if (self.log) 1 else self.max;
    }

    /// The value as the user reads it, with its unit.
    pub fn format(self: Param, buffer: []u8, value: f64) []const u8 {
        return switch (self.unit) {
            .none => std.fmt.bufPrint(buffer, "{d:.2}", .{value}),
            .percent => std.fmt.bufPrint(buffer, "{d:.0} %", .{value * 100}),
            .seconds => if (value < 1)
                std.fmt.bufPrint(buffer, "{d:.0} ms", .{value * 1000})
            else
                std.fmt.bufPrint(buffer, "{d:.2} s", .{value}),
            .ms => if (value < 10)
                std.fmt.bufPrint(buffer, "{d:.1} ms", .{value})
            else
                std.fmt.bufPrint(buffer, "{d:.0} ms", .{value}),
            .hertz => if (value < 1000)
                std.fmt.bufPrint(buffer, "{d:.0} Hz", .{value})
            else
                std.fmt.bufPrint(buffer, "{d:.1} kHz", .{value / 1000}),
            .db => std.fmt.bufPrint(buffer, "{d:.1} dB", .{value}),
            .gain => std.fmt.bufPrint(buffer, "{s}{d:.1} dB", .{ if (value > 0.05) "+" else "", value }),
            .ratio => std.fmt.bufPrint(buffer, "{d:.1}:1", .{value}),
        } catch buffer[0..0];
    }

    /// What the user typed, in the unit shown: "2.5 s", "40 %", "6 kHz".
    pub fn parse(self: Param, text: []const u8) ?f64 {
        const trimmed = std.mem.trim(u8, text, " ");
        var end: usize = 0;
        while (end < trimmed.len and (std.ascii.isDigit(trimmed[end]) or trimmed[end] == '.' or trimmed[end] == '-' or trimmed[end] == '+')) end += 1;
        const number = std.fmt.parseFloat(f64, trimmed[0..end]) catch return null;
        const suffix = std.mem.trim(u8, trimmed[end..], " ");
        return switch (self.unit) {
            .percent => number / 100,
            .seconds => if (std.mem.eql(u8, suffix, "ms")) number / 1000 else number,
            .hertz => if (std.ascii.startsWithIgnoreCase(suffix, "k")) number * 1000 else number,
            else => number,
        };
    }
};

const version: c.clap_version_t = .{ .major = 1, .minor = 2, .revision = 10 };
const state_magic = "TBPS";
const state_version: u32 = 1;

fn Descriptor(comptime P: type) type {
    return struct {
        const features = blk: {
            var list: [P.info.features.len + 1]?[*:0]const u8 = undefined;
            for (P.info.features, 0..) |f, i| list[i] = f;
            list[P.info.features.len] = null;
            break :blk list;
        };
        const value: c.clap_plugin_descriptor_t = .{
            .clap_version = version,
            .id = P.info.id,
            .name = P.info.name,
            .vendor = "toonbank",
            .url = "",
            .manual_url = "",
            .support_url = "",
            .version = "0.1.0",
            .description = P.info.description,
            .features = @ptrCast(&features),
        };
    };
}

/// A plugin's state with these values, in the order of `P.params`: what it saves, and what an
/// old project's built-in effect becomes.
pub fn stateOf(comptime P: type, values: [P.params.len]f64) [12 + P.params.len * 12]u8 {
    var bytes: [12 + P.params.len * 12]u8 = undefined;
    @memcpy(bytes[0..4], state_magic);
    std.mem.writeInt(u32, bytes[4..8], state_version, .little);
    std.mem.writeInt(u32, bytes[8..12], P.params.len, .little);
    for (P.params, values, 0..) |param, v, i| {
        const at = 12 + i * 12;
        std.mem.writeInt(u32, bytes[at..][0..4], param.id, .little);
        std.mem.writeInt(u64, bytes[at + 4 ..][0..8], @bitCast(v), .little);
    }
    return bytes;
}

/// A knob moved in a plugin's window, on its way to the audio thread and the host.
const GuiEdit = struct {
    index: u32,
    /// In the parameter's own units.
    value: f64,
    kind: gui.widgets.Edit.Kind,
};

/// How often a window looks for the mouse and draws, in milliseconds.
const frame_ms = 16;

/// A plugin's open window: its fonts, its pixels, and the X11 window showing them. Main thread.
fn Gui(comptime P: type) type {
    const View = P.View;
    return struct {
        const Self = @This();
        const a = std.heap.c_allocator;

        fonts: gui.font.Fonts,
        pixels: []u32,
        canvas: gui.widgets.Canvas,
        ui: gui.widgets.Ui,
        window: ?gui.window.Window = null,
        timer: ?c.clap_id = null,
        /// The values last drawn, to draw again when the host changes one.
        drawn: [P.params.len]f64 = @splat(std.math.nan(f64)),
        state: View.State = .{},

        fn create() !*Self {
            const self = try a.create(Self);
            errdefer a.destroy(self);
            self.fonts = try .init(a);
            errdefer self.fonts.deinit(a);
            self.pixels = try a.alloc(u32, View.width * View.height);
            self.canvas = .{ .width = View.width, .height = View.height, .pixels = self.pixels, .fonts = &self.fonts };
            self.ui = .{ .canvas = &self.canvas, .input = .{}, .accent = View.accent };
            self.window = null;
            self.timer = null;
            self.drawn = @splat(std.math.nan(f64));
            self.state = .{};
            return self;
        }

        fn destroy(self: *Self) void {
            if (self.window) |*w| w.close();
            a.free(self.pixels);
            self.fonts.deinit(a);
            a.destroy(self);
        }

        /// One frame: the mouse, the drawing, and the knobs' moves for `send`.
        fn frame(self: *Self, values: [P.params.len]f64, plugin: anytype) void {
            const w = &(self.window orelse return);
            w.poll();
            const changed = !std.mem.eql(u8, std.mem.asBytes(&values), std.mem.asBytes(&self.drawn));
            const meters = plugin.takeMeters();
            // A window with meters moves every frame.
            if (!w.damaged and !changed and meters.len == 0) return;
            self.ui.input = w.input;
            View.draw(&self.ui, &values, &self.state, &meters);
            self.drawn = values;
            w.present();
            w.input.settle();
            w.damaged = false;
            for (self.ui.takeEdits()) |e| plugin.guiEdit(e);
        }
    };
}

/// One running plugin of type `P`, behind CLAP's `clap_plugin`. Public for tests.
pub fn Plugin(comptime P: type) type {
    const count = P.params.len;
    const has_view = @hasDecl(P, "View");
    const meter_count = if (@hasDecl(P, "meter_count")) P.meter_count else 0;
    return struct {
        const Self = @This();
        const a = std.heap.c_allocator;

        clap: c.clap_plugin_t,
        host: *const c.clap_host_t,
        /// Each parameter's value in its own units, as f64 bits: the audio thread writes them
        /// from its events, the main thread reads them and writes them on loading a state.
        values: [count]std.atomic.Value(u64),
        /// Set by the main thread when `values` changed under the audio thread's feet.
        reload: std.atomic.Value(bool) = .init(false),
        dsp: ?P = null,
        /// Knob moves in its window, for the audio thread to apply and tell the host.
        gui_edits: SpscQueue(GuiEdit, 256) = .{},
        window: if (has_view) ?*Gui(P) else void = if (has_view) null else {},
        /// The plugin's levels for its window, as f32 bits: raised by the audio thread, taken
        /// by the window.
        meters: [meter_count]std.atomic.Value(u32) = @splat(.init(0)),
        host_timers: ?*const c.clap_host_timer_support_t = null,
        host_params: ?*const c.clap_host_params_t = null,

        pub fn of(plugin: [*c]const c.clap_plugin_t) *Self {
            return @alignCast(@fieldParentPtr("clap", @constCast(@as(*const c.clap_plugin_t, plugin))));
        }

        fn create(host: *const c.clap_host_t) ?*const c.clap_plugin_t {
            const self = a.create(Self) catch return null;
            self.* = .{
                .host = host,
                .values = undefined,
                .clap = .{
                    .desc = &Descriptor(P).value,
                    .plugin_data = null,
                    .init = init,
                    .destroy = destroy,
                    .activate = activate,
                    .deactivate = deactivate,
                    .start_processing = startProcessing,
                    .stop_processing = stopProcessing,
                    .reset = reset,
                    .process = process,
                    .get_extension = getExtension,
                    .on_main_thread = onMainThread,
                },
            };
            for (&self.values, P.params) |*v, param| v.* = .init(@bitCast(param.default));
            return &self.clap;
        }

        fn value(self: *const Self, i: usize) f64 {
            return @bitCast(self.values[i].load(.acquire));
        }

        fn store(self: *Self, i: usize, v: f64) void {
            self.values[i].store(@bitCast(v), .release);
        }

        fn indexOf(id: c.clap_id) ?usize {
            inline for (P.params, 0..) |param, i| if (param.id == id) return i;
            return null;
        }

        fn currentValues(self: *const Self) [count]f64 {
            var out: [count]f64 = undefined;
            for (&out, 0..) |*v, i| v.* = self.value(i);
            return out;
        }

        fn hostExtension(self: *Self, comptime T: type, id: [:0]const u8) ?*const T {
            const found = self.host.get_extension.?(self.host, id) orelse return null;
            return @ptrCast(@alignCast(found));
        }

        fn init(plugin: [*c]const c.clap_plugin_t) callconv(.c) bool {
            const self = of(plugin);
            self.host_timers = self.hostExtension(c.clap_host_timer_support_t, "clap.timer-support");
            self.host_params = self.hostExtension(c.clap_host_params_t, "clap.params");
            return true;
        }

        fn destroy(plugin: [*c]const c.clap_plugin_t) callconv(.c) void {
            const self = of(plugin);
            if (has_view) closeGui(self);
            if (self.dsp) |*dsp| dsp.deinit(a);
            a.destroy(self);
        }

        fn activate(plugin: [*c]const c.clap_plugin_t, sample_rate: f64, _: u32, _: u32) callconv(.c) bool {
            const self = of(plugin);
            if (self.dsp != null) return true;
            self.dsp = P.init(a, sample_rate, self.currentValues()) catch return false;
            return true;
        }

        fn deactivate(plugin: [*c]const c.clap_plugin_t) callconv(.c) void {
            const self = of(plugin);
            if (self.dsp) |*dsp| dsp.deinit(a);
            self.dsp = null;
        }

        fn startProcessing(_: [*c]const c.clap_plugin_t) callconv(.c) bool {
            return true;
        }

        fn stopProcessing(_: [*c]const c.clap_plugin_t) callconv(.c) void {}

        fn reset(plugin: [*c]const c.clap_plugin_t) callconv(.c) void {
            const self = of(plugin);
            if (self.dsp) |*dsp| dsp.reset();
        }

        fn onMainThread(_: [*c]const c.clap_plugin_t) callconv(.c) void {}

        /// A parameter change from the host: kept, and given to the sound if it plays.
        fn apply(self: *Self, event: *const c.clap_event_header_t) void {
            if (event.space_id != c.CLAP_CORE_EVENT_SPACE_ID or event.type != c.CLAP_EVENT_PARAM_VALUE) return;
            const change: *const c.clap_event_param_value_t = @ptrCast(@alignCast(event));
            const i = indexOf(change.param_id) orelse return;
            const v = P.params[i].valueOf(change.value);
            self.store(i, v);
            if (self.dsp) |*dsp| dsp.set(i, v);
        }

        fn process(plugin: [*c]const c.clap_plugin_t, block: [*c]const c.clap_process_t) callconv(.c) c.clap_process_status {
            const self = of(plugin);
            const dsp = &(self.dsp orelse return c.CLAP_PROCESS_ERROR);
            const p = block.*;
            if (p.audio_outputs_count < 1 or p.audio_outputs[0].channel_count < 2) return c.CLAP_PROCESS_ERROR;
            const frames = p.frames_count;
            const out = p.audio_outputs[0];
            const left = out.data32[0][0..frames];
            const right = out.data32[1][0..frames];
            if (p.audio_inputs_count > 0 and p.audio_inputs[0].channel_count > 0) {
                const in = p.audio_inputs[0];
                const in_left = in.data32[0][0..frames];
                const in_right = in.data32[if (in.channel_count > 1) 1 else 0][0..frames];
                if (in_left.ptr != left.ptr) @memcpy(left, in_left);
                if (in_right.ptr != right.ptr) @memcpy(right, in_right);
            } else {
                @memset(left, 0);
                @memset(right, 0);
            }
            if (self.reload.swap(false, .acq_rel)) {
                for (0..count) |i| dsp.set(i, self.value(i));
            }
            self.sendGuiEdits(p.out_events, dsp);

            // The sound up to each change, then the change, on its exact frame.
            var at: u32 = 0;
            const events = p.in_events;
            const n = if (events != null) events.*.size.?(events) else 0;
            for (0..n) |e| {
                const event = events.*.get.?(events, @intCast(e));
                if (event == null) continue;
                const time = @min(event.*.time, frames);
                if (time > at) {
                    dsp.process(left[at..time], right[at..time]);
                    at = time;
                }
                self.apply(event);
            }
            if (at < frames) dsp.process(left[at..], right[at..]);
            if (meter_count > 0) {
                for (dsp.readMeters(), &self.meters) |level, *m| _ = m.fetchMax(@bitCast(@max(level, 0)), .acq_rel);
            }
            return c.CLAP_PROCESS_CONTINUE;
        }

        /// Applies the window's knob moves and tells the host, gestures and all. The audio
        /// thread in a block, or the main thread in a flush.
        fn sendGuiEdits(self: *Self, out: [*c]const c.clap_output_events_t, dsp: ?*P) void {
            while (self.gui_edits.pop()) |e| {
                if (dsp) |d| d.set(e.index, e.value);
                if (out == null) continue;
                const id = P.params[e.index].id;
                const plain = P.params[e.index].plainOf(e.value);
                const gesture = struct {
                    fn event(kind: u16, param: u32) c.clap_event_param_gesture_t {
                        return .{ .header = .{ .size = @sizeOf(c.clap_event_param_gesture_t), .time = 0, .space_id = c.CLAP_CORE_EVENT_SPACE_ID, .type = kind, .flags = 0 }, .param_id = param };
                    }
                };
                if (e.kind == .begin) {
                    const begin = gesture.event(c.CLAP_EVENT_PARAM_GESTURE_BEGIN, id);
                    _ = out.*.try_push.?(out, &begin.header);
                }
                const change: c.clap_event_param_value_t = .{
                    .header = .{ .size = @sizeOf(c.clap_event_param_value_t), .time = 0, .space_id = c.CLAP_CORE_EVENT_SPACE_ID, .type = c.CLAP_EVENT_PARAM_VALUE, .flags = 0 },
                    .param_id = id,
                    .cookie = null,
                    .note_id = -1,
                    .port_index = -1,
                    .channel = -1,
                    .key = -1,
                    .value = plain,
                };
                _ = out.*.try_push.?(out, &change.header);
                if (e.kind == .end) {
                    const end = gesture.event(c.CLAP_EVENT_PARAM_GESTURE_END, id);
                    _ = out.*.try_push.?(out, &end.header);
                }
            }
        }

        /// The levels since the last call, for the window. Main thread.
        pub fn takeMeters(self: *Self) [meter_count]f32 {
            var out: [meter_count]f32 = undefined;
            for (&out, &self.meters) |*o, *m| o.* = @bitCast(m.swap(0, .acq_rel));
            return out;
        }

        /// A knob moved in the window: shown at once, heard from the next block. Main thread.
        pub fn guiEdit(self: *Self, e: gui.widgets.Edit) void {
            const value_now = P.params[e.index].valueAt(e.value);
            self.store(e.index, value_now);
            _ = self.gui_edits.push(.{ .index = e.index, .value = value_now, .kind = e.kind });
            if (self.host_params) |params| params.request_flush.?(self.host);
        }

        fn closeGui(self: *Self) void {
            const g = self.window orelse return;
            if (g.timer) |id| if (self.host_timers) |timers| {
                _ = timers.unregister_timer.?(self.host, id);
            };
            g.destroy();
            self.window = null;
        }

        fn getExtension(_: [*c]const c.clap_plugin_t, id: [*c]const u8) callconv(.c) ?*const anyopaque {
            if (id == null) return null;
            const name = std.mem.span(id);
            if (std.mem.eql(u8, name, "clap.params")) return &params_ext;
            if (std.mem.eql(u8, name, "clap.state")) return &state_ext;
            if (std.mem.eql(u8, name, "clap.audio-ports")) return &ports_ext;
            if (has_view and std.mem.eql(u8, name, "clap.gui")) return &gui_ext;
            if (has_view and std.mem.eql(u8, name, "clap.timer-support")) return &timer_ext;
            return null;
        }

        const window_api = "x11";

        const gui_ext: c.clap_plugin_gui_t = if (has_view) .{
            .is_api_supported = struct {
                fn f(_: [*c]const c.clap_plugin_t, api: [*c]const u8, floating: bool) callconv(.c) bool {
                    return !floating and api != null and std.mem.eql(u8, std.mem.span(api), window_api);
                }
            }.f,
            .get_preferred_api = struct {
                fn f(_: [*c]const c.clap_plugin_t, api: [*c][*c]const u8, floating: [*c]bool) callconv(.c) bool {
                    if (api == null or floating == null) return false;
                    api.* = window_api;
                    floating.* = false;
                    return true;
                }
            }.f,
            .create = struct {
                fn f(plugin: [*c]const c.clap_plugin_t, api: [*c]const u8, floating: bool) callconv(.c) bool {
                    const self = of(plugin);
                    if (floating or api == null or !std.mem.eql(u8, std.mem.span(api), window_api)) return false;
                    if (self.window != null) return false;
                    self.window = Gui(P).create() catch return false;
                    return true;
                }
            }.f,
            .destroy = struct {
                fn f(plugin: [*c]const c.clap_plugin_t) callconv(.c) void {
                    closeGui(of(plugin));
                }
            }.f,
            .set_scale = struct {
                fn f(_: [*c]const c.clap_plugin_t, _: f64) callconv(.c) bool {
                    return false;
                }
            }.f,
            .get_size = struct {
                fn f(_: [*c]const c.clap_plugin_t, w: [*c]u32, h: [*c]u32) callconv(.c) bool {
                    if (w == null or h == null) return false;
                    w.* = P.View.width;
                    h.* = P.View.height;
                    return true;
                }
            }.f,
            .can_resize = struct {
                fn f(_: [*c]const c.clap_plugin_t) callconv(.c) bool {
                    return false;
                }
            }.f,
            .get_resize_hints = struct {
                fn f(_: [*c]const c.clap_plugin_t, _: [*c]c.clap_gui_resize_hints_t) callconv(.c) bool {
                    return false;
                }
            }.f,
            .adjust_size = struct {
                fn f(_: [*c]const c.clap_plugin_t, w: [*c]u32, h: [*c]u32) callconv(.c) bool {
                    if (w == null or h == null) return false;
                    w.* = P.View.width;
                    h.* = P.View.height;
                    return true;
                }
            }.f,
            .set_size = struct {
                fn f(_: [*c]const c.clap_plugin_t, w: u32, h: u32) callconv(.c) bool {
                    return w == P.View.width and h == P.View.height;
                }
            }.f,
            .set_parent = struct {
                fn f(plugin: [*c]const c.clap_plugin_t, parent: [*c]const c.clap_window_t) callconv(.c) bool {
                    const self = of(plugin);
                    const g = self.window orelse return false;
                    if (parent == null or g.window != null) return false;
                    g.window = gui.window.Window.open(parent.*.unnamed_0.x11, P.View.width, P.View.height, g.pixels) catch return false;
                    if (self.host_timers) |timers| {
                        var id: c.clap_id = 0;
                        if (timers.register_timer.?(self.host, frame_ms, &id)) g.timer = id;
                    }
                    return true;
                }
            }.f,
            .set_transient = struct {
                fn f(_: [*c]const c.clap_plugin_t, _: [*c]const c.clap_window_t) callconv(.c) bool {
                    return false;
                }
            }.f,
            .suggest_title = struct {
                fn f(_: [*c]const c.clap_plugin_t, _: [*c]const u8) callconv(.c) void {}
            }.f,
            .show = struct {
                fn f(plugin: [*c]const c.clap_plugin_t) callconv(.c) bool {
                    const g = of(plugin).window orelse return false;
                    const w = &(g.window orelse return false);
                    w.show();
                    return true;
                }
            }.f,
            .hide = struct {
                fn f(plugin: [*c]const c.clap_plugin_t) callconv(.c) bool {
                    const g = of(plugin).window orelse return false;
                    const w = &(g.window orelse return false);
                    w.hide();
                    return true;
                }
            }.f,
        } else undefined;

        const timer_ext: c.clap_plugin_timer_support_t = .{
            .on_timer = struct {
                fn f(plugin: [*c]const c.clap_plugin_t, _: c.clap_id) callconv(.c) void {
                    if (!has_view) return;
                    const self = of(plugin);
                    const g = self.window orelse return;
                    g.frame(self.currentValues(), self);
                }
            }.f,
        };

        const params_ext: c.clap_plugin_params_t = .{
            .count = struct {
                fn f(_: [*c]const c.clap_plugin_t) callconv(.c) u32 {
                    return count;
                }
            }.f,
            .get_info = struct {
                fn f(_: [*c]const c.clap_plugin_t, index: u32, info: [*c]c.clap_param_info_t) callconv(.c) bool {
                    if (index >= count or info == null) return false;
                    const param = P.params[index];
                    info.* = std.mem.zeroes(c.clap_param_info_t);
                    info.*.id = param.id;
                    info.*.flags = c.CLAP_PARAM_IS_AUTOMATABLE;
                    info.*.cookie = null;
                    const len = @min(param.name.len, info.*.name.len - 1);
                    @memcpy(info.*.name[0..len], param.name[0..len]);
                    info.*.min_value = param.plainMin();
                    info.*.max_value = param.plainMax();
                    info.*.default_value = param.plainOf(param.default);
                    return true;
                }
            }.f,
            .get_value = struct {
                fn f(plugin: [*c]const c.clap_plugin_t, id: c.clap_id, out: [*c]f64) callconv(.c) bool {
                    const i = indexOf(id) orelse return false;
                    if (out == null) return false;
                    out.* = P.params[i].plainOf(of(plugin).value(i));
                    return true;
                }
            }.f,
            .value_to_text = struct {
                fn f(_: [*c]const c.clap_plugin_t, id: c.clap_id, plain: f64, buffer: [*c]u8, capacity: u32) callconv(.c) bool {
                    const i = indexOf(id) orelse return false;
                    if (buffer == null or capacity == 0) return false;
                    const param = P.params[i];
                    var text: [64]u8 = undefined;
                    const written = param.format(&text, param.valueOf(plain));
                    const len = @min(written.len, capacity - 1);
                    @memcpy(buffer[0..len], written[0..len]);
                    buffer[len] = 0;
                    return true;
                }
            }.f,
            .text_to_value = struct {
                fn f(_: [*c]const c.clap_plugin_t, id: c.clap_id, text: [*c]const u8, out: [*c]f64) callconv(.c) bool {
                    const i = indexOf(id) orelse return false;
                    if (text == null or out == null) return false;
                    const param = P.params[i];
                    out.* = param.plainOf(param.parse(std.mem.span(text)) orelse return false);
                    return true;
                }
            }.f,
            .flush = struct {
                fn f(plugin: [*c]const c.clap_plugin_t, in: [*c]const c.clap_input_events_t, out: [*c]const c.clap_output_events_t) callconv(.c) void {
                    const self = of(plugin);
                    const n = if (in != null) in.*.size.?(in) else 0;
                    for (0..n) |e| {
                        const event = in.*.get.?(in, @intCast(e));
                        if (event == null) continue;
                        if (event.*.space_id != c.CLAP_CORE_EVENT_SPACE_ID or event.*.type != c.CLAP_EVENT_PARAM_VALUE) continue;
                        const change: *const c.clap_event_param_value_t = @ptrCast(@alignCast(event));
                        const i = indexOf(change.param_id) orelse continue;
                        self.store(i, P.params[i].valueOf(change.value));
                    }
                    // Not playing: the window's moves go to the host from here.
                    self.sendGuiEdits(out, null);
                    self.reload.store(true, .release);
                }
            }.f,
        };

        const state_ext: c.clap_plugin_state_t = .{
            .save = struct {
                fn f(plugin: [*c]const c.clap_plugin_t, stream: [*c]const c.clap_ostream_t) callconv(.c) bool {
                    const self = of(plugin);
                    const bytes = stateOf(P, self.currentValues());
                    var done: usize = 0;
                    while (done < bytes.len) {
                        const n = stream.*.write.?(stream, &bytes[done], bytes.len - done);
                        if (n <= 0) return false;
                        done += @intCast(n);
                    }
                    return true;
                }
            }.f,
            .load = struct {
                fn f(plugin: [*c]const c.clap_plugin_t, stream: [*c]const c.clap_istream_t) callconv(.c) bool {
                    const self = of(plugin);
                    // Room for a state with more parameters than this version knows.
                    var bytes: [12 + 256 * 12]u8 = undefined;
                    var got: usize = 0;
                    while (got < bytes.len) {
                        const n = stream.*.read.?(stream, &bytes[got], bytes.len - got);
                        if (n < 0) return false;
                        if (n == 0) break;
                        got += @intCast(n);
                    }
                    if (got < 12 or !std.mem.eql(u8, bytes[0..4], state_magic)) return false;
                    const saved = std.mem.readInt(u32, bytes[8..12], .little);
                    var i: usize = 0;
                    while (i < saved and 12 + (i + 1) * 12 <= got) : (i += 1) {
                        const at = 12 + i * 12;
                        const id = std.mem.readInt(u32, bytes[at..][0..4], .little);
                        const v: f64 = @bitCast(std.mem.readInt(u64, bytes[at + 4 ..][0..8], .little));
                        const index = indexOf(id) orelse continue;
                        if (!std.math.isFinite(v)) continue;
                        self.store(index, std.math.clamp(v, P.params[index].min, P.params[index].max));
                    }
                    self.reload.store(true, .release);
                    return true;
                }
            }.f,
        };

        const ports_ext: c.clap_plugin_audio_ports_t = .{
            .count = struct {
                fn f(_: [*c]const c.clap_plugin_t, _: bool) callconv(.c) u32 {
                    return 1;
                }
            }.f,
            .get = struct {
                fn f(_: [*c]const c.clap_plugin_t, index: u32, is_input: bool, info: [*c]c.clap_audio_port_info_t) callconv(.c) bool {
                    if (index != 0 or info == null) return false;
                    info.* = std.mem.zeroes(c.clap_audio_port_info_t);
                    info.*.id = 0;
                    const name = if (is_input) "Input" else "Output";
                    @memcpy(info.*.name[0..name.len], name);
                    info.*.flags = c.CLAP_AUDIO_PORT_IS_MAIN;
                    info.*.channel_count = 2;
                    info.*.port_type = "stereo";
                    info.*.in_place_pair = 0;
                    return true;
                }
            }.f,
        };
    };
}

/// The CLAP entry of a file that holds the plugin types `plugins`.
pub fn Entry(comptime plugins: []const type) type {
    return struct {
        pub const factory: c.clap_plugin_factory_t = .{
            .get_plugin_count = struct {
                fn f(_: [*c]const c.clap_plugin_factory_t) callconv(.c) u32 {
                    return plugins.len;
                }
            }.f,
            .get_plugin_descriptor = struct {
                fn f(_: [*c]const c.clap_plugin_factory_t, index: u32) callconv(.c) [*c]const c.clap_plugin_descriptor_t {
                    inline for (plugins, 0..) |P, i| if (i == index) return &Descriptor(P).value;
                    return null;
                }
            }.f,
            .create_plugin = struct {
                fn f(_: [*c]const c.clap_plugin_factory_t, host: [*c]const c.clap_host_t, id: [*c]const u8) callconv(.c) [*c]const c.clap_plugin_t {
                    if (host == null or id == null) return null;
                    const wanted = std.mem.span(id);
                    inline for (plugins) |P| if (std.mem.eql(u8, wanted, P.info.id)) return Plugin(P).create(host) orelse null;
                    return null;
                }
            }.f,
        };

        pub const entry: c.clap_plugin_entry_t = .{
            .clap_version = version,
            .init = struct {
                fn f(_: [*c]const u8) callconv(.c) bool {
                    return true;
                }
            }.f,
            .deinit = struct {
                fn f() callconv(.c) void {}
            }.f,
            .get_factory = struct {
                fn f(id: [*c]const u8) callconv(.c) ?*const anyopaque {
                    if (id == null) return null;
                    if (std.mem.eql(u8, std.mem.span(id), "clap.plugin-factory")) return &factory;
                    return null;
                }
            }.f,
        };
    };
}

test "a parameter's value, its plain value and its text" {
    const decay: Param = .{ .id = 1, .name = "Decay", .min = 0.2, .max = 20, .default = 2, .unit = .seconds, .log = true };
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), decay.plainOf(2), 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 2), decay.valueOf(0.5), 1e-12);
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("2.00 s", decay.format(&buffer, 2));
    try std.testing.expectEqualStrings("500 ms", decay.format(&buffer, 0.5));
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), decay.parse("250 ms").?, 1e-12);
    const cut: Param = .{ .id = 2, .name = "Damping", .min = 1000, .max = 20000, .default = 6000, .unit = .hertz, .log = true };
    try std.testing.expectEqualStrings("6.0 kHz", cut.format(&buffer, 6000));
    try std.testing.expectApproxEqAbs(@as(f64, 4500), cut.parse("4.5 kHz").?, 1e-9);
    const mix: Param = .{ .id = 3, .name = "Mix", .min = 0, .max = 1, .default = 0.3, .unit = .percent };
    try std.testing.expectEqualStrings("30 %", mix.format(&buffer, 0.3));
    try std.testing.expectApproxEqAbs(@as(f64, 0.4), mix.parse("40 %").?, 1e-12);
}
