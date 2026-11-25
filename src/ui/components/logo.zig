//! The logo: sound bars standing on a counter (the "toonbank"), and the name with two knobs for
//! its o's. Drawn as vectors on the design's grids.

const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const Ui = @import("../ui.zig").Ui;

/// The icon is designed on a 150 by 150 tile.
const tile = 150.0;
const tile_corner = 28.0;
const bar_weight = 14.0;
const bars = [_]struct { x: f32, top: f32 }{ .{ .x = 41, .top = 72 }, .{ .x = 64, .top = 42 }, .{ .x = 87, .top = 58 }, .{ .x = 110, .top = 78 } };
const bar_bottom = 90.0;
const counter_y = 114.0;
const counter_left = 30.0;
const counter_right = 120.0;

/// The knobs, in parts of the wordmark's font height.
const knob_radius = 0.168;
const knob_stroke = 0.1;
const knob_spacing = 0.45;
/// Where the baseline and the middle of a lowercase letter lie, from the top of the line.
const knob_middle = 0.57;

pub fn icon(area: rl.Rectangle) void {
    const k = area.width / tile;
    paint.rounded(area, tile_corner * k, theme.color.raised);
    for (bars) |bar| {
        paint.line(
            .{ .x = area.x + bar.x * k, .y = area.y + bar_bottom * k },
            .{ .x = area.x + bar.x * k, .y = area.y + bar.top * k },
            bar_weight * k,
            theme.color.accent,
        );
    }
    paint.line(
        .{ .x = area.x + counter_left * k, .y = area.y + counter_y * k },
        .{ .x = area.x + counter_right * k, .y = area.y + counter_y * k },
        bar_weight * k,
        theme.color.text,
    );
}

/// "toonbank" with its line box starting at (x, y).
pub fn wordmark(ui: *Ui, x: f32, y: f32) void {
    const fonts = ui.fonts;
    const size = @TypeOf(fonts.*).height(.wordmark);
    fonts.draw(.wordmark, "t", x, y, theme.color.text);
    var at = x + fonts.width(.wordmark, "t") + 1;
    const radius = size * knob_radius;
    const stroke = size * knob_stroke;
    for (0..2) |i| {
        const centre: rl.Vector2 = .{ .x = at + radius + stroke / 2, .y = y + size * knob_middle };
        paint.arc(centre, radius, stroke, 0, 360, theme.color.accent);
        // Turned the same way as on the design: up and to the left, then up and to the right.
        const turn: f32 = if (i == 0) 225 else 315;
        paint.line(centre, paint.polar(centre, radius, turn), stroke * 0.85, theme.color.accent);
        at += size * knob_spacing;
    }
    fonts.draw(.wordmark, "nbank", at + 1, y, theme.color.text);
}
