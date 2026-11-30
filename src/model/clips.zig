//! Edits on the playlist's clips, as the playlist makes them: on the selection, by the clipboard,
//! across a line, or in time at the playhead. Each returns whether it changed the song.

const std = @import("std");
const time = @import("../engine/time.zig");
const project_zig = @import("project.zig");

const Clip = project_zig.Clip;
const Project = project_zig.Project;
const ppq = time.ppq;
const bar_ticks = time.bar_ticks;
const max_ticks = project_zig.max_song_bars * bar_ticks;

pub fn anySelected(clips: []const Clip) bool {
    for (clips) |clip| if (clip.selected) return true;
    return false;
}

pub fn selectAll(clips: []Clip, on: bool) void {
    for (clips) |*clip| clip.selected = on;
}

/// Selects the clips of `pattern`, and only those.
pub fn selectPattern(clips: []Clip, pattern: u16) void {
    for (clips) |*clip| clip.selected = clip.audio == null and clip.pattern == pattern;
}

pub fn deleteSelected(project: *Project) bool {
    var changed = false;
    var i = project.clips.items.len;
    while (i > 0) {
        i -= 1;
        if (!project.clips.items[i].selected) continue;
        project.removeClip(i);
        changed = true;
    }
    return changed;
}

/// The selection into `clipboard`, which it replaces. Returns how many.
pub fn copy(gpa: std.mem.Allocator, clipboard: *std.ArrayList(Clip), clips: []const Clip) !usize {
    clipboard.clearRetainingCapacity();
    for (clips) |clip| if (clip.selected) try clipboard.append(gpa, clip);
    return clipboard.items.len;
}

/// The clipboard's clips where they were copied from, as the new selection. Clips whose pattern
/// or channel is gone are left out.
pub fn paste(project: *Project, clipboard: []const Clip) !bool {
    if (clipboard.len == 0) return false;
    selectAll(project.clips.items, false);
    var changed = false;
    for (clipboard) |clip| {
        if (clip.pattern >= project.patterns.items.len) continue;
        if (clip.audio) |slot| if (project.channelIn(slot) == null) continue;
        var added = clip;
        added.selected = true;
        _ = try project.addClip(added);
        changed = true;
    }
    return changed;
}

/// The first and last tick of the selection.
fn span(clips: []const Clip) ?struct { u32, u32 } {
    var first: u32 = std.math.maxInt(u32);
    var end: u32 = 0;
    for (clips) |clip| if (clip.selected) {
        first = @min(first, clip.start);
        end = @max(end, clip.end());
    };
    return if (end == 0) null else .{ first, end };
}

/// Copies the selection to just after itself, by whole bars, as the new selection. What would go
/// past the song's end is left out.
pub fn duplicate(project: *Project) !bool {
    const first, const end = span(project.clips.items) orelse return false;
    const by = project_zig.wholeBars(end - first);
    const count = project.clips.items.len;
    var changed = false;
    for (0..count) |i| {
        const clip = &project.clips.items[i];
        if (!clip.selected) continue;
        clip.selected = false;
        var copied = clip.*;
        if (copied.end() + by > max_ticks) continue;
        copied.start += by;
        copied.selected = true;
        _ = try project.addClip(copied);
        changed = true;
    }
    return changed;
}

/// Gives each selected clip a pattern of its own, a copy of the one it plays, so that changing it
/// changes no other clip.
pub fn makeUnique(project: *Project) !bool {
    var changed = false;
    for (0..project.clips.items.len) |i| {
        if (!project.clips.items[i].selected or project.clips.items[i].audio != null) continue;
        const copied = try project.copyPattern(project.clips.items[i].pattern);
        project.clips.items[i].pattern = @intCast(copied);
        changed = true;
    }
    return changed;
}

