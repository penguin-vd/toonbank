//! Toony Comp's window, as the design canvas draws it ("Plugin · Toony Comp"): the curve of
//! level in against level out with the live level on it, the gain reduction over the last
//! seconds, meters in, reduction and out, and the knobs for level and time.

const std = @import("std");
const widgets = @import("gui/widgets.zig");
const style = @import("gui/style.zig");
const comp = @import("comp.zig");
const view = @import("view.zig");

const Ui = widgets.Ui;
const Rect = widgets.Rect;
const Color = widgets.Color;
const params = comp.params;

pub const width = 680;
pub const height = 440;
pub const accent: Color = .hex(0xd6b273);

const curve_width = 268;
/// The levels shown: -60 to 0 dB.
const floor_db = -60;
/// The reduction shown: 0 to 24 dB.
const most_reduction = 24;
/// Frames of reduction kept: about five seconds at the window's 60 a second.
const history = 288;
/// How fast a meter falls, in dB a frame, once its peak has passed.
const fall_db = 0.8;
/// The note's peak looks back this many frames.
const peak_frames = 50;

pub const groups = [_]view.Group{
    .{ .name = "Level", .grow = 3, .knobs = &.{ .{ .index = 0 }, .{ .index = 1 }, .{ .index = 4 } } },
    .{ .name = "Time", .grow = 2, .knobs = &.{ .{ .index = 2 }, .{ .index = 3 } } },
};

/// What the window remembers: the reduction over the last seconds, and the meters as they fall.
pub const State = struct {
    reduction: [history]f32 = @splat(0),
    at: usize = 0,
    in_db: f32 = floor_db,
    out_db: f32 = floor_db,
};

fn toDb(level: f32) f32 {
    return if (level <= 0) floor_db else @max(floor_db, 20 * std.math.log10(level));
}

pub fn draw(ui: *Ui, values: []const f64, state: *State, meters: []const f32) void {
    const canvas = ui.canvas;
    canvas.clear(style.color.widget);

    // The meters: what came since the last frame, falling slowly.
    if (meters.len == comp.meter_count) {
        state.in_db = @max(toDb(meters[0]), state.in_db - fall_db);
        state.out_db = @max(toDb(meters[2]), state.out_db - fall_db);
        state.reduction[state.at] = meters[1];
        state.at = (state.at + 1) % history;
    }

    // The mark: a knee.
    canvas.line(view.mark_x - 7, view.mark_y + 7, view.mark_x, view.mark_y, 1.8, ui.accent, 1);
    canvas.line(view.mark_x, view.mark_y, view.mark_x + 7, view.mark_y - 3, 1.8, ui.accent, 1);
    canvas.circle(view.mark_x, view.mark_y, 1.8, ui.accent, 1);
    var texts: [2][16]u8 = undefined;
    var summary: [48]u8 = undefined;
    const summary_text = std.fmt.bufPrint(&summary, "{s} \u{b7} {s}", .{ params[0].format(&texts[0], values[0]), params[1].format(&texts[1], values[1]) }) catch "";
    view.header(ui, width, comp.info.name, summary_text);

    const area = view.panels(width, height);
    curvePanel(ui, .{ .x = area.x, .y = area.y, .width = curve_width, .height = area.height }, values, state);
    reductionPanel(ui, .{ .x = area.x + curve_width + style.gap, .y = area.y, .width = area.width - curve_width - style.gap, .height = area.height }, state);
    view.knobRow(ui, width, height, &params, values, &groups);
}

