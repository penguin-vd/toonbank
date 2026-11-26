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

// The tools in the Edit menu. Each works on the selection, or on every note when none is
// selected.

/// How far apart a strum spreads a chord's notes: a 128th.
pub const strum_step = ppq / 32;
/// The shortest piece a chop or an arpeggio makes: a 64th.
pub const min_piece = ppq / 16;

fn takes(note: Note, all: bool) bool {
    return all or note.selected;
}

/// Moves each note's start to the nearest multiple of `step`.
pub fn quantize(notes: []Note, step: u32) bool {
    if (step <= 1) return false;
    const all = !anySelected(notes);
    var changed = false;
    for (notes) |*note| {
        if (!takes(note.*, all)) continue;
        const at = @min((note.tick + step / 2) / step * step, max_ticks - note.length);
        if (at == note.tick) continue;
        note.tick = at;
        changed = true;
    }
    return changed;
}

/// Cuts each note into pieces `step` long.
pub fn chop(project: *Project, index: usize, step: u32) !bool {
    const piece = @max(step, min_piece);
    const all = !anySelected(project.notes(index));
    const count = project.notes(index).len;
    var changed = false;
    for (0..count) |i| {
        const original = project.notes(index)[i];
        if (!takes(original, all) or original.length <= piece) continue;
        const end = original.tick + original.length;
        project.notes(index)[i].length = piece;
        project.notes(index)[i].one_shot = false;
        var at = original.tick + piece;
        while (at < end) : (at += piece) {
            var next = original;
            next.tick = at;
            next.length = @min(piece, end - at);
            next.one_shot = false;
            _ = try project.addNote(index, next);
        }
        changed = true;
    }
    return changed;
}

/// Joins notes on the same key that touch or overlap into one.
pub fn glue(project: *Project, index: usize) bool {
    const all = !anySelected(project.notes(index));
    var changed = false;
    outer: while (true) {
        const notes = project.notes(index);
        for (notes, 0..) |*first, i| {
            if (!takes(first.*, all)) continue;
            for (notes, 0..) |next, j| {
                if (j == i or !takes(next, all) or next.key != first.key) continue;
                if (next.tick < first.tick or next.tick > first.tick + first.length) continue;
                if (next.tick == first.tick and j < i) continue; // the earlier one takes the other
                first.length = @max(first.tick + first.length, next.tick + next.length) - first.tick;
                first.one_shot = false;
                project.removeNote(index, j);
                changed = true;
                continue :outer;
            }
        }
        return changed;
    }
}

/// Takes the chords (notes starting together) out of the pattern, in order of start and key.
fn takeChords(project: *Project, index: usize, out: *std.ArrayList(Note)) !void {
    const all = !anySelected(project.notes(index));
    var n = project.notes(index).len;
    while (n > 0) {
        n -= 1;
        const notes = project.notes(index);
        if (!takes(notes[n], all)) continue;
        // A partner may already have been taken out.
        const chord = for (notes, 0..) |other, i| {
            if (i != n and takes(other, all) and other.tick == notes[n].tick) break true;
        } else for (out.items) |taken| {
            if (taken.tick == notes[n].tick) break true;
        } else false;
        if (!chord) continue;
        try out.append(project.gpa, notes[n]);
        project.removeNote(index, n);
    }
    std.mem.sort(Note, out.items, {}, struct {
        fn lower(_: void, a: Note, b: Note) bool {
            return if (a.tick != b.tick) a.tick < b.tick else a.key < b.key;
        }
    }.lower);
}

/// The notes of `sorted` from `start` that begin together.
fn chordAt(sorted: []const Note, start: usize) []const Note {
    var end = start + 1;
    while (end < sorted.len and sorted[end].tick == sorted[start].tick) end += 1;
    return sorted[start..end];
}

/// Spreads each chord upwards: every next key starts a 128th later, ending where it did.
pub fn strum(project: *Project, index: usize) !bool {
    var chords: std.ArrayList(Note) = .empty;
    defer chords.deinit(project.gpa);
    try takeChords(project, index, &chords);
    var at: usize = 0;
    while (at < chords.items.len) {
        const chord = chordAt(chords.items, at);
        for (chord, 0..) |note, k| {
            var strummed = note;
            const by = @min(@as(u32, @intCast(k)) * strum_step, note.length -| min_piece);
            strummed.tick += by;
            strummed.length -= by;
            _ = try project.addNote(index, strummed);
        }
        at += chord.len;
    }
    return chords.items.len > 0;
}

/// Plays each chord as its keys one after another, upwards, `step` apart, for as long as it lasted.
pub fn arpeggiate(project: *Project, index: usize, step: u32) !bool {
    const piece = @max(step, min_piece);
    var chords: std.ArrayList(Note) = .empty;
    defer chords.deinit(project.gpa);
    try takeChords(project, index, &chords);
    var at: usize = 0;
    while (at < chords.items.len) {
        const chord = chordAt(chords.items, at);
        var end: u32 = 0;
        for (chord) |note| end = @max(end, note.tick + note.length);
        var tick = chord[0].tick;
        var k: usize = 0;
        while (tick < end) : ({
            tick += piece;
            k += 1;
        }) {
            var played = chord[k % chord.len];
            played.tick = tick;
            played.length = @min(piece, end - tick);
            played.one_shot = false;
            _ = try project.addNote(index, played);
        }
        at += chord.len;
    }
    return chords.items.len > 0;
}

