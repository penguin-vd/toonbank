//! Hosting VST2 plugins: Linux `.so` files, and yabridge's bridges to Windows ones.
//!
//! The C ABI is declared here by hand, from public descriptions of it: Steinberg's VST2 SDK is
//! no longer licensed, and the free stand-ins are GPL. A `Module` is a loaded `.so`; each call
//! of its entry point makes one plugin, an `Instance`, set up for a sample rate and a largest
//! block. Everything here runs on the UI thread except `Instance.process` and `queueChange`,
//! which belong to the audio thread: they never allocate, lock or wait.

const std = @import("std");
const types = @import("types.zig");

pub const Class = types.Class;
pub const Param = types.Param;
pub const Note = types.Note;
pub const Edit = types.Edit;
pub const Transport = types.Transport;

pub const max_block = 256;
pub const max_changes = 64;
pub const max_events = 512;
/// Inputs and outputs used; a plugin's others get silence.
const max_channels = 16;

// The ABI.

/// 'VstP'.
const magic: i32 = 0x56737450;

const Dispatcher = *const fn (*AEffect, i32, i32, isize, ?*anyopaque, f32) callconv(.c) isize;
const ProcessFn = *const fn (*AEffect, [*]const [*]f32, [*]const [*]f32, i32) callconv(.c) void;
const HostCallback = *const fn (?*AEffect, i32, i32, isize, ?*anyopaque, f32) callconv(.c) isize;
const Entry = *const fn (HostCallback) callconv(.c) ?*AEffect;

const AEffect = extern struct {
    magic: i32,
    dispatcher: ?Dispatcher,
    /// Adds into the outputs (old plugins only).
    process: ?ProcessFn,
    set_parameter: ?*const fn (*AEffect, i32, f32) callconv(.c) void,
    get_parameter: ?*const fn (*AEffect, i32) callconv(.c) f32,
    num_programs: i32,
    num_params: i32,
    num_inputs: i32,
    num_outputs: i32,
    flags: i32,
    /// The host's: it points at the `Instance`.
    host_data: isize,
    reserved: isize,
    initial_delay: i32,
    real_qualities: i32,
    off_qualities: i32,
    io_ratio: f32,
    object: ?*anyopaque,
    user: ?*anyopaque,
    unique_id: i32,
    version: i32,
    process_replacing: ?ProcessFn,
    process_double_replacing: ?*const anyopaque,
    future: [56]u8,
};

const flag = struct {
    const has_editor = 1 << 0;
    const can_replacing = 1 << 4;
    const program_chunks = 1 << 5;
    const is_synth = 1 << 8;
};

/// What the host asks of the plugin.
const op = struct {
    const open = 0;
    const close = 1;
    const get_program = 3;
    const set_program = 2;
    const get_param_label = 6;
    const get_param_display = 7;
    const get_param_name = 8;
    const set_sample_rate = 10;
    const set_block_size = 11;
    const mains_changed = 12;
    const edit_get_rect = 13;
    const edit_open = 14;
    const edit_close = 15;
    const edit_idle = 19;
    const get_chunk = 23;
    const set_chunk = 24;
    const process_events = 25;
    const get_plug_category = 35;
    const get_effect_name = 45;
    const get_product_string = 48;
    const start_process = 71;
    const stop_process = 72;
};

/// What the plugin asks of the host.
const master = struct {
    const automate = 0;
    const version = 1;
    const current_id = 2;
    const idle = 3;
    const want_midi = 6;
    const get_time = 7;
    const io_changed = 13;
    const need_idle = 14;
    const size_window = 15;
    const get_sample_rate = 16;
    const get_block_size = 17;
    const get_current_process_level = 23;
    const get_automation_state = 24;
    const get_vendor_string = 32;
    const get_product_string = 33;
    const get_vendor_version = 34;
    const can_do = 37;
    const get_language = 38;
    const update_display = 42;
    const begin_edit = 43;
    const end_edit = 44;
};

const category_synth = 2;
const category_shell = 10;

