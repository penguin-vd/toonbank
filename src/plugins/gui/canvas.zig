//! Where our plugins' windows draw: a buffer of 0x00RRGGBB pixels, which the window hands to X11
//! as it is. Shapes are drawn from their distance to each pixel, so every edge is smooth.
//! No allocation while drawing.

const std = @import("std");
const font = @import("font.zig");
const style = @import("style.zig");

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn hex(value: u24) Color {
        return .{ .r = @truncate(value >> 16), .g = @truncate(value >> 8), .b = @truncate(value) };
    }

    /// `other` mixed in by `t` (0 to 1): a see-through colour over a known ground, drawn solid
    /// so overlapping strokes don't darken.
    pub fn mix(self: Color, other: Color, t: f32) Color {
        const f = struct {
            fn f(a: u8, b: u8, by: f32) u8 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(a)) + (@as(f32, @floatFromInt(b)) - @as(f32, @floatFromInt(a))) * by));
            }
        }.f;
        return .{ .r = f(self.r, other.r, t), .g = f(self.g, other.g, t), .b = f(self.b, other.b, t) };
    }

    fn pixel(self: Color) u32 {
        return @as(u32, self.r) << 16 | @as(u32, self.g) << 8 | self.b;
    }
};

pub const Rect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,

    pub fn contains(self: Rect, x: f32, y: f32) bool {
        return x >= self.x and x < self.x + self.width and y >= self.y and y < self.y + self.height;
    }

    pub fn inset(self: Rect, by: f32) Rect {
        return .{ .x = self.x + by, .y = self.y + by, .width = self.width - 2 * by, .height = self.height - 2 * by };
    }
};

pub const Align = enum { left, centre, right };

