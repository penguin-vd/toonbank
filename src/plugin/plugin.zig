//! Plugins as the project holds them, and the modules they come from.
//!
//! A `Plugin` is shared like a sample: the project, its undo copies and the graphs playing it
//! count their references, on the UI thread only. It names its bundle and class, so a saved
//! project can find it again; until it is made (or if it can't be), it is silent and keeps the
//! state it was saved with.
//!
//! VST 3, VST2 and CLAP plugins sit behind the same `Plugin`, told apart by their file: a
//! `.vst3` bundle, a VST2 `.so` or a `.clap`.
//!
//! The scan asks what each file holds in a process of its own (`toonbank --describe PATH`),
//! on a thread of its own: a plugin that crashes only leaves the list, and one that is slow
//! never stops the UI.

const std = @import("std");
const vst3 = @import("vst3.zig");
const vst2 = @import("vst2.zig");
const clap = @import("clap.zig");
const own = @import("../plugins/plugins.zig");
const types = @import("types.zig");
pub const scan_cache = @import("scan_cache.zig");

pub const Param = types.Param;
pub const Note = types.Note;
pub const Control = types.Control;
pub const Edit = types.Edit;
pub const Class = types.Class;
pub const Transport = types.Transport;

/// What a project names our own plugins' file by: they are linked in, not loaded from disk.
pub const own_bundle = "toonbank:own.clap";

pub fn isOwn(bundle: []const u8) bool {
    return std.mem.eql(u8, bundle, own_bundle);
}

pub const Format = enum {
    vst3,
    vst2,
    clap,

    pub fn of(path: []const u8) Format {
        const trimmed = std.mem.trimEnd(u8, path, "/");
        if (std.mem.endsWith(u8, trimmed, ".vst3")) return .vst3;
        if (std.mem.endsWith(u8, trimmed, ".clap")) return .clap;
        return .vst2;
    }

    /// Whether a file of this name may be a plugin.
    fn candidate(name: []const u8) bool {
        return std.mem.endsWith(u8, name, ".vst3") or std.mem.endsWith(u8, name, ".clap") or std.mem.endsWith(u8, name, ".so");
    }

    pub fn label(self: Format) [:0]const u8 {
        return switch (self) {
            .vst3 => "VST 3",
            .vst2 => "VST 2",
            .clap => "CLAP",
        };
    }
};