/// Mirrors the notes in time: the last plays first.
pub fn flip(notes: []Note) bool {
    const all = !anySelected(notes);
    var bounds: Bounds = .{};
    for (notes) |note| {
        if (!takes(note, all)) continue;
        bounds.first = @min(bounds.first, note.tick);
        bounds.end = @max(bounds.end, note.tick + note.length);
    }
    if (bounds.empty()) return false;
    var changed = false;
    for (notes) |*note| {
        if (!takes(note.*, all)) continue;
        const at = bounds.first + bounds.end - (note.tick + note.length);
        if (at != note.tick) changed = true;
        note.tick = at;
    }
    return changed;
}

/// Loosens the notes a little, as played by hand: velocity by up to 15% and the start by up to
/// a 192nd, either way.
pub fn randomize(notes: []Note, random: std.Random) bool {
    const all = !anySelected(notes);
    const nudge = ppq / 48;
    var changed = false;
    for (notes) |*note| {
        if (!takes(note.*, all)) continue;
        note.velocity = std.math.clamp(note.velocity + (random.float(f32) * 2 - 1) * 0.15, 0.05, 1);
        const by = random.intRangeAtMost(i64, -nudge, nudge);
        note.tick = @intCast(std.math.clamp(@as(i64, note.tick) + by, 0, max_ticks - note.length));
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

test "quantize moves starts to the grid, the selection's or else all" {
    var project = try testProject();
    defer project.deinit();
    const notes = project.notes(0);
    notes[0].tick = 200;
    notes[1].tick = ppq + 300;
    try testing.expect(quantize(notes, ppq / 4));
    try testing.expectEqual(ppq / 4, notes[0].tick);
    try testing.expectEqual(ppq + 300, notes[1].tick); // not selected
    selectAll(notes, false);
    try testing.expect(quantize(notes, ppq / 4));
    try testing.expectEqual(ppq + ppq / 4, notes[1].tick);
    try testing.expect(!quantize(notes, ppq / 4));
}

test "chop cuts notes into pieces, and glue joins them again" {
    var project = try testProject();
    defer project.deinit();
    selectAll(project.notes(0), false);
    project.notes(0)[0].selected = true; // a beat long
    try testing.expect(try chop(&project, 0, ppq / 4));
    try testing.expectEqual(6, project.notes(0).len);
    try testing.expectEqual(ppq / 4, project.notes(0)[0].length);
    try testing.expectEqual(3 * ppq / 4, project.notes(0)[5].tick);
    try testing.expect(project.notes(0)[5].selected);
    try testing.expect(glue(&project, 0));
    try testing.expectEqual(3, project.notes(0).len);
    try testing.expectEqual(ppq, project.notes(0)[0].length);
    try testing.expect(!glue(&project, 0));
}

test "strum spreads a chord and arpeggio plays it in turn" {
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    _ = try project.addChannel("c", "", null);
    for ([_]u8{ 67, 60, 64 }) |key| _ = try project.addNote(0, .{ .tick = 0, .length = ppq, .key = key });
    _ = try project.addNote(0, .{ .tick = 2 * ppq, .length = ppq, .key = 72 }); // alone: left be
    try testing.expect(try strum(&project, 0));
    var notes = project.notes(0);
    try testing.expectEqual(4, notes.len);
    for (notes) |note| {
        if (note.key == 60) try testing.expectEqual(0, note.tick);
        if (note.key == 64) try testing.expectEqual(strum_step, note.tick);
        if (note.key == 67) try testing.expect(note.tick == 2 * strum_step and note.tick + note.length == ppq);
        if (note.key == 72) try testing.expectEqual(2 * ppq, note.tick);
    }

    for (project.notes(0)) |*note| if (note.key != 72) {
        note.length = ppq;
        note.tick = 0;
    };
    try testing.expect(try arpeggiate(&project, 0, ppq / 4));
    notes = project.notes(0);
    try testing.expectEqual(5, notes.len); // four pieces in the beat, and the lone note
    var keys: [4]u8 = undefined;
    for (notes) |note| if (note.key != 72) {
        keys[note.tick / (ppq / 4)] = note.key;
    };
    try testing.expectEqualSlices(u8, &.{ 60, 64, 67, 60 }, &keys);
}

test "flip mirrors in time, randomize stays in bounds" {
    var project = try testProject();
    defer project.deinit();
    const notes = project.notes(0);
    // The selection: a beat from 0, half a beat from 2 beats.
    try testing.expect(flip(notes));
    try testing.expectEqual(3 * ppq / 2, notes[0].tick);
    try testing.expectEqual(0, notes[2].tick);
    var prng: std.Random.DefaultPrng = .init(7);
    try testing.expect(randomize(notes, prng.random()));
    for (notes) |note| try testing.expect(note.velocity >= 0.05 and note.velocity <= 1 and note.tick + note.length <= max_ticks);
}
