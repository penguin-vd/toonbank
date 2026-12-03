//! The mouse's own shapes: drawn once, with the icons' lines, and given to the window system as
//! real cursors, so they move with the mouse and not a frame behind it.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("theme.zig");
const paint = @import("paint.zig");
const icons = @import("icons.zig");
const Cursor = @import("ui.zig").Cursor;

const metrics = theme.cursor;
/// Drawn this many times larger and scaled down, for smooth edges.
const oversample = 4;
const drawn = metrics.size * oversample;

// raylib's own GLFW, which makes cursors from pictures; raylib only offers the system's.
const GlfwImage = extern struct { width: c_int, height: c_int, pixels: [*]u8 };
extern fn glfwCreateCursor(image: *const GlfwImage, xhot: c_int, yhot: c_int) ?*anyopaque;
extern fn glfwSetCursor(window: ?*anyopaque, cursor: ?*anyopaque) void;
extern fn glfwDestroyCursor(cursor: ?*anyopaque) void;
/// The window whose GL context is ours: raylib's own handle is the window system's, not GLFW's.
extern fn glfwGetCurrentContext() ?*anyopaque;

pub const Cursors = struct {
    made: bool = false,
    handles: std.EnumArray(Cursor, ?*anyopaque) = .initFill(null),
    shown: ?Cursor = null,

    pub fn deinit(self: *Cursors) void {
        for (self.handles.values) |handle| if (handle) |cursor| glfwDestroyCursor(cursor);
        self.* = .{};
    }

    /// Makes `cursor` the mouse's shape. The first call draws them all: the window must exist.
    pub fn show(self: *Cursors, cursor: Cursor) void {
        if (!self.made) self.make();
        if (self.shown == cursor) return;
        self.shown = cursor;
        // Without a picture of our own, the system's arrow.
        glfwSetCursor(glfwGetCurrentContext() orelse return, self.handles.get(cursor));
    }

    fn make(self: *Cursors) void {
        self.made = true;
        const target = rl.loadRenderTexture(drawn, drawn) catch return;
        defer rl.unloadRenderTexture(target);
        for (std.enums.values(Cursor)) |cursor| {
            var pixels: Pixels = undefined;
            const spot = render(target, cursor, &pixels) orelse continue;
            self.handles.set(cursor, glfwCreateCursor(&.{ .width = metrics.size, .height = metrics.size, .pixels = &pixels }, spot[0], spot[1]));
        }
    }
};

const Pixels = [metrics.size * metrics.size * 4]u8;

/// Draws `cursor` into `pixels`, through `target`; returns the point of it that points.
fn render(target: rl.RenderTexture2D, cursor: Cursor, pixels: *Pixels) ?[2]c_int {
    rl.beginTextureMode(target);
    rl.clearBackground(.blank);
    rl.gl.rlPushMatrix();
    rl.gl.rlScalef(oversample, oversample, 1);
    const spot = draw(cursor);
    rl.gl.rlPopMatrix();
    rl.endTextureMode();
    var image = rl.loadImageFromTexture(target.texture) catch return null;
    defer rl.unloadImage(image);
    rl.imageFormat(&image, .uncompressed_r8g8b8a8);
    shrink(@as([*]const u8, @ptrCast(image.data))[0 .. drawn * drawn * 4], pixels);
    return spot;
}

/// All of them side by side on a widget's colour, as a picture: for the probe.
pub fn save(path: [:0]const u8) void {
    const all = std.enums.values(Cursor);
    const target = rl.loadRenderTexture(drawn, drawn) catch return;
    defer rl.unloadRenderTexture(target);
    var sheet = rl.genImageColor(@intCast(metrics.size * all.len), metrics.size, theme.color.widget);
    defer rl.unloadImage(sheet);
    for (all, 0..) |cursor, n| {
        var pixels: Pixels = undefined;
        _ = render(target, cursor, &pixels) orelse continue;
        for (0..metrics.size) |y| for (0..metrics.size) |x| {
            const pixel = pixels[(y * metrics.size + x) * 4 ..][0..4];
            const under = theme.color.widget;
            const alpha: u32 = pixel[3];
            const mixed: rl.Color = .{
                .r = @intCast((pixel[0] * alpha + @as(u32, under.r) * (255 - alpha)) / 255),
                .g = @intCast((pixel[1] * alpha + @as(u32, under.g) * (255 - alpha)) / 255),
                .b = @intCast((pixel[2] * alpha + @as(u32, under.b) * (255 - alpha)) / 255),
                .a = 255,
            };
            rl.imageDrawPixel(&sheet, @intCast(n * metrics.size + x), @intCast(y), mixed);
        };
    }
    _ = rl.exportImage(sheet, path);
}

/// The picture `oversample` times smaller, and the right way up: a texture reads back upside down.
fn shrink(from: []const u8, to: []u8) void {
    for (0..metrics.size) |y| for (0..metrics.size) |x| {
        var sum: [4]u32 = @splat(0);
        for (0..oversample) |dy| for (0..oversample) |dx| {
            const row = drawn - 1 - (y * oversample + dy);
            const at = (row * drawn + x * oversample + dx) * 4;
            const alpha: u32 = from[at + 3];
            for (0..3) |c| sum[c] += from[at + c] * alpha;
            sum[3] += alpha;
        };
        const out = to[(y * metrics.size + x) * 4 ..][0..4];
        for (0..3) |c| out[c] = if (sum[3] > 0) @intCast(sum[c] / sum[3]) else 0;
        out[3] = @intCast(sum[3] / (oversample * oversample));
    };
}