pub const Canvas = struct {
    width: u32,
    height: u32,
    pixels: []u32,
    fonts: *const font.Fonts,

    pub fn clear(self: *Canvas, color: Color) void {
        @memset(self.pixels, color.pixel());
    }

    /// Mixes `color` into the pixel by `coverage` (0 to 1).
    fn blend(self: *Canvas, x: i32, y: i32, color: Color, coverage: f32) void {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height or coverage <= 0) return;
        const at = &self.pixels[@as(usize, @intCast(y)) * self.width + @as(usize, @intCast(x))];
        if (coverage >= 1) {
            at.* = color.pixel();
            return;
        }
        const a: u32 = @intFromFloat(coverage * 256);
        const old = at.*;
        const mix = struct {
            fn f(from: u32, to: u32, by: u32) u32 {
                return (from * (256 - by) + to * by) >> 8;
            }
        }.f;
        at.* = mix(old >> 16 & 0xff, color.r, a) << 16 | mix(old >> 8 & 0xff, color.g, a) << 8 | mix(old & 0xff, color.b, a);
    }

    /// Calls `distance(x, y)` for the pixels in `box` and blends by how far inside each lies.
    fn shade(self: *Canvas, box: Rect, color: Color, alpha: f32, context: anytype, comptime distance: fn (@TypeOf(context), f32, f32) f32) void {
        const x0: i32 = @intFromFloat(@max(0, @floor(box.x - 1)));
        const y0: i32 = @intFromFloat(@max(0, @floor(box.y - 1)));
        const x1: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(self.width)), @ceil(box.x + box.width + 1)));
        const y1: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(self.height)), @ceil(box.y + box.height + 1)));
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) {
                const d = distance(context, @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
                self.blend(x, y, color, std.math.clamp(0.5 - d, 0, 1) * alpha);
            }
        }
    }

    /// A rectangle with rounded corners.
    pub fn fill(self: *Canvas, rect: Rect, radius: f32, color: Color) void {
        self.shade(rect, color, 1, .{ rect, radius }, struct {
            fn d(ctx: struct { Rect, f32 }, x: f32, y: f32) f32 {
                return roundedBox(ctx[0], ctx[1], x, y);
            }
        }.d);
    }

    /// A rounded rectangle's outline, `width` wide, centred on its edge.
    pub fn outline(self: *Canvas, rect: Rect, radius: f32, width: f32, color: Color, alpha: f32) void {
        self.shade(rect.inset(-width), color, alpha, .{ rect, radius, width }, struct {
            fn d(ctx: struct { Rect, f32, f32 }, x: f32, y: f32) f32 {
                return @abs(roundedBox(ctx[0], ctx[1], x, y)) - ctx[2] / 2;
            }
        }.d);
    }

    /// A line with round ends.
    pub fn line(self: *Canvas, ax: f32, ay: f32, bx: f32, by: f32, width: f32, color: Color, alpha: f32) void {
        const box: Rect = .{ .x = @min(ax, bx) - width, .y = @min(ay, by) - width, .width = @abs(bx - ax) + 2 * width, .height = @abs(by - ay) + 2 * width };
        self.shade(box, color, alpha, .{ ax, ay, bx, by, width }, struct {
            fn d(ctx: struct { f32, f32, f32, f32, f32 }, x: f32, y: f32) f32 {
                return segmentDistance(x, y, ctx[0], ctx[1], ctx[2], ctx[3]) - ctx[4] / 2;
            }
        }.d);
    }

    /// A line through `points` (x, y).
    pub fn polyline(self: *Canvas, points: []const [2]f32, width: f32, color: Color) void {
        if (points.len < 2) return;
        for (points[0 .. points.len - 1], points[1..]) |a, b| self.line(a[0], a[1], b[0], b[1], width, color, 1);
    }

    /// The area between `points` (x rising) and the line `y = base`, smooth along the curve.
    pub fn fillUnder(self: *Canvas, points: []const [2]f32, base: f32, color: Color, alpha: f32) void {
        if (points.len < 2) return;
        const first: i32 = @intFromFloat(@max(0, @ceil(points[0][0])));
        const last: i32 = @intFromFloat(@min(@as(f32, @floatFromInt(self.width)) - 1, @floor(points[points.len - 1][0])));
        var at: usize = 0;
        var x = first;
        while (x <= last) : (x += 1) {
            const xf: f32 = @floatFromInt(x);
            while (at + 2 < points.len and points[at + 1][0] < xf) at += 1;
            const a = points[at];
            const b = points[at + 1];
            const t = if (b[0] == a[0]) 0 else std.math.clamp((xf - a[0]) / (b[0] - a[0]), 0, 1);
            const y = a[1] + (b[1] - a[1]) * t;
            const top = @min(y, base);
            const bottom = @max(y, base);
            var row: i32 = @intFromFloat(@floor(top));
            while (@as(f32, @floatFromInt(row)) < bottom) : (row += 1) {
                const r: f32 = @floatFromInt(row);
                const coverage = std.math.clamp(@min(r + 1, bottom) - @max(r, top), 0, 1);
                self.blend(x, row, color, coverage * alpha);
            }
        }
    }

    /// A dashed line: `dash` on, `dash` off.
    pub fn dashed(self: *Canvas, ax: f32, ay: f32, bx: f32, by: f32, width: f32, dash: f32, color: Color, alpha: f32) void {
        const length = @sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay));
        if (length < 0.01) return;
        const ux = (bx - ax) / length;
        const uy = (by - ay) / length;
        var at: f32 = 0;
        while (at < length) : (at += 2 * dash) {
            const end = @min(at + dash, length);
            self.line(ax + ux * at, ay + uy * at, ax + ux * end, ay + uy * end, width, color, alpha);
        }
    }

    pub fn circle(self: *Canvas, cx: f32, cy: f32, radius: f32, color: Color, alpha: f32) void {
        self.shade(.{ .x = cx - radius, .y = cy - radius, .width = 2 * radius, .height = 2 * radius }, color, alpha, .{ cx, cy, radius }, struct {
            fn d(ctx: struct { f32, f32, f32 }, x: f32, y: f32) f32 {
                return std.math.hypot(x - ctx[0], y - ctx[1]) - ctx[2];
            }
        }.d);
    }

    pub fn ring(self: *Canvas, cx: f32, cy: f32, radius: f32, width: f32, color: Color, alpha: f32) void {
        const r = radius + width;
        self.shade(.{ .x = cx - r, .y = cy - r, .width = 2 * r, .height = 2 * r }, color, alpha, .{ cx, cy, radius, width }, struct {
            fn d(ctx: struct { f32, f32, f32, f32 }, x: f32, y: f32) f32 {
                return @abs(std.math.hypot(x - ctx[0], y - ctx[1]) - ctx[2]) - ctx[3] / 2;
            }
        }.d);
    }

    /// An arc from `from` to `to` degrees (clockwise from the right, as on screen), with round
    /// ends.
    pub fn arc(self: *Canvas, cx: f32, cy: f32, radius: f32, from: f32, to: f32, width: f32, color: Color, alpha: f32) void {
        if (to - from < 0.5) return;
        const r = radius + width;
        self.shade(.{ .x = cx - r, .y = cy - r, .width = 2 * r, .height = 2 * r }, color, alpha, .{ cx, cy, radius, from, to, width }, struct {
            fn d(ctx: struct { f32, f32, f32, f32, f32, f32 }, x: f32, y: f32) f32 {
                const dx = x - ctx[0];
                const dy = y - ctx[1];
                if (within(std.math.radiansToDegrees(std.math.atan2(dy, dx)), ctx[3], ctx[4])) {
                    return @abs(std.math.hypot(dx, dy) - ctx[2]) - ctx[5] / 2;
                }
                const a = pointAt(ctx[0], ctx[1], ctx[2], ctx[3]);
                const b = pointAt(ctx[0], ctx[1], ctx[2], ctx[4]);
                return @min(std.math.hypot(x - a[0], y - a[1]), std.math.hypot(x - b[0], y - b[1])) - ctx[5] / 2;
            }
        }.d);
    }

    /// A slice of a disc from `from` to `to` degrees.
    pub fn wedge(self: *Canvas, cx: f32, cy: f32, radius: f32, from: f32, to: f32, color: Color, alpha: f32) void {
        self.shade(.{ .x = cx - radius, .y = cy - radius, .width = 2 * radius, .height = 2 * radius }, color, alpha, .{ cx, cy, radius, from, to }, struct {
            fn d(ctx: struct { f32, f32, f32, f32, f32 }, x: f32, y: f32) f32 {
                const dx = x - ctx[0];
                const dy = y - ctx[1];
                const dist = std.math.hypot(dx, dy);
                const outside = dist - ctx[2];
                const angle = std.math.radiansToDegrees(std.math.atan2(dy, dx));
                if (within(angle, ctx[3], ctx[4])) return outside;
                // Outside the angle: the distance to the nearer edge.
                const a = edgeDistance(dx, dy, ctx[3]);
                const b = edgeDistance(dx, dy, ctx[4]);
                return @max(outside, @min(a, b));
            }
        }.d);
    }

    /// Text with its baseline at `y`.
    pub fn text(self: *Canvas, kind: style.Type, x: f32, y: f32, string: []const u8, color: Color) void {
        const face = self.fonts.face(kind);
        var pen = x;
        var it = (std.unicode.Utf8View.init(string) catch return).iterator();
        while (it.nextCodepoint()) |code| {
            const g = face.glyph(code) orelse continue;
            const gx: i32 = @as(i32, @intFromFloat(@round(pen))) + g.x;
            const gy: i32 = @as(i32, @intFromFloat(@round(y))) + g.y;
            for (0..g.height) |row| for (0..g.width) |col| {
                const a = g.alpha[row * g.width + col];
                if (a == 0) continue;
                self.blend(gx + @as(i32, @intCast(col)), gy + @as(i32, @intCast(row)), color, @as(f32, @floatFromInt(a)) / 255);
            };
            pen += g.advance;
        }
    }

    /// Text in `rect`, centred on it vertically.
    pub fn textIn(self: *Canvas, kind: style.Type, rect: Rect, string: []const u8, color: Color, alignment: Align) void {
        const face = self.fonts.face(kind);
        const width = face.measure(string);
        const x = switch (alignment) {
            .left => rect.x,
            .centre => rect.x + (rect.width - width) / 2,
            .right => rect.x + rect.width - width,
        };
        const y = rect.y + (rect.height - face.height()) / 2 + face.ascent;
        self.text(kind, x, y, string, color);
    }
};

