//! The piano roll: the selected channel's notes in the current pattern. Left click draws, moves
//! and stretches; right click erases; the lane below sets velocities.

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
const Note = core.project.Note;
const ppq = core.time.ppq;
const bar_ticks = core.time.bar_ticks;
const max_key = core.graph.max_key;
const max_ticks = core.project.max_pattern_bars * bar_ticks;
const metrics = theme.piano;

pub const snaps = [_]snap.Setting{
    .{ .label = "1/4", .ticks = ppq },
    .{ .label = "1/8", .ticks = ppq / 2 },
    .{ .label = "1/16", .ticks = ppq / 4 },
    .{ .label = "1/32", .ticks = ppq / 8 },
    .{ .label = "off", .ticks = 1 },
};
/// The shortest note made by hand without snapping.
const min_length = ppq / 32;

/// The widget's fixed parts, pure so the probe can click them.
pub const Layout = struct {
    keys: Rect,
    grid: Rect,
    velocity: Rect,

    pub fn init(content: Rect) Layout {
        const pad = metrics.pad;
        const grid: Rect = .{
            .x = content.x + metrics.keys_width,
            .y = content.y,
            .width = content.width - metrics.keys_width - pad,
            .height = content.height - metrics.velocity_height - 2 * pad,
        };
        return .{
            .keys = .{ .x = content.x + pad, .y = grid.y, .width = metrics.keys_width - pad, .height = grid.height },
            .grid = grid,
            .velocity = .{ .x = grid.x, .y = grid.y + grid.height + pad, .width = grid.width, .height = metrics.velocity_height },
        };
    }
};

const Drag = struct {
    kind: enum { move, resize },
    note: usize,
    /// How far into the note it was grabbed, in ticks.
    offset: f64 = 0,
};

