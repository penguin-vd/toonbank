//! The frame every widget shares: shadow, title bar, close button and resize grip.

const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const button = @import("button.zig");
const Ui = @import("../ui.zig").Ui;

const Rect = rl.Rectangle;
const metrics = theme.widget;

/// Where a widget's own content goes.
pub fn content(area: Rect) Rect {
    return .{
        .x = area.x,
        .y = area.y + metrics.title_height,
        .width = area.width,
        .height = area.height - metrics.title_height,
    };
}

pub fn titleBar(area: Rect) Rect {
    return .{ .x = area.x, .y = area.y, .width = area.width, .height = metrics.title_height };
}

/// Room in the title bar for a widget's own controls; pressing there doesn't move the widget.
pub fn controls(area: Rect) Rect {
    const close = closeButton(area);
    return .{
        .x = close.x - metrics.controls_width - theme.space.xs,
        .y = close.y,
        .width = metrics.controls_width,
        .height = close.height,
    };
}

pub fn closeButton(area: Rect) Rect {
    return .{
        .x = area.x + area.width - metrics.close - metrics.close_inset,
        .y = area.y + (metrics.title_height - metrics.close) / 2,
        .width = metrics.close,
        .height = metrics.close,
    };
}

pub fn resizeGrip(area: Rect) Rect {
    return .{
        .x = area.x + area.width - metrics.resize_grip,
        .y = area.y + area.height - metrics.resize_grip,
        .width = metrics.resize_grip,
        .height = metrics.resize_grip,
    };
}

/// Draws the frame, with a close button if `closable`. Returns whether it was clicked.
pub fn frame(ui: *Ui, area: Rect, title: []const u8, closable: bool) bool {
    paint.shadow(area, theme.radius.widget);
    paint.rounded(area, theme.radius.widget, theme.color.widget);
    ui.fonts.drawIn(.title, title, .{
        .x = area.x + metrics.title_pad,
        .y = area.y,
        .width = area.width - metrics.title_pad - metrics.close - 2 * metrics.close_inset,
        .height = metrics.title_height,
    }, theme.color.text, .left);
    return closable and button.icon(ui, closeButton(area), .ghost, .close, metrics.close / 2);
}

/// Two short diagonal strokes in the corner, shown while it can be grabbed. Draw it last.
pub fn grip(ui: *Ui, area: Rect, grabbed: bool) void {
    const corner = resizeGrip(area);
    if (!grabbed and !ui.over(corner)) return;
    const right = area.x + area.width - metrics.grip_inset;
    const bottom = area.y + area.height - metrics.grip_inset;
    for (metrics.grip_strokes) |reach| {
        paint.line(.{ .x = right - reach, .y = bottom }, .{ .x = right, .y = bottom - reach }, metrics.grip_weight, theme.color.soft);
    }
}
