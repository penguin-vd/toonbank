//! The widgets: which are open, where, and in what order. The browser is a fixed panel down the
//! left, always open. The others float: each opens on top, in the middle of the room beside the
//! browser, at its default size. Where it is moved or resized to lasts until it is closed.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("theme.zig");
const window = @import("components/window.zig");
const piano = @import("views/piano.zig");
const playlist = @import("views/playlist.zig");
const channels = @import("views/channels.zig");
const effect_view = @import("views/effect.zig");
const Ui = @import("ui.zig").Ui;

const Rect = rl.Rectangle;

/// In the order the dock shows them.
pub const WindowId = enum {
    browser,
    channels,
    playlist,
    piano,
    mixer,
    /// The plugin widgets, one plugin each: opened from the mixer or a channel, not the dock,
    /// and not remembered. As many as `max_effects`.
    effect_0,
    effect_1,
    effect_2,
    effect_3,
    effect_4,
    effect_5,
    effect_6,
    effect_7,

    /// Plugin widget `i`.
    pub fn effect(i: usize) WindowId {
        return @fromBackingInt(@intCast(@backingInt(WindowId.effect_0) + i));
    }

    /// Which plugin widget it is, if it is one.
    pub fn effectIndex(self: WindowId) ?usize {
        const n = @backingInt(self);
        return if (n >= @backingInt(WindowId.effect_0)) n - @backingInt(WindowId.effect_0) else null;
    }

    pub fn title(self: WindowId) [:0]const u8 {
        return switch (self) {
            .browser => "Browser",
            .channels => "Channels",
            .playlist => "Playlist",
            .piano => "Piano roll",
            .mixer => "Mixer",
            else => "Effect",
        };
    }

    /// Whether it opens again at the next start if it was open.
    pub fn remembered(self: WindowId) bool {
        return self.effectIndex() == null;
    }

    /// A fixed one stays in its place, under the floating ones, and is always open.
    pub fn fixed(self: WindowId) bool {
        return self == .browser;
    }

    fn defaultSize(self: WindowId) rl.Vector2 {
        return switch (self) {
            .browser => unreachable, // fixed
            .channels => .{ .x = theme.channels.default_width, .y = theme.channels.default_height },
            .playlist => .{ .x = theme.playlist.default_width, .y = theme.playlist.default_height },
            .piano => .{ .x = theme.piano.default_width, .y = theme.piano.default_height },
            .mixer => .{ .x = theme.mixer.default_width, .y = theme.mixer.default_height },
            else => .{ .x = theme.effect.default_width, .y = theme.effect.default_height },
        };
    }

    fn minSize(self: WindowId) rl.Vector2 {
        return switch (self) {
            .browser => unreachable, // fixed
            .channels => .{ .x = theme.channels.min_width, .y = theme.channels.min_height },
            .playlist => .{ .x = theme.playlist.min_width, .y = theme.playlist.min_height },
            .piano => .{ .x = theme.piano.min_width, .y = theme.piano.min_height },
            .mixer => .{ .x = theme.mixer.min_width, .y = theme.mixer.min_height },
            else => .{ .x = theme.effect.min_width, .y = theme.effect.min_height },
        };
    }

    /// Whether `point` is on a control of its own in its title bar, where a press doesn't move it.
    fn onControl(self: WindowId, at: Rect, point: rl.Vector2) bool {
        return switch (self) {
            .playlist => rl.checkCollisionPointRec(point, playlist.Bar.init(at).controls()),
            .piano => rl.checkCollisionPointRec(point, piano.Bar.init(at).controls()),
            .channels => channels.Bar.init(at).holds(point),
            .browser, .mixer => false,
            else => effect_view.Bar.init(at).holds(point),
        };
    }
};

const count = std.enums.values(WindowId).len;
pub const max_effects = count - @backingInt(WindowId.effect_0);

/// The widgets that open and close, in the dock's order.
pub const floating = [_]WindowId{ .channels, .playlist, .piano, .mixer };

pub const Window = struct {
    open: bool = false,
    /// Where the user put it. Null is the middle, at the default size.
    placed: ?Rect = null,
    /// A size it must have, set by what it shows (a plugin's editor).
    fit: ?Fit = null,
    /// The size the user dragged a fitted widget's corner to, until what it shows takes it.
    wish: ?rl.Vector2 = null,
};

pub const Fit = struct {
    size: rl.Vector2,
    /// Whether what it shows can take another size: then its corner asks for one.
    resizable: bool = false,
};

const Grab = struct {
    id: WindowId,
    kind: enum { move, resize },
    /// The mouse and the widget when it was grabbed.
    mouse: rl.Vector2,
    start: Rect,
};