pub const Piano = struct {
    /// Pixels scrolled from the highest key and from the start.
    scroll_y: f32 = 0,
    scroll_x: f32 = 0,
    beat_width: f32 = metrics.beat_width,
    snap_index: usize = 2,
    /// A new note gets the length of the last one made or touched.
    last_length: u32 = ppq / 4,
    drag: ?Drag = null,
    /// The key sounding because the mouse holds it, and on which slot.
    audition: ?struct { slot: u8, key: u8 } = null,
    /// Whether the keys have been scrolled to the middle once.
    centred: bool = false,

    /// The key whose row is at `y`.
    pub fn keyAt(self: *const Piano, grid: Rect, y: f32) u8 {
        const row = @floor((y - grid.y + self.scroll_y) / metrics.key_height);
        return @intFromFloat(std.math.clamp(max_key - row, 0, max_key));
    }

    pub fn tickAt(self: *const Piano, grid: Rect, x: f32) f64 {
        return @max(0, (x - grid.x + self.scroll_x) / self.beat_width * ppq);
    }

    pub fn xOf(self: *const Piano, grid: Rect, tick: u32) f32 {
        return grid.x + @as(f32, @floatFromInt(tick)) / ppq * self.beat_width - self.scroll_x;
    }

    pub fn yOf(self: *const Piano, grid: Rect, key: u8) f32 {
        return grid.y + @as(f32, @floatFromInt(max_key - @as(u32, key))) * metrics.key_height - self.scroll_y;
    }

    pub fn noteRect(self: *const Piano, grid: Rect, note: Note) Rect {
        const x = self.xOf(grid, note.tick);
        return .{
            .x = x,
            .y = self.yOf(grid, note.key) + 1,
            .width = @max(3, self.xOf(grid, note.tick + note.length) - x - 1),
            .height = metrics.key_height - 2,
        };
    }

    /// Where in the widget's title bar the snap setting is.
    pub fn snapButton(rect: Rect) Rect {
        return window.controls(rect);
    }

    pub fn frame(self: *Piano, app: *App, rect: Rect) void {
        const ui = &app.ui;
        const content = window.content(rect);
        const layout: Layout = .init(content);
        snap.snap(ui, snapButton(rect), &snaps, &self.snap_index);

        const index = app.pianoChannel() orelse {
            self.release(app);
            ui.fonts.drawIn(.body, "Add a channel first: double-click a sample in the Browser.", content, theme.color.soft, .centre);
            return;
        };
        const channel = app.project.channels.items[index];
        const color = theme.channelColor(channel.slot);
        drawTitle(app, rect, channel.name, color);

        if (!self.centred) {
            self.centred = true;
            const middle = @as(f32, max_key - core.graph.root_key) * metrics.key_height;
            self.scroll_y = middle - layout.grid.height / 2;
        }
        self.scrolling(app, layout);
        self.keys(app, layout, channel.slot);
        self.edit(app, layout, index, channel.slot);
        self.velocities(app, layout, index);
        self.drawGrid(app, layout);
        self.drawNotes(app, layout, index, color);
    }

    fn drawTitle(app: *App, rect: Rect, name: [:0]const u8, color: rl.Color) void {
        const x = rect.x + theme.widget.title_pad + theme.widget.title_width;
        const middle = rect.y + theme.widget.title_height / 2.0;
        paint.circle(x + theme.playlist.dot / 2.0, middle, theme.playlist.dot / 2.0, color);
        var buffer: [96]u8 = undefined;
        const label = text.format(&buffer, "{s}  \u{b7}  Pattern {d}", .{ name, app.project.current + 1 });
        const left = x + theme.playlist.dot + theme.space.s;
        app.ui.fonts.drawIn(.strong, label, .{
            .x = left,
            .y = rect.y,
            .width = window.controls(rect).x - left - theme.space.s,
            .height = theme.widget.title_height,
        }, theme.color.text, .left);
    }

    /// The wheel scrolls keys; with Shift, time; with Ctrl it zooms around the mouse.
    fn scrolling(self: *Piano, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const over_grid = ui.over(layout.grid) or ui.over(layout.velocity);
        if (over_grid or ui.over(layout.keys)) {
            const in = ui.input;
            if (in.ctrl and over_grid) {
                const at = self.tickAt(layout.grid, in.mouse.x);
                self.beat_width = std.math.clamp(
                    self.beat_width * std.math.pow(f32, theme.feel.zoom_per_notch, in.wheel),
                    metrics.beat_min,
                    metrics.beat_max,
                );
                // The tick under the mouse stays there.
                self.scroll_x = @as(f32, @floatCast(at / ppq)) * self.beat_width - (in.mouse.x - layout.grid.x);
            } else if (in.shift) {
                self.scroll_x -= in.wheel * self.beat_width;
            } else {
                self.scroll_y -= in.wheel * metrics.scroll_keys * metrics.key_height;
            }
            self.scroll_x -= in.wheel_x * self.beat_width;
        }
        const keys_height = @as(f32, max_key + 1) * metrics.key_height;
        self.scroll_y = std.math.clamp(self.scroll_y, 0, @max(0, keys_height - layout.grid.height));
        const longest = @as(f32, @floatFromInt(max_ticks)) / ppq * self.beat_width;
        self.scroll_x = std.math.clamp(self.scroll_x, 0, @max(0, longest - layout.grid.width));
    }

    fn sound(self: *Piano, app: *App, slot: u8, key: u8) void {
        if (self.audition) |playing| if (playing.slot == slot and playing.key == key) return;
        app.send(.{ .audition = .{ .slot = slot, .key = key } });
        self.audition = .{ .slot = slot, .key = key };
    }

    /// Lets go of the audition and the drag.
    pub fn release(self: *Piano, app: *App) void {
        if (self.audition) |playing| app.send(.{ .audition_end = playing.slot });
        self.audition = null;
        self.drag = null;
    }

    fn keys(self: *Piano, app: *App, layout: Layout, slot: u8) void {
        const ui = &app.ui;
        if (ui.pressed(layout.keys)) ui.active = .{ .kind = .keys };
        if (ui.active.kind == .keys and ui.input.left_down) self.sound(app, slot, self.keyAt(layout.grid, ui.input.mouse.y));

        ui.pushClip(layout.keys);
        defer ui.popClip();
        var key = self.keyAt(layout.grid, layout.grid.y);
        while (true) : (key -= 1) {
            const y = self.yOf(layout.grid, key);
            if (y > layout.keys.y + layout.keys.height) break;
            const black = isBlack(key);
            const held = if (self.audition) |playing| playing.key == key else false;
            const color = if (held) theme.color.accent else if (black) theme.color.hover else theme.color.soft;
            const width: f32 = if (black) metrics.black_key else metrics.white_key;
            paint.rounded(.{ .x = layout.keys.x, .y = y + 1, .width = width, .height = metrics.key_height - 2 }, theme.radius.small, color);
            if (key % 12 == 0) {
                var buffer: [8]u8 = undefined;
                app.ui.fonts.draw(.caption, noteName(&buffer, key), layout.keys.x + metrics.white_key + theme.space.xs, y + 2, theme.color.soft);
            }
            if (key == 0) break;
        }
    }

    fn edit(self: *Piano, app: *App, layout: Layout, index: usize, slot: u8) void {
        const ui = &app.ui;
        const mouse = ui.input.mouse;
        const step = snaps[self.snap_index].ticks;

        // The button went up: the note stays where it is.
        if (!ui.input.left_down and (self.drag != null or ui.active.kind == .keys or self.audition != null)) self.release(app);

        if (ui.pressed(layout.grid)) {
            const tick = self.tickAt(layout.grid, mouse.x);
            const key = self.keyAt(layout.grid, mouse.y);
            if (self.noteAt(app, layout.grid, index, mouse)) |n| {
                const note = app.project.notes(index)[n];
                const area = self.noteRect(layout.grid, note);
                // The right end stretches; short notes keep half of themselves to be moved by.
                const edge = @min(metrics.resize_edge, area.width / 2);
                self.drag = if (mouse.x >= area.x + area.width - edge)
                    .{ .kind = .resize, .note = n }
                else
                    .{ .kind = .move, .note = n, .offset = tick - @as(f64, @floatFromInt(note.tick)) };
                self.last_length = note.length;
                self.sound(app, slot, note.key);
                ui.active = .{ .kind = .note };
            } else {
                const start = @min(snap.floor(tick, step), max_ticks - self.last_length);
                if (app.project.addNote(index, .{ .tick = start, .length = self.last_length, .key = key })) |n| {
                    app.dirty = true;
                    self.drag = .{ .kind = .move, .note = n, .offset = tick - @as(f64, @floatFromInt(start)) };
                    self.sound(app, slot, key);
                    ui.active = .{ .kind = .note };
                } else |err| app.fail("Can't add a note: {s}", .{@errorName(err)});
            }
        }

        if (self.drag) |drag| if (ui.input.left_down and ui.active.kind == .note and drag.note < app.project.notes(index).len) {
            const note = &app.project.notes(index)[drag.note];
            const before = note.*;
            const tick = self.tickAt(layout.grid, mouse.x);
            switch (drag.kind) {
                .move => {
                    // Snapped where it starts, so a grabbed note keeps its place on the grid
                    // until it has travelled half a step.
                    const wanted = tick - drag.offset;
                    const moved = @abs(wanted - @as(f64, @floatFromInt(note.tick)));
                    if (moved >= @as(f64, @floatFromInt(step)) / 2) note.tick = @min(snap.round(wanted, step), max_ticks - note.length);
                    note.key = self.keyAt(layout.grid, mouse.y);
                    if (note.key != before.key) self.sound(app, slot, note.key);
                },
                .resize => {
                    const end = snap.round(tick, step);
                    const shortest = if (step > 1) step else min_length;
                    note.length = std.math.clamp(end -| note.tick, shortest, max_ticks - note.tick);
                    self.last_length = note.length;
                },
            }
            if (!std.meta.eql(before, note.*)) app.dirty = true;
        };

        if (ui.input.right_pressed and ui.over(layout.grid)) ui.active = .{ .kind = .erase };
        if (ui.active.kind == .erase and ui.input.right_down) {
            var n = app.project.notes(index).len;
            while (n > 0) {
                n -= 1;
                const area = paint.intersect(layout.grid, self.noteRect(layout.grid, app.project.notes(index)[n]));
                if (!ui.stroked(area)) continue;
                app.project.removeNote(index, n);
                self.drag = null;
                app.dirty = true;
            }
        }
        if (ui.over(layout.grid) and ui.active.kind == .none) {
            var buffer: [8]u8 = undefined;
            ui.tooltip("{s}", .{noteName(&buffer, self.keyAt(layout.grid, mouse.y))});
        }
    }

    /// The note under `point`, the one drawn on top if several are.
    fn noteAt(self: *const Piano, app: *App, grid: Rect, index: usize, point: rl.Vector2) ?usize {
        const notes = app.project.notes(index);
        var n = notes.len;
        while (n > 0) {
            n -= 1;
            if (rl.checkCollisionPointRec(point, self.noteRect(grid, notes[n]))) return n;
        }
        return null;
    }

    /// Drawing across the lane sets the velocity of the notes whose stems it passes.
    fn velocities(self: *Piano, app: *App, layout: Layout, index: usize) void {
        const ui = &app.ui;
        const lane = layout.velocity;
        if (ui.pressed(lane)) ui.active = .{ .kind = .velocity };
        if (ui.active.kind != .velocity or !ui.input.left_down) return;
        const mouse = ui.input.mouse;
        const from = if (ui.input.left_pressed) mouse.x else ui.last_mouse.x;
        const level = std.math.clamp((lane.y + lane.height - mouse.y) / lane.height, 0.01, 1);
        for (app.project.notes(index)) |*note| {
            const x = self.xOf(layout.grid, note.tick);
            if (x < @min(from, mouse.x) - metrics.velocity_reach or x > @max(from, mouse.x) + metrics.velocity_reach) continue;
            if (note.velocity != level) app.dirty = true;
            note.velocity = level;
        }
        ui.tooltip("Velocity {d:.0}%", .{level * 100});
    }

    fn drawGrid(self: *const Piano, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const grid = layout.grid;
        ui.pushClip(grid);
        var key = self.keyAt(grid, grid.y);
        while (true) : (key -= 1) {
            const y = self.yOf(grid, key);
            if (y > grid.y + grid.height) break;
            if (!isBlack(key)) {
                paint.fill(.{ .x = grid.x, .y = y, .width = grid.width, .height = metrics.key_height }, paint.faded(theme.color.text, theme.opacity.lane));
            }
            if (key == 0) break;
        }
        ui.popClip();

        const both: Rect = .{ .x = grid.x, .y = grid.y, .width = grid.width, .height = layout.velocity.y + layout.velocity.height - grid.y };
        ui.pushClip(both);
        defer ui.popClip();
        // Beats, and the snap's own lines where they are far enough apart to tell.
        const step = snaps[self.snap_index].ticks;
        const step_width = @as(f32, @floatFromInt(step)) / ppq * self.beat_width;
        const line: u32 = if (step > 1 and step < ppq and step_width >= 12) step else ppq;
        var tick = snap.floor(self.tickAt(grid, grid.x), line);
        while (self.xOf(grid, tick) <= grid.x + grid.width) : (tick += line) {
            const color = if (tick % bar_ticks == 0)
                theme.color.hover
            else if (tick % ppq == 0)
                theme.color.line
            else
                paint.faded(theme.color.line, theme.opacity.faint);
            paint.fill(.{ .x = @round(self.xOf(grid, tick)), .y = grid.y, .width = 1, .height = grid.height }, color);
        }
        // Past the pattern's last bar.
        const end = self.xOf(grid, app.project.currentPattern().length());
        if (end < grid.x + grid.width) {
            const x = @max(grid.x, end);
            paint.fill(.{ .x = x, .y = grid.y, .width = grid.x + grid.width - x, .height = grid.height }, paint.faded(theme.color.ground, theme.opacity.beyond));
        }
    }

    fn drawNotes(self: *const Piano, app: *App, layout: Layout, index: usize, color: rl.Color) void {
        const ui = &app.ui;
        const grid = layout.grid;
        const lane = layout.velocity;
        ui.fonts.draw(.label, "Vel", layout.keys.x + theme.space.xs, lane.y, theme.color.soft);
        paint.fill(.{ .x = lane.x, .y = lane.y + lane.height - 1, .width = lane.width, .height = 1 }, theme.color.line);

        ui.pushClip(grid);
        for (app.project.notes(index)) |note| {
            const area = self.noteRect(grid, note);
            paint.rounded(area, theme.radius.small, color);
            if (area.width >= metrics.named_width) {
                var buffer: [8]u8 = undefined;
                ui.fonts.drawIn(.caption, noteName(&buffer, note.key), .{
                    .x = area.x + theme.space.xs,
                    .y = area.y,
                    .width = area.width - theme.space.xs,
                    .height = area.height,
                }, theme.color.widget, .left);
            }
        }
        if (app.playing and app.project.mode == .pattern) {
            const x = grid.x + @as(f32, @floatCast(app.tick / ppq)) * self.beat_width - self.scroll_x;
            paint.fill(.{ .x = x, .y = grid.y, .width = metrics.playhead, .height = grid.height }, theme.color.accent);
        }
        ui.popClip();

        // Stems may stick out of the lane by their dot.
        const stems: Rect = .{ .x = lane.x, .y = lane.y - metrics.velocity_dot, .width = lane.width, .height = lane.height + metrics.velocity_dot };
        ui.pushClip(stems);
        defer ui.popClip();
        for (app.project.notes(index)) |note| {
            const x = self.xOf(grid, note.tick) + metrics.velocity_dot;
            const height = note.velocity * (lane.height - metrics.velocity_dot);
            const top = lane.y + lane.height - height;
            paint.fill(.{ .x = x - metrics.velocity_stem / 2.0, .y = top, .width = metrics.velocity_stem, .height = height }, color);
            paint.circle(x, top, metrics.velocity_dot, color);
        }
    }

    fn isBlack(key: u8) bool {
        return switch (key % 12) {
            1, 3, 6, 8, 10 => true,
            else => false,
        };
    }

    /// As FL Studio names them: key 60 is C5.
    pub fn noteName(buffer: *[8]u8, key: u8) [:0]const u8 {
        const names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
        return text.format(buffer, "{s}{d}", .{ names[key % 12], key / 12 });
    }
};
