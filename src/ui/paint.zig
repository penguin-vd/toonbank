//! Drawing primitives on top of raylib. The window is multisampled, so edges come out smooth.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("theme.zig");

const Rect = rl.Rectangle;

pub fn fill(area: Rect, color: rl.Color) void {
    rl.drawRectangleRec(area, color);
}

/// A picture at `area`'s corner, as much of it as `area` holds, unscaled.
pub fn picture(texture: rl.Texture2D, area: Rect) void {
    const w = @min(area.width, @as(f32, @floatFromInt(texture.width)));
    const h = @min(area.height, @as(f32, @floatFromInt(texture.height)));
    rl.drawTextureRec(texture, .{ .x = 0, .y = 0, .width = w, .height = h }, .{ .x = area.x, .y = area.y }, .white);
}

pub fn rounded(area: Rect, radius: f32, color: rl.Color) void {
    if (area.width <= 0 or area.height <= 0) return;
    rl.drawRectangleRounded(area, roundness(area, radius), theme.corner_segments, color);
}

/// A ring just outside `area`.
pub fn outline(area: Rect, radius: f32, thickness: f32, color: rl.Color) void {
    rl.drawRectangleRoundedLinesEx(area, roundness(area, radius), theme.corner_segments, thickness, color);
}

/// The soft shadow under something that floats.
pub fn shadow(area: Rect, radius: f32) void {
    const rings = theme.widget.shadow_rings;
    for (0..rings) |i| {
        const spread = @as(f32, @floatFromInt(i + 1)) * theme.widget.shadow_step;
        rounded(.{
            .x = area.x - spread,
            .y = area.y - spread + theme.widget.shadow_drop,
            .width = area.width + 2 * spread,
            .height = area.height + 2 * spread,
        }, radius + spread, faded(theme.color.shadow, theme.opacity.shadow));
    }
}

pub fn circle(x: f32, y: f32, radius: f32, color: rl.Color) void {
    rl.drawCircleV(.{ .x = x, .y = y }, radius, color);
}

/// A line with round ends.
pub fn line(from: rl.Vector2, to: rl.Vector2, thickness: f32, color: rl.Color) void {
    rl.drawLineEx(from, to, thickness, color);
    circle(from.x, from.y, thickness / 2, color);
    circle(to.x, to.y, thickness / 2, color);
}

/// Part of a circle's outline, with round ends. Angles are degrees clockwise from three o'clock.
pub fn arc(around: rl.Vector2, radius: f32, thickness: f32, from: f32, to: f32, color: rl.Color) void {
    rl.drawRing(around, radius - thickness / 2, radius + thickness / 2, from, to, 40, color);
    for ([_]f32{ from, to }) |degrees| {
        const end = polar(around, radius, degrees);
        circle(end.x, end.y, thickness / 2, color);
    }
}

pub fn polar(around: rl.Vector2, radius: f32, degrees: f32) rl.Vector2 {
    const angle = degrees * std.math.rad_per_deg;
    return .{ .x = around.x + @cos(angle) * radius, .y = around.y + @sin(angle) * radius };
}

/// `color` at a part of its opacity.
pub fn faded(color: rl.Color, opacity: f32) rl.Color {
    return rl.fade(color, opacity);
}

// Geometry.

pub fn inset(area: Rect, by: f32) Rect {
    return .{ .x = area.x + by, .y = area.y + by, .width = area.width - 2 * by, .height = area.height - 2 * by };
}

/// A `width` by `height` rectangle in the middle of `area`.
pub fn centred(area: Rect, width: f32, height: f32) Rect {
    return .{
        .x = @round(area.x + (area.width - width) / 2),
        .y = @round(area.y + (area.height - height) / 2),
        .width = width,
        .height = height,
    };
}

pub fn middleOf(area: Rect) rl.Vector2 {
    return .{ .x = area.x + area.width / 2, .y = area.y + area.height / 2 };
}

/// The part two rectangles share.
pub fn intersect(a: Rect, b: Rect) Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{
        .x = x,
        .y = y,
        .width = @max(0, @min(a.x + a.width, b.x + b.width) - x),
        .height = @max(0, @min(a.y + a.height, b.y + b.height) - y),
    };
}

fn roundness(area: Rect, radius: f32) f32 {
    return std.math.clamp(2 * radius / @min(area.width, area.height), 0, 1);
}

/// A cable: a curve leaving `from` and reaching `to` level, bending between them.
pub fn cable(from: rl.Vector2, to: rl.Vector2, thickness: f32, color: rl.Color) void {
    const bend = (to.x - from.x) / 2;
    rl.drawSplineSegmentBezierCubic(from, .{ .x = from.x + bend, .y = from.y }, .{ .x = to.x - bend, .y = to.y }, to, thickness, color);
}
