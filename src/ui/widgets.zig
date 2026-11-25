//! Our own immediate-mode widgets.

const std = @import("std");
const rl = @import("raylib");

pub const background: rl.Color = .init(30, 33, 38, 255);
pub const panel: rl.Color = .init(43, 48, 55, 255);
pub const hover: rl.Color = .init(60, 67, 76, 255);
pub const grid_beat: rl.Color = .init(62, 69, 78, 255);
pub const grid_bar: rl.Color = .init(95, 105, 118, 255);
pub const bright: rl.Color = .init(225, 230, 235, 255);
pub const dim: rl.Color = .init(140, 150, 162, 255);
pub const accent: rl.Color = .init(255, 145, 40, 255);
pub const good: rl.Color = .init(90, 200, 110, 255);
pub const warn: rl.Color = .init(235, 200, 70, 255);
pub const alert: rl.Color = .init(235, 75, 65, 255);

pub fn text(string: [:0]const u8, x: i32, y: i32, size: i32, color: rl.Color) void {
    rl.drawText(string, x, y, size, color);
}

pub fn clicked(area: rl.Rectangle) bool {
    return rl.isMouseButtonPressed(.left) and rl.checkCollisionPointRec(rl.getMousePosition(), area);
}

/// Returns true on the frame it is clicked.
pub fn button(area: rl.Rectangle, label: [:0]const u8, active: bool) bool {
    const over = rl.checkCollisionPointRec(rl.getMousePosition(), area);
    rl.drawRectangleRounded(area, 0.2, 6, if (active) accent else if (over) hover else panel);
    const size = 24;
    const x: i32 = @intFromFloat(area.x + area.width / 2);
    const y: i32 = @intFromFloat(area.y + area.height / 2);
    text(label, x - @divTrunc(rl.measureText(label, size), 2), y - size / 2, size, if (active) background else bright);
    return clicked(area);
}

/// A small caption over a large value.
pub fn readout(x: i32, y: i32, caption: [:0]const u8, value: [:0]const u8) void {
    text(caption, x, y, 14, dim);
    text(value, x, y + 22, 34, bright);
}

/// A horizontal peak meter on a dB scale, with a falling bar and a latching clip light.
pub const Meter = struct {
    /// Displayed level in dBFS.
    level: f32 = floor_db,
    clipped: bool = false,

    const floor_db = -60.0;
    const ceiling_db = 6.0;
    const fall_db_per_second = 30.0;

    pub fn update(self: *Meter, peak: f32, dt: f32) void {
        const db = if (peak > 0) 20 * std.math.log10(peak) else floor_db;
        self.level = std.math.clamp(@max(db, self.level - fall_db_per_second * dt), floor_db, ceiling_db);
        if (peak > 1) self.clipped = true;
    }

    pub fn draw(self: Meter, area: rl.Rectangle) void {
        const light = 18.0;
        var bar = area;
        bar.width -= light + 4;
        rl.drawRectangleRec(bar, panel);

        const zones = [_]struct { from: f32, to: f32, color: rl.Color }{
            .{ .from = floor_db, .to = -12, .color = good },
            .{ .from = -12, .to = 0, .color = warn },
            .{ .from = 0, .to = ceiling_db, .color = alert },
        };
        for (zones) |zone| {
            const end = @min(self.level, zone.to);
            if (end <= zone.from) break;
            rl.drawRectangleRec(.{
                .x = bar.x + bar.width * position(zone.from),
                .y = bar.y,
                .width = bar.width * (position(end) - position(zone.from)),
                .height = bar.height,
            }, zone.color);
        }
        // The 0 dBFS mark.
        rl.drawRectangleRec(.{ .x = bar.x + bar.width * position(0), .y = bar.y, .width = 1, .height = bar.height }, dim);
        rl.drawRectangleRec(
            .{ .x = bar.x + bar.width + 4, .y = bar.y, .width = light, .height = bar.height },
            if (self.clipped) alert else panel,
        );
    }

    fn position(db: f32) f32 {
        return (db - floor_db) / (ceiling_db - floor_db);
    }
};
