//! The playlist: patterns placed as clips on named tracks, with the piano roll's tools. Draw
//! places the current pattern and moves clips, paint places a row of it, select boxes clips in,
//! slice cuts them, erase and mute stroke over them. A clip stretches by its right end and trims
//! by its left. A right click opens a menu about what it is on (a clip, a lane, a track's name, a
//! pattern), a right drag erases with any tool; double click opens the clip's pattern in the
//! piano roll. A WAV dropped from the browser becomes an audio clip, drawn as its waveform, with
//! a gain of its own to drag after its name and fades to drag at the top corners of its waveform.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const text = @import("../text.zig");
const icons = @import("../icons.zig");
const button = @import("../components/button.zig");
const dropdown = @import("../components/dropdown.zig");
const mute = @import("../components/mute.zig");
const window = @import("../components/window.zig");
const snap = @import("../components/snap.zig");
const scrollbar = @import("../components/scrollbar.zig");
const TextField = @import("../components/text_field.zig").TextField;
const Tool = @import("piano.zig").Tool;
const App = @import("../app.zig").App;

const Rect = rl.Rectangle;
const Clip = core.project.Clip;
const edits = core.clips;
const ppq = core.time.ppq;
const bar_ticks = core.time.bar_ticks;
const step_ticks = core.graph.step_ticks;
const max_tracks = core.project.max_tracks;
const max_ticks = core.project.max_song_bars * bar_ticks;
const metrics = theme.playlist;
const snaps = snap.settings;
/// The ruler's drag that sets the part of the song to play round, as its id's index: the piano
/// roll's ruler has 1.
const loop_drag = 2;
/// The piano roll's tools but play, which plays a channel's notes.
const tools = std.enums.values(Tool)[0 .. std.enums.values(Tool).len - 1];

/// The edit menu, in order.
pub const EditItem = enum {
    cut,
    copy,
    paste,
    duplicate,
    select_all,
    delete,
    // On the selected clips.
    make_unique,
    fit,
    select_pattern,
    // At the playhead.
    split,
    insert_bar,
    remove_bar,

    fn label(self: EditItem) []const u8 {
        return switch (self) {
            .cut => "Cut",
            .copy => "Copy",
            .paste => "Paste",
            .duplicate => "Duplicate",
            .select_all => "Select all",
            .delete => "Delete",
            .make_unique => "Make unique",
            .fit => "Fit to what it plays",
            .split => "Split at the playhead",
            .select_pattern => "Select the pattern's clips",
            .insert_bar => "Insert a bar at the playhead",
            .remove_bar => "Remove the bar at the playhead",
        };
    }

    fn keys(self: EditItem) [:0]const u8 {
        return switch (self) {
            .cut => "Ctrl+X",
            .copy => "Ctrl+C",
            .paste => "Ctrl+V",
            .duplicate => "Ctrl+B",
            .select_all => "Ctrl+A",
            .delete => "Del",
            .split => "Ctrl+E",
            else => "",
        };
    }
};

/// What a right click on a clip offers, in order: on it, and the selection if it is part of it.
pub const ClipItem = enum { cut, copy, duplicate, delete, mute, split, make_unique, fit, reset_gain, normalize, reverse, open };
/// On an empty place in the lanes.
pub const LaneItem = enum { paste, select_all, insert_bar, remove_bar };
/// On a track's name.
pub const TrackItem = enum { rename, mute, solo, select, clear };
/// On the ruler.
pub const RulerItem = enum { seek, loop_bar, loop_selection, loop_all };
/// On a pattern in the list.
pub const PatternItem = enum { open, rename, color, duplicate, select, delete };