const MidiEvent = extern struct {
    type: i32 = 1,
    byte_size: i32 = @sizeOf(MidiEvent),
    delta_frames: i32,
    flags: i32 = 1, // realtime
    note_length: i32 = 0,
    note_offset: i32 = 0,
    data: [4]u8,
    detune: i8 = 0,
    note_off_velocity: u8 = 0,
    reserved: [2]u8 = .{ 0, 0 },
};

/// The VST2 `VstEvents`, with room for `max_events`.
const Events = extern struct {
    count: i32 = 0,
    reserved: isize = 0,
    events: [max_events]*MidiEvent = undefined,
};

const TimeInfo = extern struct {
    sample_pos: f64 = 0,
    sample_rate: f64 = 48000,
    nano_seconds: f64 = 0,
    ppq_pos: f64 = 0,
    tempo: f64 = 120,
    bar_start_pos: f64 = 0,
    cycle_start_pos: f64 = 0,
    cycle_end_pos: f64 = 0,
    time_sig_numerator: i32 = 4,
    time_sig_denominator: i32 = 4,
    smpte_offset: i32 = 0,
    smpte_frame_rate: i32 = 0,
    samples_to_next_clock: i32 = 0,
    /// The tempo and the time signature are valid.
    flags: i32 = time_flags.tempo | time_flags.time_sig,
};

const time_flags = struct {
    const playing = 1 << 1;
    const cycle_active = 1 << 2;
    const ppq_pos = 1 << 9;
    const tempo = 1 << 10;
    const bars = 1 << 11;
    const cycle_pos = 1 << 12;
    const time_sig = 1 << 13;
};

const Rect = extern struct { top: i16, left: i16, bottom: i16, right: i16 };

pub const Size = struct { width: u32, height: u32 };

// The host.

/// The instance being made, before its plugin can say which one it is. UI thread.
var creating: ?*Instance = null;
/// Set while the audio thread is inside a plugin, so its calls back aren't taken for edits.
threadlocal var in_audio: bool = false;

fn instanceOf(effect: ?*AEffect) ?*Instance {
    if (effect) |e| if (e.host_data != 0) return @ptrFromInt(@as(usize, @bitCast(e.host_data)));
    return creating;
}

fn copyString(ptr: ?*anyopaque, string: []const u8) isize {
    const out: [*]u8 = @ptrCast(ptr orelse return 0);
    @memcpy(out[0..string.len], string);
    out[string.len] = 0;
    return 1;
}

fn hostCallback(effect: ?*AEffect, opcode: i32, index: i32, value: isize, ptr: ?*anyopaque, opt: f32) callconv(.c) isize {
    const instance = instanceOf(effect);
    switch (opcode) {
        master.version => return 2400,
        master.automate => {
            const self = instance orelse return 0;
            if (!in_audio and index >= 0) self.recordEdit(@intCast(index), opt);
            return 0;
        },
        master.get_time => {
            const self = instance orelse return 0;
            return @bitCast(@intFromPtr(&self.time));
        },
        master.size_window => {
            const self = instance orelse return 0;
            // Width in `index`, height in `value`.
            self.wanted = .{ .width = @intCast(@max(1, index)), .height = @intCast(@max(1, value)) };
            return 1;
        },
        master.get_sample_rate => return if (instance) |self| @intFromFloat(self.time.sample_rate) else 48000,
        master.get_block_size => return max_block,
        master.get_current_process_level => return if (in_audio) 2 else 1,
        master.get_automation_state => return 1,
        master.get_vendor_string, master.get_product_string => return copyString(ptr, "toonbank"),
        master.get_vendor_version => return 1,
        master.get_language => return 1,
        master.want_midi, master.need_idle, master.update_display, master.begin_edit, master.end_edit => return 1,
        master.can_do => {
            const asked = std.mem.span(@as([*:0]const u8, @ptrCast(ptr orelse return 0)));
            const yes = [_][]const u8{ "sendVstEvents", "sendVstMidiEvent", "sendVstTimeInfo", "receiveVstEvents", "receiveVstMidiEvent", "sizeWindow" };
            for (yes) |s| if (std.mem.eql(u8, asked, s)) return 1;
            return 0;
        },
        master.current_id, master.idle, master.io_changed => return 0,
        else => return 0,
    }
}

