//! What toonbank remembers between runs, in `state.json` beside the config: which widgets were
//! open, the project's file and whether the computer keyboard plays notes. It is toonbank's own
//! file; a missing or broken one is simply forgotten.
//! Does file I/O: UI side only.

const std = @import("std");

pub const file_name = "state.json";
/// Beside it: a copy of the project with unsaved changes, kept until they are saved or thrown
/// away, for after a crash.
pub const autosave_name = "autosave.toonbank";
/// How often unsaved changes are copied there.
pub const autosave_seconds = 60;

pub const State = struct {
    /// The names of the open widgets.
    open: []const []const u8 = &.{},
    /// The file of the project last open, if it had one.
    project: ?[]const u8 = null,
    /// toonbank is running: still set at the next start, it didn't close properly.
    running: bool = false,
    /// There is an autosave, of `autosave_of` (null for a project without a file yet).
    autosaved: bool = false,
    autosave_of: ?[]const u8 = null,
    /// The computer keyboard plays notes.
    typing: bool = false,
};

/// The autosave beside the state file at `state_path`. In `gpa`.
pub fn autosavePath(gpa: std.mem.Allocator, state_path: []const u8) ![]u8 {
    return std.fs.path.join(gpa, &.{ std.fs.path.dirname(state_path) orelse ".", autosave_name });
}

/// Null if there is none that reads. The result lives in `arena`.
pub fn load(arena: std.mem.Allocator, io: std.Io, path: []const u8) ?State {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 16)) catch return null;
    return std.json.parseFromSliceLeaky(State, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch null;
}

pub fn save(gpa: std.mem.Allocator, io: std.Io, path: []const u8, state: State) !void {
    const text = try std.json.Stringify.valueAlloc(gpa, state, .{ .whitespace = .indent_2 });
    defer gpa.free(text);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .make_path = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.replace(io);
}

test "keeps what it is given, and shrugs off a broken file" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(folder);
    const path = try std.fs.path.join(gpa, &.{ folder, "toonbank", file_name });
    defer gpa.free(path);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    try std.testing.expectEqual(null, load(arena.allocator(), std.testing.io, path));
    try save(gpa, std.testing.io, path, .{ .open = &.{ "channels", "playlist" }, .project = "/songs/a.toonbank" });
    const back = load(arena.allocator(), std.testing.io, path).?;
    try std.testing.expectEqual(2, back.open.len);
    try std.testing.expectEqualStrings("playlist", back.open[1]);
    try std.testing.expectEqualStrings("/songs/a.toonbank", back.project.?);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "{" });
    try std.testing.expectEqual(null, load(arena.allocator(), std.testing.io, path));
}
