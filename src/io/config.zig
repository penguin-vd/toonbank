//! The user's settings, in `$XDG_CONFIG_HOME/toonbank/config.json` (by default
//! `~/.config/toonbank/config.json`). The user edits it; toonbank only writes it when there is
//! none. Does file I/O: UI side only.

const std = @import("std");

const folder = "toonbank";
const file_name = "config.json";

/// Written on the first run.
pub const default_text =
    \\{
    \\  "library": [
    \\    "~"
    \\  ],
    \\  "projects": "~/Documents/toonbank"
    \\}
    \\
;

/// What the file may hold; anything else in it is ignored.
const File = struct {
    /// The browser's folders. `~` is the home folder; other relative paths start there too.
    library: []const []const u8 = &.{},
    /// Where projects are saved and opened.
    projects: []const u8 = "~/Documents/toonbank",
    /// The Wine that yabridge starts Windows plugins with (`WINELOADER`); else the system's.
    wine: ?[]const u8 = null,
};

pub const Config = struct {
    /// Absolute paths.
    library: []const []const u8,
    projects: []const u8,
    /// An absolute path, if set.
    wine: ?[]const u8,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Reads `path`, writing the default there first if there is nothing. A file that doesn't
    /// parse is left as it is, and reported.
    pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8, home: []const u8) !Config {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const allocator = arena.allocator();

        const cwd = std.Io.Dir.cwd();
        const bytes = cwd.readFileAlloc(io, path, allocator, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
                try cwd.writeFile(io, .{ .sub_path = path, .data = default_text });
                break :blk default_text;
            },
            else => return err,
        };
        const file = try std.json.parseFromSliceLeaky(File, allocator, bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });

        const library = try allocator.alloc([]const u8, file.library.len);
        for (library, file.library) |*out, entry| out.* = try expand(allocator, entry, home);
        const projects = try expand(allocator, file.projects, home);
        const wine = if (file.wine) |loader| try expand(allocator, loader, home) else null;
        return .{ .library = library, .projects = projects, .wine = wine, .arena = arena };
    }
};

/// Where the config file lives. `xdg` is `$XDG_CONFIG_HOME`, which counts only if absolute.
pub fn filePath(gpa: std.mem.Allocator, xdg: ?[]const u8, home: []const u8) ![]u8 {
    if (xdg) |base| {
        if (std.fs.path.isAbsolute(base)) return std.fs.path.join(gpa, &.{ base, folder, file_name });
    }
    return std.fs.path.join(gpa, &.{ home, ".config", folder, file_name });
}

fn expand(arena: std.mem.Allocator, path: []const u8, home: []const u8) ![]const u8 {
    if (std.mem.eql(u8, path, "~")) return home;
    if (std.mem.startsWith(u8, path, "~/")) return std.fs.path.join(arena, &.{ home, path[2..] });
    if (std.fs.path.isAbsolute(path)) return path;
    return std.fs.path.join(arena, &.{ home, path });
}

const testing = std.testing;

test "writes a default once, and expands the folders it reads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    const path = try filePath(testing.allocator, null, home);
    defer testing.allocator.free(path);

    var first = try Config.load(testing.allocator, testing.io, path, home);
    defer first.deinit();
    try testing.expectEqual(1, first.library.len);
    try testing.expectEqualStrings(home, first.library[0]);
    try testing.expect(std.mem.endsWith(u8, first.projects, "/Documents/toonbank"));

    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = "{ \"library\": [\"~/Samples\", \"/srv/loops\", \"Music\"], \"later\": 1 }",
    });
    var second = try Config.load(testing.allocator, testing.io, path, "/home/someone");
    defer second.deinit();
    try testing.expectEqualStrings("/home/someone/Samples", second.library[0]);
    try testing.expectEqualStrings("/srv/loops", second.library[1]);
    try testing.expectEqualStrings("/home/someone/Music", second.library[2]);
    try testing.expect(first.wine == null);

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "{ \"wine\": \"~/wine/bin/wine\" }" });
    var third = try Config.load(testing.allocator, testing.io, path, "/home/someone");
    defer third.deinit();
    try testing.expectEqualStrings("/home/someone/wine/bin/wine", third.wine.?);
}

test "leaves a broken file as it is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    const path = try std.fs.path.join(testing.allocator, &.{ home, "config.json" });
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "{ \"library\": [" });

    try testing.expect(std.meta.isError(Config.load(testing.allocator, testing.io, path, home)));
    const kept = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(100));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("{ \"library\": [", kept);
}

test "an absolute XDG_CONFIG_HOME wins" {
    const path = try filePath(testing.allocator, "/xdg", "/home/someone");
    defer testing.allocator.free(path);
    try testing.expectEqualStrings("/xdg/toonbank/config.json", path);
    const ignored = try filePath(testing.allocator, "relative", "/home/someone");
    defer testing.allocator.free(ignored);
    try testing.expectEqualStrings("/home/someone/.config/toonbank/config.json", ignored);
}
