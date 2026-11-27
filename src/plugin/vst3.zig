//! Hosting VST 3 plugins through Steinberg's C interfaces (`vendor/vst3_c_api`, BSD-style).
//!
//! A `Module` is a loaded `.vst3` bundle and lists the plugins inside. An `Instance` is one
//! plugin, set up for stereo at a sample rate and a largest block. Everything here runs on the
//! UI thread except `Instance.process` (and `queueChange`), which belong to the audio thread:
//! they never allocate, lock or wait.
//!
//! The host side is small: an application context that can make messages (for plugins whose
//! processor and controller talk), a component handler, and a memory stream for state.

const std = @import("std");
const c = @import("vst3");
const types = @import("types.zig");

pub const Kind = types.Kind;
pub const Class = types.Class;
pub const Param = types.Param;
pub const Note = types.Note;
const Control = types.Control;
pub const Transport = types.Transport;

pub const max_block = 256;
/// Parameter changes and note events one block can carry.
pub const max_changes = 64;
pub const max_events = 512;

pub const Error = error{
    NotABundle,
    NoEntry,
    NoFactory,
    NoSuchClass,
    CreateFailed,
    InitializeFailed,
    NoProcessor,
    SetupFailed,
    ActivateFailed,
    OutOfMemory,
};

const Uid = [16]u8;
const ok = c.Steinberg_kResultOk;

fn succeeded(result: c.Steinberg_tresult) bool {
    return result == ok;
}

fn same(a: [*c]const u8, b: Uid) bool {
    return std.mem.eql(u8, a[0..16], &b);
}

fn Return(comptime Vtbl: type, comptime method: []const u8) type {
    const Fn = @typeInfo(@typeInfo(@FieldType(Vtbl, method)).optional.child).pointer.child;
    return @typeInfo(Fn).@"fn".return_type.?;
}

/// Calls `method` on a COM-style interface pointer.
fn call(object: anytype, comptime method: []const u8, args: anytype) Return(@typeInfo(@TypeOf(object.*.lpVtbl)).pointer.child, method) {
    const function = @field(object.*.lpVtbl.*, method).?;
    return @call(.auto, function, .{@as(?*anyopaque, @ptrCast(object))} ++ args);
}

fn queryInterface(object: anytype, comptime T: type, iid: Uid) ?*T {
    var out: ?*anyopaque = null;
    if (!succeeded(call(object, "queryInterface", .{ &iid, &out }))) return null;
    return @ptrCast(@alignCast(out orelse return null));
}

fn release(object: anytype) void {
    _ = call(object, "release", .{});
}

/// A string the C interfaces fill, NUL-padded, as UTF-8 into `buffer`.
fn ascii(field: []const u8) []const u8 {
    return field[0 .. std.mem.findScalar(u8, field, 0) orelse field.len];
}

fn utf8(buffer: []u8, field: []const c.Steinberg_char16) []const u8 {
    var units: [128]u16 = undefined;
    var n: usize = 0;
    for (field) |unit| {
        if (unit == 0 or n == units.len) break;
        units[n] = @bitCast(unit);
        n += 1;
    }
    var at: usize = 0;
    var it = std.unicode.Utf16LeIterator.init(units[0..n]);
    while (it.nextCodepoint() catch null) |point| {
        var bytes: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(point, &bytes) catch continue;
        if (at + len > buffer.len) break;
        @memcpy(buffer[at..][0..len], bytes[0..len]);
        at += len;
    }
    return buffer[0..at];
}

// The host side.

/// What the host is to a plugin: a name, and a maker of messages.
const Host = extern struct {
    vtbl: *const c.struct_Steinberg_Vst_IHostApplicationVtbl = &vtable,

    const vtable: c.struct_Steinberg_Vst_IHostApplicationVtbl = .{
        .queryInterface = query,
        .addRef = fixedRef,
        .release = fixedRef,
        .getName = getName,
        .createInstance = createInstance,
    };

    fn query(this: ?*anyopaque, iid: [*c]const u8, obj: [*c]?*anyopaque) callconv(.c) c.Steinberg_tresult {
        if (same(iid, c.Steinberg_FUnknown_iid) or same(iid, c.Steinberg_Vst_IHostApplication_iid)) {
            obj.* = this;
            return ok;
        }
        obj.* = null;
        return c.Steinberg_kNoInterface;
    }

    fn getName(_: ?*anyopaque, name: [*c]c.Steinberg_Vst_TChar) callconv(.c) c.Steinberg_tresult {
        const text = "toonbank";
        for (text, 0..) |char, i| name[i] = char;
        name[text.len] = 0;
        return ok;
    }

    fn createInstance(_: ?*anyopaque, cid: [*c]u8, iid: [*c]u8, obj: [*c]?*anyopaque) callconv(.c) c.Steinberg_tresult {
        obj.* = null;
        if (same(cid, c.Steinberg_Vst_IMessage_iid) and same(iid, c.Steinberg_Vst_IMessage_iid)) {
            const message = std.heap.c_allocator.create(Message) catch return c.Steinberg_kOutOfMemory;
            message.* = .{};
            obj.* = message;
            return ok;
        }
        if (same(cid, c.Steinberg_Vst_IAttributeList_iid) and same(iid, c.Steinberg_Vst_IAttributeList_iid)) {
            const list = std.heap.c_allocator.create(Attributes) catch return c.Steinberg_kOutOfMemory;
            list.* = .{};
            obj.* = list;
            return ok;
        }
        return c.Steinberg_kNoInterface;
    }
};

fn fixedRef(_: ?*anyopaque) callconv(.c) c.Steinberg_uint32 {
    return 1;
}

var host: Host = .{};