fn roundedBox(rect: Rect, radius: f32, x: f32, y: f32) f32 {
    const hw = rect.width / 2;
    const hh = rect.height / 2;
    const r = @min(radius, @min(hw, hh));
    const qx = @abs(x - (rect.x + hw)) - (hw - r);
    const qy = @abs(y - (rect.y + hh)) - (hh - r);
    return std.math.hypot(@max(qx, 0), @max(qy, 0)) + @min(@max(qx, qy), 0) - r;
}

fn segmentDistance(x: f32, y: f32, ax: f32, ay: f32, bx: f32, by: f32) f32 {
    const dx = bx - ax;
    const dy = by - ay;
    const length = dx * dx + dy * dy;
    const t = if (length == 0) 0 else std.math.clamp(((x - ax) * dx + (y - ay) * dy) / length, 0, 1);
    return std.math.hypot(x - (ax + t * dx), y - (ay + t * dy));
}

/// Whether `angle` lies on the arc from `from` to `to` (degrees, any turn).
fn within(angle: f32, from: f32, to: f32) bool {
    if (to - from >= 360) return true;
    const span = to - from;
    const into = @mod(angle - from, 360);
    return into <= span;
}

pub fn pointAt(cx: f32, cy: f32, radius: f32, degrees: f32) [2]f32 {
    const a = std.math.degreesToRadians(degrees);
    return .{ cx + radius * @cos(a), cy + radius * @sin(a) };
}

/// How far a point lies beyond the half-line at `degrees` from the centre.
fn edgeDistance(dx: f32, dy: f32, degrees: f32) f32 {
    const a = std.math.degreesToRadians(degrees);
    const ux = @cos(a);
    const uy = @sin(a);
    const along = dx * ux + dy * uy;
    if (along < 0) return std.math.hypot(dx, dy);
    return @abs(dx * uy - dy * ux);
}

test "a rounded box's edge, inside and out" {
    const rect: Rect = .{ .x = 0, .y = 0, .width = 10, .height = 10 };
    try std.testing.expectApproxEqAbs(@as(f32, -5), roundedBox(rect, 0, 5, 5), 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2), roundedBox(rect, 0, 12, 5), 1e-5);
    try std.testing.expect(within(170, 135, 405));
    try std.testing.expect(within(10, 135, 405));
    try std.testing.expect(!within(90, 135, 405));
}