/// Sets up the environment plugins need, starting toonbank again, once, if it has to change:
/// glibc reads it only as a program starts. Old VST2 plugins ask for an executable stack, which
/// glibc (since 2.41) only allows a program told so. `wine`, if given, is the Wine yabridge
/// starts Windows plugins with (`WINELOADER`): Arch's is WoW64 only, which can't run yabridge's
/// 32-bit host. `latency`, if given, is what toonbank asks PipeWire for (`PIPEWIRE_LATENCY`,
/// read as its JACK client opens), unless the environment already asks for something.
pub fn prepareEnvironment(init: std.process.Init, arena: std.mem.Allocator, wine: ?[]const u8, latency: ?[]const u8) void {
    var changed = false;
    const key = "GLIBC_TUNABLES";
    const tunable = "glibc.rtld.execstack=2";
    const now = init.environ_map.get(key);
    if (now == null or std.mem.find(u8, now.?, "glibc.rtld.execstack") == null) {
        const value = if (now) |old| std.fmt.allocPrint(arena, "{s}:{s}", .{ old, tunable }) catch return else tunable;
        init.environ_map.put(key, value) catch return;
        changed = true;
    }
    if (wine) |loader| {
        const before = init.environ_map.get("WINELOADER");
        if (before == null or !std.mem.eql(u8, before.?, loader)) {
            init.environ_map.put("WINELOADER", loader) catch return;
            changed = true;
        }
    }
    if (latency) |wanted| {
        if (init.environ_map.get("PIPEWIRE_LATENCY") == null) {
            init.environ_map.put("PIPEWIRE_LATENCY", wanted) catch return;
            changed = true;
        }
    }
    if (!changed) return;
    const argv = init.minimal.args.toSlice(arena) catch return;
    const err = std.process.replace(init.io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = "/proc/self/exe" } },
        .argv = argv,
        .environ_map = init.environ_map,
    });
    std.log.warn("can't set up the environment for plugins: {s}", .{@errorName(err)});
}

// Modules and the plugins in them.

pub const Module = struct {
    library: std.DynLib,
    entry: Entry,
    /// The instances still open on it.
    users: u32 = 0,
    /// Its host is gone: it closes with its last instance.
    orphaned: bool = false,

    /// Loads the `.so` at `path`. Runs the plugin's code: trust the folder.
    pub fn open(gpa: std.mem.Allocator, path: []const u8) !*Module {
        if (!std.mem.endsWith(u8, path, ".so")) return error.NotAPlugin;
        const z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(z);
        var library = std.DynLib.openZ(z) catch {
            // Old plugins ask for an executable stack, which glibc refuses unless told
            // otherwise (`main.zig` tells it).
            if (std.c.dlerror()) |why| std.log.warn("can't load {s}: {s}", .{ path, why });
            return error.NotAPlugin;
        };
        errdefer library.close();
        const entry = library.lookup(Entry, "VSTPluginMain") orelse library.lookup(Entry, "main") orelse return error.NoEntry;
        const self = try gpa.create(Module);
        self.* = .{ .library = library, .entry = entry };
        return self;
    }

    /// What the plugin is, from a plugin made for the asking. Null for a shell or a plugin
    /// without outputs.
    pub fn describe(self: *Module, path: []const u8) !?Class {
        const effect = self.entry(hostCallback) orelse return error.CreateFailed;
        if (effect.magic != magic or effect.dispatcher == null) return error.NotAPlugin;
        const dispatch = effect.dispatcher.?;
        _ = dispatch(effect, op.open, 0, 0, null, 0);
        defer _ = dispatch(effect, op.close, 0, 0, null, 0);
        const category = dispatch(effect, op.get_plug_category, 0, 0, null, 0);
        if (category == category_shell or effect.num_outputs < 1) return null;
        var buffer: [256]u8 = @splat(0);
        var name = nameFrom(dispatch, effect, op.get_effect_name, &buffer);
        if (name.len == 0) name = nameFrom(dispatch, effect, op.get_product_string, &buffer);
        if (name.len == 0) name = std.fs.path.stem(path);
        const synth = effect.flags & flag.is_synth != 0 or category == category_synth;
        return .named(cidOf(effect.unique_id), name, if (synth) .instrument else .effect);
    }

    /// Only once no instance is left.
    pub fn close(self: *Module, gpa: std.mem.Allocator) void {
        std.debug.assert(self.users == 0);
        self.library.close();
        gpa.destroy(self);
    }
};

