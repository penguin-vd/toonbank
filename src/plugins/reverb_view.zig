//! Toony Reverb's window, as the design canvas draws it ("Plugin · Toony Reverb"): the room from
//! above with its first reflections and its tail, the echoes over time, and the knobs grouped
//! as room, tone and output.

const std = @import("std");
const framework = @import("framework.zig");
const widgets = @import("gui/widgets.zig");
const style = @import("gui/style.zig");
const reverb = @import("reverb.zig");

const Ui = widgets.Ui;
const Rect = widgets.Rect;
const Color = widgets.Color;
const params = reverb.params;

pub const width = 680;
pub const height = 440;
pub const accent: Color = .hex(0x82c2ac);

const knob_area = 128;
const echoes_width = 248;

/// Where each parameter sits in `params`, by name, so the drawing reads plainly.
const Index = enum(u32) { size, decay, predelay, early, damping, lowcut, motion, width, mix };

fn value(values: []const f64, which: Index) f64 {
    return values[@backingInt(which)];
}

fn position(values: []const f64, which: Index) f64 {
    return params[@backingInt(which)].position(value(values, which));
}

/// The knob groups, as the design has them.
const groups = [_]struct { name: []const u8, grow: f32, knobs: []const Index }{
    .{ .name = "Room", .grow = 4, .knobs = &.{ .size, .decay, .predelay, .early } },
    .{ .name = "Tone", .grow = 3, .knobs = &.{ .damping, .lowcut, .motion } },
    .{ .name = "Output", .grow = 2, .knobs = &.{ .width, .mix } },
};

/// Draws the window for `values` (each parameter in its own units). Knob moves land in
/// `ui`'s edits as positions.
pub fn draw(ui: *Ui, values: []const f64) void {
    const canvas = ui.canvas;
    canvas.clear(style.color.widget);
    header(ui, values);

    const top = style.header_height;
    const panels_height = height - top - knob_area;
    const room_rect: Rect = .{ .x = style.pad, .y = top, .width = width - 2 * style.pad - style.gap - echoes_width, .height = panels_height };
    const echoes_rect: Rect = .{ .x = room_rect.x + room_rect.width + style.gap, .y = top, .width = echoes_width, .height = panels_height };
    room(ui, room_rect, values);
    echoes(ui, echoes_rect, values);
    knobs(ui, .{ .x = style.pad, .y = height - knob_area + 10, .width = width - 2 * style.pad, .height = knob_area - 22 }, values);
}

fn header(ui: *Ui, values: []const f64) void {
    const canvas = ui.canvas;
    const cy = style.header_height / 2;
    // The mark: a source and its rings.
    canvas.ring(25, cy, 7.2, 1.6, ui.accent, 1);
    canvas.ring(25, cy, 3.6, 1.6, ui.accent, 0.6);
    canvas.circle(25, cy, 1.2, ui.accent, 1);
    canvas.textIn(.title, .{ .x = 44, .y = 0, .width = 200, .height = style.header_height }, reverb.info.name, style.color.text, .left);
    var decay: [32]u8 = undefined;
    var summary: [64]u8 = undefined;
    const text = std.fmt.bufPrint(&summary, "{s} \u{b7} {d:.0} % wet", .{ params[@backingInt(Index.decay)].format(&decay, value(values, .decay)), value(values, .mix) * 100 }) catch "";
    canvas.textIn(.caption, .{ .x = width - 16 - 300, .y = 0, .width = 300, .height = style.header_height }, text, style.color.soft, .right);
}

/// A point in the room's drawing.
const P = struct { x: f32, y: f32 };

