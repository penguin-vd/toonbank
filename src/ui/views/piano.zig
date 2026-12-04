//! The piano roll: the selected channel's notes in the current pattern, over the other channels'
//! as ghosts. The tools in the title bar decide what the left button does (draw, paint a row,
//! select, slice, erase, mute); right click always erases and Ctrl drags a selection box. The
//! ruler moves the playhead; the lane below, which folds away, sets each note's velocity, pan or
//! fine pitch.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const text = @import("../text.zig");
const window = @import("../components/window.zig");
const snap = @import("../components/snap.zig");
const dropdown = @import("../components/dropdown.zig");
const button = @import("../components/button.zig");
const icons = @import("../icons.zig");
const App = @import("../app.zig").App;
const scrollbar = @import("../components/scrollbar.zig");

const Ui = @import("../ui.zig").Ui;
const Id = @import("../ui.zig").Id;

const Rect = rl.Rectangle;
const Note = core.project.Note;
const edits = core.notes;
const ppq = core.time.ppq;
const bar_ticks = core.time.bar_ticks;
const max_key = core.graph.max_key;
const max_ticks = core.project.max_pattern_bars * bar_ticks;
const metrics = theme.piano;

const snaps = snap.settings;
/// The shortest note made by hand without snapping.
const min_length = ppq / 32;

/// The widget's fixed parts, pure so the probe can click them.
pub const Layout = struct {
    ruler: Rect,
    keys: Rect,
    grid: Rect,
    /// Folds the lane and picks what it sets.
    lane_bar: Rect,
    /// Empty while the lane is folded.
    lane: Rect,
    /// Beside the lane, under the keys: its scale.
    lane_scale: Rect,

    pub fn init(content: Rect, lane_open: bool) Layout {
        const pad = metrics.pad;
        const left = content.x + pad;
        const x = left + metrics.keys_width + metrics.keys_gap;
        const width = content.x + content.width - pad - x;
        const lane: f32 = if (lane_open) metrics.lane_height else 0;
        const top = content.y + metrics.ruler_height;
        const height = content.height - metrics.ruler_height - metrics.lane_bar - lane - pad;
        const bar = top + height;
        return .{
            .ruler = .{ .x = x, .y = content.y, .width = width, .height = metrics.ruler_height },
            .keys = .{ .x = left, .y = top, .width = metrics.keys_width, .height = height },
            .grid = .{ .x = x, .y = top, .width = width, .height = height },
            .lane_bar = .{ .x = left, .y = bar, .width = x + width - left, .height = metrics.lane_bar },
            .lane = .{ .x = x, .y = bar + metrics.lane_bar, .width = width, .height = lane },
            .lane_scale = .{ .x = left, .y = bar + metrics.lane_bar, .width = metrics.keys_width, .height = lane },
        };
    }

    /// The button on the lane bar that folds the lane.
    pub fn laneToggle(self: Layout) Rect {
        return .{
            .x = self.lane_bar.x,
            .y = self.lane_bar.y + (self.lane_bar.height - metrics.lane_toggle) / 2,
            .width = metrics.lane_toggle,
            .height = metrics.lane_toggle,
        };
    }

    /// The button beside it that picks what the lane sets, as wide as `param`'s name needs.
    pub fn laneParam(self: Layout, ui: *const Ui, param: LaneParam) Rect {
        const toggle = self.laneToggle();
        return .{ .x = toggle.x + toggle.width + metrics.tool_gap, .y = toggle.y, .width = dropdown.width(ui, "", param.label()), .height = toggle.height };
    }
};

/// What the lane below the notes sets.
pub const LaneParam = enum {
    velocity,
    pan,
    fine_pitch,

    fn label(self: LaneParam) [:0]const u8 {
        return switch (self) {
            .velocity => "Velocity",
            .pan => "Pan",
            .fine_pitch => "Fine pitch",
        };
    }

    /// Whether it runs from -1 to 1 around the middle, rather than from 0 to 1.
    fn twoSided(self: LaneParam) bool {
        return self != .velocity;
    }

    /// What the top and the bottom of the lane mean.
    fn ends(self: LaneParam) [2][:0]const u8 {
        return switch (self) {
            .velocity => .{ "100%", "0%" },
            .pan => .{ "R", "L" },
            .fine_pitch => .{ "+100c", "-100c" },
        };
    }

    /// A note's value, from 0 to 1 or from -1 to 1.
    fn get(self: LaneParam, note: Note) f32 {
        return switch (self) {
            .velocity => note.velocity,
            .pan => note.pan,
            .fine_pitch => note.fine_pitch / 100,
        };
    }

    fn set(self: LaneParam, note: *Note, value: f32) void {
        switch (self) {
            .velocity => note.velocity = value,
            .pan => note.pan = @round(value * 100) / 100,
            .fine_pitch => note.fine_pitch = @round(value * 100),
        }
    }

    /// What a right click puts back.
    fn default(self: LaneParam) f32 {
        const fresh: Note = .{ .tick = 0, .length = 0, .key = 0 };
        return self.get(fresh);
    }

    /// The value at height `y` in `lane`.
    fn at(self: LaneParam, lane: Rect, y: f32) f32 {
        const room = lane.height - metrics.lane_dot;
        if (!self.twoSided()) return std.math.clamp((lane.y + lane.height - y) / room, 0.01, 1);
        const value = std.math.clamp((lane.y + lane.height / 2 - y) / (room / 2), -1, 1);
        return if (@abs(value) < metrics.lane_centre) 0 else value;
    }

    fn tooltip(self: LaneParam, ui: *Ui, value: f32) void {
        switch (self) {
            .velocity => ui.tooltip("Velocity {d:.0}%", .{value * 100}),
            .pan => if (value == 0)
                ui.tooltip("Pan centre", .{})
            else
                ui.tooltip("Pan {d:.0}% {s}", .{ @abs(value) * 100, if (value < 0) "left" else "right" }),
            .fine_pitch => ui.tooltip("Fine pitch {d:.0} cents", .{value * 100}),
        }
    }
};

