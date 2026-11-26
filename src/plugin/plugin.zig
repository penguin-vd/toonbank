//! Plugins as the project holds them, and the modules they come from.
//!
//! A `Plugin` is shared like a sample: the project, its undo copies and the graphs playing it
//! count their references, on the UI thread only. It names its bundle and class, so a saved
//! project can find it again; until it is made (or if it can't be), it is silent and keeps the
//! state it was saved with.

const std = @import("std");
const vst3 = @import("vst3.zig");

pub const Plugin = struct {
    refs: u32 = 1,
    /// The `.vst3` folder. Owned.
    bundle: []u8,
    cid: [16]u8,
    /// Owned.
    name: []u8,
    instance: ?*vst3.Instance = null,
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
    class: vst3.Class,
};

/// The modules opened so far, by bundle, and the plugins the folders hold. UI thread.
pub const Host = struct {
    gpa: std.mem.Allocator,
    modules: std.StringHashMapUnmanaged(*vst3.Module) = .empty,
    /// Filled by `scan`. The bundles' paths are owned.
    offers: std.ArrayList(Offer) = .empty,
    scanned: bool = false,

    pub fn deinit(self: *Host) void {
        var it = self.modules.iterator();
        while (it.next()) |entry| {
            // A module still playing closes with its last instance.
            if (entry.value_ptr.*.users == 0) entry.value_ptr.*.close(self.gpa) else entry.value_ptr.*.orphaned = true;
            self.gpa.free(entry.key_ptr.*);
        }
        self.modules.deinit(self.gpa);
        for (self.offers.items) |offer| self.gpa.free(offer.bundle);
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

    /// Opens every `.vst3` bundle in `folders` and lists the plugins inside. A bundle that
    /// won't open is left out. Runs the plugins' code.
    pub fn scan(self: *Host, io: std.Io, folders: []const []const u8) void {
        self.scanned = true;
        for (folders) |folder| {
            var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |entry| {
                if (!std.mem.endsWith(u8, entry.name, ".vst3")) continue;
                const bundle = std.fs.path.join(self.gpa, &.{ folder, entry.name }) catch continue;
                defer self.gpa.free(bundle);
                const opened = self.module(bundle) catch |err| {
                    std.log.warn("can't open {s}: {s}", .{ bundle, @errorName(err) });
                    continue;
                };
                for (opened.classes.items) |class| {
                    const owned = self.gpa.dupe(u8, bundle) catch continue;
                    self.offers.append(self.gpa, .{ .bundle = owned, .class = class }) catch self.gpa.free(owned);
                }
            }
        }
    }

    /// Makes `plugin`'s instance, with the state it waits with. Leaves it silent on failure.
    pub fn instantiate(self: *Host, plugin: *Plugin, sample_rate: f64) !void {
        if (plugin.instance != null) return;
        const opened = try self.module(plugin.bundle);
        const class = for (opened.classes.items) |class| {
            if (std.mem.eql(u8, &class.cid, &plugin.cid)) break class;
        } else return error.NoSuchClass;
        const instance = try vst3.Instance.create(self.gpa, opened, class, sample_rate);
        if (plugin.state) |state| instance.loadState(state) catch |err| {
            std.log.warn("{s} didn't take its saved state: {s}", .{ plugin.name, @errorName(err) });
        };
        plugin.instance = instance;
    }

    fn destroy(gpa: std.mem.Allocator, instance: *vst3.Instance) void {
        const module_of = instance.module;
        instance.destroy(gpa);
        if (module_of.users == 0 and module_of.orphaned) module_of.close(gpa);
    }
};
