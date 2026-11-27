//! What the plugin scan found, kept between runs in `~/.cache/toonbank/plugins.json`: every
//! plugin file seen, its size and change time, and the plugins it holds (as `--describe` lines).
//! A file that hasn't changed isn't opened again. It is toonbank's own file; a missing or
//! broken one only means a full scan. Does file I/O: not on the audio thread.

const std = @import("std");

pub const file_name = "plugins.json";
const version = 1;

/// A plugin file as the scan last saw it.
pub const Entry = struct {
    path: []const u8,
    size: u64,
    /// Nanoseconds since 1970.
    modified: i64,
    /// One `--describe` line per plugin in it; none for a file that holds none, or that
    /// failed: a rescan tries it again.
    plugins: []const []const u8 = &.{},

    /// Whether `size` and `modified` say the file is unchanged.
    pub fn same(self: Entry, size: u64, modified: i64) bool {
        return self.size == size and self.modified == modified;
    }
};

const File = struct {
    version: u32 = version,
    files: []const Entry = &.{},
};

/// `$XDG_CACHE_HOME/toonbank/plugins.json`, else `~/.cache/toonbank/plugins.json`.
pub fn filePath(gpa: std.mem.Allocator, xdg: ?[]const u8, home: []const u8) ![]u8 {
    if (xdg) |base| {
        if (std.fs.path.isAbsolute(base)) return std.fs.path.join(gpa, &.{ base, "toonbank", file_name });
    }
    return std.fs.path.join(gpa, &.{ home, ".cache", "toonbank", file_name });
}

/// The entries of the file at `path`, empty if there is none that reads. In `arena`.
pub fn load(arena: std.mem.Allocator, io: std.Io, path: []const u8) []const Entry {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch return &.{};
    const file = std.json.parseFromSliceLeaky(File, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch return &.{};
    if (file.version != version) return &.{};
    return file.files;
}

pub fn save(gpa: std.mem.Allocator, io: std.Io, path: []const u8, entries: []const Entry) !void {
    const text = try std.json.Stringify.valueAlloc(gpa, File{ .files = entries }, .{ .whitespace = .indent_1 });
    defer gpa.free(text);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .make_path = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.replace(io);
}

/// The entry for `path`, if any.
pub fn find(entries: []const Entry, path: []const u8) ?Entry {
    for (entries) |entry| if (std.mem.eql(u8, entry.path, path)) return entry;
    return null;
}

test "keeps what it is given, and shrugs off a broken file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(folder);
    const path = try std.fs.path.join(gpa, &.{ folder, "toonbank", file_name });
    defer gpa.free(path);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    try std.testing.expectEqual(0, load(arena.allocator(), io, path).len);
    try save(gpa, io, path, &.{
        .{ .path = "/a/Synth.vst3", .size = 10, .modified = 1_800_000_000_000_000_000, .plugins = &.{"toonbank-plugin instrument 00 Synth"} },
        .{ .path = "/a/libfoo.so", .size = 3, .modified = 5 },
    });
    const back = load(arena.allocator(), io, path);
    try std.testing.expectEqual(2, back.len);
    const synth = find(back, "/a/Synth.vst3").?;
    try std.testing.expect(synth.same(10, 1_800_000_000_000_000_000) and !synth.same(11, 1_800_000_000_000_000_000));
    try std.testing.expectEqualStrings("toonbank-plugin instrument 00 Synth", synth.plugins[0]);
    try std.testing.expectEqual(0, find(back, "/a/libfoo.so").?.plugins.len);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{" });
    try std.testing.expectEqual(0, load(arena.allocator(), io, path).len);
}

test "the cache sits in the cache folder" {
    const gpa = std.testing.allocator;
    const a = try filePath(gpa, null, "/home/me");
    defer gpa.free(a);
    try std.testing.expectEqualStrings("/home/me/.cache/toonbank/plugins.json", a);
    const b = try filePath(gpa, "/tmp/cache", "/home/me");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("/tmp/cache/toonbank/plugins.json", b);
}
