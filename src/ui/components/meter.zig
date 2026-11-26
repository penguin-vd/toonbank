//! A horizontal peak meter on a dB scale, with a falling bar and a latching clip light.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");

const range = theme.meter;

pub const Meter = struct {
    /// Displayed level in dBFS.
    level: f32 = range.floor_db,
    clipped: bool = false,

    pub fn update(self: *Meter, peak: f32, dt: f32) void {
        const db = if (peak > 0) 20 * std.math.log10(peak) else range.floor_db;
        const fallen = self.level - range.fall_db_per_second * dt;
        self.level = std.math.clamp(@max(db, fallen), range.floor_db, range.ceiling_db);
        if (peak > 1) self.clipped = true;
    }

    /// Standing up, in `color`, red over full scale; a red top stays lit after a clip.
    pub fn drawUp(self: Meter, area: rl.Rectangle, color: rl.Color) void {
        const radius = area.width / 2;
        paint.rounded(area, radius, theme.color.raised);
        const filled = (self.level - range.floor_db) / (range.ceiling_db - range.floor_db);
        if (filled > 0) {
            const height = area.height * filled;
            paint.rounded(.{ .x = area.x, .y = area.y + area.height - height, .width = area.width, .height = height }, radius, if (self.level > 0) theme.color.alert else color);
        }
        if (self.clipped) paint.rounded(.{ .x = area.x, .y = area.y, .width = area.width, .height = area.width }, radius, theme.color.alert);
    }

    /// The bar turns amber near full scale, red over it; a red end stays lit after a clip.
    pub fn draw(self: Meter, area: rl.Rectangle) void {
        const radius = area.height / 2;
        paint.rounded(area, radius, theme.color.raised);
        const filled = (self.level - range.floor_db) / (range.ceiling_db - range.floor_db);
        const color = if (self.level > 0)
            theme.color.alert
        else if (self.level > range.hot_db)
            theme.color.warn
        else
            theme.color.meter;
        if (filled > 0) {
            paint.rounded(.{ .x = area.x, .y = area.y, .width = area.width * filled, .height = area.height }, radius, color);
        }
        if (self.clipped) paint.circle(area.x + area.width - radius, area.y + radius, radius, theme.color.alert);
    }
};
