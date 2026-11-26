//! Edits on one channel's notes in a pattern, as the piano roll makes them: on the selection,
//! by the clipboard, or across a line. Each returns whether it changed the song.

const std = @import("std");
const time = @import("../engine/time.zig");
const graph = @import("../engine/graph.zig");
const project_zig = @import("project.zig");

const Note = project_zig.Note;
const Project = project_zig.Project;
const ppq = time.ppq;
const bar_ticks = time.bar_ticks;
const max_ticks = project_zig.max_pattern_bars * bar_ticks;
const max_key = graph.max_key;

pub fn anySelected(notes: []const Note) bool {
    for (notes) |note| if (note.selected) return true;
    return false;
}

pub fn selectAll(notes: []Note, on: bool) void {
    for (notes) |*note| note.selected = on;
}

/// Where the selection lies, or the notes that `only` names.
pub const Bounds = struct {
    first: u32 = std.math.maxInt(u32),
    end: u32 = 0,
    low: u8 = max_key,
    high: u8 = 0,

    pub fn of(notes: []const Note, only: ?usize) Bounds {
        var bounds: Bounds = .{};
        for (notes, 0..) |note, i| {
            if (if (only) |n| n != i else !note.selected) continue;
            bounds.first = @min(bounds.first, note.tick);
            bounds.end = @max(bounds.end, note.tick + note.length);
            bounds.low = @min(bounds.low, note.key);
            bounds.high = @max(bounds.high, note.key);
        }
        return bounds;
    }

    pub fn empty(self: Bounds) bool {
        return self.end == 0;
    }

    /// `ticks` and `keys` cut down so everything inside stays in the pattern and on the keys.
    pub fn limit(self: Bounds, ticks: i64, keys: i32) struct { i64, i32 } {
        return .{
            std.math.clamp(ticks, -@as(i64, self.first), @as(i64, max_ticks) - self.end),
            std.math.clamp(keys, -@as(i32, self.low), @as(i32, max_key) - self.high),
        };
    }
};

/// Moves the selection (or note `only`) by `ticks` and `keys`, as far as it can go.
pub fn shift(notes: []Note, only: ?usize, ticks: i64, keys: i32) bool {
    const bounds: Bounds = .of(notes, only);
    if (bounds.empty()) return false;
    const dt, const dk = bounds.limit(ticks, keys);
    if (dt == 0 and dk == 0) return false;
    for (notes, 0..) |*note, i| {
        if (if (only) |n| n != i else !note.selected) continue;
        note.tick = @intCast(@as(i64, note.tick) + dt);
        note.key = @intCast(@as(i32, note.key) + dk);
    }
    return true;
}

pub fn deleteSelected(project: *Project, index: usize) bool {
    var changed = false;
    var n = project.notes(index).len;
    while (n > 0) {
        n -= 1;
        if (!project.notes(index)[n].selected) continue;
        project.removeNote(index, n);
        changed = true;
    }
    return changed;
}

/// Replaces `clipboard` with the selection. Returns how many notes it holds.
pub fn copy(gpa: std.mem.Allocator, clipboard: *std.ArrayList(Note), notes: []const Note) !usize {
    clipboard.clearRetainingCapacity();
    for (notes) |note| {
        if (!note.selected) continue;
        var kept = note;
        kept.selected = false;
        try clipboard.append(gpa, kept);
    }
    return clipboard.items.len;
}

/// Adds the clipboard's notes where they were copied from, as the new selection.
pub fn paste(project: *Project, index: usize, clipboard: []const Note) !bool {
    if (clipboard.len == 0) return false;
    selectAll(project.notes(index), false);
    for (clipboard) |note| {
        var added = note;
        added.selected = true;
        _ = try project.addNote(index, added);
    }
    return true;
}

/// Copies the selection to just after itself, by whole bars once it is a bar or longer, else by
/// whole beats. The copy becomes the selection; what doesn't fit in a pattern is left out.
pub fn duplicate(project: *Project, index: usize) !bool {
    const bounds: Bounds = .of(project.notes(index), null);
    if (bounds.empty()) return false;
    const span = bounds.end - bounds.first;
    const by = if (span >= bar_ticks) project_zig.wholeBars(span) else (span + ppq - 1) / ppq * ppq;
    const count = project.notes(index).len;
    var changed = false;
    for (0..count) |i| {
        const note = &project.notes(index)[i];
        if (!note.selected) continue;
        note.selected = false;
        var copied = note.*;
        if (copied.tick + by + copied.length > max_ticks) continue;
        copied.tick += by;
        copied.selected = true;
        _ = try project.addNote(index, copied);
        changed = true;
    }
    return changed;
}