/// Draws `cursor` on a square of `metrics.size`; returns the point of it that points.
fn draw(cursor: Cursor) [2]c_int {
    const light = theme.color.text;
    const dark = theme.color.ground;
    switch (cursor) {
        .arrow => {
            // The tip, down its left side, round the tail, and out to the right.
            const points = [_]rl.Vector2{ .{ .x = 3, .y = 2 }, .{ .x = 3, .y = 18.5 }, .{ .x = 6.9, .y = 14.9 }, .{ .x = 9.6, .y = 20.8 }, .{ .x = 12, .y = 19.7 }, .{ .x = 9.4, .y = 14 }, .{ .x = 14.6, .y = 14 } };
            for (points, 0..) |point, i| paint.line(point, points[(i + 1) % points.len], 2 * metrics.edge + 1, dark);
            fan(&points, dark);
            for (points, 0..) |point, i| paint.line(point, points[(i + 1) % points.len], 1, light);
            fan(&points, light);
            return .{ 3, 2 };
        },
        .horizontal, .vertical => {
            const middle = metrics.size / 2.0;
            const reach = metrics.reach;
            const head = metrics.head;
            const lines = [_][2][2]f32{
                .{ .{ -reach, 0 }, .{ reach, 0 } },
                .{ .{ -reach + head, -head }, .{ -reach, 0 } },
                .{ .{ -reach, 0 }, .{ -reach + head, head } },
                .{ .{ reach - head, -head }, .{ reach, 0 } },
                .{ .{ reach, 0 }, .{ reach - head, head } },
            };
            for ([_]struct { f32, rl.Color }{ .{ metrics.stroke + 2 * metrics.edge, dark }, .{ metrics.stroke, light } }) |pass| {
                for (lines) |ends| {
                    // Upright, the same lines with x and y swapped.
                    const turn = cursor == .vertical;
                    const from: rl.Vector2 = .{ .x = middle + ends[0][@intFromBool(turn)], .y = middle + ends[0][@intFromBool(!turn)] };
                    const to: rl.Vector2 = .{ .x = middle + ends[1][@intFromBool(turn)], .y = middle + ends[1][@intFromBool(!turn)] };
                    paint.line(from, to, pass[0], pass[1]);
                }
            }
            return .{ metrics.size / 2, metrics.size / 2 };
        },
        .text => {
            const x = metrics.size / 2.0;
            const top = x - metrics.reach;
            const bottom = x + metrics.reach;
            const serif = metrics.head / 2.0;
            for ([_]struct { f32, rl.Color }{ .{ metrics.stroke + 2 * metrics.edge, dark }, .{ metrics.stroke, light } }) |pass| {
                paint.line(.{ .x = x, .y = top }, .{ .x = x, .y = bottom }, pass[0], pass[1]);
                paint.line(.{ .x = x - serif, .y = top }, .{ .x = x + serif, .y = top }, pass[0], pass[1]);
                paint.line(.{ .x = x - serif, .y = bottom }, .{ .x = x + serif, .y = bottom }, pass[0], pass[1]);
            }
            return .{ metrics.size / 2, metrics.size / 2 };
        },
        // A tool: a small cross where it acts, and its icon beside it.
        .draw, .paint, .select, .slice, .erase, .mute => {
            const at = metrics.cross + metrics.edge + 1;
            for ([_]struct { f32, rl.Color }{ .{ metrics.stroke + 2 * metrics.edge, dark }, .{ metrics.stroke, light } }) |pass| {
                paint.line(.{ .x = at - metrics.cross, .y = at }, .{ .x = at + metrics.cross, .y = at }, pass[0], pass[1]);
                paint.line(.{ .x = at, .y = at - metrics.cross }, .{ .x = at, .y = at + metrics.cross }, pass[0], pass[1]);
            }
            const icon: icons.Icon = switch (cursor) {
                inline .draw, .paint, .select, .slice, .erase, .mute => |tool| @field(icons.Icon, @tagName(tool)),
                else => unreachable,
            };
            const area: rl.Rectangle = .{ .x = at + metrics.cross, .y = at + metrics.cross, .width = metrics.icon, .height = metrics.icon };
            // The icon's lines, edged by drawing them dark all around first.
            for ([_][2]f32{ .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 }, .{ -1, 0 }, .{ 1, 0 }, .{ -1, 1 }, .{ 0, 1 }, .{ 1, 1 } }) |by| {
                icons.draw(icon, .{ .x = area.x + by[0] * metrics.edge, .y = area.y + by[1] * metrics.edge, .width = area.width, .height = area.height }, dark);
            }
            icons.draw(icon, area, light);
            return .{ @intFromFloat(at), @intFromFloat(at) };
        },
    }
}

/// Fills a shape that all of can be seen from its first point.
fn fan(points: []const rl.Vector2, color: rl.Color) void {
    for (1..points.len - 1) |i| {
        // Whichever way round it was given.
        rl.drawTriangle(points[0], points[i], points[i + 1], color);
        rl.drawTriangle(points[0], points[i + 1], points[i], color);
    }
}