/// The room from above: a shoebox that grows with Size, its first reflections bent at the
/// walls, the tail as rings around it, and the listener's ears as wide as Width.
fn room(ui: *Ui, rect: Rect, values: []const f64) void {
    const canvas = ui.canvas;
    ui.panel(rect, "Room");
    const size: f32 = @floatCast(value(values, .size));
    const early: f32 = @floatCast(value(values, .early));
    const spread_share: f32 = @floatCast(value(values, .width));
    const cx = rect.x + rect.width / 2;
    const cy = rect.y + rect.height / 2 + 8;
    const rw = (rect.width - 120) * (0.4 + 0.6 * size);
    const rh = (rect.height - 96) * (0.45 + 0.55 * size);
    const left = cx - rw / 2;
    const top = cy - rh / 2;
    const right = cx + rw / 2;
    const bottom = cy + rh / 2;

    // The tail: more rings, and brighter, for a longer decay; grey when damped.
    const decay_at: f32 = @floatCast(position(values, .decay));
    const bright = position(values, .damping) > 0.45;
    const rings: usize = 2 + @as(usize, @intFromFloat(@round(decay_at * 5)));
    for (0..rings) |k| {
        const grow: f32 = @as(f32, @floatFromInt(k + 1)) * 9;
        const ring: Rect = .{ .x = left - grow, .y = top - grow * 0.7, .width = rw + 2 * grow, .height = rh + 1.4 * grow };
        const alpha = 0.55 * std.math.pow(f32, 0.72, @floatFromInt(k));
        canvas.outline(ring, style.radius.panel + grow * 0.6, 1, if (bright) ui.accent else style.color.soft, alpha);
    }
    const walls: Rect = .{ .x = left, .y = top, .width = rw, .height = rh };
    canvas.fill(walls, style.radius.panel, style.color.wall);
    canvas.fill(walls.inset(1.5), style.radius.panel - 1, style.color.floor);

    const s: P = .{ .x = left + rw * 0.28, .y = top + rh * 0.62 };
    const l: P = .{ .x = left + rw * 0.72, .y = top + rh * 0.4 };
    // First reflections: the source mirrored in each wall, its ray bent where it meets it.
    const images = [_]struct { image: P, horizontal: bool, at: f32 }{
        .{ .image = .{ .x = s.x, .y = 2 * top - s.y }, .horizontal = true, .at = top },
        .{ .image = .{ .x = s.x, .y = 2 * bottom - s.y }, .horizontal = true, .at = bottom },
        .{ .image = .{ .x = 2 * left - s.x, .y = s.y }, .horizontal = false, .at = left },
        .{ .image = .{ .x = 2 * right - s.x, .y = s.y }, .horizontal = false, .at = right },
    };
    const ray_alpha = 0.2 + 0.75 * early;
    for (images) |w| {
        const t = if (w.horizontal) (w.at - w.image.y) / (l.y - w.image.y) else (w.at - w.image.x) / (l.x - w.image.x);
        const hit: P = .{ .x = w.image.x + (l.x - w.image.x) * t, .y = w.image.y + (l.y - w.image.y) * t };
        canvas.line(s.x, s.y, hit.x, hit.y, 1.2, ui.accent, ray_alpha);
        canvas.line(hit.x, hit.y, l.x, l.y, 1.2, ui.accent, ray_alpha);
        canvas.circle(hit.x, hit.y, 2.2, ui.accent, ray_alpha);
    }
    canvas.dashed(s.x, s.y, l.x, l.y, 1.2, 3, style.color.text, 0.55);
    // The listener's ears, facing the source.
    const spread = 12 + 70 * spread_share;
    const facing = std.math.radiansToDegrees(std.math.atan2(s.y - l.y, s.x - l.x));
    canvas.wedge(l.x, l.y, 34, facing - spread, facing + spread, ui.accent, 0.16);
    canvas.circle(s.x, s.y, 5, style.color.text, 1);
    canvas.ring(l.x, l.y, 4.2, 1.6, style.color.text, 1);
}