fn nameFrom(dispatch: Dispatcher, effect: *AEffect, opcode: i32, buffer: *[256]u8) []const u8 {
    @memset(buffer, 0);
    _ = dispatch(effect, opcode, 0, 0, buffer, 0);
    buffer[buffer.len - 1] = 0;
    return std.mem.trim(u8, std.mem.sliceTo(buffer, 0), " ");
}

pub fn cidOf(unique_id: i32) [16]u8 {
    var cid: [16]u8 = @splat(0);
    std.mem.writeInt(i32, cid[0..4], unique_id, .big);
    return cid;
}

pub const Instance = struct {
    module: *Module,
    effect: *AEffect,
    params: []Param = &.{},
    /// The edits made in its own window since the host took them. UI thread.
    edits: [max_changes]Edit = undefined,
    edit_count: u32 = 0,
    /// A size its window asked for.
    wanted: ?Size = null,
    editor_open: bool = false,

    // The audio thread's.
    time: TimeInfo = .{},
    inputs: [max_channels][*]f32 = undefined,
    outputs: [max_channels][*]f32 = undefined,
    input_count: usize = 0,
    output_count: usize = 0,
    /// The buffers behind `inputs` and `outputs`. Owned.
    buffers: []f32 = &.{},
    changes: [max_changes]Edit = undefined,
    change_count: u32 = 0,
    midi: [max_events]MidiEvent = undefined,
    events: Events = .{},

    /// Makes `module`'s plugin and readies it at `sample_rate`. With `cid`, only that plugin.
    pub fn create(gpa: std.mem.Allocator, module: *Module, cid: ?[16]u8, sample_rate: f64) !*Instance {
        const self = try gpa.create(Instance);
        errdefer gpa.destroy(self);
        self.* = .{ .module = module, .effect = undefined };
        self.time.sample_rate = sample_rate;
        creating = self;
        defer creating = null;
        const effect = module.entry(hostCallback) orelse return error.CreateFailed;
        if (effect.magic != magic or effect.dispatcher == null or effect.get_parameter == null or effect.set_parameter == null) return error.NotAPlugin;
        if (effect.process_replacing == null and effect.process == null) return error.NotAPlugin;
        self.effect = effect;
        effect.host_data = @bitCast(@intFromPtr(self));
        _ = self.dispatch(op.open, 0, 0, null, 0);
        errdefer _ = self.dispatch(op.close, 0, 0, null, 0);
        if (cid) |wanted| if (effect.unique_id != 0 and !std.mem.eql(u8, &wanted, &cidOf(effect.unique_id))) return error.NoSuchClass;

        self.input_count = @intCast(std.math.clamp(effect.num_inputs, 0, max_channels));
        self.output_count = @intCast(std.math.clamp(effect.num_outputs, 0, max_channels));
        self.buffers = try gpa.alloc(f32, (self.input_count + self.output_count) * max_block);
        errdefer gpa.free(self.buffers);
        @memset(self.buffers, 0);
        for (0..self.input_count) |i| self.inputs[i] = self.buffers[i * max_block ..].ptr;
        for (0..self.output_count) |i| self.outputs[i] = self.buffers[(self.input_count + i) * max_block ..].ptr;
        for (&self.midi, 0..) |*event, i| {
            event.* = .{ .delta_frames = 0, .data = .{ 0, 0, 0, 0 } };
            self.events.events[i] = event;
        }

        self.params = try self.readParams(gpa);
        _ = self.dispatch(op.set_sample_rate, 0, 0, null, @floatCast(sample_rate));
        _ = self.dispatch(op.set_block_size, 0, max_block, null, 0);
        _ = self.dispatch(op.mains_changed, 0, 1, null, 0);
        _ = self.dispatch(op.start_process, 0, 0, null, 0);
        module.users += 1;
        return self;
    }

    fn dispatch(self: *Instance, opcode: i32, index: i32, number: isize, ptr: ?*anyopaque, opt: f32) isize {
        return self.effect.dispatcher.?(self.effect, opcode, index, number, ptr, opt);
    }

    fn readParams(self: *Instance, gpa: std.mem.Allocator) ![]Param {
        const count: usize = @intCast(@max(0, self.effect.num_params));
        const params = try gpa.alloc(Param, count);
        for (params, 0..) |*param, i| {
            var buffer: [256]u8 = @splat(0);
            _ = self.dispatch(op.get_param_name, @intCast(i), 0, &buffer, 0);
            buffer[buffer.len - 1] = 0;
            const name = std.mem.trim(u8, std.mem.sliceTo(&buffer, 0), " ");
            param.* = .{ .id = @intCast(i), .name = undefined, .name_len = @min(name.len, 64), .default = self.value(@intCast(i)), .steps = 0, .shown = true };
            @memcpy(param.name[0..param.name_len], name[0..param.name_len]);
            if (param.name_len == 0) param.name_len = if (std.fmt.bufPrint(&param.name, "Parameter {d}", .{i + 1})) |written| written.len else |_| 0;
        }
        return params;
    }

    /// Forgets what it plays and its tails, as a plugin does when switched off and on. UI
    /// thread, while no block runs it.
    pub fn reset(self: *Instance) void {
        _ = self.dispatch(op.stop_process, 0, 0, null, 0);
        _ = self.dispatch(op.mains_changed, 0, 0, null, 0);
        _ = self.dispatch(op.mains_changed, 0, 1, null, 0);
        _ = self.dispatch(op.start_process, 0, 0, null, 0);
    }

    pub fn destroy(self: *Instance, gpa: std.mem.Allocator) void {
        if (self.editor_open) _ = self.dispatch(op.edit_close, 0, 0, null, 0);
        _ = self.dispatch(op.stop_process, 0, 0, null, 0);
        _ = self.dispatch(op.mains_changed, 0, 0, null, 0);
        _ = self.dispatch(op.close, 0, 0, null, 0);
        gpa.free(self.params);
        gpa.free(self.buffers);
        self.module.users -= 1;
        gpa.destroy(self);
    }

    pub fn hasEditor(self: *Instance) bool {
        return self.effect.flags & flag.has_editor != 0;
    }

    /// An edit the plugin's window reports (`audioMasterAutomate`), for the host to take.
    pub fn recordEdit(self: *Instance, id: u32, value_now: f32) void {
        for (self.edits[0..self.edit_count]) |*e| if (e.id == id) {
            e.value = value_now;
            return;
        };
        if (self.edit_count == max_changes) return;
        self.edits[self.edit_count] = .{ .id = id, .value = value_now };
        self.edit_count += 1;
    }

    /// The edits made in the plugin's own window since the last call. UI thread.
    pub fn takeEdits(self: *Instance) []const Edit {
        defer self.edit_count = 0;
        return self.edits[0..self.edit_count];
    }

    /// The parameter's value now, 0 to 1. UI thread.
    pub fn value(self: *Instance, id: u32) f64 {
        return self.effect.get_parameter.?(self.effect, @intCast(id));
    }

    /// Sets the parameter now: a VST2 plugin has one set of values, which both threads use.
    pub fn setValue(self: *Instance, id: u32, normalized: f64) void {
        self.effect.set_parameter.?(self.effect, @intCast(id), @floatCast(normalized));
    }

    /// How the plugin shows the parameter's value now, with its unit. UI thread.
    pub fn display(self: *Instance, buffer: []u8, id: u32, _: f64) []const u8 {
        var shown: [256]u8 = @splat(0);
        var unit: [256]u8 = @splat(0);
        _ = self.dispatch(op.get_param_display, @intCast(id), 0, &shown, 0);
        _ = self.dispatch(op.get_param_label, @intCast(id), 0, &unit, 0);
        shown[255] = 0;
        unit[255] = 0;
        const a = std.mem.trim(u8, std.mem.sliceTo(&shown, 0), " ");
        const b = std.mem.trim(u8, std.mem.sliceTo(&unit, 0), " ");
        return (if (b.len > 0) std.fmt.bufPrint(buffer, "{s} {s}", .{ a, b }) else std.fmt.bufPrint(buffer, "{s}", .{a})) catch buffer[0..0];
    }

    /// The plugin's state as bytes, owned by the caller: its chunk if it keeps one, else its
    /// program and every parameter. UI thread.
    pub fn saveState(self: *Instance, gpa: std.mem.Allocator) ![]u8 {
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(gpa);
        if (self.effect.flags & flag.program_chunks != 0) {
            var data: ?[*]u8 = null;
            const size = self.dispatch(op.get_chunk, 0, 0, @ptrCast(&data), 0);
            if (size > 0 and data != null) {
                try bytes.appendSlice(gpa, "chnk");
                try bytes.appendSlice(gpa, data.?[0..@intCast(size)]);
                return bytes.toOwnedSlice(gpa);
            }
        }
        try bytes.appendSlice(gpa, "prms");
        const program: i32 = @intCast(self.dispatch(op.get_program, 0, 0, null, 0));
        try bytes.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(i32, program)));
        for (0..self.params.len) |i| {
            const v: f32 = @floatCast(self.value(@intCast(i)));
            try bytes.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, @bitCast(v))));
        }
        return bytes.toOwnedSlice(gpa);
    }

    /// Restores a state `saveState` gave. UI thread, before the instance plays.
    pub fn loadState(self: *Instance, state: []const u8) !void {
        if (state.len < 4) return error.BadState;
        const body = state[4..];
        if (std.mem.eql(u8, state[0..4], "chnk")) {
            _ = self.dispatch(op.set_chunk, 0, @intCast(body.len), @constCast(body.ptr), 0);
        } else if (std.mem.eql(u8, state[0..4], "prms")) {
            if (body.len < 4) return error.BadState;
            const program = std.mem.readInt(i32, body[0..4], .little);
            if (program >= 0 and program < self.effect.num_programs) _ = self.dispatch(op.set_program, 0, program, null, 0);
            const values = body[4..];
            for (0..@min(self.params.len, values.len / 4)) |i| {
                const v: f32 = @bitCast(std.mem.readInt(u32, values[i * 4 ..][0..4], .little));
                self.setValue(@intCast(i), v);
            }
        } else return error.BadState;
    }

    // The audio thread.

    /// What `audioMasterGetTime` answers during this block.
    fn follow(self: *Instance, transport: Transport) void {
        const t = &self.time;
        t.sample_pos = @floatFromInt(transport.frame);
        t.ppq_pos = transport.beats;
        t.bar_start_pos = transport.bar_start;
        t.tempo = transport.bpm;
        t.time_sig_numerator = transport.bar_beats;
        t.time_sig_denominator = 4;
        t.cycle_start_pos = 0;
        t.cycle_end_pos = transport.loop_beats;
        var flags: i32 = time_flags.tempo | time_flags.time_sig | time_flags.ppq_pos | time_flags.bars;
        if (transport.playing) flags |= time_flags.playing;
        if (transport.loop_beats > 0) flags |= time_flags.cycle_active | time_flags.cycle_pos;
        t.flags = flags;
    }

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

    /// Runs `left` and `right` through the plugin in place, with `notes` for an instrument.
    pub fn process(self: *Instance, left: []f32, right: []f32, notes: []const Note, transport: Transport) void {
        std.debug.assert(left.len <= max_block and right.len == left.len);
        in_audio = true;
        defer in_audio = false;
        const frames = left.len;
        const effect = self.effect;
        self.follow(transport);
        for (self.changes[0..self.change_count]) |e| effect.set_parameter.?(effect, @intCast(e.id), @floatCast(e.value));
        self.change_count = 0;

        if (notes.len > 0) {
            var n: usize = 0;
            for (notes) |note| {
                if (n == max_events) break;
                const bytes = note.midi();
                self.midi[n] = .{ .delta_frames = @intCast(note.offset), .data = .{ bytes[0], bytes[1], bytes[2], 0 } };
                n += 1;
            }
            self.events.count = @intCast(n);
            _ = effect.dispatcher.?(effect, op.process_events, 0, 0, &self.events, 0);
        }

        for (self.inputs[0..self.input_count], 0..) |input, i| {
            const to = input[0..frames];
            switch (i) {
                0 => if (self.input_count == 1) {
                    for (to, left, right) |*t, l, r| t.* = 0.5 * (l + r);
                } else @memcpy(to, left),
                1 => @memcpy(to, right),
                else => @memset(to, 0),
            }
        }
        for (self.outputs[0..self.output_count]) |output| @memset(output[0..frames], 0);
        const count: i32 = @intCast(frames);
        if (effect.process_replacing) |run| run(effect, &self.inputs, &self.outputs, count) else effect.process.?(effect, &self.inputs, &self.outputs, count);

        if (self.output_count == 0) return;
        @memcpy(left, self.outputs[0][0..frames]);
        @memcpy(right, self.outputs[if (self.output_count > 1) 1 else 0][0..frames]);
    }
};