/// Hears the edits made in the plugin's own window, for the host to pass to the processor.
/// One per instance; the controller calls it on the UI thread.
const Handler = extern struct {
    vtbl: *const c.struct_Steinberg_Vst_IComponentHandlerVtbl = &vtable,
    /// Edits since the host last took them: parameter and value, the latest per parameter.
    edits: [max_changes]Edit = undefined,
    count: u32 = 0,

    pub const Edit = types.Edit;

    const vtable: c.struct_Steinberg_Vst_IComponentHandlerVtbl = .{
        .queryInterface = query,
        .addRef = fixedRef,
        .release = fixedRef,
        .beginEdit = edit,
        .performEdit = perform,
        .endEdit = edit,
        .restartComponent = restart,
    };

    fn query(this: ?*anyopaque, iid: [*c]const u8, obj: [*c]?*anyopaque) callconv(.c) c.Steinberg_tresult {
        if (same(iid, c.Steinberg_FUnknown_iid) or same(iid, c.Steinberg_Vst_IComponentHandler_iid)) {
            obj.* = this;
            return ok;
        }
        obj.* = null;
        return c.Steinberg_kNoInterface;
    }

    fn edit(_: ?*anyopaque, _: c.Steinberg_Vst_ParamID) callconv(.c) c.Steinberg_tresult {
        return ok;
    }

    fn perform(this: ?*anyopaque, id: c.Steinberg_Vst_ParamID, value: c.Steinberg_Vst_ParamValue) callconv(.c) c.Steinberg_tresult {
        const self: *Handler = @ptrCast(@alignCast(this));
        for (self.edits[0..self.count]) |*e| if (e.id == id) {
            e.value = value;
            return ok;
        };
        if (self.count == max_changes) return c.Steinberg_kResultFalse;
        self.edits[self.count] = .{ .id = id, .value = value };
        self.count += 1;
        return ok;
    }

    fn restart(_: ?*anyopaque, _: c.Steinberg_int32) callconv(.c) c.Steinberg_tresult {
        return ok;
    }
};

/// A counted object the host makes for a plugin; freed at its last release.
fn Counted(comptime Self: type) type {
    return struct {
        fn addRef(this: ?*anyopaque) callconv(.c) c.Steinberg_uint32 {
            const self: *Self = @ptrCast(@alignCast(this));
            self.refs += 1;
            return self.refs;
        }

        fn releaseRef(this: ?*anyopaque) callconv(.c) c.Steinberg_uint32 {
            const self: *Self = @ptrCast(@alignCast(this));
            self.refs -= 1;
            if (self.refs > 0) return self.refs;
            self.deinit();
            std.heap.c_allocator.destroy(self);
            return 0;
        }
    };
}

/// What a processor and its controller send each other.
const Message = extern struct {
    vtbl: *const c.struct_Steinberg_Vst_IMessageVtbl = &vtable,
    refs: u32 = 1,
    id: [64]u8 = @splat(0),
    attributes: *Attributes = undefined,
    has_attributes: bool = false,

    const vtable: c.struct_Steinberg_Vst_IMessageVtbl = .{
        .queryInterface = query,
        .addRef = Counted(Message).addRef,
        .release = Counted(Message).releaseRef,
        .getMessageID = getId,
        .setMessageID = setId,
        .getAttributes = getAttributes,
    };

    fn query(this: ?*anyopaque, iid: [*c]const u8, obj: [*c]?*anyopaque) callconv(.c) c.Steinberg_tresult {
        if (same(iid, c.Steinberg_FUnknown_iid) or same(iid, c.Steinberg_Vst_IMessage_iid)) {
            _ = Counted(Message).addRef(this);
            obj.* = this;
            return ok;
        }
        obj.* = null;
        return c.Steinberg_kNoInterface;
    }

    fn deinit(self: *Message) void {
        if (self.has_attributes) _ = Counted(Attributes).releaseRef(self.attributes);
    }

    fn getId(this: ?*anyopaque) callconv(.c) c.Steinberg_FIDString {
        const self: *Message = @ptrCast(@alignCast(this));
        return &self.id;
    }

    fn setId(this: ?*anyopaque, id: c.Steinberg_FIDString) callconv(.c) void {
        const self: *Message = @ptrCast(@alignCast(this));
        self.id = @splat(0);
        if (id == null) return;
        const text = std.mem.span(id);
        const n = @min(text.len, self.id.len - 1);
        @memcpy(self.id[0..n], text[0..n]);
    }

    fn getAttributes(this: ?*anyopaque) callconv(.c) [*c]c.struct_Steinberg_Vst_IAttributeList {
        const self: *Message = @ptrCast(@alignCast(this));
        if (!self.has_attributes) {
            self.attributes = std.heap.c_allocator.create(Attributes) catch return null;
            self.attributes.* = .{};
            self.has_attributes = true;
        }
        return @ptrCast(self.attributes);
    }
};