/// The echoes over time: the dry sound, the pre-delay's gap, the early taps and the tail, with
/// its envelope.
fn echoes(ui: *Ui, rect: Rect, values: []const f64) void {
    const canvas = ui.canvas;
    ui.panel(rect, "Echoes");
    const decay: f32 = @floatCast(value(values, .decay));
    const pre: f32 = @floatCast(value(values, .predelay) / 1000);
    const size: f32 = @floatCast(value(values, .size));
    const early: f32 = @floatCast(value(values, .early));
    const mix: f32 = @floatCast(value(values, .mix));
    const bright = position(values, .damping) > 0.45;
    const seconds = std.math.clamp(decay * 0.75 + pre, 0.4, 8);

    var note: [48]u8 = undefined;
    var span: [24]u8 = undefined;
    const span_text = spanText(&span, seconds);
    ui.panelNote(rect, std.fmt.bufPrint(&note, "Echoes over {s}", .{span_text}) catch "");

    const x0 = rect.x + 12;
    const x1 = rect.x + rect.width - 12;
    const base = rect.y + rect.height - 32;
    const tall = rect.height - 68;
    const xAt = struct {
        fn f(from: f32, to: f32, whole: f32, t: f32) f32 {
            return from + (to - from) * @min(t / whole, 1);
        }
    }.f;
    canvas.line(x0, base, x1, base, 1, style.color.hover, 1);
    const dry = tall * (1 - mix * 0.6);
    canvas.fill(.{ .x = x0, .y = base - dry, .width = 3, .height = dry }, 1, style.color.text);

    // The early taps, as the room's reflections arrive.
    const gaps = [_]f32{ 0.018, 0.026, 0.041, 0.055 };
    for (gaps, 0..) |gap, k| {
        const t = pre + gap * (0.4 + 1.2 * size);
        const h = tall * (0.25 + 0.6 * early) * (1 - @as(f32, @floatFromInt(k)) * 0.12);
        canvas.fill(.{ .x = xAt(x0, x1, seconds, t), .y = base - h, .width = 2, .height = h }, 1, ui.accent);
    }
    // The tail, falling 60 dB over the decay.
    const start = pre + 0.02 + 0.03 * size;
    const level = tall * 0.62 * (1 - early * 0.35);
    for (0..48) |k| {
        const kf: f32 = @floatFromInt(k);
        const t = start + (seconds - start) * kf / 47;
        const envelope = std.math.pow(f32, 10, -3 * (t - start) / decay);
        const wobble = 0.55 + 0.45 * @abs(@sin(kf * 12.9898 + 4.1));
        const h = @max(1, level * envelope * wobble);
        const color = if (k > 30 and !bright) style.color.faded else style.color.soft;
        canvas.fill(.{ .x = xAt(x0, x1, seconds, t), .y = base - h, .width = 2, .height = h }, 1, color);
    }
    var last: ?P = null;
    for (0..31) |k| {
        const t = start + (seconds - start) * @as(f32, @floatFromInt(k)) / 30;
        const point: P = .{ .x = xAt(x0, x1, seconds, t), .y = base - level * std.math.pow(f32, 10, -3 * (t - start) / decay) };
        if (last) |p| canvas.line(p.x, p.y, point.x, point.y, 1, style.color.text, 0.35);
        last = point;
    }
    const face = canvas.fonts.face(.small);
    canvas.text(.small, x0, base + 18, "0", style.color.soft);
    canvas.text(.small, x1 - face.measure(span_text), base + 18, span_text, style.color.soft);
}

fn spanText(buffer: []u8, seconds: f32) []const u8 {
    return (if (seconds < 1)
        std.fmt.bufPrint(buffer, "{d:.0} ms", .{seconds * 1000})
    else
        std.fmt.bufPrint(buffer, "{d:.1} s", .{seconds})) catch "";
}

fn knobs(ui: *Ui, rect: Rect, values: []const f64) void {
    var total: f32 = 0;
    for (groups) |g| total += g.grow;
    const usable = rect.width - style.gap * @as(f32, @floatFromInt(groups.len - 1));
    var x = rect.x;
    for (groups) |g| {
        const w = usable * g.grow / total;
        ui.canvas.textIn(.caption, .{ .x = x + 4, .y = rect.y, .width = w, .height = 14 }, g.name, style.color.soft, .left);
        // Spread like the design's space-around.
        const count: f32 = @floatFromInt(g.knobs.len);
        const room_left = w - count * style.knob.width;
        const around = room_left / count;
        for (g.knobs, 0..) |which, k| {
            const i = @backingInt(which);
            const param = params[i];
            var shown: [32]u8 = undefined;
            const kx = x + around / 2 + @as(f32, @floatFromInt(k)) * (style.knob.width + around);
            const now: f32 = @floatCast(param.position(values[i]));
            const default: f32 = @floatCast(param.position(param.default));
            _ = ui.knob(i, kx, rect.y + 20, param.name, param.format(&shown, values[i]), now, default);
        }
        x += w + style.gap;
    }
}
