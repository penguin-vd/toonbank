//! The user's settings, in `$XDG_CONFIG_HOME/toonbank/config.json` (by default
//! `~/.config/toonbank/config.json`). The user edits it, by hand or in Settings, which writes
//! it again whole; toonbank writes the default when there is none. Does file I/O: UI side only.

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

/// What the file may hold, as written: paths may start with `~`. Anything else in it is
/// ignored, and gone once Settings writes it.
pub const File = struct {
    /// The browser's folders. `~` is the home folder; other relative paths start there too.
    library: []const []const u8 = &.{},
    /// Where projects are saved and opened.
    projects: []const u8 = "~/Documents/toonbank",
    /// Plugin folders besides the standard ones.
    plugins: []const []const u8 = &.{},
    /// The Wine that yabridge starts Windows plugins with (`WINELOADER`); else the system's.
    wine: ?[]const u8 = null,
    /// The MIDI inputs to connect: those whose JACK name holds one of these, ignoring case.
    /// Left out, every device's; empty, none.
    midi: ?[]const []const u8 = null,
    /// The block size asked of PipeWire, in frames at 48 kHz; null leaves it to PipeWire.
    buffer: ?u32 = default_buffer,
    /// Real-time helper threads for plugins and inserts; null for `Workers.suggested`.
    threads: ?u32 = null,

    /// Reads `path`, writing the default there first if there is nothing. A file that doesn't
    /// parse is left as it is, and reported. Allocates in `arena`.
    pub fn read(arena: std.mem.Allocator, io: std.Io, path: []const u8) !File {
        const cwd = std.Io.Dir.cwd();
        const bytes = cwd.readFileAlloc(io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
                try cwd.writeFile(io, .{ .sub_path = path, .data = default_text });
                break :blk default_text;
            },
            else => return err,
        };
        return std.json.parseFromSliceLeaky(File, arena, bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
    }

    /// Replaces the file at `path` with this, through a file beside it, so a crash halfway
    /// leaves the old one.
    pub fn write(self: File, gpa: std.mem.Allocator, io: std.Io, path: []const u8) !void {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try std.json.Stringify.value(self, .{ .whitespace = .indent_2 }, &out.writer);
        try out.writer.writeByte('\n');
        const temporary = try std.fmt.allocPrint(gpa, "{s}.new", .{path});
        defer gpa.free(temporary);
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(path)) |parent| try cwd.createDirPath(io, parent);
        try cwd.writeFile(io, .{ .sub_path = temporary, .data = out.written() });
        try cwd.rename(temporary, cwd, path, io);
    }
};

/// Small enough to play a controller with, large enough for a few plugins.
pub const default_buffer = 256;
/// What PipeWire's quantum can be, by default (`clock.min-quantum`, `clock.max-quantum`).
pub const min_buffer = 32;
pub const max_buffer = 2048;

pub const Config = struct {
    /// Absolute paths.
    library: []const []const u8,
    projects: []const u8,
    /// Plugin folders besides the standard ones, absolute.
    plugins: []const []const u8,
    /// An absolute path, if set.
    wine: ?[]const u8,
    /// Null for every MIDI device.
    midi: ?[]const []const u8,
    /// Frames, within what PipeWire takes; null for PipeWire's own.
    buffer: ?u32,
    /// Null for as many as suit the machine.
    threads: ?u32,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Reads `path` as `File.read` does, with its paths from the root.
    pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8, home: []const u8) !Config {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const file = try File.read(allocator, io, path);

        const library = try allocator.alloc([]const u8, file.library.len);
        for (library, file.library) |*out, entry| out.* = try expand(allocator, entry, home);
        const projects = try expand(allocator, file.projects, home);
        const plugins = try allocator.alloc([]const u8, file.plugins.len);
        for (plugins, file.plugins) |*out, entry| out.* = try expand(allocator, entry, home);
        const wine = if (file.wine) |loader| try expand(allocator, loader, home) else null;
        return .{
            .library = library,
            .projects = projects,
            .plugins = plugins,
            .wine = wine,
            .midi = file.midi,
            .buffer = if (file.buffer) |frames| std.math.clamp(frames, min_buffer, max_buffer) else null,
            .threads = file.threads,
            .arena = arena,
        };
    }
};

