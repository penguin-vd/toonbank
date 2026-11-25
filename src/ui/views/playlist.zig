//! The playlist: patterns placed as clips on tracks. Left click places, moves and stretches;
//! right click erases; double click opens the clip's pattern in the piano roll.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const text = @import("../text.zig");
const window = @import("../components/window.zig");
const snap = @import("../components/snap.zig");
const App = @import("../app.zig").App;

const Rect = rl.Rectangle;
const Clip = core.project.Clip;
const Pattern = core.project.Pattern;
const ppq = core.time.ppq;
const bar_ticks = core.time.bar_ticks;
const step_ticks = core.graph.step_ticks;
const max_tracks = core.project.max_tracks;
const max_ticks = core.project.max_song_bars * bar_ticks;
const metrics = theme.playlist;

pub const snaps = [_]snap.Setting{
    .{ .label = "bar", .ticks = bar_ticks },
    .{ .label = "beat", .ticks = ppq },
    .{ .label = "step", .ticks = step_ticks },
};

/// The widget's fixed parts, pure so the probe can click them.
pub const Layout = struct {
    patterns: Rect,
    ruler: Rect,
    headers: Rect,
    lanes: Rect,

    pub fn init(content: Rect) Layout {
        const pad = metrics.pad;
        const left = content.x + pad + metrics.patterns_width;
        const lanes: Rect = .{
            .x = left + metrics.header_width,
            .y = content.y + metrics.ruler_height,
            .width = content.x + content.width - pad - left - metrics.header_width,
            .height = content.height - metrics.ruler_height - pad,
        };
        return .{
            .patterns = .{ .x = content.x + pad, .y = lanes.y, .width = metrics.patterns_width - pad, .height = lanes.height },
            .ruler = .{ .x = lanes.x, .y = content.y, .width = lanes.width, .height = metrics.ruler_height },
            .headers = .{ .x = left, .y = lanes.y, .width = metrics.header_width, .height = lanes.height },
            .lanes = lanes,
        };
    }

    pub fn pattern(self: Layout, i: usize, scroll: f32) Rect {
        return .{
            .x = self.patterns.x,
            .y = self.patterns.y + @as(f32, @floatFromInt(i)) * metrics.pattern_height - scroll,
            .width = self.patterns.width,
            .height = metrics.pattern_height,
        };
    }
};

const Drag = struct {
    kind: enum { move, resize },
    clip: usize,
    /// How far into the clip it was grabbed, in ticks.
    offset: f64 = 0,
};

