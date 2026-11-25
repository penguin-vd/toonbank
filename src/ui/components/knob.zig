//! A round knob: a track from seven o'clock to five, and a needle.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const ui_zig = @import("../ui.zig");
const Ui = ui_zig.Ui;

/// Drag, scroll and double click change `value` as `options` says. Draws the needle where
/// `position` (0 to 1) puts the result, and returns a changed value.
pub fn knob(
    ui: *Ui,
    id: ui_zig.Id,
    area: rl.Rectangle,
    value: f64,
    options: ui_zig.DragOptions,
) ?f64 {
    const changed = ui.drag(id, area, value, options);
    const now = changed orelse value;
    const position: f32 = @floatCast((now - options.min) / (options.max - options.min));
    draw(area, position, ui.engaged(id, area));
    return changed;
}

pub fn draw(area: rl.Rectangle, position: f32, engaged: bool) void {
    const centre = paint.middleOf(area);
    const radius = area.width / 2 - theme.knob.stroke;
    const start = theme.knob.start;
    const track = if (engaged) theme.color.soft else theme.color.hover;
    paint.arc(centre, radius, theme.knob.stroke, start, start + theme.knob.sweep, track);
    const at = start + theme.knob.sweep * std.math.clamp(position, 0, 1);
    paint.line(
        paint.polar(centre, radius * theme.knob.needle_from, at),
        paint.polar(centre, radius, at),
        theme.knob.needle,
        theme.color.text,
    );
}