/// Cuts the notes on keys `from` to `to` that `tick` falls inside in two there.
pub fn slice(project: *Project, index: usize, tick: u32, from: u8, to: u8) !bool {
    const low = @min(from, to);
    const high = @max(from, to);
    const count = project.notes(index).len;
    var changed = false;
    for (0..count) |i| {
        const note = &project.notes(index)[i];
        if (note.key < low or note.key > high) continue;
        if (tick <= note.tick or tick >= note.tick + note.length) continue;
        var right = note.*;
        right.tick = tick;
        right.length = note.tick + note.length - tick;
        right.one_shot = false;
        note.length = tick - note.tick;
        note.one_shot = false;
        _ = try project.addNote(index, right);
        changed = true;
    }
    return changed;
}

const testing = std.testing;

fn testProject() !Project {
    var project: Project = try .init(testing.allocator);
    errdefer project.deinit();
    _ = try project.addChannel("c", "", null);
    _ = try project.addNote(0, .{ .tick = 0, .length = ppq, .key = 60, .selected = true });
    _ = try project.addNote(0, .{ .tick = ppq, .length = ppq, .key = 64 });
    _ = try project.addNote(0, .{ .tick = 2 * ppq, .length = ppq / 2, .key = 67, .selected = true });
    return project;
}

test "shifting moves the selection together, as far as it can" {
    var project = try testProject();
    defer project.deinit();
    const notes = project.notes(0);
    try testing.expect(shift(notes, null, ppq, 2));
    try testing.expectEqual(ppq, notes[0].tick);
    try testing.expectEqual(62, notes[0].key);
    try testing.expectEqual(64, notes[1].key); // not selected
    try testing.expectEqual(69, notes[2].key);
    // Not before the start: the whole group stops there.
    try testing.expect(shift(notes, null, -10 * ppq, 0));
    try testing.expectEqual(0, notes[0].tick);
    try testing.expectEqual(2 * ppq, notes[2].tick);
    try testing.expect(!shift(notes, null, -ppq, 0));
    try testing.expect(shift(notes, 1, 0, 100));
    try testing.expectEqual(max_key, notes[1].key);
}

test "copy, paste, duplicate and delete work on the selection" {
    var project = try testProject();
    defer project.deinit();
    var clipboard: std.ArrayList(Note) = .empty;
    defer clipboard.deinit(testing.allocator);
    try testing.expectEqual(2, try copy(testing.allocator, &clipboard, project.notes(0)));
    try testing.expect(try paste(&project, 0, clipboard.items));
    try testing.expectEqual(5, project.notes(0).len);
    try testing.expect(!project.notes(0)[0].selected and project.notes(0)[3].selected);
    try testing.expect(deleteSelected(&project, 0));
    try testing.expectEqual(3, project.notes(0).len);

    // From the first beat to halfway through the third: copied three beats on.
    selectAll(project.notes(0), true);
    try testing.expect(try duplicate(&project, 0));
    try testing.expectEqual(6, project.notes(0).len);
    try testing.expectEqual(3 * ppq, project.notes(0)[3].tick);
    try testing.expect(!project.notes(0)[0].selected and project.notes(0)[5].selected);
}

test "a slice cuts the notes it crosses in two" {
    var project = try testProject();
    defer project.deinit();
    project.notes(0)[1].one_shot = true;
    try testing.expect(try slice(&project, 0, ppq + ppq / 4, 60, 64));
    const notes = project.notes(0);
    try testing.expectEqual(4, notes.len);
    try testing.expectEqual(ppq / 4, notes[1].length);
    try testing.expectEqual(ppq + ppq / 4, notes[3].tick);
    try testing.expectEqual(3 * ppq / 4, notes[3].length);
    try testing.expect(!notes[1].one_shot and !notes[3].one_shot);
    try testing.expect(!try slice(&project, 0, 0, 60, 64)); // on an edge: nothing to cut
}
