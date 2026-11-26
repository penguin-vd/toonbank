//! Plugins as the project holds them, and the modules they come from.
//!
//! A `Plugin` is shared like a sample: the project, its undo copies and the graphs playing it
//! count their references, on the UI thread only. It names its bundle and class, so a saved
//! project can find it again; until it is made (or if it can't be), it is silent and keeps the
//! state it was saved with.
//!
//! VST 3 and VST2 plugins sit behind the same `Plugin`, told apart by their file: a `.vst3`
//! bundle or a VST2 `.so`.

const std = @import("std");
const vst3 = @import("vst3.zig");
const vst2 = @import("vst2.zig");
const types = @import("types.zig");

pub const Param = types.Param;
pub const Note = types.Note;
pub const Edit = types.Edit;
pub const Class = types.Class;
pub const Transport = types.Transport;

pub const Format = enum {
    vst3,
    vst2,

    pub fn of(path: []const u8) Format {
        return if (std.mem.endsWith(u8, std.mem.trimEnd(u8, path, "/"), ".vst3")) .vst3 else .vst2;
    }

    pub fn label(self: Format) [:0]const u8 {
        return switch (self) {
            .vst3 => "VST 3",
            .vst2 => "VST 2",
        };
    }
};

/// A running plugin of either format. Its methods belong to the thread its format's say.
pub const Instance = union(Format) {
    vst3: *vst3.Instance,
    vst2: *vst2.Instance,

    pub fn params(self: Instance) []const Param {
        return switch (self) {
            inline else => |i| i.params,
        };
    }

    pub fn takeEdits(self: Instance) []const Edit {
        return switch (self) {
            inline else => |i| i.takeEdits(),
        };
    }

    pub fn value(self: Instance, id: u32) f64 {
        return switch (self) {
            inline else => |i| i.value(id),
        };
    }

    pub fn setValue(self: Instance, id: u32, normalized: f64) void {
        switch (self) {
            inline else => |i| i.setValue(id, normalized),
        }
    }

    pub fn display(self: Instance, buffer: []u8, id: u32, normalized: f64) []const u8 {
        return switch (self) {
            inline else => |i| i.display(buffer, id, normalized),
        };
    }

    pub fn saveState(self: Instance, gpa: std.mem.Allocator) ![]u8 {
        return switch (self) {
            inline else => |i| i.saveState(gpa),
        };
    }

    pub fn loadState(self: Instance, state: []const u8) !void {
        return switch (self) {
            inline else => |i| i.loadState(state),
        };
    }

    /// Audio thread.
    pub fn queueChange(self: Instance, id: u32, normalized: f64) void {
        switch (self) {
            inline else => |i| i.queueChange(id, normalized),
        }
    }

    /// Audio thread.
    pub fn process(self: Instance, left: []f32, right: []f32, notes: []const Note, transport: Transport) void {
        switch (self) {
            inline else => |i| i.process(left, right, notes, transport),
        }
    }
};

pub const Plugin = struct {
    refs: u32 = 1,
    /// The `.vst3` folder or the VST2 `.so`. Owned.
    bundle: []u8,
    cid: [16]u8,
    /// Owned.
    name: []u8,
    instance: ?Instance = null,
    /// A saved state waiting for the instance. Owned.
    state: ?[]u8 = null,

    pub fn create(gpa: std.mem.Allocator, bundle: []const u8, cid: [16]u8, name: []const u8) !*Plugin {
        const self = try gpa.create(Plugin);
        errdefer gpa.destroy(self);
        const owned_bundle = try gpa.dupe(u8, bundle);
        errdefer gpa.free(owned_bundle);
        self.* = .{ .bundle = owned_bundle, .cid = cid, .name = try gpa.dupe(u8, name) };
        return self;
    }

    pub fn retain(self: *Plugin) *Plugin {
        self.refs += 1;
        return self;
    }

    pub fn release(self: *Plugin, gpa: std.mem.Allocator) void {
        self.refs -= 1;
        if (self.refs > 0) return;
        if (self.instance) |instance| Host.destroy(gpa, instance);
        if (self.state) |state| gpa.free(state);
        gpa.free(self.bundle);
        gpa.free(self.name);
        gpa.destroy(self);
    }

    /// The state to save: the instance's now, else what it was loaded with. Owned.
    pub fn currentState(self: *Plugin, gpa: std.mem.Allocator) !?[]u8 {
        if (self.instance) |instance| return instance.saveState(gpa) catch null;
        return if (self.state) |state| try gpa.dupe(u8, state) else null;
    }
};

/// A plugin on offer: from which bundle, which class, and what it is.
pub const Offer = struct {
    bundle: []const u8,
    class: Class,

    pub fn format(self: *const Offer) Format {
        return .of(self.bundle);
    }
};