/// Level in against level out: flat to the threshold, then rising by the ratio; the makeup on
/// top; the live level as a dot on it.
fn curvePanel(ui: *Ui, panel: Rect, values: []const f64, state: *const State) void {
    const canvas = ui.canvas;
    ui.panel(panel, "Curve");
    const c0x = panel.x + 34;
    const c1x = panel.x + 234;
    const c0y = panel.y + 34;
    const c1y = panel.y + 234;
    const threshold: f32 = @floatCast(values[0]);
    const ratio: f32 = @floatCast(values[1]);
    const makeup: f32 = @floatCast(values[4]);
    const Map = struct {
        x0: f32,
        x1: f32,
        y0: f32,
        y1: f32,
        fn x(self: @This(), db: f32) f32 {
            return self.x0 + (self.x1 - self.x0) * (db - floor_db) / -floor_db;
        }
        fn y(self: @This(), db: f32) f32 {
            return self.y1 - (self.y1 - self.y0) * (std.math.clamp(db, floor_db, 0) - floor_db) / -floor_db;
        }
    };
    const map: Map = .{ .x0 = c0x, .x1 = c1x, .y0 = c0y, .y1 = c1y };
    const out = struct {
        fn f(db: f32, t: f32, r: f32, m: f32) f32 {
            return (if (db <= t) db else t + (db - t) / r) + m;
        }
    }.f;
    for ([_]f32{ -48, -36, -24, -12 }) |db| {
        canvas.line(map.x(db), c0y, map.x(db), c1y, 1, style.color.line, 1);
        canvas.line(c0x, map.y(db), c1x, map.y(db), 1, style.color.line, 1);
    }
    canvas.dashed(c0x, c1y, c1x, c0y, 1, 3, style.color.hover, 1);
    canvas.line(map.x(threshold), c0y, map.x(threshold), c1y, 1, style.color.raised.mix(ui.accent, 0.35), 1);
    var curve: [61][2]f32 = undefined;
    for (&curve, 0..) |*p, k| {
        const db: f32 = floor_db + @as(f32, @floatFromInt(k));
        p.* = .{ map.x(db), map.y(out(db, threshold, ratio, makeup)) };
    }
    canvas.polyline(&curve, 2, ui.accent);
    const knee_y = map.y(out(threshold, threshold, ratio, makeup));
    canvas.circle(map.x(threshold), knee_y, 4, style.color.widget, 1);
    canvas.ring(map.x(threshold), knee_y, 4, 1.6, style.color.text, 1);
    if (state.in_db > floor_db) canvas.circle(map.x(state.in_db), map.y(out(state.in_db, threshold, ratio, makeup)), 5, style.color.text, 1);
    canvas.text(.small, c0x, panel.y + 252, "-60", style.color.soft);
    const face = canvas.fonts.face(.small);
    canvas.text(.small, c1x - face.measure("0 dB in"), panel.y + 252, "0 dB in", style.color.soft);
}

/// The reduction over the last seconds, newest on the right, and the meters.
fn reductionPanel(ui: *Ui, panel: Rect, state: *const State) void {
    const canvas = ui.canvas;
    ui.panel(panel, "Gain reduction");
    const top = panel.y + 34;
    const tall = 200;
    const x0 = panel.x + 12;
    const x1 = panel.x + 292;
    const yOf = struct {
        fn f(t: f32, db: f32) f32 {
            return t + tall * @min(db, most_reduction) / most_reduction;
        }
    }.f;
    const face = canvas.fonts.face(.small);
    for ([_]f32{ 0, 6, 12, 18 }) |db| {
        const y = yOf(top, db);
        canvas.line(x0, y, x1, y, 1, style.color.line, 1);
        var label: [8]u8 = undefined;
        const text = if (db == 0) "0" else std.fmt.bufPrint(&label, "-{d:.0}", .{db}) catch "";
        canvas.text(.small, x1 + 6, y + 3.5, text, style.color.soft);
    }
    var line: [history][2]f32 = undefined;
    var peak: f32 = 0;
    for (&line, 0..) |*p, k| {
        const r = state.reduction[(state.at + k) % history];
        if (k >= history - peak_frames) peak = @max(peak, r);
        p.* = .{ x0 + (x1 - x0) * @as(f32, @floatFromInt(k)) / (history - 1), yOf(top, r) };
    }
    canvas.fillUnder(&line, top, ui.accent, 0.22);
    canvas.polyline(&line, 1.6, ui.accent);
    var note: [16]u8 = undefined;
    ui.panelNote(panel, std.fmt.bufPrint(&note, "-{d:.1} dB", .{peak}) catch "");

    const meters = [_]struct { label: []const u8, x: f32, fill: f32, from_top: bool, color: Color }{
        .{ .label = "In", .x = panel.x + 322, .fill = (state.in_db - floor_db) / -floor_db, .from_top = false, .color = style.color.text },
        .{ .label = "GR", .x = panel.x + 342, .fill = @min(peak, most_reduction) / most_reduction, .from_top = true, .color = ui.accent },
        .{ .label = "Out", .x = panel.x + 362, .fill = (state.out_db - floor_db) / -floor_db, .from_top = false, .color = style.color.text },
    };
    for (meters) |m| {
        canvas.fill(.{ .x = m.x, .y = top, .width = 8, .height = tall }, 2, style.color.hover);
        const h = tall * std.math.clamp(m.fill, 0, 1);
        if (h > 0.5) canvas.fill(.{ .x = m.x, .y = if (m.from_top) top else top + tall - h, .width = 8, .height = h }, 2, m.color);
        canvas.text(.small, m.x + 4 - face.measure(m.label) / 2, panel.y + 252, m.label, style.color.soft);
    }
}