/// Named values on a message: numbers, text and bytes.
const Attributes = extern struct {
    vtbl: *const c.struct_Steinberg_Vst_IAttributeListVtbl = &vtable,
    refs: u32 = 1,
    entries: ?*std.ArrayList(Entry) = null,

    const Entry = struct {
        id: []u8,
        value: union(enum) { int: i64, float: f64, string: []u16, binary: []u8 },
    };

    const vtable: c.struct_Steinberg_Vst_IAttributeListVtbl = .{
        .queryInterface = query,
        .addRef = Counted(Attributes).addRef,
        .release = Counted(Attributes).releaseRef,
        .setInt = setInt,
        .getInt = getInt,
        .setFloat = setFloat,
        .getFloat = getFloat,
        .setString = setString,
        .getString = getString,
        .setBinary = setBinary,
        .getBinary = getBinary,
    };

    const gpa = std.heap.c_allocator;

    fn query(this: ?*anyopaque, iid: [*c]const u8, obj: [*c]?*anyopaque) callconv(.c) c.Steinberg_tresult {
        if (same(iid, c.Steinberg_FUnknown_iid) or same(iid, c.Steinberg_Vst_IAttributeList_iid)) {
            _ = Counted(Attributes).addRef(this);
            obj.* = this;
            return ok;
        }
        obj.* = null;
        return c.Steinberg_kNoInterface;
    }

    fn deinit(self: *Attributes) void {
        const list = self.entries orelse return;
        for (list.items) |entry| free(entry);
        list.deinit(gpa);
        gpa.destroy(list);
    }

    fn free(entry: Entry) void {
        gpa.free(entry.id);
        switch (entry.value) {
            .string => |s| gpa.free(s),
            .binary => |b| gpa.free(b),
            else => {},
        }
    }

    fn of(this: ?*anyopaque) *Attributes {
        return @ptrCast(@alignCast(this));
    }

    fn find(self: *Attributes, id: c.Steinberg_Vst_IAttributeList_AttrID) ?*Entry {
        const list = self.entries orelse return null;
        const name = std.mem.span(id);
        for (list.items) |*entry| if (std.mem.eql(u8, entry.id, name)) return entry;
        return null;
    }

    fn put(self: *Attributes, id: c.Steinberg_Vst_IAttributeList_AttrID, value: @FieldType(Entry, "value")) c.Steinberg_tresult {
        if (id == null) return c.Steinberg_kInvalidArgument;
        if (self.find(id)) |entry| {
            const name = entry.id;
            entry.id = &.{};
            free(entry.*);
            entry.* = .{ .id = name, .value = value };
            return ok;
        }
        if (self.entries == null) {
            self.entries = gpa.create(std.ArrayList(Entry)) catch return c.Steinberg_kOutOfMemory;
            self.entries.?.* = .empty;
        }
        const name = gpa.dupe(u8, std.mem.span(id)) catch return c.Steinberg_kOutOfMemory;
        self.entries.?.append(gpa, .{ .id = name, .value = value }) catch {
            gpa.free(name);
            return c.Steinberg_kOutOfMemory;
        };
        return ok;
    }

    fn setInt(this: ?*anyopaque, id: c.Steinberg_Vst_IAttributeList_AttrID, value: c.Steinberg_int64) callconv(.c) c.Steinberg_tresult {
        return of(this).put(id, .{ .int = value });
    }

    fn getInt(this: ?*anyopaque, id: c.Steinberg_Vst_IAttributeList_AttrID, value: [*c]c.Steinberg_int64) callconv(.c) c.Steinberg_tresult {
        const entry = of(this).find(id) orelse return c.Steinberg_kResultFalse;
        if (entry.value != .int) return c.Steinberg_kResultFalse;
        value.* = entry.value.int;
        return ok;
    }

    fn setFloat(this: ?*anyopaque, id: c.Steinberg_Vst_IAttributeList_AttrID, value: f64) callconv(.c) c.Steinberg_tresult {
        return of(this).put(id, .{ .float = value });
    }

    fn getFloat(this: ?*anyopaque, id: c.Steinberg_Vst_IAttributeList_AttrID, value: [*c]f64) callconv(.c) c.Steinberg_tresult {
        const entry = of(this).find(id) orelse return c.Steinberg_kResultFalse;
        if (entry.value != .float) return c.Steinberg_kResultFalse;
        value.* = entry.value.float;
        return ok;
    }

    fn setString(this: ?*anyopaque, id: c.Steinberg_Vst_IAttributeList_AttrID, string: [*c]const c.Steinberg_Vst_TChar) callconv(.c) c.Steinberg_tresult {
        var n: usize = 0;
        while (string[n] != 0) n += 1;
        const copy = gpa.alloc(u16, n + 1) catch return c.Steinberg_kOutOfMemory;
        for (copy, 0..) |*unit, i| unit.* = @bitCast(string[i]);
        return of(this).put(id, .{ .string = copy });
    }

    fn getString(this: ?*anyopaque, id: c.Steinberg_Vst_IAttributeList_AttrID, string: [*c]c.Steinberg_Vst_TChar, size: c.Steinberg_uint32) callconv(.c) c.Steinberg_tresult {
        const entry = of(this).find(id) orelse return c.Steinberg_kResultFalse;
        if (entry.value != .string or size < 2) return c.Steinberg_kResultFalse;
        const n = @min(entry.value.string.len, size / 2);
        for (0..n) |i| string[i] = @bitCast(entry.value.string[i]);
        string[n - 1] = 0;
        return ok;
    }

    fn setBinary(this: ?*anyopaque, id: c.Steinberg_Vst_IAttributeList_AttrID, data: ?*const anyopaque, size: c.Steinberg_uint32) callconv(.c) c.Steinberg_tresult {
        const copy = gpa.alloc(u8, size) catch return c.Steinberg_kOutOfMemory;
        if (size > 0) @memcpy(copy, @as([*]const u8, @ptrCast(data.?))[0..size]);
        return of(this).put(id, .{ .binary = copy });
    }

    fn getBinary(this: ?*anyopaque, id: c.Steinberg_Vst_IAttributeList_AttrID, data: [*c]?*const anyopaque, size: [*c]c.Steinberg_uint32) callconv(.c) c.Steinberg_tresult {
        const entry = of(this).find(id) orelse return c.Steinberg_kResultFalse;
        if (entry.value != .binary) return c.Steinberg_kResultFalse;
        data.* = entry.value.binary.ptr;
        size.* = @intCast(entry.value.binary.len);
        return ok;
    }
};