/// How deep the scan goes into a plugin folder's folders (yabridge's, a vendor's).
const max_depth = 4;

/// The modules opened so far, by bundle, and the plugins the folders hold. UI thread.
pub const Host = struct {
    gpa: std.mem.Allocator,
    modules: std.StringHashMapUnmanaged(*vst3.Module) = .empty,
    modules2: std.StringHashMapUnmanaged(*vst2.Module) = .empty,
    /// Filled by `scan`. The bundles' paths are owned.
    offers: std.ArrayList(Offer) = .empty,
    scanned: bool = false,
    /// A program that describes a VST2 plugin in a process of its own (`toonbank
    /// --describe-vst2 PATH`), so one that crashes only leaves the list: yabridge ends the
    /// whole process when its Wine host won't start. Null describes them here.
    describer: ?[]const u8 = null,

    pub fn deinit(self: *Host) void {
        var it = self.modules.iterator();
        while (it.next()) |entry| {
            // A module still playing closes with its last instance.
            if (entry.value_ptr.*.users == 0) entry.value_ptr.*.close(self.gpa) else entry.value_ptr.*.orphaned = true;
            self.gpa.free(entry.key_ptr.*);
        }
        self.modules.deinit(self.gpa);
        var it2 = self.modules2.iterator();
        while (it2.next()) |entry| {
            if (entry.value_ptr.*.users == 0) entry.value_ptr.*.close(self.gpa) else entry.value_ptr.*.orphaned = true;
            self.gpa.free(entry.key_ptr.*);
        }
        self.modules2.deinit(self.gpa);
        for (self.offers.items) |item| self.gpa.free(item.bundle);
        self.offers.deinit(self.gpa);
    }

    /// The module of `bundle`, opened the first time.
    pub fn module(self: *Host, bundle: []const u8) !*vst3.Module {
        if (self.modules.get(bundle)) |found| return found;
        const opened = try vst3.Module.open(self.gpa, bundle);
        errdefer opened.close(self.gpa);
        const key = try self.gpa.dupe(u8, bundle);
        errdefer self.gpa.free(key);
        try self.modules.put(self.gpa, key, opened);
        return opened;
    }

    /// The VST2 module of `path`, loaded the first time.
    pub fn module2(self: *Host, path: []const u8) !*vst2.Module {
        if (self.modules2.get(path)) |found| return found;
        const opened = try vst2.Module.open(self.gpa, path);
        errdefer opened.close(self.gpa);
        const key = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(key);
        try self.modules2.put(self.gpa, key, opened);
        return opened;
    }

    /// Opens every `.vst3` bundle and VST2 `.so` in `folders` and their folders, and lists the
    /// plugins inside. One that won't open is left out. Runs the plugins' code.
    pub fn scan(self: *Host, io: std.Io, folders: []const []const u8) void {
        self.scanned = true;
        for (folders) |folder| self.scanFolder(io, folder, 0);
    }

    fn scanFolder(self: *Host, io: std.Io, folder: []const u8, depth: u32) void {
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |entry| {
            const path = std.fs.path.join(self.gpa, &.{ folder, entry.name }) catch continue;
            defer self.gpa.free(path);
            if (std.mem.endsWith(u8, entry.name, ".vst3")) {
                self.offerVst3(path);
            } else if (std.mem.endsWith(u8, entry.name, ".so")) {
                self.offerVst2(io, path);
            } else if (depth < max_depth and (entry.kind == .directory or entry.kind == .sym_link)) {
                self.scanFolder(io, path, depth + 1);
            }
        }
    }

    fn offered(self: *const Host, path: []const u8) bool {
        for (self.offers.items) |item| if (std.mem.eql(u8, item.bundle, path)) return true;
        return false;
    }

    fn offerVst3(self: *Host, bundle: []const u8) void {
        if (self.offered(bundle)) return;
        const opened = self.module(bundle) catch |err| {
            std.log.warn("can't open {s}: {s}", .{ bundle, @errorName(err) });
            return;
        };
        for (opened.classes.items) |class| self.offer(bundle, class);
    }

    fn offerVst2(self: *Host, io: std.Io, path: []const u8) void {
        if (self.offered(path)) return;
        const found = if (self.describer) |program| describeApart(self.gpa, io, program, path) else blk: {
            // Not a plugin at all, mostly: a library beside one.
            const opened = self.module2(path) catch return;
            break :blk opened.describe(path);
        };
        const class = found catch |err| {
            std.log.warn("can't open {s}: {s}", .{ path, @errorName(err) });
            return;
        } orelse return;
        self.offer(path, class);
    }

    fn offer(self: *Host, path: []const u8, class: Class) void {
        const owned = self.gpa.dupe(u8, path) catch return;
        self.offers.append(self.gpa, .{ .bundle = owned, .class = class }) catch self.gpa.free(owned);
    }

    /// Makes `plugin`'s instance, with the state it waits with. Leaves it silent on failure.
    pub fn instantiate(self: *Host, plugin: *Plugin, sample_rate: f64) !void {
        if (plugin.instance != null) return;
        const instance: Instance = switch (Format.of(plugin.bundle)) {
            .vst3 => blk: {
                const opened = try self.module(plugin.bundle);
                const class = for (opened.classes.items) |class| {
                    if (std.mem.eql(u8, &class.cid, &plugin.cid)) break class;
                } else return error.NoSuchClass;
                break :blk .{ .vst3 = try vst3.Instance.create(self.gpa, opened, class, sample_rate) };
            },
            .vst2 => .{ .vst2 = try vst2.Instance.create(self.gpa, try self.module2(plugin.bundle), plugin.cid, sample_rate) },
        };
        if (plugin.state) |state| instance.loadState(state) catch |err| {
            std.log.warn("{s} didn't take its saved state: {s}", .{ plugin.name, @errorName(err) });
        };
        plugin.instance = instance;
    }

    fn destroy(gpa: std.mem.Allocator, instance: Instance) void {
        switch (instance) {
            inline else => |i| {
                const module_of = i.module;
                i.destroy(gpa);
                if (module_of.users == 0 and module_of.orphaned) module_of.close(gpa);
            },
        }
    }
};

