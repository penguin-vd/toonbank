//! A vertical fader: drag it up and down, scroll for steps, double click for 0 dB. Its travel
//! follows the cube root of the volume, so 0 dB sits at `unity` with room above it and more
//! room where it's quiet.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const ui_zig = @import("../ui.zig");
const Ui = ui_zig.Ui;

const metrics = theme.mixer;
/// Where 0 dB is, from the bottom.
pub const unity = 0.8;

pub fn volumeOf(position: f32) f32 {
    const x = position / unity;
    return x * x * x;
}

pub fn positionOf(volume: f32) f32 {
    return std.math.clamp(unity * std.math.cbrt(volume), 0, 1);
}

/// `area` is the whole travel. Returns a changed volume, at most `max`.
pub fn fader(ui: *Ui, id: ui_zig.Id, area: rl.Rectangle, volume: f32, max: f32) ?f32 {
    const travel = area.height - metrics.handle_height;
    const position = positionOf(volume);
    const changed = ui.drag(id, area, position, .{
        .min = 0,
        .max = @min(1, positionOf(max)),
        .default = unity,
        .per_pixel = 1 / travel,
        .per_notch = metrics.fader_per_notch,
    });
    const now: f32 = if (changed) |p| @floatCast(p) else position;

    const track: rl.Rectangle = .{
        .x = @round(area.x + (area.width - metrics.fader_track) / 2),
        .y = area.y,
        .width = metrics.fader_track,
        .height = area.height,
    };
    paint.rounded(track, metrics.fader_track / 2.0, if (ui.engaged(id, area)) theme.color.soft else theme.color.hover);
    // A tick at 0 dB.
    const zero = area.y + (1 - unity) * travel + metrics.handle_height / 2;
    paint.fill(.{ .x = area.x, .y = @round(zero), .width = area.width, .height = 1 }, theme.color.line);
    const handle: rl.Rectangle = .{
        .x = area.x,
        .y = @round(area.y + (1 - now) * travel),
        .width = area.width,
        .height = metrics.handle_height,
    };
    paint.shadow(handle, theme.radius.small);
    paint.rounded(handle, theme.radius.small, theme.color.text);
    return if (changed) |p| volumeOf(@floatCast(p)) else null;
}

/// "0.0", "-6.0", "-inf" for silence.
pub fn decibels(buffer: []u8, volume: f32) []const u8 {
    if (volume <= 0) return "-inf";
    return std.fmt.bufPrint(buffer, "{d:.1}", .{20 * std.math.log10(volume)}) catch "";
}
