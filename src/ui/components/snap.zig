//! The snap: one grid for the playlist and the piano roll, set in the dock and drawn there as a
//! little ruler whose lines are as fine as the snap.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");

const ppq = core.time.ppq;
const bar_ticks = core.time.bar_ticks;

pub const Setting = struct {
    label: [:0]const u8,
    /// In ticks; 1 is no snapping.
    ticks: u32,
    /// Said beside it in the list.
    hint: [:0]const u8 = "",
};

pub const settings = [_]Setting{
    .{ .label = "Bar", .ticks = bar_ticks },
    .{ .label = "1/2", .ticks = 2 * ppq },
    .{ .label = "1/4", .ticks = ppq, .hint = "beat" },
    .{ .label = "1/8", .ticks = ppq / 2 },
    .{ .label = "1/16", .ticks = ppq / 4, .hint = "step" },
    .{ .label = "1/32", .ticks = ppq / 8 },
    .{ .label = "1/64", .ticks = ppq / 16 },
    .{ .label = "1/4.", .ticks = 3 * ppq / 2, .hint = "dotted" },
    .{ .label = "1/8.", .ticks = 3 * ppq / 4, .hint = "dotted" },
    .{ .label = "1/16.", .ticks = 3 * ppq / 8, .hint = "dotted" },
    .{ .label = "1/4T", .ticks = 2 * ppq / 3, .hint = "triplet" },
    .{ .label = "1/8T", .ticks = ppq / 3, .hint = "triplet" },
    .{ .label = "1/16T", .ticks = ppq / 6, .hint = "triplet" },
    .{ .label = "Free", .ticks = 1, .hint = "no grid" },
};

/// 1/16, a step.
pub const default = 4;

/// The setting `notches` of the wheel away from `index`, among the plain ones in order (bar to
/// 1/64); from a dotted, triplet or free setting it goes back to the nearest plain one.
pub fn wheeled(index: usize, notches: f32) usize {
    const plain = 7;
    var at: i32 = @intCast(if (index < plain) index else nearestPlain(settings[index].ticks));
    // Up is coarser, as a zoom out.
    if (notches > 0) at -= 1;
    if (notches < 0) at += 1;
    return @intCast(std.math.clamp(at, 0, plain - 1));
}

fn nearestPlain(ticks: u32) usize {
    var best: usize = 0;
    for (settings[0..7], 0..) |setting, k| {
        const a = @abs(@as(i64, setting.ticks) - ticks);
        const b = @abs(@as(i64, settings[best].ticks) - ticks);
        if (a < b) best = k;
    }
    return best;
}

/// A ruler for `ticks` in `area`: a bar with a line per snap, so the finer the snap, the denser
/// the lines. The beats' lines are taller; free snapping is the ends alone.
pub fn ruler(area: rl.Rectangle, ticks: u32, color: rl.Color) void {
    const base = area.y + area.height;
    paint.fill(.{ .x = area.x, .y = base - 1, .width = area.width, .height = 1 }, theme.color.hover);
    const span = bar_ticks;
    const lines: u32 = if (ticks == 1) 1 else span / ticks;
    var k: u32 = 0;
    while (k <= lines) : (k += 1) {
        const tick = k * (if (ticks == 1) span else ticks);
        if (tick > span) break;
        const end = k == 0 or tick == span;
        const beat = tick % ppq == 0;
        const share: f32 = if (end) 1 else if (beat) theme.snap.beat_share else theme.snap.line_share;
        const x = @min(area.x + area.width - 1, @round(area.x + @as(f32, @floatFromInt(tick)) / @as(f32, @floatFromInt(span)) * area.width));
        const shade = if (end or beat) color else paint.faded(color, theme.opacity.faint);
        paint.fill(.{ .x = x, .y = base - area.height * share, .width = 1, .height = area.height * share }, shade);
    }
}

/// `tick` moved down to a multiple of `step`.
pub fn floor(tick: f64, step: u32) u32 {
    const grid: f64 = @floatFromInt(step);
    return @intFromFloat(@max(0, @floor(tick / grid) * grid));
}

/// `tick` moved to the nearest multiple of `step`.
pub fn round(tick: f64, step: u32) u32 {
    const grid: f64 = @floatFromInt(step);
    return @intFromFloat(@max(0, @round(tick / grid) * grid));
}
