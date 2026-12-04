//! The icons, drawn as lines on a 14 by 14 grid and scaled to any square.

const rl = @import("raylib");
const paint = @import("paint.zig");

pub const Icon = enum { play, stop, previous, next, down, plus, draw, paint, select, slice, erase, mute, close, search, folder, sound, browser, channels, playlist, piano, mixer, plug, window, up, keyboard };

const grid = 14.0;
/// Line weight on the grid.
const weight = 1.4;

pub fn draw(icon: Icon, area: rl.Rectangle, color: rl.Color) void {
    const pen: Pen = .{ .area = area, .scale = area.width / grid, .color = color };
    switch (icon) {
        .play => rl.drawTriangle(pen.at(4, 2), pen.at(4, 12), pen.at(12, 7), color),
        .stop => pen.box(3, 3, 8, 8, 1.5),
        .previous => pen.path(&.{ .{ 9, 3 }, .{ 5, 7 }, .{ 9, 11 } }),
        .next => pen.path(&.{ .{ 5, 3 }, .{ 9, 7 }, .{ 5, 11 } }),
        .down => pen.path(&.{ .{ 3, 5 }, .{ 7, 9 }, .{ 11, 5 } }),
        .up => pen.path(&.{ .{ 3, 9 }, .{ 7, 5 }, .{ 11, 9 } }),
        // A window with its title bar: a plugin's parameters and editor.
        .window => {
            pen.path(&.{ .{ 2, 3 }, .{ 12, 3 }, .{ 12, 11 }, .{ 2, 11 }, .{ 2, 3 } });
            pen.path(&.{ .{ 2, 5.5 }, .{ 12, 5.5 } });
        },
        // The piano roll's tools.
        .draw => pen.path(&.{ .{ 2, 12 }, .{ 3, 9 }, .{ 10, 2 }, .{ 12, 4 }, .{ 5, 11 }, .{ 2, 12 } }),
        // A roller.
        .paint => {
            pen.path(&.{ .{ 3, 3 }, .{ 10, 3 }, .{ 10, 6 }, .{ 3, 6 }, .{ 3, 3 } });
            pen.path(&.{ .{ 10, 4.5 }, .{ 12, 4.5 }, .{ 12, 8 }, .{ 7, 8 }, .{ 7, 12 } });
        },
        // The corners of a box.
        .select => {
            pen.path(&.{ .{ 2.5, 5 }, .{ 2.5, 2.5 }, .{ 5, 2.5 } });
            pen.path(&.{ .{ 9, 2.5 }, .{ 11.5, 2.5 }, .{ 11.5, 5 } });
            pen.path(&.{ .{ 11.5, 9 }, .{ 11.5, 11.5 }, .{ 9, 11.5 } });
            pen.path(&.{ .{ 5, 11.5 }, .{ 2.5, 11.5 }, .{ 2.5, 9 } });
        },
        // A cut between two halves.
        .slice => {
            pen.path(&.{ .{ 7, 1.5 }, .{ 7, 12.5 } });
            pen.path(&.{ .{ 3, 4.5 }, .{ 5, 7 }, .{ 3, 9.5 } });
            pen.path(&.{ .{ 11, 4.5 }, .{ 9, 7 }, .{ 11, 9.5 } });
        },
        // A bin.
        .erase => {
            pen.path(&.{ .{ 2.5, 4 }, .{ 11.5, 4 } });
            pen.path(&.{ .{ 5, 4 }, .{ 5, 2.5 }, .{ 9, 2.5 }, .{ 9, 4 } });
            pen.path(&.{ .{ 4, 4 }, .{ 5, 12 }, .{ 9, 12 }, .{ 10, 4 } });
        },
        // A speaker, crossed out.
        .mute => {
            pen.path(&.{ .{ 2, 5 }, .{ 4.5, 5 }, .{ 7.5, 2.5 }, .{ 7.5, 11.5 }, .{ 4.5, 9 }, .{ 2, 9 }, .{ 2, 5 } });
            pen.path(&.{ .{ 9.5, 5 }, .{ 12.5, 9 } });
            pen.path(&.{ .{ 12.5, 5 }, .{ 9.5, 9 } });
        },
        .plus => {
            pen.path(&.{ .{ 7, 2.5 }, .{ 7, 11.5 } });
            pen.path(&.{ .{ 2.5, 7 }, .{ 11.5, 7 } });
        },
        .close => {
            pen.path(&.{ .{ 3.5, 3.5 }, .{ 10.5, 10.5 } });
            pen.path(&.{ .{ 10.5, 3.5 }, .{ 3.5, 10.5 } });
        },
        .search => {
            paint.arc(pen.at(6, 6), 4 * pen.scale, weight * pen.scale, 0, 360, color);
            pen.path(&.{ .{ 9.2, 9.2 }, .{ 12.5, 12.5 } });
        },
        .folder => {
            pen.box(1.5, 3, 5, 2.5, 0.8);
            pen.box(1.5, 4.5, 11, 7, 1);
        },
        .sound => {
            for ([_][3]f32{ .{ 2, 6, 8 }, .{ 4.5, 4.5, 9.5 }, .{ 7, 2.5, 11.5 }, .{ 9.5, 5, 9 }, .{ 12, 6.5, 7.5 } }) |bar| {
                pen.path(&.{ .{ bar[0], bar[1] }, .{ bar[0], bar[2] } });
            }
        },
        .browser => pen.path(&.{
            .{ 1.8, 3.5 }, .{ 5.6, 3.5 }, .{ 7, 5 }, .{ 12.2, 5 }, .{ 12.2, 11.2 }, .{ 1.8, 11.2 }, .{ 1.8, 3.5 },
        }),
        // Clips staggered over three tracks.
        .playlist => {
            pen.box(1.5, 2.5, 7, 2, 1);
            pen.box(5, 6, 7.5, 2, 1);
            pen.box(2.5, 9.5, 5, 2, 1);
        },
        // Keys in a frame.
        .piano => {
            pen.path(&.{ .{ 1.8, 2.5 }, .{ 12.2, 2.5 }, .{ 12.2, 11.5 }, .{ 1.8, 11.5 }, .{ 1.8, 2.5 } });
            pen.path(&.{ .{ 5.3, 2.5 }, .{ 5.3, 7.5 } });
            pen.path(&.{ .{ 8.7, 2.5 }, .{ 8.7, 7.5 } });
        },
        // A computer keyboard: two rows of keys and the space bar in a frame.
        .keyboard => {
            pen.path(&.{ .{ 1, 3.5 }, .{ 13, 3.5 }, .{ 13, 10.5 }, .{ 1, 10.5 }, .{ 1, 3.5 } });
            for ([_]f32{ 3.2, 5.6, 8, 10.4 }) |x| pen.box(x - 0.6, 5, 1.2, 1.2, 0.3);
            for ([_]f32{ 4.4, 6.8, 9.2 }) |x| pen.box(x - 0.6, 6.9, 1.2, 1.2, 0.3);
            pen.path(&.{ .{ 4.5, 8.9 }, .{ 9.5, 8.9 } });
        },
        // A plug: a plugin.
        .plug => {
            pen.path(&.{ .{ 5, 1.5 }, .{ 5, 4 } });
            pen.path(&.{ .{ 9, 1.5 }, .{ 9, 4 } });
            pen.path(&.{ .{ 3.5, 4 }, .{ 10.5, 4 }, .{ 10.5, 7 }, .{ 9.5, 9.3 }, .{ 7, 10.5 }, .{ 4.5, 9.3 }, .{ 3.5, 7 }, .{ 3.5, 4 } });
            pen.path(&.{ .{ 7, 10.5 }, .{ 7, 12.5 } });
        },
        // Three faders.
        .mixer => {
            for ([_][2]f32{ .{ 3, 9 }, .{ 7, 4.5 }, .{ 11, 7.5 } }) |fader| {
                pen.path(&.{ .{ fader[0], 2 }, .{ fader[0], 12 } });
                pen.path(&.{ .{ fader[0] - 1.6, fader[1] }, .{ fader[0] + 1.6, fader[1] } });
            }
        },
        // Two cables crossing, with their plugs.
        .channels => {
            pen.curve(.{ 2, 3.5 }, .{ 8, 3.5 }, .{ 6, 10.5 }, .{ 12, 10.5 });
            pen.curve(.{ 2, 10.5 }, .{ 8, 10.5 }, .{ 6, 3.5 }, .{ 12, 3.5 });
            for ([_][2]f32{ .{ 2, 3.5 }, .{ 12, 10.5 }, .{ 2, 10.5 }, .{ 12, 3.5 } }) |end| {
                const at = pen.at(end[0], end[1]);
                paint.circle(at.x, at.y, 1.4 * pen.scale, color);
            }
        },
    }
}