/// The title bar's controls, pure so the probe can click them.
pub const Bar = struct {
    /// What the pencil places: the current pattern.
    brush: Rect,
    tools: [tools.len]Rect,
    edit: Rect,

    pub fn init(rect: Rect) Bar {
        const title = theme.widget.title_height;
        const brush: Rect = .{
            .x = rect.x + theme.widget.title_pad + theme.widget.title_width,
            .y = rect.y + (title - theme.dropdown.height) / 2,
            .width = metrics.brush_width,
            .height = theme.dropdown.height,
        };
        var bar: Bar = .{ .brush = brush, .tools = undefined, .edit = undefined };
        var x = brush.x + brush.width + theme.space.m;
        for (&bar.tools) |*area| {
            area.* = .{ .x = x, .y = rect.y + (title - theme.piano.tool) / 2, .width = theme.piano.tool, .height = theme.piano.tool };
            x += theme.piano.tool + theme.piano.tool_gap;
        }
        bar.edit = .{ .x = x - theme.piano.tool_gap + theme.space.s, .y = brush.y, .width = theme.piano.edit_width, .height = theme.dropdown.height };
        return bar;
    }

    /// The brush, tools and Edit, from end to end: the rest of the title bar moves the widget.
    pub fn controls(self: Bar) Rect {
        return .{ .x = self.brush.x, .y = self.brush.y, .width = self.edit.x + self.edit.width - self.brush.x, .height = self.brush.height };
    }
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

const Drag = union(enum) {
    /// The grabbed clip, and the selection with it if it is selected.
    move: struct {
        clip: usize,
        group: bool,
        /// How far into the clip it was grabbed, in ticks.
        offset: f64,
    },
    /// By its end, or by its start, which cuts into what it plays.
    resize: struct { clip: usize, group: bool, edge: enum { start, end } = .end },
    /// A row of the current pattern, painted on from `next`.
    paint: struct { next: u32, track: u8 },
    /// A selection box; with `add`, it only adds to the selection.
    box: struct { from: rl.Vector2, add: bool },
    /// What the stroke passes is erased, muted or unmuted.
    stroke: enum { erase, mute, unmute },
};

pub const Playlist = struct {
    scroll_x: f32 = 0,
    scroll_y: f32 = 0,
    patterns_scroll: f32 = 0,
    bar_width: f32 = metrics.bar_width,
    track_height: f32 = metrics.track_height,
    /// The dock's snap, taken at the start of each frame.
    snap_index: usize = snap.default,
    tool: Tool = .draw,
    drag: ?Drag = null,
    clipboard: std.ArrayList(Clip) = .empty,
    /// A right press that hasn't moved yet: let go, it opens a menu; dragged, it erases.
    context: ?rl.Vector2 = null,
    /// What the open menu is about: where it was asked for, and the clip or pattern it is on.
    menu: struct { tick: u32 = 0, track: u8 = 0, clip: usize = 0, pattern: usize = 0 } = .{},
    /// The open clip menu's items, in the order it lists them.
    menu_items: [std.enums.values(ClipItem).len]ClipItem = undefined,
    menu_count: usize = 0,
    /// The pattern whose name is being typed, in `name`.
    naming_pattern: ?usize = null,
    /// The track whose name is being typed, in `name`.
    naming: ?u8 = null,
    name: TextField = .{ .icon = false },

    pub fn deinit(self: *Playlist, gpa: std.mem.Allocator) void {
        self.clipboard.deinit(gpa);
    }

    /// For another project: forgets the view, keeps the tool and the clipboard.
    pub fn reset(self: *Playlist) void {
        self.* = .{ .tool = self.tool, .clipboard = self.clipboard };
    }

    pub fn tickAt(self: *const Playlist, lanes: Rect, x: f32) f64 {
        return @max(0, (x - lanes.x + self.scroll_x) / self.bar_width * bar_ticks);
    }

    pub fn xOf(self: *const Playlist, lanes: Rect, tick: f64) f32 {
        return lanes.x + @as(f32, @floatCast(tick / bar_ticks)) * self.bar_width - self.scroll_x;
    }

    pub fn trackRect(self: *const Playlist, lanes: Rect, track: usize) Rect {
        return .{
            .x = lanes.x,
            .y = lanes.y + @as(f32, @floatFromInt(track)) * self.track_height - self.scroll_y,
            .width = lanes.width,
            .height = self.track_height,
        };
    }

    /// A track's header: its mute light and its name.
    pub fn header(self: *const Playlist, layout: Layout, track: usize) struct { light: Rect, name: Rect } {
        const row = self.trackRect(layout.lanes, track);
        const light: Rect = .{ .x = layout.headers.x, .y = row.y, .width = metrics.light_width, .height = row.height };
        return .{ .light = light, .name = .{ .x = light.x + light.width, .y = row.y + metrics.clip_inset, .width = layout.headers.width - light.width - theme.space.s, .height = row.height - 2 * metrics.clip_inset } };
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
        const row = @floor((y - lanes.y + self.scroll_y) / self.track_height);
        return @intFromFloat(std.math.clamp(row, 0, max_tracks - 1));
    }

    fn step(self: *const Playlist) u32 {
        return snaps[self.snap_index].ticks;
    }

    /// Where a file dropped at `point` lands: on the snap before it, on its track.
    pub fn landing(self: *const Playlist, lanes: Rect, point: rl.Vector2) struct { track: u8, start: u32 } {
        return .{ .track = self.trackAt(lanes, point.y), .start = @min(snap.floor(self.tickAt(lanes, point.x), self.step()), max_ticks - 1) };
    }

    pub fn frame(self: *Playlist, app: *App, rect: Rect) void {
        const layout: Layout = .init(window.content(rect));
        self.snap_index = app.snap;
        if (app.takePick(.playlist_edit)) |n| self.editItem(app, @fromBackingInt(@intCast(n)));
        if (app.takePick(.playlist_brush)) |n| app.selectPattern(n);
        if (app.takePick(.playlist_clip)) |n| if (n < self.menu_count) self.clipItem(app, self.menu_items[n]);
        if (app.takePick(.playlist_ruler)) |n| self.rulerItem(app, @fromBackingInt(@intCast(n)));
        if (app.takePick(.playlist_lane)) |n| self.laneItem(app, @fromBackingInt(@intCast(n)));
        if (app.takePick(.playlist_track)) |n| self.trackItem(app, @fromBackingInt(@intCast(n)));
        if (app.takePick(.playlist_pattern)) |n| self.patternItem(app, @fromBackingInt(@intCast(n)));
        self.titleBar(app, rect);

        self.scrolling(app, layout);
        self.patternList(app, layout);
        self.seeking(app, layout);
        self.tracks(app, layout);
        self.edit(app, layout);
        self.draw(app, layout);
    }

    /// The brush, the tools and the edit menu.
    fn titleBar(self: *Playlist, app: *App, rect: Rect) void {
        const ui = &app.ui;
        const bar: Bar = .init(rect);
        const project = app.project;
        var buffer: [24]u8 = undefined;
        const name = project.patternName(project.current, &buffer);
        if (dropdown.frame(ui, bar.brush, "", name, theme.patternColor(app.project.patternHue(project.current)), app.dropdownOpen(.playlist_brush))) {
            var list: dropdown.List = .{ .owner = .playlist_brush, .anchor = bar.brush, .current = project.current };
            for (0..@min(project.patterns.items.len, dropdown.max_items)) |k| {
                var label: [24]u8 = undefined;
                list.add(project.patternName(k, &label), .{ .dot = theme.patternColor(app.project.patternHue(k)) });
            }
            app.openDropdown(list);
        }
        if (ui.over(bar.brush)) ui.tooltip("What the pencil places", .{});
        for (tools, bar.tools) |tool, area| {
            if (button.icon(ui, area, if (tool == self.tool) .accent else .ghost, tool.icon(), theme.piano.tool_icon)) self.tool = tool;
            if (ui.over(area)) ui.tooltip("{s} ({c})", .{ tool.name(), std.ascii.toUpper(tool.key()) });
        }
        if (dropdown.frame(ui, bar.edit, "", "Edit", null, app.dropdownOpen(.playlist_edit))) {
            const clips = project.clips.items;
            const selection = edits.anySelected(clips);
            var list: dropdown.List = .{ .owner = .playlist_edit, .anchor = bar.edit, .width = theme.dropdown.widest };
            for (std.enums.values(EditItem)) |item| list.add(item.label(), .{
                .hint = item.keys(),
                .divided = item == .make_unique or item == .insert_bar,
                .enabled = switch (item) {
                    .cut, .copy, .duplicate, .delete, .make_unique, .fit => selection,
                    .paste => self.clipboard.items.len > 0,
                    .select_all, .remove_bar, .split => clips.len > 0,
                    .select_pattern, .insert_bar => true,
                },
            });
            app.openDropdown(list);
        }
    }

    /// The tools' letters, Escape to deselect, Delete, and the arrows to move the selection
    /// (with Shift, by bars).
    pub fn keyboard(self: *Playlist, app: *App) void {
        const in = app.ui.input;
        // While the computer keyboard plays notes, its letters are notes.
        if (!in.ctrl and !in.alt and !app.typing) for (in.characters()) |c| for (tools) |tool| {
            if (c == tool.key() or c == std.ascii.toUpper(tool.key())) self.tool = tool;
        };
        if (self.drag != null) return;
        const clips = app.project.clips.items;
        if (in.escape) edits.selectAll(clips, false);
        if (in.delete) self.editItem(app, .delete);
        const arrow = in.arrow orelse return;
        const along: i64 = if (in.shift) bar_ticks else self.step();
        if (switch (arrow) {
            .left => shift(clips, -along, 0),
            .right => shift(clips, along, 0),
            .up => shift(clips, 0, -1),
            .down => shift(clips, 0, 1),
        }) app.dirty = true;
    }

    /// The editing shortcuts with Ctrl.
    pub fn command(self: *Playlist, app: *App, which: @import("../input.zig").Command) void {
        self.editItem(app, switch (which) {
            .select_all => .select_all,
            .cut => .cut,
            .copy => .copy,
            .paste => .paste,
            .duplicate => .duplicate,
            .split => .split,
            else => return,
        });
    }

    pub fn editItem(self: *Playlist, app: *App, item: EditItem) void {
        self.drag = null;
        const project = app.project;
        const clips = project.clips.items;
        // At the playhead's bar.
        const at = @as(u32, @intFromFloat(@max(0, app.tick))) / bar_ticks * bar_ticks;
        const changed = switch (item) {
            .select_all => blk: {
                edits.selectAll(clips, true);
                break :blk false;
            },
            .select_pattern => blk: {
                edits.selectPattern(clips, @intCast(project.current));
                break :blk false;
            },
            .copy, .cut => blk: {
                const count = edits.copy(app.gpa, &self.clipboard, clips) catch |err| {
                    app.fail("Can't copy: {s}", .{@errorName(err)});
                    break :blk false;
                };
                break :blk item == .cut and count > 0 and edits.deleteSelected(project);
            },
            .paste => edits.paste(project, self.clipboard.items, null) catch |err| blk: {
                app.fail("Can't paste: {s}", .{@errorName(err)});
                break :blk false;
            },
            .duplicate => edits.duplicate(project) catch |err| blk: {
                app.fail("Can't duplicate: {s}", .{@errorName(err)});
                break :blk false;
            },
            .delete => edits.deleteSelected(project),
            .make_unique => edits.makeUnique(project) catch |err| blk: {
                app.fail("Can't make a pattern: {s}", .{@errorName(err)});
                break :blk false;
            },
            .fit => edits.fit(project),
            .split => self.split(app, @intFromFloat(@max(0, app.tick))),
            .insert_bar => self.insertBar(app, at),
            .remove_bar => edits.removeBar(project, at),
        };
        if (changed) app.dirty = true;
    }

    fn split(self: *Playlist, app: *App, tick: u32) bool {
        _ = self;
        return edits.split(app.project, tick) catch |err| blk: {
            app.fail("Can't split: {s}", .{@errorName(err)});
            break :blk false;
        };
    }

    fn insertBar(self: *Playlist, app: *App, at: u32) bool {
        _ = self;
        return edits.insertBar(app.project, at) catch |err| blk: {
            app.fail("Can't insert a bar: {s}", .{@errorName(err)});
            break :blk false;
        };
    }

    /// The menu of a right click at `point` in the lanes: the clip's there, else the lane's.
    fn openMenu(self: *Playlist, app: *App, lanes: Rect, point: rl.Vector2) void {
        const project = app.project;
        const clips = project.clips.items;
        const tick = self.tickAt(lanes, point.x);
        const hit = self.clipAt(app, lanes, point) orelse {
            self.menu = .{ .tick = @min(snap.floor(tick, self.step()), max_ticks - 1), .track = self.trackAt(lanes, point.y) };
            var list: dropdown.List = .context(.playlist_lane, point);
            for (std.enums.values(LaneItem)) |item| list.add(switch (item) {
                .paste => "Paste here",
                .select_all => "Select all",
                .insert_bar => "Insert a bar here",
                .remove_bar => "Remove this bar",
            }, .{
                .hint = if (item == .select_all) "Ctrl+A" else "",
                .divided = item == .insert_bar,
                .enabled = switch (item) {
                    .paste => self.clipboard.items.len > 0,
                    .select_all, .remove_bar => clips.len > 0,
                    .insert_bar => true,
                },
            });
            return app.openDropdown(list);
        };
        // On a clip outside the selection, it alone is what the menu is about.
        if (!clips[hit].selected) {
            edits.selectAll(clips, false);
            clips[hit].selected = true;
        }
        const clip = clips[hit];
        if (clip.audio == null) app.selectPattern(clip.pattern);
        const at = self.sliceTick(app, tick);
        self.menu = .{ .tick = at, .track = clip.track, .clip = hit };
        var list: dropdown.List = .context(.playlist_clip, point);
        self.menu_count = 0;
        for (std.enums.values(ClipItem)) |item| {
            // Only what this kind of clip can do.
            if (clip.audio == null and (item == .reset_gain or item == .normalize or item == .reverse)) continue;
            self.menu_items[self.menu_count] = item;
            self.menu_count += 1;
            list.add(switch (item) {
                .cut => "Cut",
                .copy => "Copy",
                .duplicate => "Duplicate",
                .delete => "Delete",
                .mute => if (clip.muted) "Unmute" else "Mute",
                .split => "Split here",
                .make_unique => "Make unique",
                .fit => if (clip.audio != null) "Fit to its sample" else "Fit to its pattern",
                .reset_gain => "Gain to 0 dB",
                .normalize => "Normalize",
                .reverse => if (clip.reverse) "Play forwards" else "Reverse",
                .open => if (clip.audio != null) "Show its channel" else "Open in the piano roll",
            }, .{
                .hint = switch (item) {
                    .cut => "Ctrl+X",
                    .copy => "Ctrl+C",
                    .duplicate => "Ctrl+B",
                    .delete => "Del",
                    else => "",
                },
                .divided = item == .mute or item == .reset_gain or item == .open,
                .enabled = switch (item) {
                    .split => at > clip.start and at < clip.end(),
                    .reset_gain => clip.gain != 1,
                    else => true,
                },
            });
        }
        app.openDropdown(list);
    }

    fn clipItem(self: *Playlist, app: *App, item: ClipItem) void {
        const project = app.project;
        const clips = project.clips.items;
        const changed = switch (item) {
            .cut => return self.editItem(app, .cut),
            .copy => return self.editItem(app, .copy),
            .duplicate => return self.editItem(app, .duplicate),
            .delete => return self.editItem(app, .delete),
            .make_unique => return self.editItem(app, .make_unique),
            .fit => return self.editItem(app, .fit),
            .mute => blk: {
                if (self.menu.clip >= clips.len) return;
                const muted = !clips[self.menu.clip].muted;
                for (clips) |*clip| if (clip.selected) {
                    clip.muted = muted;
                };
                break :blk true;
            },
            .split => self.split(app, self.menu.tick),
            .reset_gain => blk: {
                var any = false;
                for (clips) |*clip| if (clip.selected and clip.audio != null and edits.setGain(clip, 0)) {
                    any = true;
                };
                break :blk any;
            },
            .normalize => edits.normalize(project),
            .reverse => if (self.menu.clip < clips.len) edits.reverse(project, !clips[self.menu.clip].reverse) else false,
            .open => {
                if (self.menu.clip >= clips.len) return;
                if (clips[self.menu.clip].audio) |slot| {
                    if (project.channelIn(slot)) |index| app.showChannel(index);
                } else app.openPiano(null);
                return;
            },
        };
        if (changed) app.dirty = true;
    }

    fn laneItem(self: *Playlist, app: *App, item: LaneItem) void {
        const project = app.project;
        const bar = self.menu.tick / bar_ticks * bar_ticks;
        const changed = switch (item) {
            .paste => edits.paste(project, self.clipboard.items, .{ .tick = self.menu.tick, .track = self.menu.track }) catch |err| blk: {
                app.fail("Can't paste: {s}", .{@errorName(err)});
                break :blk false;
            },
            .select_all => return self.editItem(app, .select_all),
            .insert_bar => self.insertBar(app, bar),
            .remove_bar => edits.removeBar(project, bar),
        };
        if (changed) app.dirty = true;
    }

    fn rulerItem(self: *Playlist, app: *App, item: RulerItem) void {
        const project = app.project;
        if (project.mode != .song) app.setMode(.song);
        const bar = self.menu.tick / bar_ticks * bar_ticks;
        switch (item) {
            .seek => return app.seek(@min(self.menu.tick, project.songLength() - 1)),
            .loop_bar => project.loop = .{ bar, bar + bar_ticks },
            .loop_selection => {
                var first: u32 = std.math.maxInt(u32);
                var end: u32 = 0;
                for (project.clips.items) |clip| if (clip.selected) {
                    first = @min(first, clip.start);
                    end = @max(end, clip.end());
                };
                if (end == 0) return;
                project.loop = .{ first, end };
            },
            .loop_all => project.loop = null,
        }
        app.dirty = true;
    }

    fn trackItem(self: *Playlist, app: *App, item: TrackItem) void {
        const project = app.project;
        const track = self.menu.track;
        switch (item) {
            .rename => {
                self.naming = track;
                self.name.set(project.track_names[track].get());
                app.ui.focus = .{ .kind = .track, .index = track };
                return;
            },
            .mute => project.muted_tracks[track] = !project.muted_tracks[track],
            .solo => project.soloTrack(track),
            .select => {
                for (project.clips.items) |*clip| clip.selected = clip.track == track;
                return;
            },
            .clear => {
                var i = project.clips.items.len;
                while (i > 0) {
                    i -= 1;
                    if (project.clips.items[i].track == track) project.removeClip(i);
                }
            },
        }
        app.dirty = true;
    }

    fn patternItem(self: *Playlist, app: *App, item: PatternItem) void {
        const project = app.project;
        const pattern = self.menu.pattern;
        if (pattern >= project.patterns.items.len) return;
        switch (item) {
            .open => {
                app.selectPattern(pattern);
                app.openPiano(null);
            },
            .rename => {
                self.naming_pattern = pattern;
                self.name.set(project.patterns.items[pattern].name.get());
                app.ui.focus = .{ .kind = .pattern_name, .index = @intCast(pattern) };
            },
            .color => app.pickColor(.{ .pattern = pattern }),
            .duplicate => {
                const copied = project.copyPattern(pattern) catch |err| return app.fail("Can't make a pattern: {s}", .{@errorName(err)});
                project.current = copied;
                app.dirty = true;
            },
            .select => edits.selectPattern(project.clips.items, @intCast(pattern)),
            .delete => if (project.removePattern(pattern)) {
                app.dirty = true;
            },
        }
    }

    /// The wheel scrolls tracks; with Shift, time; with Ctrl it zooms around the mouse: in time
    /// over the lanes and the ruler, in the tracks' height over their headers.
    fn scrolling(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const in = ui.input;
        const over_time = ui.over(layout.lanes) or ui.over(layout.ruler);
        if (over_time or ui.over(layout.headers)) {
            if (in.ctrl and !over_time) {
                const track = (in.mouse.y - layout.lanes.y + self.scroll_y) / self.track_height;
                self.track_height = std.math.clamp(
                    self.track_height * std.math.pow(f32, theme.feel.zoom_per_notch, in.wheel),
                    metrics.track_min,
                    metrics.track_max,
                );
                self.scroll_y = track * self.track_height - (in.mouse.y - layout.lanes.y);
            } else if (in.ctrl and over_time) {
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
                self.scroll_y -= in.wheel * self.track_height;
            }
            self.scroll_x -= in.wheel_x * self.bar_width;
        }
        if (ui.over(layout.patterns)) self.patterns_scroll -= in.wheel * metrics.pattern_height;
        const patterns_height = @as(f32, @floatFromInt(app.project.patterns.items.len)) * metrics.pattern_height;
        self.patterns_scroll = std.math.clamp(self.patterns_scroll, 0, @max(0, patterns_height - layout.patterns.height));
        self.scroll_y = std.math.clamp(self.scroll_y, 0, @max(0, max_tracks * self.track_height - layout.lanes.height));
        // Room to place something a few bars past the end.
        const longest = (@as(f32, @floatFromInt(app.project.songLength() / bar_ticks)) + 32) * self.bar_width;
        self.scroll_x = std.math.clamp(self.scroll_x, 0, @max(0, longest - layout.lanes.width));
        // In the margin below and beside the lanes.
        scrollbar.frame(ui, .{ .kind = .scroll, .index = 0 }, scrollbar.outside(layout.lanes, .bottom), &self.scroll_x, layout.lanes.width, longest);
        scrollbar.frame(ui, .{ .kind = .scroll, .index = 1 }, scrollbar.outside(layout.lanes, .right), &self.scroll_y, layout.lanes.height, max_tracks * self.track_height);
        scrollbar.frame(ui, .{ .kind = .scroll, .index = 2 }, scrollbar.outside(layout.patterns, .right), &self.patterns_scroll, layout.patterns.height, patterns_height);
    }

    /// The patterns, each with its colour and how many clips play it. A click makes it the
    /// current one, what the pencil places; a double click opens it in the piano roll.
    fn patternList(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        ui.pushClip(layout.patterns);
        defer ui.popClip();
        if (self.naming_pattern) |i| if (i >= app.project.patterns.items.len or !ui.focus.eql(.{ .kind = .pattern_name, .index = @intCast(i) })) {
            self.naming_pattern = null;
        };
        for (0..app.project.patterns.items.len) |i| {
            const row = layout.pattern(i, self.patterns_scroll);
            if (row.y > layout.patterns.y + layout.patterns.height or row.y + row.height < layout.patterns.y) continue;
            if (ui.pressed(row)) {
                app.selectPattern(i);
                if (ui.doubleClick(.{ .kind = .track, .index = @intCast(i + max_tracks) })) app.openPiano(null);
            }
            if (ui.input.right_pressed and ui.over(row)) {
                app.selectPattern(i);
                self.menu = .{ .pattern = i };
                var uses: usize = 0;
                for (app.project.clips.items) |clip| uses += @intFromBool(clip.audio == null and clip.pattern == i);
                var list: dropdown.List = .context(.playlist_pattern, ui.input.mouse);
                for (std.enums.values(PatternItem)) |item| list.add(switch (item) {
                    .open => "Open in the piano roll",
                    .rename => "Rename",
                    .color => "Colour\u{2026}",
                    .duplicate => "Duplicate",
                    .select => "Select its clips",
                    .delete => "Delete",
                }, .{
                    .divided = item == .delete,
                    .enabled = switch (item) {
                        .select => uses > 0,
                        .delete => app.project.patterns.items.len > 1,
                        else => true,
                    },
                });
                app.openDropdown(list);
            }
            const current = i == app.project.current;
            if (current) {
                paint.rounded(row, theme.radius.control, theme.color.raised);
            } else if (ui.over(row)) {
                paint.rounded(row, theme.radius.control, theme.color.hover);
            }
            const square = metrics.swatch;
            paint.rounded(.{ .x = row.x + theme.space.s, .y = row.y + (row.height - square) / 2, .width = square, .height = square }, theme.radius.small, theme.patternColor(app.project.patternHue(i)));
            const inner: Rect = .{ .x = row.x + 2 * theme.space.s + square, .y = row.y, .width = row.width - 3 * theme.space.s - square, .height = row.height };
            var buffer: [32]u8 = undefined;
            if (self.naming_pattern != null and self.naming_pattern.? == i) {
                if (self.name.frame(ui, .{ .kind = .pattern_name, .index = @intCast(i) }, paint.inset(row, 2), "Pattern name")) {
                    app.project.patterns.items[i].name.set(self.name.text());
                    app.touch();
                }
                continue;
            }
            ui.fonts.drawIn(if (current) .strong else .body, app.project.patternName(i, &buffer), inner, if (current) theme.color.text else theme.color.soft, .left);
            var uses: usize = 0;
            for (app.project.clips.items) |clip| uses += @intFromBool(clip.audio == null and clip.pattern == i);
            if (uses > 0) ui.fonts.drawIn(.label, text.format(&buffer, "{d}\u{d7}", .{uses}), inner, theme.color.soft, .right);
            if (ui.over(row)) ui.tooltip("Click: the pencil places it. Double-click: its notes. Right click: more", .{});
        }
    }

    /// Pressing and dragging along the ruler moves the song's playhead.
    fn seeking(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        if (ui.over(layout.ruler) and ui.active.kind == .none) ui.tooltip("Drag: the playhead. Ctrl+drag: play a part round, Ctrl+click: all of it again", .{});
        if (ui.input.right_pressed and ui.over(layout.ruler)) {
            self.menu = .{ .tick = @min(snap.floor(self.tickAt(layout.lanes, ui.input.mouse.x), self.step()), max_ticks - 1) };
            var list: dropdown.List = .context(.playlist_ruler, ui.input.mouse);
            for (std.enums.values(RulerItem)) |item| list.add(switch (item) {
                .seek => "Playhead here",
                .loop_bar => "Loop this bar",
                .loop_selection => "Loop the selected clips",
                .loop_all => "Play all of it",
            }, .{
                .divided = item == .loop_bar,
                .enabled = switch (item) {
                    .loop_selection => edits.anySelected(app.project.clips.items),
                    .loop_all => app.project.loop != null,
                    else => true,
                },
            });
            app.openDropdown(list);
        }
        if (ui.pressed(layout.ruler)) {
            if (app.project.mode != .song) app.setMode(.song);
            // With Ctrl, the part of the song that plays round: from here to where it is let go.
            ui.active = .{ .kind = .ruler, .index = if (ui.input.ctrl) loop_drag else 0 };
            ui.grab = ui.input.mouse;
            ui.grab_value = if (ui.input.ctrl) @floatFromInt(snap.round(self.tickAt(layout.lanes, ui.input.mouse.x), self.step())) else -1;
        }
        if (ui.active.eql(.{ .kind = .ruler, .index = loop_drag })) {
            const from: u32 = @intFromFloat(ui.grab_value);
            const to = @min(snap.round(self.tickAt(layout.lanes, ui.input.mouse.x), self.step()), max_ticks);
            const moved = @abs(ui.input.mouse.x - ui.grab.x) > theme.feel.drag_threshold;
            const part: ?[2]u32 = if (moved and to != from) .{ @min(from, to), @max(from, to) } else if (ui.input.left_released) null else app.project.loop;
            if (!std.meta.eql(part, app.project.loop) and (moved or ui.input.left_released)) {
                app.project.loop = part;
                app.dirty = true;
            }
            return;
        }
        if (ui.active.kind != .ruler or !ui.input.left_down) return;
        const last = app.project.songLength() - 1;
        const tick = @min(snap.floor(self.tickAt(layout.lanes, ui.input.mouse.x), self.step()), last);
        // Only when it moves: holding still mustn't pin the playhead while playing.
        if (@as(f64, @floatFromInt(tick)) != ui.grab_value) {
            ui.grab_value = @floatFromInt(tick);
            app.seek(tick);
        }
    }

    /// The tracks' headers: a light that mutes, and a name a double click changes.
    fn tracks(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        ui.pushClip(layout.headers);
        defer ui.popClip();
        if (self.naming) |track| if (!ui.focus.eql(.{ .kind = .track, .index = track })) {
            self.naming = null;
        };
        for (0..max_tracks) |track| {
            const parts = self.header(layout, track);
            if (parts.light.y + parts.light.height < layout.headers.y or parts.light.y > layout.headers.y + layout.headers.height) continue;
            const muted = &app.project.muted_tracks[track];
            if (mute.light(ui, parts.light, !muted.*)) {
                muted.* = !muted.*;
                app.dirty = true;
            }
            // Right click on the light solos, and again brings the others back; on the name it
            // opens the track's menu.
            if (ui.input.right_pressed and ui.over(parts.light)) {
                app.project.soloTrack(track);
                app.dirty = true;
            }
            if (ui.input.right_pressed and ui.over(parts.name)) {
                self.menu = .{ .track = @intCast(track) };
                var on_it: usize = 0;
                for (app.project.clips.items) |clip| on_it += @intFromBool(clip.track == track);
                var list: dropdown.List = .context(.playlist_track, ui.input.mouse);
                for (std.enums.values(TrackItem)) |item| list.add(switch (item) {
                    .rename => "Rename",
                    .mute => if (muted.*) "Unmute" else "Mute",
                    .solo => "Solo",
                    .select => "Select its clips",
                    .clear => "Delete its clips",
                }, .{ .divided = item == .select, .enabled = item != .select and item != .clear or on_it > 0 });
                app.openDropdown(list);
            }
            const name = &app.project.track_names[track];
            if (ui.over(parts.light)) ui.tooltip("Click to {s}, right click to solo", .{if (muted.*) "unmute" else "mute"});
            if (self.naming != null and self.naming.? == track) {
                const id: @import("../ui.zig").Id = .{ .kind = .track, .index = @intCast(track) };
                if (self.name.frame(ui, id, parts.name, "Track name")) {
                    name.set(self.name.text());
                    app.touch();
                }
                continue;
            }
            if (ui.pressed(parts.name) and ui.doubleClick(.{ .kind = .track, .index = @intCast(track) })) {
                self.naming = @intCast(track);
                self.name.set(name.get());
                ui.focus = .{ .kind = .track, .index = @intCast(track) };
            }
            if (ui.over(parts.name)) ui.tooltip("Double-click to name it, right click for more", .{});
            var buffer: [32]u8 = undefined;
            const shown = if (name.len > 0) name.get() else text.format(&buffer, "Track {d}", .{track + 1});
            const color = if (muted.*) theme.color.hover else if (name.len > 0) theme.color.text else theme.color.soft;
            ui.fonts.drawIn(.body, shown, paint.inset(parts.name, theme.space.xs), color, .left);
        }
    }

    fn edit(self: *Playlist, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const lanes = layout.lanes;
        const mouse = ui.input.mouse;
        const project = app.project;
        const grid = self.step();

        if (!ui.input.left_down and !ui.input.right_down) {
            if (self.drag) |drag| if (drag == .box) self.selectBox(app, lanes, drag.box.from, drag.box.add);
            self.drag = null;
        }

        // Right, with any tool: a click opens a menu, a drag erases.
        if (ui.input.right_pressed and ui.over(lanes)) {
            self.context = mouse;
            ui.active = .{ .kind = .clip };
        }
        if (self.context) |from| {
            if (!ui.input.right_down) {
                self.context = null;
                return self.openMenu(app, lanes, from);
            }
            if (@max(@abs(mouse.x - from.x), @abs(mouse.y - from.y)) > theme.feel.drag_threshold) {
                self.context = null;
                self.drag = .{ .stroke = .erase };
                // What the press was on goes too.
                if (self.clipAt(app, lanes, from)) |i| {
                    project.removeClip(i);
                    app.dirty = true;
                }
            }
        }

        const on_gain = self.fades(app, lanes) or self.gain(app, lanes);
        if (!on_gain and self.drag == null and ui.over(lanes) and self.grabs()) {
            if (self.clipAt(app, lanes, mouse)) |i| {
                if (self.edgeAt(self.clipRect(lanes, project.clips.items[i]), mouse.x) != null) ui.cursor = .horizontal;
            }
        }
        if (self.drag) |drag| if (drag == .resize) {
            ui.cursor = .horizontal;
        };
        if (ui.cursor == .arrow and ui.over(lanes)) ui.cursor = self.tool.cursor();

        if (!on_gain and ui.pressed(lanes)) {
            const tick = self.tickAt(lanes, mouse.x);
            const hit = self.clipAt(app, lanes, mouse);
            if (hit) |i| if (project.clips.items[i].audio == null) {
                app.selectPattern(project.clips.items[i].pattern);
                if (ui.doubleClick(.{ .kind = .clip, .index = @intCast(i) })) {
                    app.openPiano(null);
                    return;
                }
            };
            ui.active = .{ .kind = .clip };
            switch (self.tool) {
                .draw, .paint, .select => if (hit) |i| self.grab(app, lanes, i, tick) else switch (self.tool) {
                    .select => {
                        if (!ui.input.shift) edits.selectAll(project.clips.items, false);
                        self.drag = .{ .box = .{ .from = mouse, .add = ui.input.shift } };
                    },
                    else => {
                        edits.selectAll(project.clips.items, false);
                        const placed = self.place(app, lanes, tick, mouse.y) orelse return;
                        const clip = project.clips.items[placed];
                        self.drag = if (self.tool == .paint)
                            .{ .paint = .{ .next = clip.end(), .track = clip.track } }
                        else
                            .{ .move = .{ .clip = placed, .group = false, .offset = tick - @as(f64, @floatFromInt(clip.start)) } };
                    },
                },
                .slice => if (hit) |i| {
                    const clip = project.clips.items[i];
                    if (edits.slice(project, clip.track, self.sliceTick(app, tick)) catch false) app.dirty = true;
                },
                .erase => self.drag = .{ .stroke = .erase },
                .mute => self.drag = .{ .stroke = if (hit) |i| (if (project.clips.items[i].muted) .unmute else .mute) else .mute },
                // Only the piano roll's.
                .play => {},
            }
        }

        const drag = self.drag orelse return;
        if (ui.active.kind != .clip) return;
        const tick = self.tickAt(lanes, mouse.x);
        switch (drag) {
            .move => |move| if (move.clip < project.clips.items.len) {
                const clip = project.clips.items[move.clip];
                const wanted = tick - move.offset;
                var ticks: i64 = 0;
                if (@abs(wanted - @as(f64, @floatFromInt(clip.start))) >= @as(f64, @floatFromInt(grid)) / 2) {
                    ticks = @as(i64, snap.round(@max(0, wanted), grid)) - clip.start;
                }
                const tracks_moved = @as(i32, self.trackAt(lanes, mouse.y)) - clip.track;
                const moved = if (move.group)
                    shift(project.clips.items, ticks, tracks_moved)
                else
                    shiftOne(&project.clips.items[move.clip], ticks, tracks_moved);
                if (moved) app.dirty = true;
            },
            .resize => |resize| if (resize.clip < project.clips.items.len) {
                const clip = &project.clips.items[resize.clip];
                if (resize.edge == .start) {
                    const by = @as(i64, snap.round(tick, grid)) - clip.start;
                    if (by != 0) for (0..project.clips.items.len) |k| {
                        if (k != resize.clip and !(resize.group and project.clips.items[k].selected)) continue;
                        if (edits.trimStart(project, k, by, grid)) app.dirty = true;
                    };
                    return;
                }
                const length = std.math.clamp(snap.round(tick, grid) -| clip.start, grid, max_ticks - clip.start);
                const by = @as(i64, length) - clip.length;
                if (by != 0) {
                    for (project.clips.items, 0..) |*other, k| {
                        if (k != resize.clip and !(resize.group and other.selected)) continue;
                        var longest: i64 = max_ticks - other.start;
                        // An audio clip goes no further than its sample.
                        if (other.audio) |slot| if (project.audioLength(slot)) |whole| {
                            longest = @min(longest, @as(i64, whole) - other.offset);
                        };
                        const grown = std.math.clamp(@as(i64, other.length) + by, @min(grid, longest), @max(1, longest));
                        other.length = @intCast(grown);
                        edits.fitFades(other);
                    }
                    app.dirty = true;
                }
            },
            .paint => |row| {
                const length = project.currentPattern().length();
                var next = row.next;
                while (@as(f64, @floatFromInt(next)) <= tick and next + length <= max_ticks) : (next += length) {
                    _ = project.addClip(.{ .pattern = @intCast(project.current), .track = row.track, .start = next, .length = length }) catch break;
                    app.dirty = true;
                }
                self.drag = .{ .paint = .{ .next = next, .track = row.track } };
            },
            .box => {},
            .stroke => |stroke| {
                var i = project.clips.items.len;
                while (i > 0) {
                    i -= 1;
                    const clip = &project.clips.items[i];
                    if (!ui.stroked(paint.intersect(lanes, self.clipRect(lanes, clip.*)))) continue;
                    switch (stroke) {
                        .erase => project.removeClip(i),
                        .mute, .unmute => {
                            if (clip.muted == (stroke == .mute)) continue;
                            clip.muted = stroke == .mute;
                        },
                    }
                    app.dirty = true;
                }
            },
        }
    }

    /// A press on clip `i`: its right edge stretches it, the rest moves it; the selection goes
    /// with it if it is part of it.
    fn grab(self: *Playlist, app: *App, lanes: Rect, i: usize, tick: f64) void {
        const ui = &app.ui;
        const clips = app.project.clips.items;
        if (!clips[i].selected) {
            if (!ui.input.shift) edits.selectAll(clips, false);
            if (self.tool == .select or ui.input.shift) clips[i].selected = true;
        }
        const clip = clips[i];
        self.drag = if (self.edgeAt(self.clipRect(lanes, clip), ui.input.mouse.x)) |edge|
            .{ .resize = .{ .clip = i, .group = clip.selected, .edge = if (edge == .start) .start else .end } }
        else
            .{ .move = .{ .clip = i, .group = clip.selected, .offset = tick - @as(f64, @floatFromInt(clip.start)) } };
    }

    /// Whether the tool takes hold of clips: moves them and drags their ends.
    fn grabs(self: *const Playlist) bool {
        return self.tool == .draw or self.tool == .paint or self.tool == .select;
    }

    /// Which end of a clip drawn in `area` a press at `x` drags, if either.
    fn edgeAt(self: *const Playlist, area: Rect, x: f32) ?enum { start, end } {
        _ = self;
        const edge = @min(metrics.resize_edge, area.width / 3);
        if (x >= area.x + area.width - edge) return .end;
        if (x <= area.x + edge) return .start;
        return null;
    }

    /// Where a cut at `tick` lands: on the snap, or with Alt held right there.
    fn sliceTick(self: *const Playlist, app: *const App, tick: f64) u32 {
        return if (app.ui.input.alt) @intFromFloat(@round(tick)) else snap.round(tick, self.step());
    }

    /// The name of what a clip plays, as its title shows it.
    fn clipName(app: *const App, clip: Clip, buffer: []u8) [:0]const u8 {
        if (clip.audio) |slot| if (app.project.channelIn(slot)) |index| return app.project.channels.items[index].name;
        return app.project.patternName(clip.pattern, buffer);
    }

    /// Where a clip's title starts: at its left end, or at the lanes' if that is out of view.
    fn titleX(lanes: Rect, area: Rect) f32 {
        return @max(area.x, lanes.x) + theme.space.xs + 2;
    }

    /// Where an audio clip's gain is: at the right end of its title, as far as that is in view.
    /// Null on a clip too small to show it.
    pub fn gainTag(self: *const Playlist, app: *const App, lanes: Rect, clip: Clip) ?Rect {
        _ = app;
        if (clip.audio == null) return null;
        const area = self.clipRect(lanes, clip);
        const left = @max(area.x, lanes.x);
        var right = @min(area.x + area.width, lanes.x + lanes.width) - theme.space.xs;
        if (clip.muted) right -= metrics.clip_title;
        if (right - left < metrics.gain_width + theme.space.xs or area.height < metrics.clip_title + 2) return null;
        return .{ .x = right - metrics.gain_width, .y = area.y + 1, .width = metrics.gain_width, .height = metrics.clip_title };
    }

    /// Where the grip that sets one of an audio clip's fades is: at the top of its waveform, as
    /// far in from its end as the fade is long. Null on a clip too small for it.
    pub fn fadeHandle(self: *const Playlist, lanes: Rect, clip: Clip, which: edits.Fade) ?Rect {
        if (clip.audio == null) return null;
        const area = self.clipRect(lanes, clip);
        const size = metrics.fade_handle;
        if (area.width < 3 * size or area.height < metrics.clip_title + metrics.fade_grip + 4) return null;
        const ticks: f32 = @floatFromInt(if (which == .in) clip.fade_in else clip.fade_out);
        const along = ticks / bar_ticks * self.bar_width;
        const x = if (which == .in) area.x + along - size / 2.0 else area.x + area.width - along - size / 2.0;
        return .{ .x = std.math.clamp(x, area.x, area.x + area.width - size), .y = area.y + metrics.clip_title + 1, .width = size, .height = size };
    }

    /// An audio clip's fades, dragged sideways by their squares; the selection's with it if the
    /// clip is part of it. Returns whether the mouse is theirs.
    fn fades(self: *Playlist, app: *App, lanes: Rect) bool {
        const ui = &app.ui;
        const clips = app.project.clips.items;
        const held = ui.active.kind == .clip_fade_in or ui.active.kind == .clip_fade_out;
        if (!self.grabs() or (self.drag != null and !held)) return false;
        const i: usize = if (held) ui.active.index else self.clipAt(app, lanes, ui.input.mouse) orelse return false;
        if (i >= clips.len) return false;
        for ([_]edits.Fade{ .in, .out }) |which| {
            const id: @import("../ui.zig").Id = .{ .kind = if (which == .in) .clip_fade_in else .clip_fade_out, .index = @intCast(i) };
            const handle = self.fadeHandle(lanes, clips[i], which) orelse continue;
            const now = if (which == .in) clips[i].fade_in else clips[i].fade_out;
            if (!held and ui.over(lanes) and ui.pressed(handle)) {
                if (ui.doubleClick(id)) {
                    if (edits.setFade(clips, i, which, 0)) app.dirty = true;
                } else {
                    ui.active = id;
                    ui.grab = ui.input.mouse;
                    ui.grab_value = @floatFromInt(now);
                }
            } else if (ui.active.eql(id) and ui.input.left_down) {
                const moved = (ui.input.mouse.x - ui.grab.x) / self.bar_width * bar_ticks;
                const wanted = ui.grab_value + if (which == .in) moved else -moved;
                if (edits.setFade(clips, i, which, @intFromFloat(std.math.clamp(wanted, 0, max_ticks)))) app.dirty = true;
            } else if (held or !(ui.over(lanes) and ui.over(handle))) continue;
            ui.cursor = .horizontal;
            const ticks: f64 = @floatFromInt(if (which == .in) clips[i].fade_in else clips[i].fade_out);
            ui.tooltip("Fade {s}: {d:.2} s. Drag sideways, double-click for none", .{ @tagName(which), ticks * 60 / (app.project.bpm * ppq) });
            return true;
        }
        return false;
    }

    /// How much of an audio clip sounds at `tick` of the song, by its fades.
    fn fadeAt(clip: Clip, tick: f64) f32 {
        const into = tick - @as(f64, @floatFromInt(clip.start));
        const left = @as(f64, @floatFromInt(clip.length)) - into;
        var level: f64 = 1;
        if (into < @as(f64, @floatFromInt(clip.fade_in))) level = @max(0, into) / @as(f64, @floatFromInt(clip.fade_in));
        if (left < @as(f64, @floatFromInt(clip.fade_out))) level *= @max(0, left) / @as(f64, @floatFromInt(clip.fade_out));
        return @floatCast(level);
    }

    /// The fades of an audio clip over its waveform in `area`: what a fade takes away is shaded
    /// off, above and below the level it leaves, and under the mouse each has a grip to set it.
    fn drawFades(self: *const Playlist, app: *App, lanes: Rect, n: usize, clip: Clip, area: Rect, color: rl.Color) void {
        const ui = &app.ui;
        const top = area.y;
        const bottom = area.y + area.height;
        const middle = area.y + area.height / 2;
        const shade = paint.faded(theme.color.widget, theme.opacity.fade_shade);
        const edge = paint.faded(color, theme.opacity.fade_edge);
        for ([_]edits.Fade{ .in, .out }) |which| {
            const ticks = if (which == .in) clip.fade_in else clip.fade_out;
            if (ticks == 0) continue;
            // From silence at the clip's end to the whole of it where the fade stops.
            const silent = self.xOf(lanes, @floatFromInt(if (which == .in) clip.start else clip.end()));
            const full = self.xOf(lanes, @floatFromInt(if (which == .in) clip.start + ticks else clip.end() - ticks));
            for ([_]f32{ top, bottom }) |side| {
                paint.triangle(.{ .x = silent, .y = middle }, .{ .x = silent, .y = side }, .{ .x = full, .y = side }, shade);
                paint.line(.{ .x = silent, .y = middle }, .{ .x = full, .y = side }, metrics.fade_line, edge);
            }
        }
        const held_in = ui.active.eql(.{ .kind = .clip_fade_in, .index = @intCast(n) });
        const held_out = ui.active.eql(.{ .kind = .clip_fade_out, .index = @intCast(n) });
        const on_clip = self.grabs() and ui.active.kind == .none and ui.over(self.clipRect(lanes, clip));
        if (!on_clip and !held_in and !held_out) return;
        for ([_]edits.Fade{ .in, .out }, [_]bool{ held_in, held_out }) |which, held| {
            const handle = self.fadeHandle(lanes, clip, which) orelse continue;
            const lit = held or (on_clip and ui.over(handle));
            const grip = paint.centred(handle, metrics.fade_grip, metrics.fade_grip);
            paint.rounded(grip, theme.radius.grip, if (lit) theme.color.accent else theme.color.widget);
            paint.outline(grip, theme.radius.grip, 1, if (lit) theme.color.accent else color);
        }
    }

    /// An audio clip's gain, dragged up and down on its tag; the selection's with it if the clip
    /// is part of it. Returns whether the mouse is its.
    fn gain(self: *Playlist, app: *App, lanes: Rect) bool {
        const ui = &app.ui;
        const clips = app.project.clips.items;
        if (!self.grabs() or (self.drag != null and ui.active.kind != .clip_gain)) return false;
        const i: usize = if (ui.active.kind == .clip_gain) ui.active.index else self.clipAt(app, lanes, ui.input.mouse) orelse return false;
        if (i >= clips.len) return false;
        const tag = self.gainTag(app, lanes, clips[i]) orelse return false;
        const id: @import("../ui.zig").Id = .{ .kind = .clip_gain, .index = @intCast(i) };
        if (!ui.active.eql(id) and !(ui.over(lanes) and ui.over(tag))) return false;
        const db: f64 = edits.decibels(clips[i].gain);
        if (ui.drag(id, tag, db, .{
            .min = edits.decibels(core.project.min_clip_gain),
            .max = edits.decibels(core.project.max_clip_gain),
            .default = 0,
            .per_pixel = theme.feel.gain_per_pixel,
            .per_notch = 0,
            .step = 0.1,
        })) |new| {
            const changed = if (clips[i].selected)
                edits.changeGain(clips, @floatCast(new - db))
            else
                edits.setGain(&clips[i], @floatCast(new));
            if (changed) app.dirty = true;
        }
        ui.cursor = .vertical;
        ui.tooltip("Clip gain: {d:.1} dB. Drag up or down, double-click for 0 dB", .{edits.decibels(clips[i].gain)});
        return true;
    }

    /// Places the current pattern at `tick` on the snap, on the track at `y`. Returns its index.
    fn place(self: *Playlist, app: *App, lanes: Rect, tick: f64, y: f32) ?usize {
        const project = app.project;
        const length = project.currentPattern().length();
        const clip: Clip = .{
            .pattern = @intCast(project.current),
            .track = self.trackAt(lanes, y),
            .start = @min(snap.floor(tick, self.step()), max_ticks - length),
            .length = length,
        };
        const i = project.addClip(clip) catch |err| {
            app.fail("Can't add a clip: {s}", .{@errorName(err)});
            return null;
        };
        app.dirty = true;
        // A double click here opens the piano roll, as on any clip.
        _ = app.ui.doubleClick(.{ .kind = .clip, .index = @intCast(i) });
        return i;
    }

    /// Selects what the box from `from` to the mouse touches; without `add`, only that.
    fn selectBox(self: *const Playlist, app: *App, lanes: Rect, from: rl.Vector2, add: bool) void {
        const box = boxRect(from, app.ui.input.mouse);
        for (app.project.clips.items) |*clip| {
            const touched = paint.intersect(box, self.clipRect(lanes, clip.*));
            const in = touched.width > 0 and touched.height > 0;
            if (in) clip.selected = true else if (!add) clip.selected = false;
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

        // Every other group of four bars a shade lighter; bar numbers, and the grid. Zoomed out,
        // only every 4th, 16th, ... bar has a line and a number.
        const grid: Rect = .{ .x = lanes.x, .y = layout.ruler.y, .width = lanes.width, .height = lanes.y + lanes.height - layout.ruler.y };
        ui.pushClip(grid);
        const every = spacing(self.bar_width, metrics.numbered_min);
        const lined = spacing(self.bar_width, metrics.line_min);
        const strong_every = @max(4, lined * 4);
        const beats = self.bar_width >= metrics.beats_min;
        var bar: u32 = @intFromFloat(self.tickAt(lanes, lanes.x) / bar_ticks);
        bar -= bar % lined;
        while (true) : (bar += lined) {
            const x = @round(self.xOf(lanes, @floatFromInt(bar * bar_ticks)));
            if (x > right) break;
            if ((bar / strong_every) % 2 == 1) paint.fill(.{ .x = x, .y = lanes.y, .width = self.bar_width * @as(f32, @floatFromInt(lined)), .height = lanes.height }, paint.faded(theme.color.text, theme.opacity.lane));
            if (beats) for (1..4) |b| {
                const at = @round(x + self.bar_width * @as(f32, @floatFromInt(b)) / 4);
                paint.fill(.{ .x = at, .y = lanes.y, .width = 1, .height = lanes.height }, paint.faded(theme.color.line, theme.opacity.faint));
            };
            const strong = bar % strong_every == 0;
            paint.fill(.{ .x = x, .y = lanes.y, .width = 1, .height = lanes.height }, if (strong) theme.color.hover else theme.color.line);
            if (bar % every != 0) continue;
            var buffer: [12]u8 = undefined;
            ui.fonts.draw(if (strong) .strong else .caption, text.format(&buffer, "{d}", .{bar + 1}), x + theme.space.xs, layout.ruler.y + theme.space.xs, if (strong) theme.color.text else theme.color.soft);
        }
        ui.popClip();

        ui.pushClip(lanes);
        for (0..max_tracks + 1) |track| {
            const row = self.trackRect(lanes, track);
            paint.fill(.{ .x = lanes.x, .y = row.y, .width = lanes.width, .height = 1 }, theme.color.line);
        }
        for (app.project.clips.items, 0..) |clip, n| self.drawClip(app, lanes, n, clip);
        self.drawLanding(app, lanes);
        self.drawSlice(app, lanes);
        if (self.drag) |drag| if (drag == .box) {
            const box = boxRect(drag.box.from, ui.input.mouse);
            paint.fill(box, paint.faded(theme.color.accent, theme.opacity.box));
            paint.outline(box, 0, 1, paint.faded(theme.color.accent, theme.opacity.box_edge));
        };
        ui.popClip();

        if (app.project.loop) |part| {
            // What plays round: marked along the ruler, the rest of the lanes dimmed.
            const from = std.math.clamp(self.xOf(lanes, @floatFromInt(part[0])), lanes.x, right);
            const to = std.math.clamp(self.xOf(lanes, @floatFromInt(part[1])), lanes.x, right);
            const dim = paint.faded(theme.color.widget, theme.opacity.loop_dim);
            paint.fill(.{ .x = lanes.x, .y = lanes.y, .width = from - lanes.x, .height = lanes.height }, dim);
            paint.fill(.{ .x = to, .y = lanes.y, .width = right - to, .height = lanes.height }, dim);
            paint.fill(.{ .x = from, .y = lanes.y - metrics.loop_bar, .width = to - from, .height = metrics.loop_bar }, theme.color.accent);
        }
        if (app.project.mode != .song) return;
        const x = self.xOf(lanes, app.tick);
        if (x < lanes.x or x > right) return;
        paint.fill(.{ .x = x, .y = layout.ruler.y + theme.space.m, .width = metrics.playhead, .height = grid.height - theme.space.m }, theme.color.accent);
        paint.circle(x + metrics.playhead / 2.0, layout.ruler.y + theme.space.m, metrics.playhead_dot, theme.color.accent);
    }

    /// With the slice tool over a clip: the line it would be cut along.
    fn drawSlice(self: *const Playlist, app: *App, lanes: Rect) void {
        const ui = &app.ui;
        if (self.tool != .slice or self.drag != null or !ui.over(lanes)) return;
        const hit = self.clipAt(app, lanes, ui.input.mouse) orelse return;
        const clip = app.project.clips.items[hit];
        const at = self.sliceTick(app, self.tickAt(lanes, ui.input.mouse.x));
        if (at <= clip.start or at >= clip.end()) return;
        const row = self.trackRect(lanes, clip.track);
        paint.fill(.{ .x = @round(self.xOf(lanes, @floatFromInt(at))), .y = row.y, .width = metrics.slice_line, .height = row.height }, theme.color.accent);
        ui.tooltip("Cuts on the snap; hold Alt to cut right here", .{});
    }

    /// Where a file being dragged from the browser would land: as long as its sample if a
    /// channel has it already, else a bar, which it grows to once loaded.
    fn drawLanding(self: *const Playlist, app: *App, lanes: Rect) void {
        const path = app.browser.draggedPath() orelse return;
        const mouse = app.ui.input.mouse;
        if (!app.ui.over(lanes)) return;
        const at = self.landing(lanes, mouse);
        var length: u32 = bar_ticks;
        for (app.project.channels.items) |channel| {
            if (channel.plugin != null or !std.mem.eql(u8, channel.path, path)) continue;
            if (channel.sample) |sample| length = app.project.ticksOf(sample);
        }
        const area = self.clipRect(lanes, .{ .pattern = 0, .track = at.track, .start = at.start, .length = @min(length, max_ticks - at.start) });
        paint.rounded(area, theme.radius.small, paint.faded(theme.color.accent, theme.opacity.box));
        paint.outline(area, theme.radius.small, 1, paint.faded(theme.color.accent, theme.opacity.box_edge));
    }

    /// A clip: tinted in its pattern's (or channel's) colour, its name and notes (or waveform)
    /// in the colour itself. A muted one, or one on a muted track, fades; a selected one is
    /// ringed.
    fn drawClip(self: *const Playlist, app: *App, lanes: Rect, n: usize, clip: Clip) void {
        const ui = &app.ui;
        const area = self.clipRect(lanes, clip);
        if (area.x > lanes.x + lanes.width or area.x + area.width < lanes.x) return;
        if (area.y > lanes.y + lanes.height or area.y + area.height < lanes.y) return;
        const quiet = clip.muted or app.project.muted_tracks[clip.track];
        const channel: ?*const core.project.Channel = if (clip.audio) |slot|
            if (app.project.channelIn(slot)) |index| &app.project.channels.items[index] else return
        else
            null;
        var color = if (clip.audio) |slot| theme.channelColor(app.project.channelHue(slot)) else theme.patternColor(app.project.patternHue(clip.pattern));
        if (quiet) color = paint.faded(color, theme.opacity.muted);
        paint.rounded(area, theme.radius.small, theme.color.widget);
        paint.rounded(area, theme.radius.small, paint.faded(color, if (quiet) theme.opacity.box else theme.opacity.tint));
        if (clip.selected) paint.outline(area, theme.radius.small, metrics.selected_ring, theme.color.accent);

        ui.pushClip(area);
        defer ui.popClip();
        var buffer: [160]u8 = undefined;
        // The title stays in view on a clip that begins out of it.
        var title = titleX(lanes, area);
        var title_end = area.x + area.width - theme.space.xs;
        // Backwards: an arrow pointing back before the name.
        if (clip.reverse) {
            const mark = metrics.clip_title - 4;
            icons.draw(.previous, .{ .x = title - 2, .y = area.y + 3, .width = mark, .height = mark }, color);
            title += mark;
        }
        if (self.gainTag(app, lanes, clip)) |tag| {
            // Shown once it is set, and under the mouse to set it.
            const held = ui.active.eql(.{ .kind = .clip_gain, .index = @intCast(n) });
            const on_clip = self.grabs() and ui.active.kind == .none and ui.over(area);
            if (clip.gain != 1 or held or on_clip) {
                if (held or (on_clip and ui.over(tag))) paint.rounded(tag, theme.radius.small, paint.faded(color, theme.opacity.box));
                var label: [16]u8 = undefined;
                const db = edits.decibels(clip.gain);
                ui.fonts.drawIn(.caption, text.format(&label, "{s}{d:.1} dB", .{ if (db > 0) "+" else "", db }), paint.inset(tag, 2), if (held or (on_clip and ui.over(tag))) theme.color.text else if (clip.gain == 1) theme.color.soft else color, .right);
                title_end = tag.x - theme.space.xs;
            }
        }
        if (title_end > title) ui.fonts.drawIn(.caption, clipName(app, clip, &buffer), .{ .x = title, .y = area.y + 1, .width = title_end - title, .height = metrics.clip_title }, color, .left);
        if (clip.muted) icons.draw(.mute, .{ .x = area.x + area.width - metrics.clip_title - theme.space.xs, .y = area.y + 1, .width = metrics.clip_title - 2, .height = metrics.clip_title - 2 }, color);
        const notes: Rect = .{
            .x = area.x,
            .y = area.y + metrics.clip_title + 2,
            .width = area.width,
            .height = area.height - metrics.clip_title - theme.space.xs - 2,
        };
        if (channel) |c| {
            if (c.sample) |sample| self.drawWave(app, lanes, clip, sample.sample, notes, color);
            self.drawFades(app, lanes, n, clip, notes, color);
        } else self.drawContent(app, lanes, clip, notes, color);
    }

    /// The sample's loudness from where the clip begins in it, mirrored about the middle: one
    /// column a pixel, each as loud as the loudest frame under it.
    fn drawWave(self: *const Playlist, app: *App, lanes: Rect, clip: Clip, sample: core.sample.Sample, area: Rect, color: rl.Color) void {
        const left = @max(area.x, lanes.x);
        const right = @min(area.x + area.width, lanes.x + lanes.width);
        const frames_per_tick = @as(f64, @floatFromInt(sample.sample_rate)) * 60 / (app.project.bpm * ppq);
        const begin = @as(f64, @floatFromInt(clip.start)) - @as(f64, @floatFromInt(clip.offset));
        const middle = area.y + area.height / 2;
        var x = @floor(left);
        while (x < right) : (x += 1) {
            const from = (self.tickAt(lanes, x) - begin) * frames_per_tick;
            const to = (self.tickAt(lanes, x + 1) - begin) * frames_per_tick;
            if (to <= 0) continue;
            // Backwards, the same frames counted from the file's end.
            const first: usize = @intFromFloat(@max(0, from));
            const last: usize = @intFromFloat(@max(0, to));
            const total = sample.frames();
            const peak = if (clip.reverse) sample.peak(total -| last, total -| first) else sample.peak(first, last);
            const level = peak * clip.gain * fadeAt(clip, self.tickAt(lanes, x + 0.5));
            const half = @max(metrics.wave_floor, @min(1, level) * area.height / 2);
            paint.fill(.{ .x = x, .y = middle - half, .width = 1, .height = 2 * half }, color);
        }
    }

    /// The pattern's notes in miniature, pass after pass: one-shots (steps) on their channel's
    /// line, other notes by their key.
    fn drawContent(self: *const Playlist, app: *App, lanes: Rect, clip: Clip, area: Rect, color: rl.Color) void {
        const project = app.project;
        const pattern = &project.patterns.items[clip.pattern];
        const length = pattern.length();

        // The keys used, to spread the notes over the clip's height.
        var low: u8 = core.graph.max_key;
        var high: u8 = 0;
        for (project.channels.items) |channel| {
            for (pattern.notes[channel.slot].items) |note| {
                if (note.one_shot) continue;
                low = @min(low, note.key);
                high = @max(high, note.key);
            }
        }
        const span: f32 = @floatFromInt(@max(11, high -| low));
        const rows: f32 = @floatFromInt(@max(1, project.channels.items.len));
        const usable = area.height - metrics.note_weight;

        // A clip that begins inside its pattern starts its first pass before itself.
        var from = @as(i64, clip.start) - clip.offset % length;
        while (from < clip.end()) : (from += length) {
            if (self.xOf(lanes, @floatFromInt(from)) > lanes.x + lanes.width) break;
            if (self.xOf(lanes, @floatFromInt(from + length)) < lanes.x) continue;
            for (project.channels.items, 0..) |channel, row| {
                const step_y = area.y + @as(f32, @floatFromInt(row)) / rows * usable;
                for (pattern.notes[channel.slot].items) |note| {
                    if (note.muted) continue;
                    const at = from + note.tick;
                    if (at < clip.start) continue;
                    if (note.one_shot) {
                        self.dash(lanes, clip, @intCast(at), step_ticks / 2, step_y, color);
                    } else {
                        const y = area.y + (1 - @as(f32, @floatFromInt(note.key -| low)) / span) * usable;
                        self.dash(lanes, clip, @intCast(at), note.length, y, color);
                    }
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

/// The fewest bars (1, 4, 16, ...) between marks that keeps them `apart` pixels apart.
fn spacing(bar_width: f32, apart: f32) u32 {
    var bars: u32 = 1;
    while (@as(f32, @floatFromInt(bars)) * bar_width < apart and bars < bar_ticks) bars *= 4;
    return bars;
}

fn boxRect(a: rl.Vector2, b: rl.Vector2) Rect {
    return .{ .x = @min(a.x, b.x), .y = @min(a.y, b.y), .width = @abs(a.x - b.x), .height = @abs(a.y - b.y) };
}

/// Moves the selection by `ticks` and `tracks`, as far as all of it can go.
fn shift(clips: []Clip, ticks: i64, tracks: i32) bool {
    var along = ticks;
    var across = tracks;
    for (clips) |clip| if (clip.selected) {
        along = std.math.clamp(along, -@as(i64, clip.start), @as(i64, max_ticks - clip.end()));
        across = std.math.clamp(across, -@as(i32, clip.track), @as(i32, max_tracks - 1 - clip.track));
    };
    if (along == 0 and across == 0) return false;
    for (clips) |*clip| if (clip.selected) {
        clip.start = @intCast(@as(i64, clip.start) + along);
        clip.track = @intCast(@as(i32, clip.track) + across);
    };
    return true;
}

fn shiftOne(clip: *Clip, ticks: i64, tracks: i32) bool {
    const along = std.math.clamp(ticks, -@as(i64, clip.start), @as(i64, max_ticks - clip.end()));
    const across = std.math.clamp(tracks, -@as(i32, clip.track), @as(i32, max_tracks - 1 - clip.track));
    if (along == 0 and across == 0) return false;
    clip.start = @intCast(@as(i64, clip.start) + along);
    clip.track = @intCast(@as(i32, clip.track) + across);
    return true;
}