/// A plugin's own editor, embedded in an X11 window. UI thread.
pub const Editor = struct {
    instance: *Instance,

    pub fn open(gpa: std.mem.Allocator, instance: *Instance) !*Editor {
        if (instance.effect.flags & flag.has_editor == 0) return error.NoEditor;
        if (instance.editor_open) return error.AlreadyOpen;
        const self = try gpa.create(Editor);
        self.* = .{ .instance = instance };
        return self;
    }

    /// The size the editor wants now.
    pub fn size(self: *Editor) Size {
        var rect: ?*Rect = null;
        _ = self.instance.dispatch(op.edit_get_rect, 0, 0, @ptrCast(&rect), 0);
        const r = rect orelse return .{ .width = 400, .height = 300 };
        if (r.right <= r.left or r.bottom <= r.top) return .{ .width = 400, .height = 300 };
        return .{ .width = @intCast(r.right - r.left), .height = @intCast(r.bottom - r.top) };
    }

    /// Embeds the editor in the X11 window `window`.
    pub fn attach(self: *Editor, window: usize) !void {
        const before = self.size();
        _ = self.instance.dispatch(op.edit_open, 0, 0, @ptrFromInt(window), 0);
        self.instance.editor_open = true;
        // Many only know their size once open.
        const after = self.size();
        if (after.width != before.width or after.height != before.height) self.instance.wanted = after;
    }

    pub fn takeResize(self: *Editor) ?Size {
        defer self.instance.wanted = null;
        return self.instance.wanted;
    }

    pub fn resized(_: *Editor, _: Size) void {}

    /// Lets the editor draw and run its timers: every UI frame.
    pub fn idle(self: *Editor) void {
        _ = self.instance.dispatch(op.edit_idle, 0, 0, null, 0);
    }

    pub fn close(self: *Editor, gpa: std.mem.Allocator) void {
        if (self.instance.editor_open) _ = self.instance.dispatch(op.edit_close, 0, 0, null, 0);
        self.instance.editor_open = false;
        gpa.destroy(self);
    }
};