/// A plugin's state in memory: what `getState` writes and `setState` reads.
pub const Stream = extern struct {
    vtbl: *const c.struct_Steinberg_IBStreamVtbl = &vtable,
    bytes: ?*std.ArrayList(u8) = null,
    position: usize = 0,

    const vtable: c.struct_Steinberg_IBStreamVtbl = .{
        .queryInterface = query,
        .addRef = fixedRef,
        .release = fixedRef,
        .read = read,
        .write = write,
        .seek = seek,
        .tell = tell,
    };

    fn query(this: ?*anyopaque, iid: [*c]const u8, obj: [*c]?*anyopaque) callconv(.c) c.Steinberg_tresult {
        if (same(iid, c.Steinberg_FUnknown_iid) or same(iid, c.Steinberg_IBStream_iid)) {
            obj.* = this;
            return ok;
        }
        obj.* = null;
        return c.Steinberg_kNoInterface;
    }

    fn of(this: ?*anyopaque) *Stream {
        return @ptrCast(@alignCast(this));
    }

    fn read(this: ?*anyopaque, buffer: ?*anyopaque, count: c.Steinberg_int32, done: [*c]c.Steinberg_int32) callconv(.c) c.Steinberg_tresult {
        const self = of(this);
        const items = self.bytes.?.items;
        const n = @min(@as(usize, @intCast(@max(count, 0))), items.len -| self.position);
        if (n > 0) @memcpy(@as([*]u8, @ptrCast(buffer.?))[0..n], items[self.position..][0..n]);
        self.position += n;
        if (done != null) done.* = @intCast(n);
        return ok;
    }

    fn write(this: ?*anyopaque, buffer: ?*anyopaque, count: c.Steinberg_int32, done: [*c]c.Steinberg_int32) callconv(.c) c.Steinberg_tresult {
        const self = of(this);
        const list = self.bytes.?;
        const n: usize = @intCast(@max(count, 0));
        const end = self.position + n;
        if (end > list.items.len) list.resize(std.heap.c_allocator, end) catch return c.Steinberg_kOutOfMemory;
        if (n > 0) @memcpy(list.items[self.position..end], @as([*]const u8, @ptrCast(buffer.?))[0..n]);
        self.position = end;
        if (done != null) done.* = @intCast(n);
        return ok;
    }

    fn seek(this: ?*anyopaque, pos: c.Steinberg_int64, mode: c.Steinberg_int32, result: [*c]c.Steinberg_int64) callconv(.c) c.Steinberg_tresult {
        const self = of(this);
        const base: i64 = switch (mode) {
            c.Steinberg_IBStream_IStreamSeekMode_kIBSeekSet => 0,
            c.Steinberg_IBStream_IStreamSeekMode_kIBSeekCur => @intCast(self.position),
            else => @intCast(self.bytes.?.items.len),
        };
        const to = std.math.clamp(base + pos, 0, @as(i64, @intCast(self.bytes.?.items.len)));
        self.position = @intCast(to);
        if (result != null) result.* = to;
        return ok;
    }

    fn tell(this: ?*anyopaque, pos: [*c]c.Steinberg_int64) callconv(.c) c.Steinberg_tresult {
        if (pos != null) pos.* = @intCast(of(this).position);
        return ok;
    }
};

// The audio thread's lists: filled before each block, read by the plugin during it.

const ValueQueue = extern struct {
    vtbl: *const c.struct_Steinberg_Vst_IParamValueQueueVtbl = &vtable,
    id: c.Steinberg_Vst_ParamID = 0,
    value: f64 = 0,

    const vtable: c.struct_Steinberg_Vst_IParamValueQueueVtbl = .{
        .queryInterface = noInterface,
        .addRef = fixedRef,
        .release = fixedRef,
        .getParameterId = getId,
        .getPointCount = count,
        .getPoint = getPoint,
        .addPoint = addPoint,
    };

    fn of(this: ?*anyopaque) *ValueQueue {
        return @ptrCast(@alignCast(this));
    }

    fn getId(this: ?*anyopaque) callconv(.c) c.Steinberg_Vst_ParamID {
        return of(this).id;
    }

    fn count(_: ?*anyopaque) callconv(.c) c.Steinberg_int32 {
        return 1;
    }

    fn getPoint(this: ?*anyopaque, index: c.Steinberg_int32, offset: [*c]c.Steinberg_int32, value: [*c]c.Steinberg_Vst_ParamValue) callconv(.c) c.Steinberg_tresult {
        if (index != 0) return c.Steinberg_kInvalidArgument;
        offset.* = 0;
        value.* = of(this).value;
        return ok;
    }

    /// Only the output list's queue is written to, and what the plugin says there isn't kept.
    fn addPoint(_: ?*anyopaque, _: c.Steinberg_int32, _: c.Steinberg_Vst_ParamValue, index: [*c]c.Steinberg_int32) callconv(.c) c.Steinberg_tresult {
        if (index != null) index.* = 0;
        return ok;
    }
};

/// A block's parameter changes: the input list, or the output list the plugin writes to (some,
/// like DPF's, insist on one), which takes everything into one queue and forgets it.
const Changes = extern struct {
    vtbl: *const c.struct_Steinberg_Vst_IParameterChangesVtbl = &vtable,
    count: u32 = 0,
    queues: [max_changes]ValueQueue = @splat(.{}),
    sink: ValueQueue = .{},

    const vtable: c.struct_Steinberg_Vst_IParameterChangesVtbl = .{
        .queryInterface = noInterface,
        .addRef = fixedRef,
        .release = fixedRef,
        .getParameterCount = getCount,
        .getParameterData = getData,
        .addParameterData = addData,
    };

    fn of(this: ?*anyopaque) *Changes {
        return @ptrCast(@alignCast(this));
    }

    fn getCount(this: ?*anyopaque) callconv(.c) c.Steinberg_int32 {
        return @intCast(of(this).count);
    }

    fn getData(this: ?*anyopaque, index: c.Steinberg_int32) callconv(.c) [*c]c.struct_Steinberg_Vst_IParamValueQueue {
        const self = of(this);
        if (index < 0 or index >= self.count) return null;
        return @ptrCast(&self.queues[@intCast(index)]);
    }

    fn addData(this: ?*anyopaque, _: [*c]const c.Steinberg_Vst_ParamID, index: [*c]c.Steinberg_int32) callconv(.c) [*c]c.struct_Steinberg_Vst_IParamValueQueue {
        if (index != null) index.* = 0;
        return @ptrCast(&of(this).sink);
    }

    /// The latest value for `id` this block.
    fn set(self: *Changes, id: c.Steinberg_Vst_ParamID, value: f64) void {
        for (self.queues[0..self.count]) |*queue| if (queue.id == id) {
            queue.value = value;
            return;
        };
        if (self.count == max_changes) return;
        self.queues[self.count] = .{ .id = id, .value = value };
        self.count += 1;
    }
};

