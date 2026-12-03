//! A horizontal slider: press anywhere on it and drag; scroll for steps; double click resets.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const ui_zig = @import("../ui.zig");
const Ui = ui_zig.Ui;

pub const Options = struct {
    /// Where a double click puts it, in [0, 1].
    default: f32,
    per_notch: f32,
    fill: rl.Color,
};

/// `position` is in [0, 1]. Returns a changed position.
pub fn slider(ui: *Ui, id: ui_zig.Id, area: rl.Rectangle, position: f32, options: Options) ?f32 {
    const half = theme.slider.handle_width / 2.0;
    var new = position;
    if (ui.pressed(area)) {
        if (ui.doubleClick(id)) new = options.default else ui.active = id;
    }
    // Follows the mouse while held, but not on the frame of a double click.
    if (ui.active.eql(id)) ui.cursor = .horizontal;
    if (ui.active.eql(id) and ui.input.left_down) {
        new = (ui.input.mouse.x - area.x - half) / (area.width - 2 * half);
    }
    if (ui.over(area)) new += ui.input.wheel * options.per_notch;
    new = std.math.clamp(new, 0, 1);

    const track: rl.Rectangle = .{
        .x = area.x,
        .y = area.y + (area.height - theme.slider.track) / 2,
        .width = area.width,
        .height = theme.slider.track,
    };
    const radius = theme.slider.track / 2.0;
    paint.rounded(track, radius, theme.color.hover);
    const x = area.x + new * (area.width - 2 * half);
    paint.rounded(.{ .x = track.x, .y = track.y, .width = x + half - track.x, .height = track.height }, radius, options.fill);
    paint.rounded(.{ .x = x, .y = area.y, .width = 2 * half, .height = area.height }, half, theme.color.text);
    return if (new != position) new else null;
}