const Pen = struct {
    area: rl.Rectangle,
    scale: f32,
    color: rl.Color,

    fn at(self: Pen, x: f32, y: f32) rl.Vector2 {
        return .{ .x = self.area.x + x * self.scale, .y = self.area.y + y * self.scale };
    }

    fn path(self: Pen, points: []const [2]f32) void {
        for (points[0 .. points.len - 1], points[1..]) |a, b| {
            paint.line(self.at(a[0], a[1]), self.at(b[0], b[1]), weight * self.scale, self.color);
        }
    }

    fn box(self: Pen, x: f32, y: f32, width: f32, height: f32, radius: f32) void {
        const corner = self.at(x, y);
        paint.rounded(
            .{ .x = corner.x, .y = corner.y, .width = width * self.scale, .height = height * self.scale },
            radius * self.scale,
            self.color,
        );
    }

    fn curve(self: Pen, a: [2]f32, b: [2]f32, c: [2]f32, d: [2]f32) void {
        const from = self.at(a[0], a[1]);
        const to = self.at(d[0], d[1]);
        rl.drawSplineSegmentBezierCubic(from, self.at(b[0], b[1]), self.at(c[0], c[1]), to, weight * self.scale, self.color);
        paint.circle(from.x, from.y, weight * self.scale / 2, self.color);
        paint.circle(to.x, to.y, weight * self.scale / 2, self.color);
    }
};