const Events = extern struct {
    vtbl: *const c.struct_Steinberg_Vst_IEventListVtbl = &vtable,
    count: u32 = 0,
    events: [max_events]c.struct_Steinberg_Vst_Event = @splat(.{}),

    const vtable: c.struct_Steinberg_Vst_IEventListVtbl = .{
        .queryInterface = noInterface,
        .addRef = fixedRef,
        .release = fixedRef,
        .getEventCount = getCount,
        .getEvent = getEvent,
        .addEvent = addEvent,
    };

    fn of(this: ?*anyopaque) *Events {
        return @ptrCast(@alignCast(this));
    }

    fn getCount(this: ?*anyopaque) callconv(.c) c.Steinberg_int32 {
        return @intCast(of(this).count);
    }

    fn getEvent(this: ?*anyopaque, index: c.Steinberg_int32, event: [*c]c.struct_Steinberg_Vst_Event) callconv(.c) c.Steinberg_tresult {
        const self = of(this);
        if (index < 0 or index >= self.count) return c.Steinberg_kInvalidArgument;
        event.* = self.events[@intCast(index)];
        return ok;
    }

    fn addEvent(_: ?*anyopaque, _: [*c]c.struct_Steinberg_Vst_Event) callconv(.c) c.Steinberg_tresult {
        return c.Steinberg_kResultFalse;
    }
};

fn noInterface(_: ?*anyopaque, _: [*c]const u8, obj: [*c]?*anyopaque) callconv(.c) c.Steinberg_tresult {
    obj.* = null;
    return c.Steinberg_kNoInterface;
}

// Modules and the plugins in them.

pub const Module = struct {
    library: std.DynLib,
    factory: *c.struct_Steinberg_IPluginFactory,
    exit: ?*const fn () callconv(.c) bool,
    classes: std.ArrayList(Class) = .empty,
    /// The instances still open on it.
    users: u32 = 0,
    /// Its host is gone: it closes with its last instance.
    orphaned: bool = false,

    /// Loads `bundle` (a `.vst3` folder). Runs the plugin's code: trust the folder.
    pub fn open(gpa: std.mem.Allocator, bundle: []const u8) !*Module {
        const stem = std.fs.path.stem(bundle);
        if (!std.mem.endsWith(u8, bundle, ".vst3")) return error.NotABundle;
        const path = try std.fmt.allocPrintSentinel(gpa, "{s}/Contents/x86_64-linux/{s}.so", .{ std.mem.trimEnd(u8, bundle, "/"), stem }, 0);
        defer gpa.free(path);
        var library = std.DynLib.openZ(path) catch return error.NotABundle;
        errdefer library.close();

        const entry = library.lookup(*const fn (?*anyopaque) callconv(.c) bool, "ModuleEntry") orelse return error.NoEntry;
        if (!entry(library.inner.handle)) return error.NoEntry;
        const exit = library.lookup(*const fn () callconv(.c) bool, "ModuleExit");
        errdefer if (exit) |f| {
            _ = f();
        };
        const get = library.lookup(*const fn () callconv(.c) ?*c.struct_Steinberg_IPluginFactory, "GetPluginFactory") orelse return error.NoFactory;
        const factory = get() orelse return error.NoFactory;

        const self = try gpa.create(Module);
        errdefer gpa.destroy(self);
        self.* = .{ .library = library, .factory = factory, .exit = exit };
        try self.listClasses(gpa);
        return self;
    }

    fn listClasses(self: *Module, gpa: std.mem.Allocator) !void {
        const factory2 = queryInterface(self.factory, c.struct_Steinberg_IPluginFactory2, c.Steinberg_IPluginFactory2_iid);
        defer if (factory2) |f| release(f);
        const count = call(self.factory, "countClasses", .{});
        for (0..@intCast(@max(count, 0))) |i| {
            var info: c.struct_Steinberg_PClassInfo = .{};
            if (!succeeded(call(self.factory, "getClassInfo", .{ @as(i32, @intCast(i)), &info }))) continue;
            if (!std.mem.eql(u8, ascii(@ptrCast(&info.category)), "Audio Module Class")) continue;
            var kind: Kind = .other;
            if (factory2) |f| {
                var info2: c.struct_Steinberg_PClassInfo2 = .{};
                if (succeeded(call(f, "getClassInfo2", .{ @as(i32, @intCast(i)), &info2 }))) {
                    const sub = ascii(@ptrCast(&info2.subCategories));
                    kind = if (std.mem.find(u8, sub, "Instrument") != null) .instrument else if (std.mem.find(u8, sub, "Fx") != null) .effect else .other;
                }
            }
            try self.classes.append(gpa, .named(info.cid, ascii(@ptrCast(&info.name)), kind));
        }
    }

    /// Only once no instance is left.
    pub fn close(self: *Module, gpa: std.mem.Allocator) void {
        std.debug.assert(self.users == 0);
        release(self.factory);
        if (self.exit) |f| _ = f();
        self.library.close();
        self.classes.deinit(gpa);
        gpa.destroy(self);
    }
};