pub const Tool = enum {
    draw,
    paint,
    select,
    slice,
    erase,
    mute,
    /// Held down, plays the channel's notes under the mouse as it moves, as a
    /// playback tool does.
    play,

    pub fn icon(self: Tool) icons.Icon {
        return switch (self) {
            inline else => |tool| @field(icons.Icon, @tagName(tool)),
        };
    }

    pub fn name(self: Tool) [:0]const u8 {
        return switch (self) {
            .draw => "Draw",
            .paint => "Paint",
            .select => "Select",
            .slice => "Slice",
            .erase => "Erase",
            .mute => "Mute",
            .play => "Play what is under the mouse",
        };
    }

    /// The mouse's shape where the tool acts.
    pub fn cursor(self: Tool) @import("../ui.zig").Cursor {
        return switch (self) {
            .draw => .draw,
            .paint => .paint,
            .select => .select,
            .slice => .slice,
            .erase => .erase,
            .mute => .mute,
            .play => .arrow,
        };
    }

    /// Its key.
    pub fn key(self: Tool) u8 {
        return switch (self) {
            .draw => 'p',
            .paint => 'b',
            .select => 'e',
            .slice => 'c',
            .erase => 'd',
            .mute => 't',
            .play => 'y',
        };
    }
};

const tools = std.enums.values(Tool);

/// The edit menu, in order.
pub const EditItem = enum {
    cut,
    copy,
    paste,
    duplicate,
    select_all,
    delete,
    // The tools: on the selection, or on every note when none is selected.
    quantize,
    strum,
    arpeggio,
    chop,
    glue,
    flip,
    randomize,

    fn label(self: EditItem) []const u8 {
        return switch (self) {
            .cut => "Cut",
            .copy => "Copy",
            .paste => "Paste",
            .duplicate => "Duplicate",
            .select_all => "Select all",
            .delete => "Delete",
            .quantize => "Quantize",
            .strum => "Strum",
            .arpeggio => "Arpeggio",
            .chop => "Chop",
            .glue => "Glue",
            .flip => "Flip",
            .randomize => "Randomize",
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
            .quantize => "Alt+Q",
            .strum => "Alt+S",
            .arpeggio => "Alt+A",
            .chop => "Alt+U",
            .glue => "Ctrl+G",
            .flip => "Alt+F",
            .randomize => "Alt+R",
        };
    }

    /// The letter that does it with Alt.
    fn altLetter(self: EditItem) ?u8 {
        return switch (self) {
            .quantize => 'q',
            .strum => 's',
            .arpeggio => 'a',
            .chop => 'u',
            .flip => 'f',
            .randomize => 'r',
            else => null,
        };
    }

    fn isTool(self: EditItem) bool {
        return @backingInt(self) >= @backingInt(EditItem.quantize);
    }
};

/// The title bar's controls, pure so the probe can click them.
pub const Bar = struct {
    channel: Rect,
    tools: [tools.len]Rect,
    edit: Rect,
    /// Where the pattern's name goes, if there is room.
    pattern: Rect,

    pub fn init(rect: Rect) Bar {
        const title = theme.widget.title_height;
        const channel: Rect = .{
            .x = rect.x + theme.widget.title_pad + theme.widget.title_width,
            .y = rect.y + (title - theme.dropdown.height) / 2,
            .width = metrics.channel_width,
            .height = theme.dropdown.height,
        };
        var bar: Bar = .{ .channel = channel, .tools = undefined, .edit = undefined, .pattern = undefined };
        var x = channel.x + channel.width + theme.space.s;
        for (&bar.tools) |*area| {
            area.* = .{ .x = x, .y = rect.y + (title - metrics.tool) / 2, .width = metrics.tool, .height = metrics.tool };
            x += metrics.tool + metrics.tool_gap;
        }
        bar.edit = .{ .x = x - metrics.tool_gap + theme.space.s, .y = channel.y, .width = metrics.edit_width, .height = theme.dropdown.height };
        const left = bar.edit.x + bar.edit.width + theme.space.m;
        bar.pattern = .{ .x = left, .y = rect.y, .width = @max(0, window.closeButton(rect).x - left - theme.space.s), .height = title };
        return bar;
    }

    /// The channel, tools and Edit, from end to end: the pattern's name beside them still moves
    /// the widget.
    pub fn controls(self: Bar) Rect {
        return .{ .x = self.channel.x, .y = self.channel.y, .width = self.edit.x + self.edit.width - self.channel.x, .height = self.channel.height };
    }
};

const Drag = union(enum) {
    /// The grabbed note, and the selection with it if it is selected.
    move: struct {
        note: usize,
        group: bool,
        /// How far into the note it was grabbed, in ticks.
        offset: f64,
        tick: u32,
        key: u8,
        /// How far it has gone.
        ticks: i64 = 0,
        keys: i32 = 0,
    },
    resize: struct { note: usize, group: bool },
    /// A row of notes, painted on from `next`.
    paint: struct { next: u32 },
    /// A selection box; with `add`, it only adds to the selection.
    box: struct { from: rl.Vector2, add: bool },
    slice: struct { tick: u32, key: u8 },
    /// What the stroke passes is erased, muted or unmuted.
    stroke: Stroke,
    /// The play tool held down.
    listen,
};

const Stroke = enum { erase, mute, unmute };