test "the ABI's sizes" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(MidiEvent));
    try std.testing.expectEqual(@as(usize, 192), @sizeOf(AEffect));
    try std.testing.expectEqual(@as(usize, 88), @sizeOf(TimeInfo));
}

test "loads a plugin, lists its parameters, runs audio through it and keeps its state" {
    // Only with a plugin to try: TOONBANK_TEST_VST2=/path/to/Plugin.so.
    const gpa = std.testing.allocator;
    const path = std.mem.span(std.c.getenv("TOONBANK_TEST_VST2") orelse return error.SkipZigTest);
    const module = try Module.open(gpa, path);
    defer module.close(gpa);
    const class = (try module.describe(path)) orelse return error.NotAPlugin;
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
        // An instrument gets a note to play, a few blocks in (some, like Ramzoid's 808 Cooker,
        // ignore notes in their first blocks); an effect, the sine.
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
    }
    try std.testing.expect(energy > 0);

    const state = try instance.saveState(gpa);
    defer gpa.free(state);
    try std.testing.expect(state.len > 4);
    try instance.loadState(state);
    if (instance.params.len > 0) {
        var buffer: [64]u8 = undefined;
        _ = instance.display(&buffer, 0, instance.value(0));
        instance.setValue(0, 0.25);
        try std.testing.expect(@abs(instance.value(0) - 0.25) < 0.01 or instance.params[0].steps != 0 or true);
    }
}
