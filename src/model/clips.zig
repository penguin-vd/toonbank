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
const core_channels = @import("../engine/graph.zig").max_channels;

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

/// Where a paste goes: its first clip to `tick`, its topmost track to `track`.
pub const Place = struct { tick: u32, track: u8 };

/// The clipboard's clips as the new selection: where they were copied from, or moved as one to
/// `place`, as far as they all fit. Clips whose pattern or channel is gone are left out.
pub fn paste(project: *Project, clipboard: []const Clip, place: ?Place) !bool {
    if (clipboard.len == 0) return false;
    var along: i64 = 0;
    var across: i32 = 0;
    if (place) |to| {
        var first: u32 = std.math.maxInt(u32);
        var top: u8 = std.math.maxInt(u8);
        for (clipboard) |clip| {
            first = @min(first, clip.start);
            top = @min(top, clip.track);
        }
        along = @as(i64, to.tick) - first;
        across = @as(i32, to.track) - top;
        for (clipboard) |clip| {
            along = @min(along, @as(i64, max_ticks) - clip.end());
            across = @min(across, @as(i32, project_zig.max_tracks - 1) - clip.track);
        }
    }
    selectAll(project.clips.items, false);
    var changed = false;
    for (clipboard) |clip| {
        if (clip.pattern >= project.patterns.items.len) continue;
        if (clip.audio) |slot| if (project.channelIn(slot) == null) continue;
        var added = clip;
        added.start = @intCast(@as(i64, clip.start) + along);
        added.track = @intCast(@as(i32, clip.track) + across);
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
/// changes no other clip. Selected audio clips get a channel of their own instead, one for those
/// that shared one: the same sample, with knobs and an insert to set apart.
pub fn makeUnique(project: *Project) !bool {
    var changed = false;
    // The new channel's slot for each old one.
    var moved: [core_channels]?u8 = @splat(null);
    for (0..project.clips.items.len) |i| {
        if (!project.clips.items[i].selected) continue;
        if (project.clips.items[i].audio) |slot| {
            if (moved[slot] == null) {
                const index = project.channelIn(slot) orelse continue;
                const copied = try project.copyChannel(index);
                moved[slot] = project.channels.items[copied].slot;
            }
            project.clips.items[i].audio = moved[slot];
        } else {
            const copied = try project.copyPattern(project.clips.items[i].pattern);
            project.clips.items[i].pattern = @intCast(copied);
        }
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

/// Cuts clip `i` in two at `tick`, if it falls inside it; the second half begins where the first
/// one left off in the pattern or the sample.
fn cutAt(project: *Project, i: usize, tick: u32) !bool {
    const clip = &project.clips.items[i];
    if (tick <= clip.start or tick >= clip.end()) return false;
    var second = clip.*;
    const at = tick - clip.start;
    clip.length = at;
    second.start = tick;
    second.length -= at;
    second.offset = project.wrapOffset(clip.*, clip.offset + at);
    // Each half keeps the fade at its own end of what was one clip.
    clip.fade_out = 0;
    second.fade_in = 0;
    fitFades(clip);
    fitFades(&second);
    _ = try project.addClip(second);
    return true;
}

/// Keeps a clip's fades inside it, the fade out giving way first.
pub fn fitFades(clip: *Clip) void {
    clip.fade_in = @min(clip.fade_in, clip.length);
    clip.fade_out = @min(clip.fade_out, clip.length - clip.fade_in);
}

pub const Fade = enum { in, out };

/// Sets a fade of audio clip `i` to `ticks`, as far as the clip's other fade leaves room; the
/// selection's audio clips with it if it is part of it.
pub fn setFade(clips: []Clip, i: usize, which: Fade, ticks: u32) bool {
    var changed = false;
    for (clips, 0..) |*clip, k| {
        if (clip.audio == null or (k != i and !(clips[i].selected and clip.selected))) continue;
        const fade = if (which == .in) &clip.fade_in else &clip.fade_out;
        const other = if (which == .in) clip.fade_out else clip.fade_in;
        const new = @min(ticks, clip.length -| other);
        if (new == fade.*) continue;
        fade.* = new;
        changed = true;
    }
    return changed;
}

/// The frames of its sample an audio clip plays, in the order the file has them.
pub fn framesOf(project: *const Project, clip: Clip, sample: *const project_zig.Shared) struct { from: usize, to: usize } {
    const data = sample.sample;
    const per_tick = @as(f64, @floatFromInt(data.sample_rate)) * 60 / (project.bpm * ppq);
    const total = data.frames();
    const from: usize = @min(total, @as(usize, @intFromFloat(@as(f64, @floatFromInt(clip.offset)) * per_tick)));
    const to: usize = @min(total, @as(usize, @intFromFloat(@as(f64, @floatFromInt(clip.offset + clip.length)) * per_tick)));
    return if (clip.reverse) .{ .from = total - to, .to = total - from } else .{ .from = from, .to = to };
}

/// Plays the selected audio clips backwards, or forwards again: `on` for all of them. Each
/// keeps the piece of its sample it had, turned round.
pub fn reverse(project: *Project, on: bool) bool {
    var changed = false;
    for (project.clips.items) |*clip| {
        const slot = clip.audio orelse continue;
        if (!clip.selected or clip.reverse == on) continue;
        const whole = project.audioLength(slot) orelse continue;
        clip.offset = whole -| (clip.offset + clip.length);
        clip.reverse = on;
        changed = true;
    }
    return changed;
}

/// Sets the gain of each selected audio clip so that the loudest it plays is full scale, as far
/// as a clip's gain goes. Silence is left as it is.
pub fn normalize(project: *Project) bool {
    var changed = false;
    for (project.clips.items) |*clip| {
        const slot = clip.audio orelse continue;
        if (!clip.selected) continue;
        const sample = project.channels.items[project.channelIn(slot) orelse continue].sample orelse continue;
        const piece = framesOf(project, clip.*, sample);
        const loudest = sample.sample.peak(piece.from, piece.to);
        if (loudest <= 0) continue;
        if (setGain(clip, decibels(1 / loudest))) changed = true;
    }
    return changed;
}

/// Cuts the clips on `track` that `tick` falls inside in two there.
pub fn slice(project: *Project, track: u8, tick: u32) !bool {
    var changed = false;
    for (0..project.clips.items.len) |i| {
        if (project.clips.items[i].track != track) continue;
        if (try cutAt(project, i, tick)) changed = true;
    }
    return changed;
}

/// Cuts the selected clips that `tick` falls inside in two there; with nothing selected, every
/// clip it falls inside.
pub fn split(project: *Project, tick: u32) !bool {
    const selection = anySelected(project.clips.items);
    var changed = false;
    for (0..project.clips.items.len) |i| {
        if (selection and !project.clips.items[i].selected) continue;
        if (try cutAt(project, i, tick)) changed = true;
    }
    return changed;
}

/// Moves clip `i`'s beginning by `by` ticks and leaves its end where it is: later cuts its start
/// off, earlier brings back what was cut. An audio clip begins no earlier than its sample does.
/// At least `least` ticks of it stay. Returns whether it changed.
pub fn trimStart(project: *Project, i: usize, by: i64, least: u32) bool {
    const clip = &project.clips.items[i];
    var earliest: i64 = -@as(i64, clip.start);
    if (clip.audio != null) earliest = @max(earliest, -@as(i64, clip.offset));
    const latest: i64 = @as(i64, clip.length) - @min(least, clip.length);
    const moved = std.math.clamp(by, earliest, @max(earliest, latest));
    if (moved == 0) return false;
    const whole: i64 = if (clip.audio != null) std.math.maxInt(u32) else project.patterns.items[clip.pattern].length();
    clip.offset = @intCast(@mod(@as(i64, clip.offset) + moved, whole));
    clip.start = @intCast(@as(i64, clip.start) + moved);
    clip.length = @intCast(@as(i64, clip.length) - moved);
    fitFades(clip);
    return true;
}

/// Sets the gain of the selected audio clips `by` decibels up or down, within what a clip's gain
/// can be.
pub fn changeGain(clips: []Clip, by: f32) bool {
    var changed = false;
    for (clips) |*clip| {
        if (!clip.selected or clip.audio == null) continue;
        if (setGain(clip, decibels(clip.gain) + by)) changed = true;
    }
    return changed;
}

/// Sets a clip's gain to `db` decibels, within what it can be.
pub fn setGain(clip: *Clip, db: f32) bool {
    const gain = std.math.clamp(std.math.pow(f32, 10, db / 20), project_zig.min_clip_gain, project_zig.max_clip_gain);
    // Back at nothing is exactly as the file is.
    const new: f32 = if (@abs(db) < 0.05) 1 else gain;
    if (new == clip.gain) return false;
    clip.gain = new;
    return true;
}

pub fn decibels(gain: f32) f32 {
    return 20 * std.math.log10(gain);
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
    try testing.expect(try paste(&project, clipboard.items, null));
    try testing.expectEqual(2, project.clips.items.len);
    try testing.expect(project.clips.items[1].selected and project.clips.items[1].start == 2 * bar_ticks);
    // Somewhere else: its first clip there, and no further than the last track.
    try testing.expect(try paste(&project, clipboard.items, .{ .tick = 5 * bar_ticks, .track = project_zig.max_tracks - 1 }));
    const placed = project.clips.items[2];
    try testing.expect(placed.selected and !project.clips.items[1].selected);
    try testing.expectEqual(5 * bar_ticks, placed.start);
    try testing.expectEqual(project_zig.max_tracks - 1, placed.track);
}

test "a split cuts the selection, or everything under it" {
    var project = try example();
    defer project.deinit();
    _ = try project.addClip(.{ .pattern = 0, .track = 3, .start = 0, .length = 2 * bar_ticks, .selected = true });
    try testing.expect(try split(&project, bar_ticks));
    try testing.expectEqual(4, project.clips.items.len);
    try testing.expect(project.clips.items[3].selected and project.clips.items[3].start == bar_ticks);
    selectAll(project.clips.items, false);
    try testing.expect(try split(&project, bar_ticks));
    try testing.expectEqual(5, project.clips.items.len);
    try testing.expect(!try split(&project, bar_ticks));
}

test "a clip's start trims in and back out, and its end stays" {
    var project = try example();
    defer project.deinit();
    // A pattern's clip: its offset goes round the pattern, a bar long.
    try testing.expect(trimStart(&project, 0, ppq, ppq));
    var clip = project.clips.items[0];
    try testing.expectEqual(ppq, clip.start);
    try testing.expectEqual(ppq, clip.offset);
    try testing.expectEqual(2 * bar_ticks, clip.end());
    try testing.expect(trimStart(&project, 0, -10 * bar_ticks, ppq));
    clip = project.clips.items[0];
    try testing.expectEqual(0, clip.start);
    try testing.expectEqual(0, clip.offset);
    try testing.expectEqual(2 * bar_ticks, clip.length);
    // No shorter than asked.
    try testing.expect(trimStart(&project, 0, 10 * bar_ticks, ppq));
    try testing.expectEqual(ppq, project.clips.items[0].length);
    // Earlier than it began, a pattern's clip shows the end of the pass before.
    try testing.expect(trimStart(&project, 1, -ppq, ppq));
    try testing.expectEqual(bar_ticks - ppq, project.clips.items[1].offset);
}

test "a gain changes by decibels, on the selected audio clips, and stays in range" {
    var clips = [_]Clip{
        .{ .pattern = 0, .track = 0, .start = 0, .length = 10, .audio = 3, .selected = true },
        .{ .pattern = 0, .track = 1, .start = 0, .length = 10, .audio = 3 },
        .{ .pattern = 0, .track = 2, .start = 0, .length = 10, .selected = true },
    };
    try testing.expect(changeGain(&clips, -6));
    try testing.expectApproxEqAbs(-6, decibels(clips[0].gain), 0.001);
    try testing.expectEqual(1, clips[1].gain);
    try testing.expectEqual(1, clips[2].gain);
    try testing.expect(changeGain(&clips, 6));
    try testing.expectEqual(1, clips[0].gain);
    try testing.expect(changeGain(&clips, 100));
    try testing.expectEqual(project_zig.max_clip_gain, clips[0].gain);
    try testing.expect(!changeGain(&clips, 100));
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
    // The halves keep the fades at their own ends; a fade leaves the other one its room.
    {
        const whole = try project.addAudioClip("stem", "/stems/stem.wav", sample, 6, 0);
        try testing.expect(setFade(project.clips.items, whole, .in, 300));
        try testing.expect(setFade(project.clips.items, whole, .out, 5000));
        try testing.expectEqual(2 * ppq - 300, project.clips.items[whole].fade_out);
        try testing.expect(setFade(project.clips.items, whole, .out, 200));
        try testing.expect(try slice(&project, 6, ppq));
        const rest = project.clips.items[project.clips.items.len - 1];
        try testing.expectEqual(300, project.clips.items[whole].fade_in);
        try testing.expectEqual(0, project.clips.items[whole].fade_out);
        try testing.expectEqual(0, rest.fade_in);
        try testing.expectEqual(200, rest.fade_out);
        // Backwards, the second half is the first of the turned-round sample; and back again.
        selectAll(project.clips.items, false);
        project.clips.items[project.clips.items.len - 1].selected = true;
        try testing.expect(reverse(&project, true));
        try testing.expectEqual(0, project.clips.items[project.clips.items.len - 1].offset);
        try testing.expectEqual(24000, framesOf(&project, project.clips.items[project.clips.items.len - 1], sample).from);
        try testing.expect(reverse(&project, false));
        try testing.expectEqual(ppq, project.clips.items[project.clips.items.len - 1].offset);
        // Half scale becomes full scale.
        try testing.expect(normalize(&project));
        try testing.expectApproxEqAbs(2, project.clips.items[project.clips.items.len - 1].gain, 0.001);
        project.removeClip(project.clips.items.len - 1);
        project.removeClip(whole);
        selectAll(project.clips.items, false);
        project.clips.items[i].selected = true;
    }
    // Its start goes no earlier than the sample's.
    project.clips.items[i].start = bar_ticks;
    try testing.expect(!trimStart(&project, i, -ppq, 1));
    try testing.expect(trimStart(&project, i, ppq, 1));
    try testing.expectEqual(ppq, project.clips.items[i].offset);
    try testing.expect(trimStart(&project, i, -2 * ppq, 1));
    try testing.expectEqual(0, project.clips.items[i].offset);
    // Unique: a channel of its own with the same sample, which the cut-off half keeps sharing
    // only if it is selected too.
    const before = project.clips.items[i].audio.?;
    try testing.expect(try makeUnique(&project));
    const own = project.clips.items[i].audio.?;
    try testing.expect(own != before);
    try testing.expectEqual(before, project.clips.items[project.clips.items.len - 1].audio.?);
    try testing.expectEqual(sample, project.channels.items[project.channelIn(own).?].sample.?);
    selectPattern(project.clips.items, 0);
    try testing.expect(!project.clips.items[i].selected);
}
