//! The floating widgets: which are open, where, and in what order; moving and resizing them.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("theme.zig");
const window = @import("components/window.zig");
const Ui = @import("ui.zig").Ui;

const Rect = rl.Rectangle;

pub const WindowId = enum {
    browser,
    channels,

    pub fn title(self: WindowId) [:0]const u8 {
        return switch (self) {
            .browser => "Browser",
            .channels => "Channels",
        };
    }

    fn minSize(self: WindowId) rl.Vector2 {
        return switch (self) {
            .browser => .{ .x = theme.browser.min_width, .y = theme.browser.min_height },
            .channels => .{ .x = theme.channels.min_width, .y = theme.channels.min_height },
        };
    }
};

const count = std.enums.values(WindowId).len;

pub const Window = struct {
    open: bool = true,
    /// Where the user put it. Null follows the default layout, which follows the main window.
    placed: ?Rect = null,
};

const Grab = struct {
    id: WindowId,
    kind: enum { move, resize },
    /// The mouse and the widget when it was grabbed.
    mouse: rl.Vector2,
    start: Rect,
};

pub const Desktop = struct {
    windows: std.EnumArray(WindowId, Window) = .initFill(.{}),
    /// Back to front.
    order: [count]WindowId = .{ .browser, .channels },
    grab: ?Grab = null,

    /// Where `id` is, kept inside `area`.
    pub fn rect(self: *const Desktop, id: WindowId, area: Rect) Rect {
        const wanted = self.windows.get(id).placed orelse default(id, area);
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

    /// The browser down the left, the channels beside it.
    fn default(id: WindowId, area: Rect) Rect {
        const margin = theme.desktop.margin;
        const left = area.x + margin;
        const top = area.y + margin;
        const height = area.height - 2 * margin;
        return switch (id) {
            .browser => .{ .x = left, .y = top, .width = theme.browser.width, .height = height },
            .channels => blk: {
                const x = left + theme.browser.width + theme.desktop.gap;
                break :blk .{ .x = x, .y = top, .width = area.x + area.width - margin - x, .height = height };
            },
        };
    }

    pub fn isOpen(self: *const Desktop, id: WindowId) bool {
        return self.windows.get(id).open;
    }

    pub fn close(self: *Desktop, id: WindowId) void {
        self.windows.getPtr(id).open = false;
    }

    /// Opens a closed widget on top, or closes an open one.
    pub fn toggle(self: *Desktop, id: WindowId) void {
        const w = self.windows.getPtr(id);
        w.open = !w.open;
        if (w.open) self.raise(id);
    }

    pub fn raise(self: *Desktop, id: WindowId) void {
        const at = std.mem.findScalar(WindowId, &self.order, id).?;
        std.mem.copyForwards(WindowId, self.order[at .. count - 1], self.order[at + 1 ..]);
        self.order[count - 1] = id;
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
        if (!ui.input.left_pressed and !ui.input.right_pressed) return;
        self.raise(id);
        if (!ui.input.left_pressed) return;
        const at = self.rect(id, area);
        const on = struct {
            fn f(point: rl.Vector2, r: Rect) bool {
                return rl.checkCollisionPointRec(point, r);
            }
        }.f;
        const kind: @FieldType(Grab, "kind") = if (on(mouse, window.resizeGrip(at)))
            .resize
        else if (on(mouse, window.titleBar(at)) and !on(mouse, window.closeButton(at)))
            .move
        else
            return;
        self.grab = .{ .id = id, .kind = kind, .mouse = mouse, .start = at };
        // The widget's content mustn't react to this press too.
        ui.press_taken = true;
    }
};

test "raising keeps the others in order" {
    var desktop: Desktop = .{};
    desktop.raise(.browser);
    try std.testing.expectEqual([_]WindowId{ .channels, .browser }, desktop.order);
    desktop.raise(.browser);
    try std.testing.expectEqual([_]WindowId{ .channels, .browser }, desktop.order);
}