/// A running plugin of either format. Its methods belong to the thread its format's say.
pub const Instance = union(Format) {
    vst3: *vst3.Instance,
    vst2: *vst2.Instance,
    clap: *clap.Instance,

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

    /// Whether the plugin's state changed inside it since the last call (CLAP says so). UI
    /// thread.
    /// Whether the plugin has a window of its own that embeds in ours. UI thread.
    pub fn hasEditor(self: Instance) bool {
        return switch (self) {
            inline else => |i| i.hasEditor(),
        };
    }

    pub fn takeDirty(self: Instance) bool {
        return switch (self) {
            .clap => |i| i.takeDirty(),
            else => false,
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

    /// Forgets what it plays and its tails. UI thread, while no block runs it.
    pub fn reset(self: Instance) void {
        switch (self) {
            inline else => |i| i.reset(),
        }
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
    /// The `.vst3` folder, the VST2 `.so` or the `.clap`. Owned.
    bundle: []u8,
    /// VST 3: the class id; VST2: the unique id; CLAP: `clap.cidOf` the plugin's id.
    cid: [16]u8,
    /// Owned.
    name: []u8,
    instance: ?Instance = null,
    /// A saved state waiting for the instance. Owned.
    state: ?[]u8 = null,
    /// Set, the time its blocks take is counted: for `toonbank --render`'s report only, as
    /// reading the clock has no place in the app's audio thread.
    profile: ?Profile = null,

    pub const Profile = struct {
        total_ns: u64 = 0,
        worst_ns: u64 = 0,
        blocks: u64 = 0,
    };

    /// Runs a block through its instance, if it has one. The thread that runs the graph.
    pub fn run(self: *Plugin, left: []f32, right: []f32, notes: []const Note, transport: Transport) void {
        const instance = self.instance orelse return;
        const profile = if (self.profile) |*p| p else return instance.process(left, right, notes, transport);
        const start = nanoseconds();
        instance.process(left, right, notes, transport);
        const took = nanoseconds() -| start;
        profile.total_ns += took;
        profile.worst_ns = @max(profile.worst_ns, took);
        profile.blocks += 1;
    }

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

/// A monotonic clock, for timing blocks.
pub fn nanoseconds() u64 {
    var now: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &now);
    return @as(u64, @intCast(now.sec)) * std.time.ns_per_s + @as(u64, @intCast(now.nsec));
}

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
    modules_clap: std.StringHashMapUnmanaged(*clap.Module) = .empty,
    /// Filled by the scan. The bundles' paths are owned.
    offers: std.ArrayList(Offer) = .empty,
    scanned: bool = false,
    /// A program that describes a plugin file in a process of its own (`toonbank --describe
    /// PATH`), so one that crashes only leaves the list: yabridge ends the whole process when
    /// its Wine host won't start. With one, the scan runs on a thread of its own; without,
    /// `startScan` describes them here, at once.
    describer: ?[]const u8 = null,
    /// The scan running in the background.
    scanner: ?*Scanner = null,
    /// Our own plugins, offered without a scan. Filled by `ownOffers`.
    own_offers: std.ArrayList(Offer) = .empty,
    /// Where the background scan's results are kept between runs (`scan_cache`): the list is
    /// there at once, and only new or changed files are opened. Null keeps nothing.
    cache_path: ?[]const u8 = null,
    io: ?std.Io = null,

    pub fn deinit(self: *Host) void {
        if (self.scanner) |scanner| scanner.stop();
        self.scanner = null;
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
        var it3 = self.modules_clap.iterator();
        while (it3.next()) |entry| {
            if (entry.value_ptr.*.users == 0) entry.value_ptr.*.close(self.gpa) else entry.value_ptr.*.orphaned = true;
            self.gpa.free(entry.key_ptr.*);
        }
        self.modules_clap.deinit(self.gpa);
        for (self.offers.items) |item| self.gpa.free(item.bundle);
        self.offers.deinit(self.gpa);
        self.own_offers.deinit(self.gpa);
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

    /// The CLAP module of `path`, loaded the first time.
    pub fn moduleClap(self: *Host, path: []const u8) !*clap.Module {
        if (self.modules_clap.get(path)) |found| return found;
        const opened = if (isOwn(path)) try clap.Module.openLinked(self.gpa, own.entry, path) else try clap.Module.open(self.gpa, path);
        errdefer opened.close(self.gpa);
        const key = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(key);
        try self.modules_clap.put(self.gpa, key, opened);
        return opened;
    }

    /// Our own plugins, from the file linked into toonbank.
    pub fn ownOffers(self: *Host) []const Offer {
        if (self.own_offers.items.len > 0) return self.own_offers.items;
        const opened = self.moduleClap(own_bundle) catch return &.{};
        for (opened.classes.items) |class| self.own_offers.append(self.gpa, .{ .bundle = own_bundle, .class = class }) catch break;
        return self.own_offers.items;
    }

    /// Lists the plugins in `folders`, once: in the background with a `describer`, else here
    /// and now. `poll` takes what the background scan found.
    /// With a cache, what it holds is offered at once, and the background scan only opens the
    /// files that changed since.
    pub fn startScan(self: *Host, io: std.Io, folders: []const []const u8) void {
        if (self.scanned or self.scanner != null) return;
        if (self.describer == null) return self.scan(io, folders);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const known = if (self.cache_path) |path| scan_cache.load(arena.allocator(), io, path) else &.{};
        if (self.offers.items.len == 0) for (known) |entry| for (entry.plugins) |line| {
            if (parseLine(line)) |class| self.offer(entry.path, class);
        };
        self.startScanner(io, folders, known);
    }

    /// Opens every plugin file in `folders` again, in the background, changed or not; the list
    /// stays as it is until the scan is done. Not while one is going.
    pub fn rescan(self: *Host, io: std.Io, folders: []const []const u8) void {
        if (self.scanner != null) return;
        if (self.describer == null) {
            self.clearOffers();
            return self.scan(io, folders);
        }
        self.scanned = false;
        self.startScanner(io, folders, &.{});
    }

    fn startScanner(self: *Host, io: std.Io, folders: []const []const u8, known: []const scan_cache.Entry) void {
        self.io = io;
        self.scanner = Scanner.start(io, self.describer.?, folders, known) catch |err| {
            std.log.warn("can't scan for plugins: {s}", .{@errorName(err)});
            self.scanned = true;
            return;
        };
    }

    fn clearOffers(self: *Host) void {
        for (self.offers.items) |item| self.gpa.free(item.bundle);
        self.offers.clearRetainingCapacity();
    }

    /// Whether the background scan is still going.
    pub fn scanning(self: *const Host) bool {
        return self.scanner != null;
    }

    /// Takes the plugins the background scan found, once it is done, in place of the list, and
    /// keeps them in the cache. Every UI frame, except while something holds an index into
    /// `offers`.
    pub fn poll(self: *Host) void {
        const scanner = self.scanner orelse return;
        if (!scanner.done.load(.acquire)) return;
        scanner.thread.join();
        self.clearOffers();
        for (scanner.found.items) |item| self.offer(item.bundle, item.class);
        if (self.cache_path) |path| scan_cache.save(self.gpa, self.io.?, path, scanner.seen.items) catch |err| {
            std.log.warn("can't keep the plugin list in {s}: {s}", .{ path, @errorName(err) });
        };
        scanner.destroy();
        self.scanner = null;
        self.scanned = true;
    }

    /// Opens every `.vst3` bundle, VST2 `.so` and `.clap` in `folders` and their folders, here
    /// and now, and lists the plugins inside. One that won't open is left out. Runs the
    /// plugins' code in this process.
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
            if (Format.candidate(entry.name)) {
                if (self.offered(path)) continue;
                switch (Format.of(path)) {
                    .vst3 => self.offerVst3(path),
                    .vst2 => self.offerVst2(path),
                    .clap => self.offerClap(path),
                }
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
        const opened = self.module(bundle) catch |err| {
            std.log.warn("can't open {s}: {s}", .{ bundle, @errorName(err) });
            return;
        };
        for (opened.classes.items) |class| self.offer(bundle, class);
    }

    fn offerVst2(self: *Host, path: []const u8) void {
        // Not a plugin at all, mostly: a library beside one.
        const opened = self.module2(path) catch return;
        const class = opened.describe(path) catch |err| {
            std.log.warn("can't open {s}: {s}", .{ path, @errorName(err) });
            return;
        } orelse return;
        self.offer(path, class);
    }

    fn offerClap(self: *Host, path: []const u8) void {
        const opened = self.moduleClap(path) catch |err| {
            std.log.warn("can't open {s}: {s}", .{ path, @errorName(err) });
            return;
        };
        for (opened.classes.items) |class| self.offer(path, class);
    }

    fn offer(self: *Host, path: []const u8, class: Class) void {
        // Our own `.clap`, copied into a plugin folder: already offered as built in.
        for (self.ownOffers()) |item| if (std.mem.eql(u8, &item.class.cid, &class.cid)) return;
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
            .clap => .{ .clap = try clap.Instance.create(self.gpa, try self.moduleClap(plugin.bundle), plugin.cid, sample_rate) },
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

/// The background scan: walks the folders and asks a process of its own what each plugin file
/// holds. Its memory is the C allocator's, so it can be left behind if the program ends first.
pub const Scanner = struct {
    io: std.Io,
    program: []u8,
    folders: [][]u8,
    /// Holds `known` and `seen`.
    arena: std.heap.ArenaAllocator = .init(a),
    /// What the last scan saw: a file that hasn't changed since isn't opened again.
    known: []const scan_cache.Entry = &.{},
    /// Every plugin file this scan saw, for the cache.
    seen: std.ArrayList(scan_cache.Entry) = .empty,
    /// The bundles' paths are owned.
    found: std.ArrayList(Offer) = .empty,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    const a = std.heap.c_allocator;

    fn start(io: std.Io, program: []const u8, folders: []const []const u8, known: []const scan_cache.Entry) !*Scanner {
        const self = try a.create(Scanner);
        errdefer a.destroy(self);
        self.* = .{ .io = io, .program = try a.dupe(u8, program), .folders = try a.alloc([]u8, folders.len) };
        for (self.folders, folders) |*to, from| to.* = a.dupe(u8, from) catch &.{};
        self.known = copyEntries(self.arena.allocator(), known) catch &.{};
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            self.destroy();
            return err;
        };
        return self;
    }

    fn run(self: *Scanner) void {
        for (self.folders) |folder| self.walk(folder, 0);
        self.done.store(true, .release);
    }

    fn walk(self: *Scanner, folder: []const u8, depth: u32) void {
        var dir = std.Io.Dir.cwd().openDir(self.io, folder, .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        while (it.next(self.io) catch null) |entry| {
            if (self.cancel.load(.acquire)) return;
            const path = std.fs.path.join(a, &.{ folder, entry.name }) catch continue;
            defer a.free(path);
            if (Format.candidate(entry.name)) {
                self.look(path) catch |err| std.log.warn("can't list {s}: {s}", .{ path, @errorName(err) });
            } else if (depth < max_depth and (entry.kind == .directory or entry.kind == .sym_link)) {
                self.walk(path, depth + 1);
            }
        }
    }

    /// Lists the plugins in the file at `path`: from the last scan if it hasn't changed, else
    /// by asking a process of its own.
    fn look(self: *Scanner, path: []const u8) !void {
        const arena = self.arena.allocator();
        const print = fingerprint(self.io, path) orelse return;
        if (scan_cache.find(self.known, path)) |old| if (old.same(print.size, print.modified)) {
            for (old.plugins) |line| {
                const class = parseLine(line) orelse continue;
                try self.found.append(a, .{ .bundle = try a.dupe(u8, path), .class = class });
            }
            return self.seen.append(arena, old);
        };
        const before = self.found.items.len;
        describeApart(self.io, self.program, path, &self.found) catch |err| {
            std.log.warn("can't open {s}: {s}", .{ path, @errorName(err) });
        };
        const lines = try arena.alloc([]const u8, self.found.items.len - before);
        for (lines, self.found.items[before..]) |*line, offer| {
            var buffer: [256]u8 = undefined;
            const written = try describeLine(&buffer, offer.class);
            line.* = try arena.dupe(u8, written[0 .. written.len - 1]);
        }
        try self.seen.append(arena, .{ .path = try arena.dupe(u8, path), .size = print.size, .modified = print.modified, .plugins = lines });
    }

    /// When the host goes: waits for a scan that is done, else leaves it behind, told to stop.
    fn stop(self: *Scanner) void {
        self.cancel.store(true, .release);
        if (!self.done.load(.acquire)) return self.thread.detach();
        self.thread.join();
        self.destroy();
    }

    fn destroy(self: *Scanner) void {
        self.arena.deinit();
        for (self.found.items) |item| a.free(item.bundle);
        self.found.deinit(a);
        for (self.folders) |folder| a.free(folder);
        a.free(self.folders);
        a.free(self.program);
        a.destroy(self);
    }
};

fn copyEntries(arena: std.mem.Allocator, entries: []const scan_cache.Entry) ![]const scan_cache.Entry {
    const copies = try arena.alloc(scan_cache.Entry, entries.len);
    for (copies, entries) |*copy, entry| {
        const lines = try arena.alloc([]const u8, entry.plugins.len);
        for (lines, entry.plugins) |*line, from| line.* = try arena.dupe(u8, from);
        copy.* = .{ .path = try arena.dupe(u8, entry.path), .size = entry.size, .modified = entry.modified, .plugins = lines };
    }
    return copies;
}

/// What says a plugin file changed: the size and change time of its library (inside a VST 3
/// bundle, whose folder keeps its time when the library is replaced), else of the file.
fn fingerprint(io: std.Io, path: []const u8) ?struct { size: u64, modified: i64 } {
    const cwd = std.Io.Dir.cwd();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const library = if (Format.of(path) == .vst3)
        std.fmt.bufPrint(&buffer, "{s}/Contents/x86_64-linux/{s}.so", .{ std.mem.trimEnd(u8, path, "/"), std.fs.path.stem(path) }) catch path
    else
        path;
    const stat = cwd.statFile(io, library, .{}) catch cwd.statFile(io, path, .{}) catch return null;
    const changed = std.math.cast(i64, stat.mtime.nanoseconds) orelse std.math.maxInt(i64);
    return .{ .size = stat.size, .modified = changed };
}

/// How long a plugin file may take to describe itself: through yabridge, Wine starts first.
const describe_timeout: std.Io.Duration = .fromSeconds(60);

/// Runs `program --describe path` and adds the plugins it names to `found`, with the C
/// allocator. Nothing for a file that isn't a plugin to offer.
fn describeApart(io: std.Io, program: []const u8, path: []const u8, found: *std.ArrayList(Offer)) !void {
    const a = std.heap.c_allocator;
    const result = try std.process.run(a, io, .{
        .exe = .{ .explicit = .{ .dir = std.Io.Dir.cwd(), .path = program } },
        .argv = &.{ program, "--describe", path },
        .stdout_limit = .limited(256 << 10),
        .stderr_limit = .limited(1 << 20),
        .timeout = .{ .duration = .{ .raw = describe_timeout, .clock = .awake } },
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    if (!result.term.success()) {
        if (result.term == .exited and result.term.exited == not_a_plugin) return;
        return error.PluginCrashed;
    }
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        const class = parseLine(line) orelse continue;
        const owned = try a.dupe(u8, path);
        found.append(a, .{ .bundle = owned, .class = class }) catch |err| {
            a.free(owned);
            return err;
        };
    }
}

/// The exit code of `--describe` for a file that isn't a plugin to offer.
pub const not_a_plugin = 3;
const line_prefix = "toonbank-plugin ";

/// `toonbank --describe PATH`: writes a line for each plugin in the file at `path` to stdout,
/// and gives the exit code. Runs the plugin's code; never closes what it opened, since some
/// plugins leave threads behind that a closed library would crash.
pub fn describe(gpa: std.mem.Allocator, io: std.Io, path: []const u8) u8 {
    var classes: std.ArrayList(Class) = .empty;
    switch (Format.of(path)) {
        .vst3 => {
            const module = vst3.Module.open(gpa, path) catch return not_a_plugin;
            classes.appendSlice(gpa, module.classes.items) catch return 1;
        },
        .vst2 => {
            const module = vst2.Module.open(gpa, path) catch return not_a_plugin;
            const class = (module.describe(path) catch return not_a_plugin) orelse return not_a_plugin;
            classes.append(gpa, class) catch return 1;
        },
        .clap => {
            const module = clap.Module.open(gpa, path) catch return not_a_plugin;
            classes.appendSlice(gpa, module.classes.items) catch return 1;
        },
    }
    if (classes.items.len == 0) return not_a_plugin;
    for (classes.items) |class| {
        var buffer: [256]u8 = undefined;
        const line = describeLine(&buffer, class) catch continue;
        std.Io.File.stdout().writeStreamingAll(io, line) catch return 1;
    }
    return 0;
}

/// A line saying what `class` is, for `--describe`.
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
    const folders = try gpa.alloc([]const u8, 9);
    folders[0] = try std.fs.path.join(gpa, &.{ home, ".vst3" });
    folders[1] = try gpa.dupe(u8, "/usr/lib/vst3");
    folders[2] = try gpa.dupe(u8, "/usr/local/lib/vst3");
    folders[3] = try std.fs.path.join(gpa, &.{ home, ".vst" });
    folders[4] = try gpa.dupe(u8, "/usr/lib/vst");
    folders[5] = try gpa.dupe(u8, "/usr/local/lib/vst");
    folders[6] = try std.fs.path.join(gpa, &.{ home, ".clap" });
    folders[7] = try gpa.dupe(u8, "/usr/lib/clap");
    folders[8] = try gpa.dupe(u8, "/usr/local/lib/clap");
    return folders;
}

test {
    _ = types;
}
