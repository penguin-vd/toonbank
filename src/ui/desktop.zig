//! The widgets: which are open, where, and in what order. The browser is a fixed panel down the
//! left, always open. The others float: each opens on top, in the middle of the room beside the
//! browser, at its default size. Where it is moved or resized to lasts until it is closed.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("theme.zig");
const window = @import("components/window.zig");
const piano = @import("views/piano.zig");
const channels = @import("views/channels.zig");
const effect = @import("views/effect.zig");
const Ui = @import("ui.zig").Ui;

const Rect = rl.Rectangle;

/// In the order the dock shows them.
pub const WindowId = enum {
    browser,
    channels,
    playlist,
    piano,
    mixer,
    /// One mixer effect's knobs: opened from the mixer, not the dock, and not remembered.
    effect,

    pub fn title(self: WindowId) [:0]const u8 {
        return switch (self) {
            .browser => "Browser",
            .channels => "Channels",
            .playlist => "Playlist",
            .piano => "Piano roll",
            .mixer => "Mixer",
            .effect => "Effect",
        };
    }

    /// Whether it opens again at the next start if it was open.
    pub fn remembered(self: WindowId) bool {
        return self != .effect;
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
            .effect => .{ .x = theme.effect.default_width, .y = theme.effect.default_height },
        };
    }

    fn minSize(self: WindowId) rl.Vector2 {
        return switch (self) {
            .browser => unreachable, // fixed
            .channels => .{ .x = theme.channels.min_width, .y = theme.channels.min_height },
            .playlist => .{ .x = theme.playlist.min_width, .y = theme.playlist.min_height },
            .piano => .{ .x = theme.piano.min_width, .y = theme.piano.min_height },
            .mixer => .{ .x = theme.mixer.min_width, .y = theme.mixer.min_height },
            .effect => .{ .x = theme.effect.min_width, .y = theme.effect.min_height },
        };
    }

    /// Whether `point` is on a control of its own in its title bar, where a press doesn't move it.
    fn onControl(self: WindowId, at: Rect, point: rl.Vector2) bool {
        return switch (self) {
            .playlist => rl.checkCollisionPointRec(point, window.controls(at)),
            .piano => rl.checkCollisionPointRec(point, piano.Bar.init(at).controls()) or
                rl.checkCollisionPointRec(point, window.controls(at)),
            .channels => channels.Bar.init(at).holds(point),
            .effect => effect.Bar.init(at).holds(point),
            .browser, .mixer => false,
        };
    }
};

const count = std.enums.values(WindowId).len;

/// The widgets that open and close, in the dock's order.
pub const floating = [_]WindowId{ .channels, .playlist, .piano, .mixer };

pub const Window = struct {
    open: bool = false,
    /// Where the user put it. Null is the middle, at the default size.
    placed: ?Rect = null,
    /// A size it must have, set by what it shows (a plugin's editor): it can't be resized then.
    fit: ?rl.Vector2 = null,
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
    windows: std.EnumArray(WindowId, Window) = .init(.{
        .browser = .{ .open = true },
        .channels = .{ .open = true },
        .playlist = .{},
        .piano = .{},
        .mixer = .{},
        .effect = .{},
    }),
    /// Back to front.
    order: [count]WindowId = .{ .browser, .effect, .mixer, .playlist, .piano, .channels },
    grab: ?Grab = null,

    /// Where `id` is, kept inside `area`.
    pub fn rect(self: *const Desktop, id: WindowId, area: Rect) Rect {
        if (id.fixed()) return panel(area);
        const w = self.windows.get(id);
        var wanted = w.placed orelse centred(w.fit orelse id.defaultSize(), besidePanel(area));
        if (w.fit) |size| {
            wanted.width = size.x;
            wanted.height = size.y;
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

    /// Gives `id` the size `size`, or lets it be sized again by the user if null.
    pub fn fit(self: *Desktop, id: WindowId, size: ?rl.Vector2) void {
        self.windows.getPtr(id).fit = size;
    }

    /// Whether the user may resize `id` by its corner.
    pub fn resizable(self: *const Desktop, id: WindowId) bool {
        return !id.fixed() and self.windows.get(id).fit == null;
    }

    pub fn close(self: *Desktop, id: WindowId) void {
        if (id.fixed()) return;
        self.windows.getPtr(id).open = false;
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
