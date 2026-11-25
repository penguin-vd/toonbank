//! Our own immediate-mode widgets: how things look. What they do is in `input.zig`.

const std = @import("std");
const rl = @import("raylib");

pub const background: rl.Color = .init(30, 33, 38, 255);
pub const panel: rl.Color = .init(43, 48, 55, 255);
pub const panel_dark: rl.Color = .init(36, 40, 46, 255);
pub const hover: rl.Color = .init(60, 67, 76, 255);
pub const step_off: rl.Color = .init(72, 80, 92, 255);
/// Every other beat, so four steps read as a group.
pub const step_off_alt: rl.Color = .init(92, 70, 72, 255);
pub const bright: rl.Color = .init(225, 230, 235, 255);
pub const dim: rl.Color = .init(140, 150, 162, 255);
pub const accent: rl.Color = .init(255, 145, 40, 255);
pub const good: rl.Color = .init(90, 200, 110, 255);
pub const warn: rl.Color = .init(235, 200, 70, 255);
pub const alert: rl.Color = .init(235, 75, 65, 255);

pub fn text(string: [:0]const u8, x: f32, y: f32, size: i32, color: rl.Color) void {
    rl.drawText(string, @intFromFloat(x), @intFromFloat(y), size, color);
}

/// Formats into `buffer` for drawing at once; cut short if it doesn't fit.
pub fn format(buffer: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    var writer: std.Io.Writer = .fixed(buffer[0 .. buffer.len - 1]);
    writer.print(fmt, args) catch {};
    const len = writer.buffered().len;
    buffer[len] = 0;
    return buffer[0..len :0];
}

/// Drawing between this and `endClip` stays inside `area`.
pub fn beginClip(area: rl.Rectangle) void {
    rl.beginScissorMode(
        @intFromFloat(area.x),
        @intFromFloat(area.y),
        @intFromFloat(@max(0, area.width)),
        @intFromFloat(@max(0, area.height)),
    );
}

/// The part two rectangles share, for a clip inside a clip.
pub fn intersect(a: rl.Rectangle, b: rl.Rectangle) rl.Rectangle {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{
        .x = x,
        .y = y,
        .width = @max(0, @min(a.x + a.width, b.x + b.width) - x),
        .height = @max(0, @min(a.y + a.height, b.y + b.height) - y),
    };
}

pub fn endClip() void {
    rl.endScissorMode();
}

pub fn button(area: rl.Rectangle, label: [:0]const u8, size: i32, active: bool, over: bool) void {
    rl.drawRectangleRounded(area, 0.2, 6, if (active) accent else if (over) hover else panel);
    const x = area.x + (area.width - @as(f32, @floatFromInt(rl.measureText(label, size)))) / 2;
    const y = area.y + (area.height - @as(f32, @floatFromInt(size))) / 2;
    text(label, x, y, size, if (active) background else bright);
}

/// A small caption over a large value.
pub fn readout(x: f32, y: f32, caption: [:0]const u8, value: [:0]const u8) void {
    text(caption, x, y, 10, dim);
    text(value, x, y + 16, 30, bright);
}

/// A knob in the square `area`; `position` in [0, 1] turns it from 7 o'clock to 5. With a
/// `centre`, the arc grows from there, as for pan.
pub fn knob(area: rl.Rectangle, position: f32, centre: f32, over: bool) void {
    const radius = area.width / 2;
    const middle: rl.Vector2 = .{ .x = area.x + radius, .y = area.y + radius };
    const start = 135.0;
    const sweep = 270.0;
    const at = start + sweep * std.math.clamp(position, 0, 1);
    const from = start + sweep * centre;
    rl.drawCircleV(middle, radius - 3, if (over) hover else panel);
    rl.drawRing(middle, radius - 2, radius, start, start + sweep, 24, step_off);
    rl.drawRing(middle, radius - 2, radius, @min(from, at), @max(from, at), 24, accent);
    const angle = at * std.math.rad_per_deg;
    rl.drawLineEx(middle, .{
        .x = middle.x + @cos(angle) * (radius - 4),
        .y = middle.y + @sin(angle) * (radius - 4),
    }, 2, bright);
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
        const light = 12.0;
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