pub const Playlist = struct {
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    patterns_scroll: f32 = 0,
    bar_width: f32 = metrics.bar_width,
    snap_index: usize = 0,
    drag: ?Drag = null,

    pub fn tickAt(self: *const Playlist, lanes: Rect, x: f32) f64 {
        return @max(0, (x - lanes.x + self.scroll_x) / self.bar_width * bar_ticks);
    }

    pub fn xOf(self: *const Playlist, lanes: Rect, tick: f64) f32 {
        return lanes.x + @as(f32, @floatCast(tick / bar_ticks)) * self.bar_width - self.scroll_x;
    }

    pub fn trackRect(self: *const Playlist, lanes: Rect, track: usize) Rect {
        return .{
            .x = lanes.x,
            .y = lanes.y + @as(f32, @floatFromInt(track)) * metrics.track_height - self.scroll_y,
            .width = lanes.width,
            .height = metrics.track_height,
        };
    }

    pub fn clipRect(self: *const Playlist, lanes: Rect, clip: Clip) Rect {
        const row = self.trackRect(lanes, clip.track);
        const x = self.xOf(lanes, @floatFromInt(clip.start));
        return .{
            .x = x,
            .y = row.y + metrics.clip_inset,
            .width = @max(3, self.xOf(lanes, @floatFromInt(clip.end())) - x - 1),
            .height = row.height - 2 * metrics.clip_inset,
        };
    }

    fn trackAt(self: *const Playlist, lanes: Rect, y: f32) u8 {
        const row = @floor((y - lanes.y + self.scroll_y) / metrics.track_height);
        return @intFromFloat(std.math.clamp(row, 0, max_tracks - 1));
    }

    pub fn frame(self: *Playlist, app: *App, rect: Rect) void {
        const ui = &app.ui;
        const layout: Layout = .init(window.content(rect));
        snap.snap(ui, window.controls(rect), &snaps, &self.snap_index);

        self.scrolling(app, layout);
        self.patternList(app, layout);
        self.seeking(app, layout);
        self.tracks(app, layout);
        self.edit(app, layout);
        self.draw(app, layout);
    }

    /// The wheel scrolls tracks; with Shift, time; with Ctrl it zooms around the mouse.
    fn scrolling(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const in = ui.input;
        const over_time = ui.over(layout.lanes) or ui.over(layout.ruler);
        if (over_time or ui.over(layout.headers)) {
            if (in.ctrl and over_time) {
                const at = self.tickAt(layout.lanes, in.mouse.x);
                self.bar_width = std.math.clamp(
                    self.bar_width * std.math.pow(f32, theme.feel.zoom_per_notch, in.wheel),
                    metrics.bar_min,
                    metrics.bar_max,
                );
                self.scroll_x = @as(f32, @floatCast(at / bar_ticks)) * self.bar_width - (in.mouse.x - layout.lanes.x);
            } else if (in.shift) {
                self.scroll_x -= in.wheel * self.bar_width;
            } else {
                self.scroll_y -= in.wheel * metrics.track_height;
            }
            self.scroll_x -= in.wheel_x * self.bar_width;
        }
        if (ui.over(layout.patterns)) self.patterns_scroll -= in.wheel * metrics.pattern_height;
        const patterns_height = @as(f32, @floatFromInt(app.project.patterns.items.len)) * metrics.pattern_height;
        self.patterns_scroll = std.math.clamp(self.patterns_scroll, 0, @max(0, patterns_height - layout.patterns.height));
        self.scroll_y = std.math.clamp(self.scroll_y, 0, @max(0, max_tracks * metrics.track_height - layout.lanes.height));
        // Room to place something a few bars past the end.
        const longest = (@as(f32, @floatFromInt(app.project.songLength() / bar_ticks)) + 32) * self.bar_width;
        self.scroll_x = std.math.clamp(self.scroll_x, 0, @max(0, longest - layout.lanes.width));
    }

    fn patternList(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        ui.pushClip(layout.patterns);
        defer ui.popClip();
        for (0..app.project.patterns.items.len) |i| {
            const row = layout.pattern(i, self.patterns_scroll);
            if (ui.pressed(row)) app.selectPattern(i);
            if (i == app.project.current) {
                paint.rounded(row, theme.radius.control, theme.color.raised);
            } else if (ui.over(row)) {
                paint.rounded(row, theme.radius.control, theme.color.hover);
            }
            const dot = metrics.dot / 2.0;
            paint.circle(row.x + theme.space.s + dot, row.y + row.height / 2, dot, theme.patternColor(i));
            var buffer: [32]u8 = undefined;
            ui.fonts.drawIn(.body, text.format(&buffer, "Pattern {d}", .{i + 1}), .{
                .x = row.x + 2 * theme.space.s + metrics.dot,
                .y = row.y,
                .width = row.width - 3 * theme.space.s - metrics.dot,
                .height = row.height,
            }, theme.color.text, .left);
        }
    }

    /// Pressing and dragging along the ruler moves the song's playhead.
    fn seeking(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        if (ui.pressed(layout.ruler)) {
            if (app.project.mode != .song) app.setMode(.song);
            ui.active = .{ .kind = .ruler };
            ui.grab_value = -1;
        }
        if (ui.active.kind != .ruler or !ui.input.left_down) return;
        const last = app.project.songLength() - 1;
        const tick = @min(snap.floor(self.tickAt(layout.lanes, ui.input.mouse.x), snaps[self.snap_index].ticks), last);
        // Only when it moves: holding still mustn't pin the playhead while playing.
        if (@as(f64, @floatFromInt(tick)) != ui.grab_value) {
            ui.grab_value = @floatFromInt(tick);
            app.seek(tick);
        }
    }

    fn tracks(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        ui.pushClip(layout.headers);
        defer ui.popClip();
        for (0..max_tracks) |track| {
            const row = self.trackRect(layout.lanes, track);
            if (row.y + row.height < layout.headers.y or row.y > layout.headers.y + layout.headers.height) continue;
            const area: Rect = .{ .x = layout.headers.x, .y = row.y, .width = layout.headers.width, .height = row.height };
            const muted = &app.project.muted_tracks[track];
            if (ui.pressed(area)) {
                muted.* = !muted.*;
                app.dirty = true;
            }
            if (ui.over(area)) ui.tooltip("Track {d}: click to {s}", .{ track + 1, if (muted.*) "unmute" else "mute" });
            const dot = metrics.dot / 2.0;
            paint.circle(area.x + dot + 1, area.y + area.height / 2, dot - 1, if (muted.*) theme.color.hover else theme.color.meter);
            var buffer: [24]u8 = undefined;
            ui.fonts.drawIn(.body, text.format(&buffer, "Track {d}", .{track + 1}), .{
                .x = area.x + metrics.dot + theme.space.s,
                .y = area.y,
                .width = area.width - metrics.dot - theme.space.s,
                .height = area.height,
            }, if (muted.*) theme.color.hover else theme.color.soft, .left);
        }
    }

    fn edit(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const lanes = layout.lanes;
        const mouse = ui.input.mouse;
        const step = snaps[self.snap_index].ticks;
        const project = app.project;

        if (!ui.input.left_down) self.drag = null;

        if (ui.pressed(lanes)) {
            const tick = self.tickAt(lanes, mouse.x);
            if (self.clipAt(app, lanes, mouse)) |i| {
                const clip = project.clips.items[i];
                app.selectPattern(clip.pattern);
                if (ui.doubleClick(.{ .kind = .clip, .index = @intCast(i) })) {
                    app.openPiano(null);
                    return;
                }
                const area = self.clipRect(lanes, clip);
                const edge = @min(metrics.resize_edge, area.width / 2);
                self.drag = if (mouse.x >= area.x + area.width - edge)
                    .{ .kind = .resize, .clip = i }
                else
                    .{ .kind = .move, .clip = i, .offset = tick - @as(f64, @floatFromInt(clip.start)) };
                ui.active = .{ .kind = .clip };
            } else {
                const length = project.currentPattern().length();
                const start = @min(snap.floor(tick, step), max_ticks - length);
                const clip: Clip = .{
                    .pattern = @intCast(project.current),
                    .track = self.trackAt(lanes, mouse.y),
                    .start = start,
                    .length = length,
                };
                if (project.addClip(clip)) |i| {
                    app.dirty = true;
                    // A double click here opens the piano roll, as on any clip.
                    _ = ui.doubleClick(.{ .kind = .clip, .index = @intCast(i) });
                    self.drag = .{ .kind = .move, .clip = i, .offset = tick - @as(f64, @floatFromInt(start)) };
                    ui.active = .{ .kind = .clip };
                } else |err| app.fail("Can't add a clip: {s}", .{@errorName(err)});
            }
        }

        if (self.drag) |drag| if (ui.active.kind == .clip and drag.clip < project.clips.items.len) {
            const clip = &project.clips.items[drag.clip];
            const before = clip.*;
            const tick = self.tickAt(lanes, mouse.x);
            switch (drag.kind) {
                .move => {
                    const wanted = tick - drag.offset;
                    const moved = @abs(wanted - @as(f64, @floatFromInt(clip.start)));
                    if (moved >= @as(f64, @floatFromInt(step)) / 2) clip.start = @min(snap.round(wanted, step), max_ticks - clip.length);
                    clip.track = self.trackAt(lanes, mouse.y);
                },
                .resize => clip.length = std.math.clamp(snap.round(tick, step) -| clip.start, step, max_ticks - clip.start),
            }
            if (!std.meta.eql(before, clip.*)) app.dirty = true;
        };

        if (ui.input.right_pressed and ui.over(lanes)) ui.active = .{ .kind = .erase };
        if (ui.active.kind == .erase and ui.input.right_down) {
            var i = project.clips.items.len;
            while (i > 0) {
                i -= 1;
                if (!ui.stroked(paint.intersect(lanes, self.clipRect(lanes, project.clips.items[i])))) continue;
                project.removeClip(i);
                self.drag = null;
                app.dirty = true;
            }
        }
    }

    /// The clip under `point`, the one drawn on top if several are.
    fn clipAt(self: *const Playlist, app: *App, lanes: Rect, point: rl.Vector2) ?usize {
        var i = app.project.clips.items.len;
        while (i > 0) {
            i -= 1;
            if (rl.checkCollisionPointRec(point, self.clipRect(lanes, app.project.clips.items[i]))) return i;
        }
        return null;
    }

    fn draw(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const lanes = layout.lanes;
        const right = lanes.x + lanes.width;

        // Bar numbers, and the grid beneath the clips.
        const grid: Rect = .{ .x = lanes.x, .y = layout.ruler.y, .width = lanes.width, .height = lanes.y + lanes.height - layout.ruler.y };
        ui.pushClip(grid);
        const every: u32 = if (self.bar_width >= metrics.numbered_min) 1 else 4;
        var bar: u32 = @intFromFloat(self.tickAt(lanes, lanes.x) / bar_ticks);
        while (true) : (bar += 1) {
            const x = @round(self.xOf(lanes, @floatFromInt(bar * bar_ticks)));
            if (x > right) break;
            const color = if (bar % 4 == 0) theme.color.hover else paint.faded(theme.color.line, theme.opacity.faint);
            paint.fill(.{ .x = x, .y = lanes.y, .width = 1, .height = lanes.height }, color);
            if (bar % every != 0) continue;
            var buffer: [12]u8 = undefined;
            ui.fonts.draw(.caption, text.format(&buffer, "{d}", .{bar + 1}), x + theme.space.xs, layout.ruler.y + theme.space.xs, theme.color.soft);
        }
        ui.popClip();

        ui.pushClip(lanes);
        for (0..max_tracks + 1) |track| {
            const row = self.trackRect(lanes, track);
            paint.fill(.{ .x = lanes.x, .y = row.y, .width = lanes.width, .height = 1 }, theme.color.line);
        }
        for (app.project.clips.items) |clip| self.drawClip(app, lanes, clip);
        ui.popClip();

        if (app.project.mode != .song) return;
        const x = self.xOf(lanes, app.tick);
        if (x < lanes.x or x > right) return;
        paint.fill(.{ .x = x, .y = layout.ruler.y + theme.space.m, .width = metrics.playhead, .height = grid.height - theme.space.m }, theme.color.accent);
        paint.circle(x + metrics.playhead / 2.0, layout.ruler.y + theme.space.m, metrics.playhead_dot, theme.color.accent);
    }

    fn drawClip(self: *const Playlist, app: *App, lanes: Rect, clip: Clip) void {
        const ui = &app.ui;
        const area = self.clipRect(lanes, clip);
        if (area.x > lanes.x + lanes.width or area.x + area.width < lanes.x) return;
        if (area.y > lanes.y + lanes.height or area.y + area.height < lanes.y) return;
        const muted = app.project.muted_tracks[clip.track];
        var color = theme.patternColor(clip.pattern);
        if (muted) color = paint.faded(color, theme.opacity.muted);
        paint.rounded(area, theme.radius.small, theme.color.widget);
        paint.rounded(area, theme.radius.small, paint.faded(color, theme.opacity.tint));

        ui.pushClip(area);
        defer ui.popClip();
        var buffer: [32]u8 = undefined;
        ui.fonts.drawIn(.caption, text.format(&buffer, "Pattern {d}", .{clip.pattern + 1}), .{
            .x = area.x + theme.space.xs + 2,
            .y = area.y + 1,
            .width = area.width - theme.space.s,
            .height = metrics.clip_title,
        }, color, .left);
        const notes: Rect = .{
            .x = area.x,
            .y = area.y + metrics.clip_title + 2,
            .width = area.width,
            .height = area.height - metrics.clip_title - theme.space.xs - 2,
        };
        self.drawContent(app, lanes, clip, notes, color);
    }

    /// The pattern's steps and notes in miniature, pass after pass: notes by their key, steps by
    /// their channel.
    fn drawContent(self: *const Playlist, app: *App, lanes: Rect, clip: Clip, area: Rect, color: rl.Color) void {
        const project = app.project;
        const pattern = &project.patterns.items[clip.pattern];
        const length = pattern.length();

        // The keys used, to spread the notes over the clip's height.
        var low: u8 = core.graph.max_key;
        var high: u8 = 0;
        for (project.channels.items) |channel| {
            for (pattern.notes[channel.slot].items) |note| {
                low = @min(low, note.key);
                high = @max(high, note.key);
            }
        }
        const span: f32 = @floatFromInt(@max(11, high -| low));
        const rows: f32 = @floatFromInt(@max(1, project.channels.items.len));
        const usable = area.height - metrics.note_weight;

        var from = clip.start;
        while (from < clip.end()) : (from += length) {
            if (self.xOf(lanes, @floatFromInt(from)) > lanes.x + lanes.width) break;
            if (self.xOf(lanes, @floatFromInt(from + length)) < lanes.x) continue;
            for (project.channels.items, 0..) |channel, row| {
                const step_y = area.y + @as(f32, @floatFromInt(row)) / rows * usable;
                var bar: u32 = 0;
                // Most channels have no steps in most patterns: skip them at once.
                while (pattern.steps[channel.slot] != 0 and bar < length) : (bar += bar_ticks) {
                    for (0..core.graph.steps_per_bar) |s| {
                        if (pattern.steps[channel.slot] & (@as(u16, 1) << @intCast(s)) == 0) continue;
                        self.dash(lanes, clip, from + bar + @as(u32, @intCast(s)) * step_ticks, step_ticks / 2, step_y, color);
                    }
                }
                for (pattern.notes[channel.slot].items) |note| {
                    const y = area.y + (1 - @as(f32, @floatFromInt(note.key - low)) / span) * usable;
                    self.dash(lanes, clip, from + note.tick, note.length, y, color);
                }
            }
        }
    }

    fn dash(self: *const Playlist, lanes: Rect, clip: Clip, tick: u32, length: u32, y: f32, color: rl.Color) void {
        if (tick >= clip.end()) return;
        const x = self.xOf(lanes, @floatFromInt(tick));
        const end = self.xOf(lanes, @floatFromInt(@min(tick + length, clip.end())));
        paint.fill(.{ .x = x + 1, .y = @round(y), .width = @max(1, end - x - 2), .height = metrics.note_weight }, color);
    }
};