/// Makes each selected clip one pass of its pattern, or the rest of its sample, from where it
/// begins in it.
pub fn fit(project: *Project) bool {
    var changed = false;
    for (project.clips.items) |*clip| {
        if (!clip.selected) continue;
        const whole = if (clip.audio) |slot| project.audioLength(slot) orelse continue else project.patterns.items[clip.pattern].length();
        if (clip.offset >= whole) continue;
        const length = whole - clip.offset;
        const fitted = @min(length, max_ticks - clip.start);
        if (fitted == clip.length) continue;
        clip.length = fitted;
        changed = true;
    }
    return changed;
}

/// Cuts the clips on `track` that `tick` falls inside in two there; the second half begins
/// where the first one left off in the pattern.
pub fn slice(project: *Project, track: u8, tick: u32) !bool {
    var changed = false;
    const count = project.clips.items.len;
    for (0..count) |i| {
        const clip = &project.clips.items[i];
        if (clip.track != track or tick <= clip.start or tick >= clip.end()) continue;
        var second = clip.*;
        const cut = tick - clip.start;
        clip.length = cut;
        second.start = tick;
        second.length -= cut;
        second.offset = project.wrapOffset(clip.*, clip.offset + cut);
        _ = try project.addClip(second);
        changed = true;
    }
    return changed;
}

/// Makes room for a bar at `at`: what starts there or later moves a bar on, and a clip across it
/// is cut there with its second half moved on too.
pub fn insertBar(project: *Project, at: u32) !bool {
    var changed = false;
    for (0..project.clips.items.len) |i| {
        const clip = project.clips.items[i];
        if (at > clip.start and at < clip.end()) {
            _ = try slice(project, clip.track, at);
            changed = true;
        }
    }
    for (project.clips.items) |*clip| {
        if (clip.start < at) continue;
        if (clip.end() + bar_ticks > max_ticks) continue;
        clip.start += bar_ticks;
        changed = true;
    }
    return changed;
}

/// Takes out the bar from `at`: what lies in it goes, what comes after moves a bar back, and a
/// clip across it gets shorter.
pub fn removeBar(project: *Project, at: u32) bool {
    const gone = at + bar_ticks;
    var changed = false;
    var i = project.clips.items.len;
    while (i > 0) {
        i -= 1;
        const clip = &project.clips.items[i];
        if (clip.end() <= at) continue;
        changed = true;
        if (clip.start >= gone) {
            clip.start -= bar_ticks;
        } else if (clip.start >= at and clip.end() <= gone) {
            project.removeClip(i);
        } else if (clip.start < at) {
            // It starts before the bar and runs into it, or across it.
            clip.length -= @min(clip.end(), gone) - at;
        } else {
            // It starts inside the bar and runs on past it: its rest moves to `at`.
            const cut = gone - clip.start;
            clip.offset = project.wrapOffset(clip.*, clip.offset + cut);
            clip.length -= cut;
            clip.start = at;
        }
    }
    return changed;
}

const testing = std.testing;

fn example() !Project {
    var project: Project = try .init(testing.allocator);
    errdefer project.deinit();
    try project.addPattern();
    _ = try project.addClip(.{ .pattern = 0, .track = 0, .start = 0, .length = 2 * bar_ticks });
    _ = try project.addClip(.{ .pattern = 1, .track = 1, .start = 2 * bar_ticks, .length = bar_ticks });
    return project;
}

test "copy and paste put the selection back where it was, selected" {
    var project = try example();
    defer project.deinit();
    var clipboard: std.ArrayList(Clip) = .empty;
    defer clipboard.deinit(testing.allocator);
    project.clips.items[1].selected = true;
    try testing.expectEqual(1, try copy(testing.allocator, &clipboard, project.clips.items));
    try testing.expect(deleteSelected(&project));
    try testing.expectEqual(1, project.clips.items.len);
    try testing.expect(try paste(&project, clipboard.items));
    try testing.expectEqual(2, project.clips.items.len);
    try testing.expect(project.clips.items[1].selected and project.clips.items[1].start == 2 * bar_ticks);
}