pub const Instance = struct {
    module: *Module,
    class: Class,
    component: *c.struct_Steinberg_Vst_IComponent,
    processor: *c.struct_Steinberg_Vst_IAudioProcessor,
    controller: ?*c.struct_Steinberg_Vst_IEditController,
    /// Whether the controller is an object of its own, rather than the component itself.
    separate: bool,
    connections: ?[2]*c.struct_Steinberg_Vst_IConnectionPoint = null,
    params: []Param = &.{},
    inputs: u32,
    has_events: bool,
    /// The edits made in its own window. UI thread.
    handler: Handler = .{},

    // The audio thread's.
    scratch: [2][max_block]f32 = undefined,
    changes: Changes = .{},
    /// What the plugin reports back each block; ignored.
    out_changes: Changes = .{},
    events: Events = .{},
    /// The parameter each MIDI controller moves (by `Control.number`), as the plugin maps them.
    midi_map: [Control.bend_number + 1]?c.Steinberg_Vst_ParamID = @splat(null),
    context: c.struct_Steinberg_Vst_ProcessContext = .{},
    sample_rate: f64,

    /// Makes plugin `class` of `module` and readies it for stereo at `sample_rate`.
    pub fn create(gpa: std.mem.Allocator, module: *Module, class: Class, sample_rate: f64) !*Instance {
        var component_ptr: ?*anyopaque = null;
        if (!succeeded(call(module.factory, "createInstance", .{ @as([*c]const u8, &class.cid), @as([*c]const u8, &c.Steinberg_Vst_IComponent_iid), &component_ptr })))
            return error.CreateFailed;
        const component: *c.struct_Steinberg_Vst_IComponent = @ptrCast(@alignCast(component_ptr orelse return error.CreateFailed));
        errdefer release(component);
        if (!succeeded(call(component, "initialize", .{@as([*c]c.struct_Steinberg_FUnknown, @ptrCast(&host))}))) return error.InitializeFailed;
        errdefer _ = call(component, "terminate", .{});
        const processor = queryInterface(component, c.struct_Steinberg_Vst_IAudioProcessor, c.Steinberg_Vst_IAudioProcessor_iid) orelse return error.NoProcessor;
        errdefer release(processor);

        const self = try gpa.create(Instance);
        errdefer gpa.destroy(self);
        self.* = .{
            .module = module,
            .class = class,
            .component = component,
            .processor = processor,
            .controller = null,
            .separate = false,
            .inputs = 0,
            .has_events = false,
            .sample_rate = sample_rate,
        };
        self.openController(module);
        errdefer self.closeController();
        self.mapMidi();
        try self.setUp(sample_rate);
        self.params = try self.readParams(gpa);
        module.users += 1;
        return self;
    }

    fn openController(self: *Instance, module: *Module) void {
        if (queryInterface(self.component, c.struct_Steinberg_Vst_IEditController, c.Steinberg_Vst_IEditController_iid)) |single| {
            self.controller = single;
        } else {
            var cid: Uid = undefined;
            if (!succeeded(call(self.component, "getControllerClassId", .{@as([*c]u8, &cid)}))) return;
            var out: ?*anyopaque = null;
            if (!succeeded(call(module.factory, "createInstance", .{ @as([*c]const u8, &cid), @as([*c]const u8, &c.Steinberg_Vst_IEditController_iid), &out }))) return;
            const controller: *c.struct_Steinberg_Vst_IEditController = @ptrCast(@alignCast(out orelse return));
            if (!succeeded(call(controller, "initialize", .{@as([*c]c.struct_Steinberg_FUnknown, @ptrCast(&host))}))) {
                release(controller);
                return;
            }
            self.controller = controller;
            self.separate = true;
        }
        const controller = self.controller.?;
        _ = call(controller, "setComponentHandler", .{@as([*c]c.struct_Steinberg_Vst_IComponentHandler, @ptrCast(&self.handler))});
        if (!self.separate) return;
        // A processor and its controller talk through connection points, and start alike.
        const a = queryInterface(self.component, c.struct_Steinberg_Vst_IConnectionPoint, c.Steinberg_Vst_IConnectionPoint_iid);
        const b = queryInterface(controller, c.struct_Steinberg_Vst_IConnectionPoint, c.Steinberg_Vst_IConnectionPoint_iid);
        if (a != null and b != null) {
            _ = call(a.?, "connect", .{@as([*c]c.struct_Steinberg_Vst_IConnectionPoint, b.?)});
            _ = call(b.?, "connect", .{@as([*c]c.struct_Steinberg_Vst_IConnectionPoint, a.?)});
            self.connections = .{ a.?, b.? };
        } else {
            if (a) |p| release(p);
            if (b) |p| release(p);
        }
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(std.heap.c_allocator);
        var stream: Stream = .{ .bytes = &bytes };
        if (succeeded(call(self.component, "getState", .{@as([*c]c.struct_Steinberg_IBStream, @ptrCast(&stream))}))) {
            stream.position = 0;
            _ = call(controller, "setComponentState", .{@as([*c]c.struct_Steinberg_IBStream, @ptrCast(&stream))});
        }
    }

    /// Asks the controller which parameters the pitch wheel and the MIDI controllers move.
    fn mapMidi(self: *Instance) void {
        const controller = self.controller orelse return;
        const mapping = queryInterface(controller, c.struct_Steinberg_Vst_IMidiMapping, c.Steinberg_Vst_IMidiMapping_iid) orelse return;
        defer release(mapping);
        for (&self.midi_map, 0..) |*slot, n| {
            var id: c.Steinberg_Vst_ParamID = 0;
            if (succeeded(call(mapping, "getMidiControllerAssignment", .{ 0, 0, @as(c.Steinberg_Vst_CtrlNumber, @intCast(n)), &id }))) slot.* = id;
        }
    }

    fn closeController(self: *Instance) void {
        const controller = self.controller orelse return;
        if (self.connections) |points| {
            _ = call(points[0], "disconnect", .{@as([*c]c.struct_Steinberg_Vst_IConnectionPoint, points[1])});
            _ = call(points[1], "disconnect", .{@as([*c]c.struct_Steinberg_Vst_IConnectionPoint, points[0])});
            release(points[0]);
            release(points[1]);
        }
        if (self.separate) _ = call(controller, "terminate", .{});
        release(controller);
        self.controller = null;
    }

    /// Stereo in (when it takes audio) and out, the first event input, 32-bit, real time.
    fn setUp(self: *Instance, sample_rate: f64) !void {
        const audio = c.Steinberg_Vst_MediaTypes_kAudio;
        const input = c.Steinberg_Vst_BusDirections_kInput;
        const output = c.Steinberg_Vst_BusDirections_kOutput;
        const ins = call(self.component, "getBusCount", .{ audio, input });
        const outs = call(self.component, "getBusCount", .{ audio, output });
        if (outs < 1) return error.SetupFailed;
        self.inputs = @intFromBool(ins > 0);
        if (ins > 0) _ = call(self.component, "activateBus", .{ audio, input, 0, 1 });
        _ = call(self.component, "activateBus", .{ audio, output, 0, 1 });
        if (call(self.component, "getBusCount", .{ c.Steinberg_Vst_MediaTypes_kEvent, input }) > 0) {
            _ = call(self.component, "activateBus", .{ c.Steinberg_Vst_MediaTypes_kEvent, input, 0, 1 });
            self.has_events = true;
        }
        var stereo_in: c.Steinberg_Vst_SpeakerArrangement = c.Steinberg_Vst_SpeakerArr_kStereo;
        var stereo_out: c.Steinberg_Vst_SpeakerArrangement = c.Steinberg_Vst_SpeakerArr_kStereo;
        _ = call(self.processor, "setBusArrangements", .{ &stereo_in, @as(i32, @intCast(self.inputs)), &stereo_out, 1 });
        var setup: c.struct_Steinberg_Vst_ProcessSetup = .{
            .processMode = c.Steinberg_Vst_ProcessModes_kRealtime,
            .symbolicSampleSize = c.Steinberg_Vst_SymbolicSampleSizes_kSample32,
            .maxSamplesPerBlock = max_block,
            .sampleRate = sample_rate,
        };
        if (!succeeded(call(self.processor, "setupProcessing", .{&setup}))) return error.SetupFailed;
        if (!succeeded(call(self.component, "setActive", .{1}))) return error.ActivateFailed;
        _ = call(self.processor, "setProcessing", .{1});
    }

    fn readParams(self: *Instance, gpa: std.mem.Allocator) ![]Param {
        const controller = self.controller orelse return &.{};
        const count: usize = @intCast(@max(0, call(controller, "getParameterCount", .{})));
        const params = try gpa.alloc(Param, count);
        var kept: usize = 0;
        for (0..count) |i| {
            var info: c.struct_Steinberg_Vst_ParameterInfo = .{};
            if (!succeeded(call(controller, "getParameterInfo", .{ @as(i32, @intCast(i)), &info }))) continue;
            var param: Param = .{ .id = info.id, .name = undefined, .name_len = 0, .default = info.defaultNormalizedValue, .steps = info.stepCount, .shown = false };
            param.name_len = utf8(&param.name, &info.title).len;
            const flags: u32 = @bitCast(info.flags);
            param.shown = flags & c.Steinberg_Vst_ParameterInfo_ParameterFlags_kIsHidden == 0 and
                flags & c.Steinberg_Vst_ParameterInfo_ParameterFlags_kIsReadOnly == 0;
            params[kept] = param;
            kept += 1;
        }
        return gpa.realloc(params, kept);
    }

    /// Forgets what it plays and its tails, as a plugin does when switched off and on. UI
    /// thread, while no block runs it.
    pub fn reset(self: *Instance) void {
        _ = call(self.processor, "setProcessing", .{0});
        _ = call(self.component, "setActive", .{0});
        _ = call(self.component, "setActive", .{1});
        _ = call(self.processor, "setProcessing", .{1});
    }

    pub fn destroy(self: *Instance, gpa: std.mem.Allocator) void {
        _ = call(self.processor, "setProcessing", .{0});
        _ = call(self.component, "setActive", .{0});
        self.closeController();
        release(self.processor);
        _ = call(self.component, "terminate", .{});
        release(self.component);
        gpa.free(self.params);
        self.module.users -= 1;
        gpa.destroy(self);
    }

    /// The edits made in the plugin's own window since the last call, for the processor. UI
    /// thread.
    pub fn takeEdits(self: *Instance) []const Handler.Edit {
        defer self.handler.count = 0;
        return self.handler.edits[0..self.handler.count];
    }

    /// Whether it may have a view: a controller makes it. Whether the view embeds in X11 is
    /// only known once it is made.
    pub fn hasEditor(self: *Instance) bool {
        return self.controller != null;
    }

    /// The parameter's value now, 0 to 1. UI thread.
    pub fn value(self: *Instance, id: u32) f64 {
        const controller = self.controller orelse return 0;
        return call(controller, "getParamNormalized", .{id});
    }

    /// Tells the controller; the processor hears it through `queueChange`. UI thread.
    pub fn setValue(self: *Instance, id: u32, normalized: f64) void {
        const controller = self.controller orelse return;
        _ = call(controller, "setParamNormalized", .{ id, normalized });
    }

    /// How the plugin shows `normalized`, with its unit. UI thread.
    pub fn display(self: *Instance, buffer: []u8, id: u32, normalized: f64) []const u8 {
        const controller = self.controller orelse return "";
        var string: c.Steinberg_Vst_String128 = @splat(0);
        if (!succeeded(call(controller, "getParamStringByValue", .{ id, normalized, &string }))) return "";
        return utf8(buffer, &string);
    }

    /// The plugin's state as bytes, owned by the caller. UI thread.
    pub fn saveState(self: *Instance, gpa: std.mem.Allocator) ![]u8 {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(std.heap.c_allocator);
        var stream: Stream = .{ .bytes = &bytes };
        if (!succeeded(call(self.component, "getState", .{@as([*c]c.struct_Steinberg_IBStream, @ptrCast(&stream))}))) return error.NoState;
        return gpa.dupe(u8, bytes.items);
    }

    /// Restores a state `saveState` gave. UI thread, before the instance plays.
    pub fn loadState(self: *Instance, state: []const u8) !void {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(std.heap.c_allocator);
        try bytes.appendSlice(std.heap.c_allocator, state);
        var stream: Stream = .{ .bytes = &bytes };
        if (!succeeded(call(self.component, "setState", .{@as([*c]c.struct_Steinberg_IBStream, @ptrCast(&stream))}))) return error.BadState;
        if (self.controller) |controller| if (self.separate) {
            stream.position = 0;
            _ = call(controller, "setComponentState", .{@as([*c]c.struct_Steinberg_IBStream, @ptrCast(&stream))});
        };
    }

    // The audio thread.

    /// A parameter change for the next block.
    pub fn queueChange(self: *Instance, id: u32, normalized: f64) void {
        self.changes.set(id, normalized);
    }

    /// Runs `left` and `right` through the plugin in place, with `notes` for an instrument.
    pub fn process(self: *Instance, left: []f32, right: []f32, notes: []const Note, transport: Transport) void {
        std.debug.assert(left.len <= max_block and right.len == left.len);
        const frames = left.len;
        @memcpy(self.scratch[0][0..frames], left);
        @memcpy(self.scratch[1][0..frames], right);
        var in_channels: [2][*c]f32 = .{ &self.scratch[0], &self.scratch[1] };
        var out_channels: [2][*c]f32 = .{ left.ptr, right.ptr };
        var in_bus: c.struct_Steinberg_Vst_AudioBusBuffers = .{ .numChannels = 2 };
        in_bus.unnamed_0.Steinberg_Vst_AudioBusBuffers_channelBuffers32 = &in_channels;
        var out_bus: c.struct_Steinberg_Vst_AudioBusBuffers = .{ .numChannels = 2 };
        out_bus.unnamed_0.Steinberg_Vst_AudioBusBuffers_channelBuffers32 = &out_channels;

        self.events.count = 0;
        for (notes) |note| {
            if (note.control) |control| {
                // A wheel moves the parameter the plugin maps it to.
                if (self.midi_map[control.number()]) |id| self.changes.set(id, control.normalized());
                continue;
            }
            if (self.events.count == max_events) break;
            var event: c.struct_Steinberg_Vst_Event = .{ .sampleOffset = @intCast(note.offset) };
            if (note.on) {
                event.type = c.Steinberg_Vst_Event_EventTypes_kNoteOnEvent;
                event.unnamed_0.Steinberg_Vst_Event_noteOn = .{ .pitch = note.key, .velocity = note.velocity, .noteId = -1 };
            } else {
                event.type = c.Steinberg_Vst_Event_EventTypes_kNoteOffEvent;
                event.unnamed_0.Steinberg_Vst_Event_noteOff = .{ .pitch = note.key, .velocity = note.velocity, .noteId = -1 };
            }
            self.events.events[self.events.count] = event;
            self.events.count += 1;
        }

        var data: c.struct_Steinberg_Vst_ProcessData = .{
            .processMode = c.Steinberg_Vst_ProcessModes_kRealtime,
            .symbolicSampleSize = c.Steinberg_Vst_SymbolicSampleSizes_kSample32,
            .numSamples = @intCast(frames),
            .numInputs = @intCast(self.inputs),
            .numOutputs = 1,
            .inputs = if (self.inputs > 0) &in_bus else null,
            .outputs = &out_bus,
            .inputParameterChanges = @ptrCast(&self.changes),
            .outputParameterChanges = @ptrCast(&self.out_changes),
            .inputEvents = if (self.has_events) @ptrCast(&self.events) else null,
            .processContext = self.contextOf(transport),
        };
        _ = call(self.processor, "process", .{&data});
        self.changes.count = 0;
    }

    fn contextOf(self: *Instance, transport: Transport) *c.struct_Steinberg_Vst_ProcessContext {
        const flags = struct {
            const playing = c.Steinberg_Vst_ProcessContext_StatesAndFlags_kPlaying;
            const cycle = c.Steinberg_Vst_ProcessContext_StatesAndFlags_kCycleActive | c.Steinberg_Vst_ProcessContext_StatesAndFlags_kCycleValid;
            const always = c.Steinberg_Vst_ProcessContext_StatesAndFlags_kTempoValid |
                c.Steinberg_Vst_ProcessContext_StatesAndFlags_kTimeSigValid |
                c.Steinberg_Vst_ProcessContext_StatesAndFlags_kProjectTimeMusicValid |
                c.Steinberg_Vst_ProcessContext_StatesAndFlags_kBarPositionValid |
                c.Steinberg_Vst_ProcessContext_StatesAndFlags_kContTimeValid;
        };
        const context = &self.context;
        var state: u32 = flags.always;
        if (transport.playing) state |= flags.playing;
        if (transport.loop_beats > 0) state |= flags.cycle;
        context.state = state;
        context.sampleRate = self.sample_rate;
        context.projectTimeSamples = @intCast(transport.frame);
        context.continousTimeSamples = @intCast(transport.frame);
        context.projectTimeMusic = transport.beats;
        context.barPositionMusic = transport.bar_start;
        context.cycleStartMusic = 0;
        context.cycleEndMusic = transport.loop_beats;
        context.tempo = transport.bpm;
        context.timeSigNumerator = transport.bar_beats;
        context.timeSigDenominator = 4;
        return context;
    }
};

test "loads a plugin, lists its parameters, runs audio through it and keeps its state" {
    // Only with a plugin to try: TOONBANK_TEST_VST3=/path/to/Effect.vst3.
    const gpa = std.testing.allocator;
    const bundle = std.c.getenv("TOONBANK_TEST_VST3") orelse return error.SkipZigTest;
    const module = try Module.open(gpa, std.mem.span(bundle));
    defer module.close(gpa);
    try std.testing.expect(module.classes.items.len > 0);
    const class = module.classes.items[0];
    const instance = try Instance.create(gpa, module, class, 48000);
    defer instance.destroy(gpa);
    try std.testing.expect(instance.params.len > 0);

    var left: [max_block]f32 = undefined;
    var right: [max_block]f32 = undefined;
    var energy: f32 = 0;
    for (0..200) |block| {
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
    try std.testing.expect(state.len > 0);
    try instance.loadState(state);
    var buffer: [64]u8 = undefined;
    _ = instance.display(&buffer, instance.params[0].id, instance.value(instance.params[0].id));
}