pub const Desktop = struct {
    /// At the start the browser and the channels are open.
    windows: std.EnumArray(WindowId, Window) = .initDefault(.{}, .{
        .browser = .{ .open = true },
        .channels = .{ .open = true },
        .playlist = .{ .open = true },
    }),
    /// The widgets keep themselves laid out side by side, filling the room, as they open and
    /// close: until the user moves or resizes one, and again after "Arrange the widgets".
    tidy: bool = true,
    /// Which were open, and in what room, when they were last laid out.
    tidied: struct { open: u8 = 0, width: f32 = 0, height: f32 = 0 } = .{},
    /// Back to front.
    order: [count]WindowId = .{ .browser, .effect_0, .effect_1, .effect_2, .effect_3, .effect_4, .effect_5, .effect_6, .effect_7, .mixer, .playlist, .piano, .channels },
    grab: ?Grab = null,

    /// Where `id` is, kept inside `area`.
    pub fn rect(self: *const Desktop, id: WindowId, area: Rect) Rect {
        if (id.fixed()) return panel(area);
        const w = self.windows.get(id);
        var wanted = w.placed orelse centred(if (w.fit) |f| f.size else id.defaultSize(), besidePanel(area));
        if (w.fit) |f| {
            wanted.width = f.size.x;
            wanted.height = f.size.y;
        }
        const min = id.minSize();
        const width = std.math.clamp(wanted.width, min.x, @max(min.x, area.width));
        const height = std.math.clamp(wanted.height, min.y, @max(min.y, area.height));
        return .{
            .x = std.math.clamp(wanted.x, area.x, @max(area.x, area.x + area.width - width)),
            .y = std.math.clamp(wanted.y, area.y, @max(area.y, area.y + area.height - height)),
            .width = width,
            .height = height,
        };
    }

    /// The browser's place: down the left.
    fn panel(area: Rect) Rect {
        const margin = theme.desktop.margin;
        return .{
            .x = area.x + margin,
            .y = area.y + margin,
            .width = theme.browser.width,
            .height = area.height - 2 * margin,
        };
    }

    fn besidePanel(area: Rect) Rect {
        const taken = theme.desktop.margin + theme.browser.width;
        return .{ .x = area.x + taken, .y = area.y, .width = area.width - taken, .height = area.height };
    }

    /// `size`, or as much of it as fits, in the middle of `room`.
    fn centred(size: rl.Vector2, room: Rect) Rect {
        const width = @min(size.x, room.width - 2 * theme.desktop.margin);
        const height = @min(size.y, room.height - 2 * theme.desktop.margin);
        return .{
            .x = @round(room.x + (room.width - width) / 2),
            .y = @round(room.y + (room.height - height) / 2),
            .width = width,
            .height = height,
        };
    }

    pub fn isOpen(self: *const Desktop, id: WindowId) bool {
        return self.windows.get(id).open;
    }

    /// Gives `id` a size of what it shows, or lets it be sized by the user again if null.
    pub fn fit(self: *Desktop, id: WindowId, to: ?Fit) void {
        self.windows.getPtr(id).fit = to;
    }

    /// The size the user asked a fitted widget for by its corner, once.
    pub fn takeWish(self: *Desktop, id: WindowId) ?rl.Vector2 {
        const w = self.windows.getPtr(id);
        defer w.wish = null;
        return w.wish;
    }

    /// Whether the user may resize `id` by its corner.
    pub fn resizable(self: *const Desktop, id: WindowId) bool {
        if (id.fixed()) return false;
        const f = self.windows.get(id).fit orelse return true;
        return f.resizable;
    }

    pub fn close(self: *Desktop, id: WindowId) void {
        if (id.fixed()) return;
        self.windows.getPtr(id).open = false;
    }

    /// Lays the widgets out again if they keep themselves so and one opened or closed, or the
    /// room changed.
    pub fn keepTidy(self: *Desktop, area: Rect) void {
        if (!self.tidy) return;
        var open: u8 = 0;
        for (floating, 0..) |id, i| open |= @as(u8, @intFromBool(self.isOpen(id))) << @intCast(i);
        if (open == self.tidied.open and area.width == self.tidied.width and area.height == self.tidied.height) return;
        self.tidied = .{ .open = open, .width = area.width, .height = area.height };
        self.arrange(area);
    }

    /// Lays the open widgets out beside the browser so that none covers another: one fills the
    /// room; the playlist takes the upper part with the others below it; without it they share
    /// the room in two rows.
    pub fn arrange(self: *Desktop, area: Rect) void {
        self.tidy = true;
        const margin = theme.desktop.margin;
        const fixed = panel(area);
        const room: Rect = .{
            .x = fixed.x + fixed.width + margin,
            .y = area.y + margin,
            .width = area.x + area.width - margin - (fixed.x + fixed.width + margin),
            .height = area.height - 2 * margin,
        };
        var open: [floating.len]WindowId = undefined;
        var n: usize = 0;
        for (floating) |id| if (self.isOpen(id)) {
            open[n] = id;
            n += 1;
        };
        if (n == 0) return;
        // The playlist first: it is what the others are arranged around.
        for (open[0..n], 0..) |id, i| if (id == .playlist) {
            std.mem.swap(WindowId, &open[0], &open[i]);
        };
        const top: usize = if (n <= 2 or open[0] == .playlist) 1 else n - n / 2;
        // The lower row is as tall as its tallest needs, at least; a row's width is shared out by
        // what each needs.
        var lower = @round((room.height - margin) * (1 - theme.desktop.upper_share));
        for (open[top..n]) |id| lower = @max(lower, id.minSize().y);
        const upper = if (n == 1) room.height else room.height - margin - lower;
        for ([_][]const WindowId{ open[0..top], open[top..n] }, 0..) |row, r| {
            var needed: f32 = 0;
            for (row) |id| needed += id.minSize().x;
            const spare = room.width - @as(f32, @floatFromInt(row.len -| 1)) * margin;
            var x = room.x;
            for (row) |id| {
                const wide = @round(spare * id.minSize().x / needed);
                self.windows.getPtr(id).placed = .{
                    .x = x,
                    .y = if (r == 1) room.y + upper + margin else room.y,
                    .width = wide,
                    .height = if (r == 1) lower else upper,
                };
                x += wide + margin;
            }
        }
    }

    /// Opens a closed widget on top, or closes an open one.
    pub fn toggle(self: *Desktop, id: WindowId) void {
        if (id.fixed()) return;
        if (self.isOpen(id)) return self.close(id);
        self.windows.set(id, .{ .open = true, .fit = self.windows.get(id).fit });
        self.raise(id);
    }

    /// Brings a floating widget to the front.
    pub fn raise(self: *Desktop, id: WindowId) void {
        if (id.fixed()) return;
        const at = std.mem.findScalar(WindowId, &self.order, id).?;
        std.mem.copyForwards(WindowId, self.order[at .. count - 1], self.order[at + 1 ..]);
        self.order[count - 1] = id;
    }

    /// The widget in front, if any is open.
    pub fn front(self: *const Desktop) ?WindowId {
        var i: usize = count;
        while (i > 0) {
            i -= 1;
            if (self.isOpen(self.order[i])) return self.order[i];
        }
        return null;
    }

    /// The frontmost open widget at `point`.
    pub fn topAt(self: *const Desktop, point: rl.Vector2, area: Rect) ?WindowId {
        var i: usize = count;
        while (i > 0) {
            i -= 1;
            const id = self.order[i];
            if (self.isOpen(id) and rl.checkCollisionPointRec(point, self.rect(id, area))) return id;
        }
        return null;
    }

    /// Raises what was clicked and moves or resizes what is held. `under` is the widget the mouse
    /// is on, if nothing is over it.
    pub fn update(self: *Desktop, ui: *Ui, area: Rect, under: ?WindowId) void {
        const mouse = ui.input.mouse;
        if (self.grab) |grab| {
            if (!ui.input.left_down) {
                self.grab = null;
                return;
            }
            const dx = mouse.x - grab.mouse.x;
            const dy = mouse.y - grab.mouse.y;
            // A click that doesn't move leaves the widget following the layout.
            if (dx == 0 and dy == 0 and self.windows.get(grab.id).placed == null) return;
            var next = grab.start;
            switch (grab.kind) {
                .move => {
                    next.x += dx;
                    next.y += dy;
                },
                .resize => {
                    const min = grab.id.minSize();
                    next.width = std.math.clamp(next.width + dx, min.x, area.x + area.width - next.x);
                    next.height = std.math.clamp(next.height + dy, min.y, @max(min.y, area.y + area.height - next.y));
                },
            }
            const w = self.windows.getPtr(grab.id);
            if (grab.kind == .resize and w.fit != null) {
                // What it shows decides its size: it is asked for this one, where it stands.
                w.wish = .{ .x = next.width, .y = next.height };
                w.placed = .{ .x = grab.start.x, .y = grab.start.y, .width = grab.start.width, .height = grab.start.height };
                return;
            }
            w.placed = next;
            // Kept as it is shown, so a drag past an edge doesn't have to be dragged back first.
            w.placed = self.rect(grab.id, area);
            return;
        }

        const id = under orelse return;
        if (id.fixed()) return;
        if (!ui.input.left_pressed and !ui.input.right_pressed) return;
        self.raise(id);
        if (!ui.input.left_pressed) return;
        const at = self.rect(id, area);
        const on = struct {
            fn f(point: rl.Vector2, r: Rect) bool {
                return rl.checkCollisionPointRec(point, r);
            }
        }.f;
        const kind: @FieldType(Grab, "kind") = if (self.resizable(id) and on(mouse, window.resizeGrip(at)))
            .resize
        else if (on(mouse, window.titleBar(at)) and !on(mouse, window.closeButton(at)) and
            !id.onControl(at, mouse))
            .move
        else
            return;
        self.grab = .{ .id = id, .kind = kind, .mouse = mouse, .start = at };
        // From here on the widgets are where the user puts them.
        if (id.effectIndex() == null) self.tidy = false;
        // The widget's content mustn't react to this press too.
        ui.press_taken = true;
    }
};

test "raising keeps the others in order, and the fixed panel underneath" {
    var desktop: Desktop = .{};
    desktop.raise(.playlist);
    try std.testing.expectEqual([_]WindowId{ .browser, .piano, .channels, .playlist }, desktop.order);
    desktop.raise(.browser);
    try std.testing.expectEqual([_]WindowId{ .browser, .piano, .channels, .playlist }, desktop.order);
}