test "duplicate moves the copy on by the selection's whole bars" {
    var project = try example();
    defer project.deinit();
    selectAll(project.clips.items, true);
    try testing.expect(try duplicate(&project));
    try testing.expectEqual(4, project.clips.items.len);
    try testing.expectEqual(3 * bar_ticks, project.clips.items[2].start);
    try testing.expectEqual(5 * bar_ticks, project.clips.items[3].start);
    try testing.expect(!project.clips.items[0].selected and project.clips.items[3].selected);
}

test "make unique gives a clip a copy of its pattern" {
    var project = try example();
    defer project.deinit();
    project.clips.items[1].selected = true;
    try testing.expect(try makeUnique(&project));
    try testing.expectEqual(3, project.patterns.items.len);
    try testing.expectEqual(2, project.clips.items[1].pattern);
    try testing.expectEqual(0, project.clips.items[0].pattern);
}

test "a slice cuts a clip in two that play on as one" {
    var project = try example();
    defer project.deinit();
    try testing.expect(try slice(&project, 0, bar_ticks + ppq));
    try testing.expectEqual(3, project.clips.items.len);
    const first = project.clips.items[0];
    const second = project.clips.items[2];
    try testing.expectEqual(bar_ticks + ppq, first.length);
    try testing.expectEqual(bar_ticks + ppq, second.start);
    try testing.expectEqual(bar_ticks - ppq, second.length);
    // The pattern is a bar long: the second half begins a beat into it.
    try testing.expectEqual(ppq, second.offset);
    try testing.expect(!try slice(&project, 1, 0));
}

test "a bar goes in and comes out at the playhead" {
    var project = try example();
    defer project.deinit();
    try testing.expect(try insertBar(&project, bar_ticks));
    // The first clip is cut there, its rest moved on; the second clip moved on.
    try testing.expectEqual(3, project.clips.items.len);
    try testing.expectEqual(bar_ticks, project.clips.items[0].length);
    try testing.expectEqual(3 * bar_ticks, project.clips.items[1].start);
    try testing.expectEqual(2 * bar_ticks, project.clips.items[2].start);
    try testing.expect(removeBar(&project, bar_ticks));
    try testing.expectEqual(2 * bar_ticks, project.clips.items[1].start);
    try testing.expectEqual(bar_ticks, project.clips.items[2].start);
    try testing.expect(removeBar(&project, 0));
    try testing.expectEqual(2, project.clips.items.len);
    try testing.expectEqual(0, project.clips.items[1].start);
}

test "fit makes a clip one pass of its pattern" {
    var project = try example();
    defer project.deinit();
    project.clips.items[0].selected = true;
    try testing.expect(fit(&project));
    try testing.expectEqual(bar_ticks, project.clips.items[0].length);
    try testing.expect(!fit(&project));
}

test "an audio clip slices into halves that play on, and fits to the rest of its sample" {
    const data = try testing.allocator.alloc(f32, 48000);
    @memset(data, 0.5);
    const sample = try project_zig.Shared.create(testing.allocator, .{ .sample_rate = 48000, .channels = 1, .left = data, .right = data });
    defer sample.release(testing.allocator);
    var project = try example();
    defer project.deinit();
    const i = try project.addAudioClip("stem", "/stems/stem.wav", sample, 4, 0);
    try testing.expect(try slice(&project, 4, 1500));
    const second = project.clips.items[project.clips.items.len - 1];
    try testing.expectEqual(1500, second.offset);
    try testing.expectEqual(2 * ppq - 1500, second.length);
    project.clips.items[i].selected = true;
    project.clips.items[i].length = 10;
    try testing.expect(fit(&project));
    try testing.expectEqual(2 * ppq, project.clips.items[i].length);
    // No pattern to make unique, and not one of the pattern's clips.
    try testing.expect(!try makeUnique(&project));
    selectPattern(project.clips.items, 0);
    try testing.expect(!project.clips.items[i].selected);
}
