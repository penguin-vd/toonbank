//! A thin bar beside something that scrolls: where the view is in the whole, and a thumb to drag
//! it by. Nothing is drawn while everything fits.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const ui_zig = @import("../ui.zig");
const Ui = ui_zig.Ui;

const Rect = rl.Rectangle;
const metrics = theme.scrollbar;

pub const Edge = enum { bottom, right };

/// The bar's place just past an edge of `view`, in the margin around it.
pub fn outside(view: Rect, edge: Edge) Rect {
    return switch (edge) {
        .bottom => .{ .x = view.x, .y = view.y + view.height + metrics.gap, .width = view.width, .height = metrics.thickness },
        .right => .{ .x = view.x + view.width + metrics.gap, .y = view.y, .width = metrics.thickness, .height = view.height },
    };
}

/// Where the thumb is in `track`, for `visible` of `whole` scrolled by `scroll`; null if all of
/// it is in view. Pure, so the probe can drag it.
pub fn thumb(track: Rect, scroll: f32, visible: f32, whole: f32) ?Rect {
    if (whole <= visible or visible <= 0) return null;
    const across = track.width > track.height;
    const room = if (across) track.width else track.height;
    const length = @max(metrics.thumb_min, room * visible / whole);
    if (length >= room) return null;
    const at = (room - length) * std.math.clamp(scroll / (whole - visible), 0, 1);
    return if (across)
        .{ .x = track.x + at, .y = track.y, .width = length, .height = track.height }
    else
        .{ .x = track.x, .y = track.y + at, .width = track.width, .height = length };
}

/// Draws the bar in `track` and lets it be dragged; a press beside the thumb brings it there.
/// Changes `scroll`, which the caller keeps within its bounds as always.
pub fn frame(ui: *Ui, id: ui_zig.Id, track: Rect, scroll: *f32, visible: f32, whole: f32) void {
    const at = thumb(track, scroll.*, visible, whole) orelse return;
    const across = track.width > track.height;
    const room = (if (across) track.width - at.width else track.height - at.height);
    const per_pixel = (whole - visible) / room;
    // Easier to hit than it is thin.
    const reach: Rect = if (across)
        .{ .x = track.x, .y = track.y - metrics.gap, .width = track.width, .height = track.height + 2 * metrics.gap }
    else
        .{ .x = track.x - metrics.gap, .y = track.y, .width = track.width + 2 * metrics.gap, .height = track.height };
    const mouse = ui.input.mouse;
    if (ui.pressed(reach)) {
        if (!rl.checkCollisionPointRec(mouse, .{ .x = if (across) at.x else reach.x, .y = if (across) reach.y else at.y, .width = if (across) at.width else reach.width, .height = if (across) reach.height else at.height })) {
            const along = if (across) mouse.x - track.x - at.width / 2 else mouse.y - track.y - at.height / 2;
            scroll.* = std.math.clamp(along, 0, room) * per_pixel;
        }
        ui.active = id;
        ui.grab = mouse;
        ui.grab_value = scroll.*;
    } else if (ui.active.eql(id) and ui.input.left_down) {
        const moved = if (across) mouse.x - ui.grab.x else mouse.y - ui.grab.y;
        scroll.* = std.math.clamp(@as(f32, @floatCast(ui.grab_value)) + moved * per_pixel, 0, whole - visible);
    }
    const lit = ui.active.eql(id) or (ui.active.kind == .none and ui.over(reach));
    const shown = thumb(track, scroll.*, visible, whole) orelse return;
    paint.rounded(shown, metrics.thickness / 2.0, if (lit) theme.color.soft else theme.color.hover);
}

test "the thumb is as long as the share in view, and goes from end to end" {
    const track: Rect = .{ .x = 10, .y = 0, .width = 200, .height = 4 };
    try std.testing.expectEqual(null, thumb(track, 0, 300, 300));
    const start = thumb(track, 0, 100, 400).?;
    try std.testing.expectEqual(10, start.x);
    try std.testing.expectEqual(50, start.width);
    const end = thumb(track, 300, 100, 400).?;
    try std.testing.expectEqual(210, end.x + end.width);
    // Never too short to take hold of.
    try std.testing.expectEqual(metrics.thumb_min, thumb(track, 0, 1, 4000).?.width);
}