/// Whether the MIDI port `name` is one `filter` (a config's `midi`) asks for.
pub fn wantsMidi(filter: ?[]const []const u8, name: []const u8) bool {
    const parts = filter orelse return true;
    for (parts) |part| if (part.len > 0 and std.ascii.findIgnoreCase(name, part) != null) return true;
    return false;
}

/// Where the config file lives. `xdg` is `$XDG_CONFIG_HOME`, which counts only if absolute.
pub fn filePath(gpa: std.mem.Allocator, xdg: ?[]const u8, home: []const u8) ![]u8 {
    if (xdg) |base| {
        if (std.fs.path.isAbsolute(base)) return std.fs.path.join(gpa, &.{ base, folder, file_name });
    }
    return std.fs.path.join(gpa, &.{ home, ".config", folder, file_name });
}

/// `path` from the root: `~` is the home folder, and relative paths start there too.
pub fn expand(arena: std.mem.Allocator, path: []const u8, home: []const u8) ![]const u8 {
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
    try testing.expect(third.midi == null);
    try testing.expectEqual(default_buffer, third.buffer.?);

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "{ \"midi\": [\"jd-xi\"] }" });
    var fourth = try Config.load(testing.allocator, testing.io, path, "/home/someone");
    defer fourth.deinit();
    try testing.expectEqualStrings("jd-xi", fourth.midi.?[0]);

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "{ \"buffer\": 8 }" });
    var fifth = try Config.load(testing.allocator, testing.io, path, "/home/someone");
    defer fifth.deinit();
    try testing.expectEqual(min_buffer, fifth.buffer.?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "{ \"buffer\": null }" });
    var sixth = try Config.load(testing.allocator, testing.io, path, "/home/someone");
    defer sixth.deinit();
    try testing.expect(sixth.buffer == null);
}

/// `path` with the home folder as `~`, as Settings writes it.
pub fn shorten(arena: std.mem.Allocator, path: []const u8, home: []const u8) ![]const u8 {
    if (home.len > 1 and std.mem.startsWith(u8, path, home)) {
        const rest = path[home.len..];
        if (rest.len == 0) return "~";
        if (rest[0] == '/') return std.fmt.allocPrint(arena, "~{s}", .{rest});
    }
    return arena.dupe(u8, path);
}

test "Settings writes what it read, and the settings it adds" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(home);
    const path = try filePath(testing.allocator, null, home);
    defer testing.allocator.free(path);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var file = try File.read(arena.allocator(), testing.io, path);
    try testing.expectEqualStrings("~", file.library[0]);
    file.plugins = &.{"~/plugins"};
    file.threads = 3;
    file.midi = &.{"JD-Xi"};
    try file.write(testing.allocator, testing.io, path);

    var config = try Config.load(testing.allocator, testing.io, path, "/home/someone");
    defer config.deinit();
    try testing.expectEqualStrings("/home/someone", config.library[0]);
    try testing.expectEqualStrings("/home/someone/plugins", config.plugins[0]);
    try testing.expectEqual(3, config.threads.?);
    try testing.expectEqualStrings("JD-Xi", config.midi.?[0]);
    try testing.expectEqual(default_buffer, config.buffer.?);
    // Every device again, and PipeWire's own buffer: null, not empty or the default.
    file.midi = null;
    file.buffer = null;
    try file.write(testing.allocator, testing.io, path);
    const again = try File.read(arena.allocator(), testing.io, path);
    try testing.expect(again.midi == null and again.buffer == null);

    try testing.expectEqualStrings("~/Samples", try shorten(arena.allocator(), "/home/someone/Samples", "/home/someone"));
    try testing.expectEqualStrings("~", try shorten(arena.allocator(), "/home/someone", "/home/someone"));
    try testing.expectEqualStrings("/home/someones", try shorten(arena.allocator(), "/home/someones", "/home/someone"));
}

test "a MIDI filter picks ports by part of their name, every one without it" {
    const port = "Midi-Bridge:JD-Xi: MIDI 1 (capture)";
    try testing.expect(wantsMidi(null, port));
    try testing.expect(wantsMidi(&.{"jd-xi"}, port));
    try testing.expect(wantsMidi(&.{ "Launchkey", "JD-Xi" }, port));
    try testing.expect(!wantsMidi(&.{"Launchkey"}, port));
    try testing.expect(!wantsMidi(&.{}, port));
    try testing.expect(!wantsMidi(&.{""}, port));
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