pub const Piano = struct {
    /// Pixels scrolled from the highest key and from the start.
    scroll_y: f32 = 0,
    scroll_x: f32 = 0,
    beat_width: f32 = metrics.beat_width,
    /// The dock's snap, taken at the start of each frame.
    snap_index: usize = snap.default,
    tool: Tool = .draw,
    /// Copied notes, from any channel. Owned.
    clipboard: std.ArrayList(Note) = .empty,
    /// Whether the lane below the notes shows, and what it sets.
    lane_open: bool = true,
    lane_param: LaneParam = .velocity,
    /// A key's row: the vertical zoom.
    key_height: f32 = metrics.key_height,
    /// A new note gets the length of the last one made or touched.
    last_length: u32 = ppq / 4,
    drag: ?Drag = null,
    /// A right press on no note that hasn't moved yet: let go, it opens the edit menu.
    context: ?rl.Vector2 = null,
    /// The key sounding because the mouse holds it, and on which slot.
    audition: ?struct { slot: u8, key: u8 } = null,
    /// What the play tool sounds: per key, the start of the note under the mouse.
    listening: [128]?u32 = @splat(null),
    /// Whether the keys have been scrolled to the middle once.
    centred: bool = false,

    /// The key whose row is at `y`.
    pub fn keyAt(self: *const Piano, grid: Rect, y: f32) u8 {
        const row = @floor((y - grid.y + self.scroll_y) / self.key_height);
        return @intFromFloat(std.math.clamp(max_key - row, 0, max_key));
    }

    pub fn tickAt(self: *const Piano, grid: Rect, x: f32) f64 {
        return @max(0, (x - grid.x + self.scroll_x) / self.beat_width * ppq);
    }

    pub fn xOf(self: *const Piano, grid: Rect, tick: u32) f32 {
        return grid.x + @as(f32, @floatFromInt(tick)) / ppq * self.beat_width - self.scroll_x;
    }

    pub fn yOf(self: *const Piano, grid: Rect, key: u8) f32 {
        return grid.y + @as(f32, @floatFromInt(max_key - @as(u32, key))) * self.key_height - self.scroll_y;
    }

    pub fn deinit(self: *Piano, gpa: std.mem.Allocator) void {
        self.clipboard.deinit(gpa);
    }

    /// For another project: forgets the view, keeps the tool, the lane and the clipboard.
    pub fn reset(self: *Piano) void {
        self.* = .{ .tool = self.tool, .lane_open = self.lane_open, .lane_param = self.lane_param, .clipboard = self.clipboard };
    }

    fn snapTicks(self: *const Piano) u32 {
        return snaps[self.snap_index].ticks;
    }

    /// What chop and arpeggio cut by: the snap, or a step without one.
    fn pieceTicks(self: *const Piano) u32 {
        const step = self.snapTicks();
        return if (step > 1) step else ppq / 4;
    }

    pub fn noteRect(self: *const Piano, grid: Rect, note: Note) Rect {
        const x = self.xOf(grid, note.tick);
        return .{
            .x = x,
            .y = self.yOf(grid, note.key) + metrics.note_inset,
            .width = @max(3, self.xOf(grid, note.tick + note.length) - x - 1),
            .height = self.key_height - 2 * metrics.note_inset,
        };
    }

    pub fn frame(self: *Piano, app: *App, rect: Rect) void {
        const ui = &app.ui;
        const content = window.content(rect);
        self.snap_index = app.snap;
        if (app.takePick(.piano_channel)) |n| if (n < app.project.channels.items.len) {
            self.release(app);
            app.selected = n;
        };
        if (app.takePick(.piano_edit)) |n| self.editItem(app, @fromBackingInt(@intCast(n)));
        if (app.takePick(.piano_lane)) |n| self.lane_param = @fromBackingInt(@intCast(n));

        const index = app.pianoChannel() orelse {
            self.release(app);
            ui.fonts.drawIn(.body, "Add a channel first: double-click a sample in the Browser.", content, theme.color.soft, .centre);
            return;
        };
        const channel = app.project.channels.items[index];
        const color = theme.channelColor(app.project.channelHue(channel.slot));
        self.titleBar(app, rect, index);

        if (ui.pressed(Layout.init(content, self.lane_open).laneToggle())) self.lane_open = !self.lane_open;
        const layout: Layout = .init(content, self.lane_open);

        if (!self.centred) {
            self.centred = true;
            const middle = @as(f32, max_key - core.graph.root_key) * self.key_height;
            self.scroll_y = middle - layout.grid.height / 2;
        }
        self.scrolling(app, layout);
        self.seeking(app, layout);
        self.keyboardKeys(app, layout, channel.slot, color);
        self.edit(app, layout, index, channel.slot);
        if (self.lane_open) self.laneEdit(app, layout, index);
        self.drawGrid(app, layout);
        self.drawGhosts(app, layout, index);
        self.drawNotes(app, layout, index, color);
        self.drawRuler(app, layout);
        self.drawLaneBar(app, layout);
    }

    /// The channel's dropdown, the tools, the edit menu and the pattern's name.
    fn titleBar(self: *Piano, app: *App, rect: Rect, index: usize) void {
        const ui = &app.ui;
        const bar: Bar = .init(rect);
        const channels = app.project.channels.items;
        if (dropdown.frame(ui, bar.channel, "", channels[index].name, theme.channelColor(app.project.channelHue(channels[index].slot)), app.dropdownOpen(.piano_channel))) {
            var list: dropdown.List = .{ .owner = .piano_channel, .anchor = bar.channel, .current = index };
            for (channels) |channel| list.add(channel.name, .{ .dot = theme.channelColor(app.project.channelHue(channel.slot)) });
            app.openDropdown(list);
        }
        for (tools, bar.tools) |tool, area| {
            if (button.icon(ui, area, if (tool == self.tool) .accent else .ghost, tool.icon(), metrics.tool_icon)) self.tool = tool;
            if (ui.over(area)) ui.tooltip("{s} ({c})", .{ tool.name(), std.ascii.toUpper(tool.key()) });
        }
        if (dropdown.frame(ui, bar.edit, "", "Edit", null, app.dropdownOpen(.piano_edit))) {
            self.openEdit(app, index, .{ .owner = .piano_edit, .anchor = bar.edit, .width = theme.dropdown.wide });
        }
        if (bar.pattern.width >= metrics.pattern_min) {
            var buffer: [32]u8 = undefined;
            ui.fonts.drawIn(.body, app.project.patternName(app.project.current, &buffer), bar.pattern, theme.color.soft, .left);
        }
    }

    /// The keys the piano roll takes while it is in front: the tools' letters, Alt with the Edit
    /// menu's tools, Escape to deselect, Delete, and the arrows to move the selection (with Shift
    /// by bars or octaves).
    pub fn keyboard(self: *Piano, app: *App) void {
        const in = app.ui.input;
        const index = app.pianoChannel() orelse return;
        // While the computer keyboard plays notes, its letters are notes.
        if (!in.ctrl and !in.alt and !app.typing) for (in.characters()) |c| for (tools) |tool| {
            if (c == tool.key() or c == std.ascii.toUpper(tool.key())) self.tool = tool;
        };
        if (in.alt_letter) |letter| if (self.drag == null) for (std.enums.values(EditItem)) |item| {
            if (item.altLetter() == letter) self.editItem(app, item);
        };
        if (self.drag != null) return;
        const notes = app.project.notes(index);
        if (in.escape) edits.selectAll(notes, false);
        if (in.delete) self.editItem(app, .delete);
        const arrow = in.arrow orelse return;
        const along: i64 = if (in.shift) bar_ticks else self.snapTicks();
        const across: i32 = if (in.shift) 12 else 1;
        const moved = switch (arrow) {
            .left => edits.shift(notes, null, -along, 0),
            .right => edits.shift(notes, null, along, 0),
            .up => edits.shift(notes, null, 0, across),
            .down => edits.shift(notes, null, 0, -across),
        };
        if (moved) app.dirty = true;
    }

    /// The editing shortcuts with Ctrl.
    pub fn command(self: *Piano, app: *App, which: @import("../input.zig").Command) void {
        self.editItem(app, switch (which) {
            .select_all => .select_all,
            .cut => .cut,
            .copy => .copy,
            .paste => .paste,
            .duplicate => .duplicate,
            .glue => .glue,
            else => return,
        });
    }

    pub fn editItem(self: *Piano, app: *App, item: EditItem) void {
        const index = app.pianoChannel() orelse return;
        self.release(app);
        const notes = app.project.notes(index);
        const changed = switch (item) {
            .select_all => blk: {
                edits.selectAll(notes, true);
                break :blk false;
            },
            .copy, .cut => blk: {
                const count = edits.copy(app.gpa, &self.clipboard, notes) catch |err| {
                    app.fail("Can't copy: {s}", .{@errorName(err)});
                    break :blk false;
                };
                break :blk item == .cut and count > 0 and edits.deleteSelected(app.project, index);
            },
            .paste => edits.paste(app.project, index, self.clipboard.items) catch |err| blk: {
                app.fail("Can't paste: {s}", .{@errorName(err)});
                break :blk false;
            },
            .duplicate => edits.duplicate(app.project, index) catch |err| blk: {
                app.fail("Can't duplicate: {s}", .{@errorName(err)});
                break :blk false;
            },
            .delete => edits.deleteSelected(app.project, index),
            .quantize => edits.quantize(notes, self.snapTicks()),
            .flip => edits.flip(notes),
            .glue => edits.glue(app.project, index),
            .randomize => blk: {
                var prng: std.Random.DefaultPrng = .init(@bitCast(app.ui.input.time));
                break :blk edits.randomize(notes, prng.random());
            },
            .strum, .chop, .arpeggio => (switch (item) {
                .strum => edits.strum(app.project, index),
                .chop => edits.chop(app.project, index, self.pieceTicks()),
                else => edits.arpeggiate(app.project, index, self.pieceTicks()),
            }) catch |err| blk: {
                app.fail("Can't {s}: {s}", .{ item.label(), @errorName(err) });
                break :blk false;
            },
        };
        if (changed) app.dirty = true;
        if (item.isTool() and !changed) app.notify("{s}: nothing to change", .{item.label()});
    }

    /// Pressing and dragging along the ruler moves the pattern's playhead.
    fn seeking(self: *Piano, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const id: Id = .{ .kind = .ruler, .index = 1 };
        if (ui.pressed(layout.ruler)) {
            if (app.project.mode != .pattern) app.setMode(.pattern);
            ui.active = id;
            ui.grab_value = -1;
        }
        if (!ui.active.eql(id) or !ui.input.left_down) return;
        const last = app.project.currentPattern().length() - 1;
        const tick = @min(snap.floor(self.tickAt(layout.grid, ui.input.mouse.x), snaps[self.snap_index].ticks), last);
        // Only when it moves: holding still mustn't pin the playhead while playing.
        if (@as(f64, @floatFromInt(tick)) != ui.grab_value) {
            ui.grab_value = @floatFromInt(tick);
            app.seek(tick);
        }
    }

    /// The wheel scrolls keys; with Shift, time; with Ctrl it zooms around the mouse: in time
    /// over the grid, in height over the keys.
    fn scrolling(self: *Piano, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const over_grid = ui.over(layout.grid) or ui.over(layout.lane) or ui.over(layout.ruler);
        if (over_grid or ui.over(layout.keys)) {
            const in = ui.input;
            if (in.ctrl and !over_grid) {
                const rows = (in.mouse.y - layout.grid.y + self.scroll_y) / self.key_height;
                self.key_height = std.math.clamp(
                    @round(self.key_height * std.math.pow(f32, theme.feel.zoom_per_notch, in.wheel)),
                    metrics.key_min,
                    metrics.key_max,
                );
                // The key under the mouse stays there.
                self.scroll_y = rows * self.key_height - (in.mouse.y - layout.grid.y);
            } else if (in.ctrl) {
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
                self.scroll_y -= in.wheel * metrics.scroll_keys * self.key_height;
            }
            self.scroll_x -= in.wheel_x * self.beat_width;
        }
        const keys_height = @as(f32, max_key + 1) * self.key_height;
        self.scroll_y = std.math.clamp(self.scroll_y, 0, @max(0, keys_height - layout.grid.height));
        const longest = @as(f32, @floatFromInt(max_ticks)) / ppq * self.beat_width;
        self.scroll_x = std.math.clamp(self.scroll_x, 0, @max(0, longest - layout.grid.width));
        // Beside the grid, and below the lane or its bar.
        scrollbar.frame(ui, .{ .kind = .scroll, .index = 3 }, scrollbar.outside(layout.grid, .right), &self.scroll_y, layout.grid.height, keys_height);
        const above = if (layout.lane.height > 0) layout.lane else layout.lane_bar;
        const below = scrollbar.outside(.{ .x = layout.grid.x, .y = above.y, .width = layout.grid.width, .height = above.height }, .bottom);
        scrollbar.frame(ui, .{ .kind = .scroll, .index = 4 }, below, &self.scroll_x, layout.grid.width, longest);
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
        for (&self.listening, 0..) |*sounding, key| if (sounding.* != null) {
            app.send(.{ .live = .{ .note_off = @intCast(key) } });
            sounding.* = null;
        };
        self.drag = null;
    }

    fn keyboardKeys(self: *Piano, app: *App, layout: Layout, slot: u8, color: rl.Color) void {
        const ui = &app.ui;
        if (ui.pressed(layout.keys)) ui.active = .{ .kind = .keys };
        if (ui.active.kind == .keys and ui.input.left_down) self.sound(app, slot, self.keyAt(layout.grid, ui.input.mouse.y));

        const area = layout.keys;
        ui.pushClip(area);
        defer ui.popClip();
        paint.fill(area, theme.color.key_white);
        const black_width = @round(area.width * metrics.black_share);
        var key = self.keyAt(layout.grid, layout.grid.y);
        while (true) : (key -= 1) {
            const y = self.yOf(layout.grid, key);
            if (y > area.y + area.height) break;
            // By the mouse, or on a controller, which plays the channel shown.
            const held = app.midi_keys[key] or if (self.audition) |playing| playing.key == key else false;
            if (isBlack(key)) {
                // Rounded on the right only: the left corners lie outside the clip.
                const r = theme.radius.small;
                paint.rounded(.{ .x = area.x - r, .y = y + 1, .width = black_width + r, .height = self.key_height - 2 }, r, if (held) color else theme.color.key_black);
                // Where the two white keys beside it meet.
                paint.fill(.{ .x = area.x + black_width, .y = y + @round(self.key_height / 2.0), .width = area.width - black_width, .height = 1 }, theme.color.key_edge);
            } else {
                if (held) paint.fill(.{ .x = area.x, .y = y, .width = area.width, .height = self.key_height }, color);
                // B meets C, and E meets F, without a black key between.
                if (key % 12 == 0 or key % 12 == 5) paint.fill(.{ .x = area.x, .y = y + self.key_height - 1, .width = area.width, .height = 1 }, theme.color.key_edge);
                if (key % 12 == 0 and self.key_height >= metrics.named_height) {
                    var buffer: [8]u8 = undefined;
                    ui.fonts.drawIn(.caption, noteName(&buffer, key), .{
                        .x = area.x,
                        .y = y,
                        .width = area.width - theme.space.xs - 2,
                        .height = self.key_height,
                    }, theme.color.key_name, .right);
                }
            }
            if (key == 0) break;
        }
    }

    fn edit(self: *Piano, app: *App, layout: Layout, index: usize, slot: u8) void {
        const ui = &app.ui;
        const in = ui.input;
        const grid = layout.grid;

        // The button went up: a slice cuts, anything else stays where it is.
        if (!in.left_down and (self.drag != null or ui.active.kind == .keys or self.audition != null)) {
            if (self.drag) |drag| if (drag == .slice) {
                const cut = edits.slice(app.project, index, drag.slice.tick, drag.slice.key, self.keyAt(grid, in.mouse.y)) catch |err| blk: {
                    app.fail("Can't slice: {s}", .{@errorName(err)});
                    break :blk false;
                };
                if (cut) app.dirty = true;
            };
            self.release(app);
        }

        if (ui.pressed(grid)) self.press(app, grid, index, slot);
        if (self.drag) |drag| if (in.left_down and ui.active.kind == .note) self.dragging(app, grid, index, slot, drag);

        // Right click erases, whatever the tool.
        if (ui.over(grid) and ui.cursor == .arrow) ui.cursor = self.tool.cursor();
        if (in.right_pressed and ui.over(grid)) {
            ui.active = .{ .kind = .erase };
            self.drag = null;
            // On no note, a click that doesn't move opens the edit menu there.
            self.context = if (self.noteAt(app, grid, index, in.mouse) == null) in.mouse else null;
        }
        if (self.context) |from| {
            if (!in.right_down) {
                self.context = null;
                return self.openEdit(app, index, .context(.piano_edit, from));
            }
            if (@max(@abs(in.mouse.x - from.x), @abs(in.mouse.y - from.y)) > theme.feel.drag_threshold) self.context = null;
        }
        if (ui.active.kind == .erase and in.right_down) self.stroke(app, grid, index, .erase);

        if (ui.over(grid) and ui.active.kind == .none) {
            var buffer: [8]u8 = undefined;
            ui.tooltip("{s}", .{noteName(&buffer, self.keyAt(grid, in.mouse.y))});
        }
    }

    fn press(self: *Piano, app: *App, grid: Rect, index: usize, slot: u8) void {
        const ui = &app.ui;
        const in = ui.input;
        const mouse = in.mouse;
        const tick = self.tickAt(grid, mouse.x);
        const key = self.keyAt(grid, mouse.y);
        const notes = app.project.notes(index);
        const hit = self.noteAt(app, grid, index, mouse);
        ui.active = .{ .kind = .note };

        // A box with Ctrl, whatever the tool, and with the select tool off the notes.
        if (in.ctrl or (self.tool == .select and hit == null)) {
            if (!in.shift) edits.selectAll(notes, false);
            self.drag = .{ .box = .{ .from = mouse, .add = in.shift } };
            return;
        }
        switch (self.tool) {
            .erase => return self.startStroke(app, grid, index, .erase),
            .mute => return self.startStroke(app, grid, index, if (hit) |n| (if (notes[n].muted) .unmute else .mute) else .mute),
            .slice => {
                self.drag = .{ .slice = .{ .tick = snap.round(tick, self.snapTicks()), .key = key } };
                return;
            },
            .play => {
                self.drag = .listen;
                return self.listen(app, grid, index);
            },
            .draw, .paint, .select => {},
        }

        if (hit) |n| {
            if (self.tool == .select) {
                // Shift adds to the selection, or takes a selected note out of it.
                if (in.shift and notes[n].selected) {
                    notes[n].selected = false;
                    self.drag = null;
                    ui.active = .none;
                    return;
                }
                if (!notes[n].selected and !in.shift) edits.selectAll(notes, false);
                notes[n].selected = true;
            }
            const note = notes[n];
            const area = self.noteRect(grid, note);
            // The right end stretches; short notes keep half of themselves to be moved by.
            const edge = @min(metrics.resize_edge, area.width / 2);
            self.drag = if (mouse.x >= area.x + area.width - edge)
                .{ .resize = .{ .note = n, .group = note.selected } }
            else
                .{ .move = .{ .note = n, .group = note.selected, .offset = tick - @as(f64, @floatFromInt(note.tick)), .tick = note.tick, .key = note.key } };
            self.last_length = note.length;
            self.sound(app, slot, note.key);
            return;
        }

        // Off the notes, the draw and paint tools make one.
        edits.selectAll(notes, false);
        const start = @min(snap.floor(tick, self.snapTicks()), max_ticks - self.last_length);
        const n = app.project.addNote(index, .{ .tick = start, .length = self.last_length, .key = key }) catch |err| {
            app.fail("Can't add a note: {s}", .{@errorName(err)});
            ui.active = .none;
            return;
        };
        app.dirty = true;
        self.sound(app, slot, key);
        self.drag = if (self.tool == .paint)
            .{ .paint = .{ .next = start + self.last_length } }
        else
            .{ .move = .{ .note = n, .group = false, .offset = tick - @as(f64, @floatFromInt(start)), .tick = start, .key = key } };
    }

    fn dragging(self: *Piano, app: *App, grid: Rect, index: usize, slot: u8, drag: Drag) void {
        const mouse = app.ui.input.mouse;
        const step = self.snapTicks();
        const notes = app.project.notes(index);
        const tick = self.tickAt(grid, mouse.x);
        switch (drag) {
            .move => |grab| {
                if (grab.note >= notes.len) return;
                const note = notes[grab.note];
                // Snapped where it starts, so a grabbed note keeps its place on the grid until it
                // has travelled half a step.
                const wanted = tick - grab.offset;
                const at = if (@abs(wanted - @as(f64, @floatFromInt(note.tick))) >= @as(f64, @floatFromInt(step)) / 2) snap.round(wanted, step) else note.tick;
                const ticks = @as(i64, at) - grab.tick;
                const keys = @as(i32, self.keyAt(grid, mouse.y)) - grab.key;
                const only: ?usize = if (grab.group) null else grab.note;
                if (!edits.shift(notes, only, ticks - grab.ticks, keys - grab.keys)) return;
                var moved = grab;
                moved.ticks = @as(i64, notes[grab.note].tick) - grab.tick;
                moved.keys = @as(i32, notes[grab.note].key) - grab.key;
                self.drag = .{ .move = moved };
                app.dirty = true;
                if (moved.keys != grab.keys) self.sound(app, slot, notes[grab.note].key);
            },
            .resize => |grab| {
                if (grab.note >= notes.len) return;
                const note = notes[grab.note];
                const shortest = if (step > 1) step else min_length;
                const length = std.math.clamp(snap.round(tick, step) -| note.tick, shortest, max_ticks - note.tick);
                if (length == note.length) return;
                const by = @as(i64, length) - note.length;
                for (notes, 0..) |*other, i| {
                    if (i != grab.note and !(grab.group and other.selected)) continue;
                    other.length = @intCast(std.math.clamp(@as(i64, other.length) + by, shortest, max_ticks - other.tick));
                    // Stretched, a step becomes a note that ends.
                    other.one_shot = false;
                }
                self.last_length = length;
                app.dirty = true;
            },
            .paint => |row| {
                const at = snap.floor(tick, step);
                if (at < row.next or at + self.last_length > max_ticks) return;
                const key = self.keyAt(grid, mouse.y);
                _ = app.project.addNote(index, .{ .tick = at, .length = self.last_length, .key = key }) catch return;
                self.drag = .{ .paint = .{ .next = at + self.last_length } };
                self.sound(app, slot, key);
                app.dirty = true;
            },
            .box => |box| {
                const area = boxRect(box.from, mouse);
                for (notes) |*note| {
                    if (rl.checkCollisionRecs(area, self.noteRect(grid, note.*))) note.selected = true else if (!box.add) note.selected = false;
                }
            },
            .stroke => |action| self.stroke(app, grid, index, action),
            .listen => self.listen(app, grid, index),
            .slice => {},
        }
    }

    /// Sounds the channel's notes under the mouse, as a controller's keys on the channel a
    /// controller plays: a note starts when the mouse reaches it and ends when it leaves.
    fn listen(self: *Piano, app: *App, grid: Rect, index: usize) void {
        const tick = self.tickAt(grid, app.ui.input.mouse.x);
        var under: [128]?Note = @splat(null);
        for (app.project.notes(index)) |note| {
            const from: f64 = @floatFromInt(note.tick);
            if (note.muted or tick < from or tick >= from + @as(f64, @floatFromInt(@max(note.length, 1)))) continue;
            if (under[note.key] == null) under[note.key] = note;
        }
        for (&self.listening, under, 0..) |*sounding, wanted, key| {
            const start: ?u32 = if (wanted) |note| note.tick else null;
            if (sounding.* == start) continue;
            // Another note on the same key starts it again.
            if (sounding.* != null) app.send(.{ .live = .{ .note_off = @intCast(key) } });
            if (wanted) |note| {
                const velocity: u8 = @intFromFloat(std.math.clamp(@round(note.velocity * 127), 1, 127));
                app.send(.{ .live = .{ .note_on = .{ .key = @intCast(key), .velocity = velocity } } });
            }
            sounding.* = start;
        }
    }

    fn boxRect(a: rl.Vector2, b: rl.Vector2) Rect {
        return .{ .x = @min(a.x, b.x), .y = @min(a.y, b.y), .width = @abs(a.x - b.x), .height = @abs(a.y - b.y) };
    }

    fn startStroke(self: *Piano, app: *App, grid: Rect, index: usize, action: Stroke) void {
        self.drag = .{ .stroke = action };
        self.stroke(app, grid, index, action);
    }

    /// Erases, mutes or unmutes the notes the held button's stroke passes this frame.
    /// Fills `empty` with the edit menu's items and opens it: below Edit, or where a right click
    /// asked for it.
    fn openEdit(self: *const Piano, app: *App, index: usize, empty: dropdown.List) void {
        var list = empty;
        const notes = app.project.notes(index);
        const selection = edits.anySelected(notes);
        for (std.enums.values(EditItem)) |item| list.add(item.label(), .{
            .hint = item.keys(),
            .divided = item == .quantize,
            .enabled = switch (item) {
                .cut, .copy, .duplicate, .delete => selection,
                .paste => self.clipboard.items.len > 0,
                .select_all => notes.len > 0,
                else => notes.len > 0,
            },
        });
        app.openDropdown(list);
    }

    fn stroke(self: *const Piano, app: *App, grid: Rect, index: usize, action: Stroke) void {
        const ui = &app.ui;
        var n = app.project.notes(index).len;
        while (n > 0) {
            n -= 1;
            const note = &app.project.notes(index)[n];
            if (!ui.stroked(paint.intersect(grid, self.noteRect(grid, note.*)))) continue;
            switch (action) {
                .erase => app.project.removeNote(index, n),
                .mute, .unmute => {
                    const muted = action == .mute;
                    if (note.muted == muted) continue;
                    note.muted = muted;
                },
            }
            app.dirty = true;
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

    /// Drawing across the lane sets the notes whose stems it passes; with the right button, it
    /// puts them back to the default.
    fn laneEdit(self: *Piano, app: *App, layout: Layout, index: usize) void {
        const ui = &app.ui;
        const in = ui.input;
        const lane = layout.lane;
        if (ui.pressed(lane)) ui.active = .{ .kind = .lane };
        if (in.right_pressed and ui.over(lane)) ui.active = .{ .kind = .lane_reset };
        const resetting = ui.active.kind == .lane_reset;
        if (!(ui.active.kind == .lane and in.left_down) and !(resetting and in.right_down)) return;
        const mouse = in.mouse;
        const from = if (in.left_pressed or in.right_pressed) mouse.x else ui.last_mouse.x;
        const param = self.lane_param;
        const value = if (resetting) param.default() else param.at(lane, mouse.y);
        // With a selection, only the selected notes.
        const only_selected = edits.anySelected(app.project.notes(index));
        for (app.project.notes(index)) |*note| {
            if (only_selected and !note.selected) continue;
            const x = self.xOf(layout.grid, note.tick);
            if (x < @min(from, mouse.x) - metrics.lane_reach or x > @max(from, mouse.x) + metrics.lane_reach) continue;
            const before = param.get(note.*);
            param.set(note, value);
            if (param.get(note.*) != before) app.dirty = true;
        }
        param.tooltip(ui, value);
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
                paint.fill(.{ .x = grid.x, .y = y, .width = grid.width, .height = self.key_height }, paint.faded(theme.color.text, theme.opacity.lane));
            }
            if (key % 12 == 0) {
                paint.fill(.{ .x = grid.x, .y = y + self.key_height - 1, .width = grid.width, .height = 1 }, paint.faded(theme.color.text, theme.opacity.octave));
            }
            if (key == 0) break;
        }
        ui.popClip();

        const both: Rect = .{ .x = grid.x, .y = grid.y, .width = grid.width, .height = grid.height };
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

    /// The pattern's other channels' notes, faintly, so the parts can be lined up.
    fn drawGhosts(self: *const Piano, app: *App, layout: Layout, index: usize) void {
        const ui = &app.ui;
        ui.pushClip(layout.grid);
        defer ui.popClip();
        for (app.project.channels.items, 0..) |channel, i| {
            if (i == index) continue;
            const color = paint.faded(theme.channelColor(app.project.channelHue(channel.slot)), theme.opacity.ghost);
            for (app.project.notes(i)) |note| {
                const area = self.noteRect(layout.grid, note);
                if (area.x > layout.grid.x + layout.grid.width or area.x + area.width < layout.grid.x) continue;
                paint.rounded(area, theme.radius.small, color);
            }
        }
    }

    fn drawNotes(self: *const Piano, app: *App, layout: Layout, index: usize, color: rl.Color) void {
        const ui = &app.ui;
        const grid = layout.grid;
        const lane = layout.lane;
        const mouse = ui.input.mouse;
        ui.pushClip(grid);
        for (app.project.notes(index)) |note| {
            const area = self.noteRect(grid, note);
            if (note.selected) {
                const ring = metrics.ring;
                paint.outline(.{ .x = area.x - ring, .y = area.y - ring, .width = area.width + 2 * ring, .height = area.height + 2 * ring }, theme.radius.small + ring, ring, theme.color.accent);
            }
            // A muted note is only its outline.
            if (note.muted) paint.outline(area, theme.radius.small, metrics.muted_line, color) else paint.rounded(area, theme.radius.small, color);
            if (area.width >= metrics.named_width and self.key_height >= metrics.named_height) {
                var buffer: [8]u8 = undefined;
                ui.fonts.drawIn(.caption, noteName(&buffer, note.key), .{
                    .x = area.x + theme.space.xs,
                    .y = area.y,
                    .width = area.width - theme.space.xs,
                    .height = area.height,
                }, if (note.muted) color else theme.color.widget, .left);
            }
        }
        if (self.drag) |drag| switch (drag) {
            .box => |box| {
                const area = boxRect(box.from, mouse);
                paint.fill(area, paint.faded(theme.color.accent, theme.opacity.box));
                paint.outline(area, 0, 1, paint.faded(theme.color.accent, theme.opacity.box_edge));
            },
            .slice => |cut| {
                const key = self.keyAt(grid, mouse.y);
                const top = self.yOf(grid, @max(key, cut.key));
                const bottom = self.yOf(grid, @min(key, cut.key)) + self.key_height;
                paint.fill(.{ .x = self.xOf(grid, cut.tick) - metrics.slice_line / 2.0, .y = top, .width = metrics.slice_line, .height = bottom - top }, theme.color.accent);
            },
            else => {},
        };
        // The play tool's line: where it plays.
        if (self.drag) |drag| if (drag == .listen) {
            const x = std.math.clamp(app.ui.input.mouse.x, grid.x, grid.x + grid.width);
            paint.fill(.{ .x = x - metrics.playhead / 2.0, .y = grid.y, .width = metrics.playhead, .height = grid.height }, theme.color.soft);
        };
        if (app.project.mode == .pattern) {
            const x = self.playheadX(app, grid);
            paint.fill(.{ .x = x - metrics.playhead / 2.0, .y = grid.y, .width = metrics.playhead, .height = grid.height }, theme.color.accent);
        }
        ui.popClip();

        if (!self.lane_open) return;
        const param = self.lane_param;
        // Where the stems start: the bottom, or the middle of a two-sided lane.
        const room = lane.height - metrics.lane_dot;
        const base = if (param.twoSided()) @round(lane.y + lane.height / 2) else lane.y + lane.height - 1;
        const reach = if (param.twoSided()) room / 2 else room;
        paint.fill(.{ .x = lane.x, .y = base, .width = lane.width, .height = 1 }, theme.color.line);
        const ends = param.ends();
        const scale = paint.inset(layout.lane_scale, theme.space.xs);
        ui.fonts.drawIn(.label, ends[0], .{ .x = scale.x, .y = lane.y, .width = scale.width, .height = metrics.lane_dot * 3 }, theme.color.soft, .right);
        ui.fonts.drawIn(.label, ends[1], .{ .x = scale.x, .y = lane.y + lane.height - metrics.lane_dot * 3, .width = scale.width, .height = metrics.lane_dot * 3 }, theme.color.soft, .right);

        // Stems may stick out of the lane by their dot.
        const stems: Rect = .{ .x = lane.x, .y = lane.y - metrics.lane_dot - metrics.ring, .width = lane.width, .height = lane.height + 2 * (metrics.lane_dot + metrics.ring) };
        ui.pushClip(stems);
        defer ui.popClip();
        for (app.project.notes(index)) |note| {
            const x = self.xOf(grid, note.tick) + metrics.lane_dot;
            const tip = base - param.get(note) * reach;
            const shade = if (note.muted) paint.faded(color, theme.opacity.muted) else color;
            paint.fill(.{ .x = x - metrics.lane_stem / 2.0, .y = @min(tip, base), .width = metrics.lane_stem, .height = @max(1, @abs(base - tip)) }, shade);
            if (note.selected) paint.circle(x, tip, metrics.lane_dot + metrics.ring, theme.color.accent);
            paint.circle(x, tip, metrics.lane_dot, shade);
        }
    }

    fn playheadX(self: *const Piano, app: *const App, grid: Rect) f32 {
        return @round(grid.x + @as(f32, @floatCast(app.tick / ppq)) * self.beat_width - self.scroll_x);
    }

    /// Bar numbers and beats over the grid, and the playhead's head.
    fn drawRuler(self: *const Piano, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const ruler = layout.ruler;
        ui.pushClip(ruler);
        defer ui.popClip();
        const bottom = ruler.y + ruler.height;
        paint.fill(.{ .x = ruler.x, .y = bottom - 1, .width = ruler.width, .height = 1 }, theme.color.hover);
        var tick = snap.floor(self.tickAt(layout.grid, ruler.x), ppq);
        while (self.xOf(layout.grid, tick) <= ruler.x + ruler.width) : (tick += ppq) {
            const x = @round(self.xOf(layout.grid, tick));
            if (tick % bar_ticks == 0) {
                paint.fill(.{ .x = x, .y = ruler.y + theme.space.xs, .width = 1, .height = ruler.height - theme.space.xs }, theme.color.hover);
                var buffer: [12]u8 = undefined;
                ui.fonts.drawIn(.label, text.format(&buffer, "{d}", .{tick / bar_ticks + 1}), .{
                    .x = x + theme.space.xs + 1,
                    .y = ruler.y + theme.space.xs,
                    .width = self.beat_width * 4,
                    .height = ruler.height - theme.space.xs - metrics.ruler_tick,
                }, theme.color.soft, .left);
            } else {
                paint.fill(.{ .x = x, .y = bottom - metrics.ruler_tick, .width = 1, .height = metrics.ruler_tick }, theme.color.hover);
            }
        }
        if (app.project.mode != .pattern) return;
        const x = self.playheadX(app, layout.grid);
        const half = metrics.head_width / 2.0;
        rl.drawTriangle(.{ .x = x - half, .y = bottom - metrics.head_height }, .{ .x = x, .y = bottom }, .{ .x = x + half, .y = bottom - metrics.head_height }, theme.color.accent);
    }

    /// The lane's fold button, what it sets, and a line to the right edge.
    fn drawLaneBar(self: *const Piano, app: *App, layout: Layout) void {
        const ui = &app.ui;
        const toggle = layout.laneToggle();
        _ = button.frame(ui, toggle, .ghost);
        const chevron: Rect = .{
            .x = toggle.x + (toggle.width - metrics.lane_chevron) / 2,
            .y = toggle.y + (toggle.height - metrics.lane_chevron) / 2,
            .width = metrics.lane_chevron,
            .height = metrics.lane_chevron,
        };
        icons.draw(if (self.lane_open) .down else .next, chevron, theme.color.soft);
        if (ui.over(toggle)) ui.tooltip("{s}", .{if (self.lane_open) "Fold the lane away" else "Show the lane"});
        const pick = layout.laneParam(ui, self.lane_param);
        if (dropdown.frame(ui, pick, "", self.lane_param.label(), null, app.dropdownOpen(.piano_lane))) {
            var list: dropdown.List = .{ .owner = .piano_lane, .anchor = pick, .current = @backingInt(self.lane_param) };
            for (std.enums.values(LaneParam)) |param| list.add(param.label(), .{});
            app.openDropdown(list);
        }
        const right = layout.lane_bar.x + layout.lane_bar.width;
        const from = pick.x + pick.width + theme.space.s;
        paint.fill(.{ .x = from, .y = toggle.y + toggle.height / 2, .width = right - from, .height = 1 }, theme.color.line);
    }

    fn isBlack(key: u8) bool {
        return switch (key % 12) {
            1, 3, 6, 8, 10 => true,
            else => false,
        };
    }

    /// Named so that key 60 is C5.
    pub fn noteName(buffer: *[8]u8, key: u8) [:0]const u8 {
        const names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
        return text.format(buffer, "{s}{d}", .{ names[key % 12], key / 12 });
    }
};