/// How long a plugin may take to describe itself: through yabridge, Wine starts first.
const describe_timeout: std.Io.Duration = .fromSeconds(60);

/// Runs `program --describe-vst2 path` and reads what `describeLine` wrote. Null for a file
/// that isn't a plugin to offer.
fn describeApart(gpa: std.mem.Allocator, io: std.Io, program: []const u8, path: []const u8) !?Class {
    const result = try std.process.run(gpa, io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = program } },
        .argv = &.{ program, "--describe-vst2", path },
        .stdout_limit = .limited(64 << 10),
        .stderr_limit = .limited(1 << 20),
        .timeout = .{ .duration = .{ .raw = describe_timeout, .clock = .awake } },
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) return if (result.term == .exited and result.term.exited == not_a_plugin) null else error.PluginCrashed;
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| if (parseLine(line)) |class| return class;
    return error.NoDescription;
}

/// The exit code of `--describe-vst2` for a file that isn't a plugin to offer.
pub const not_a_plugin = 3;
const line_prefix = "toonbank-vst2 ";

/// A line saying what `class` is, for `--describe-vst2`.
pub fn describeLine(buffer: []u8, class: Class) ![]const u8 {
    return std.fmt.bufPrint(buffer, line_prefix ++ "{s} {x} {s}\n", .{ @tagName(class.kind), &class.cid, class.label() });
}

fn parseLine(line: []const u8) ?Class {
    if (!std.mem.startsWith(u8, line, line_prefix)) return null;
    var fields = std.mem.splitScalar(u8, line[line_prefix.len..], ' ');
    const kind = std.meta.stringToEnum(types.Kind, fields.next() orelse return null) orelse return null;
    const hex = fields.next() orelse return null;
    var cid: [16]u8 = undefined;
    if (hex.len != 32) return null;
    _ = std.fmt.hexToBytes(&cid, hex) catch return null;
    return .named(cid, std.mem.trimEnd(u8, fields.rest(), "\r"), kind);
}

test "a plugin's description passes between processes" {
    var buffer: [128]u8 = undefined;
    const class: Class = .named(vst2.cidOf(0x4d656f77), "Meow Synth", .instrument);
    const line = try describeLine(&buffer, class);
    const back = parseLine(line[0 .. line.len - 1]).?;
    try std.testing.expectEqualStrings("Meow Synth", back.label());
    try std.testing.expectEqual(class.kind, back.kind);
    try std.testing.expectEqualSlices(u8, &class.cid, &back.cid);
    try std.testing.expect(parseLine("noise from the plugin") == null);
}

/// The folders plugins are installed in on Linux. The scan goes into their folders too, so
/// yabridge's bridges (`~/.vst3/yabridge`, `~/.vst/yabridge`) are found with them.
pub fn standardFolders(gpa: std.mem.Allocator, home: []const u8) ![]const []const u8 {
    const folders = try gpa.alloc([]const u8, 6);
    folders[0] = try std.fs.path.join(gpa, &.{ home, ".vst3" });
    folders[1] = try gpa.dupe(u8, "/usr/lib/vst3");
    folders[2] = try gpa.dupe(u8, "/usr/local/lib/vst3");
    folders[3] = try std.fs.path.join(gpa, &.{ home, ".vst" });
    folders[4] = try gpa.dupe(u8, "/usr/lib/vst");
    folders[5] = try gpa.dupe(u8, "/usr/local/lib/vst");
    return folders;
}
