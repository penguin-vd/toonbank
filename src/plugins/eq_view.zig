//! Toony EQ's window, as the design canvas draws it ("Plugin · Toony EQ"): the response from
//! 20 Hz to 20 kHz with its three bands as points to drag (sideways for the frequency, up and
//! down for the gain, the wheel on the peak for its width), and the knobs per band below.

const std = @import("std");
const widgets = @import("gui/widgets.zig");
const style = @import("gui/style.zig");
const biquad = @import("../dsp/biquad.zig");
const eq = @import("eq.zig");
const view = @import("view.zig");

const Ui = widgets.Ui;
const Rect = widgets.Rect;
const Color = widgets.Color;
const params = eq.params;

pub const width = 680;
pub const height = 440;
pub const accent: Color = .hex(0x86b2d8);

/// The curve's range: ±18 dB, the bands' own.
const range = 18;
const low_hz = 20;
const decades = 3;
/// The sample rate the curve is drawn at: the shape doesn't depend on it below 20 kHz.
const draw_rate = 48000;
const points = 201;
const handle_radius = 6;
const halo_radius = 11;
const grab_radius = 12;
/// Wheel notches move the peak's width by this much of its range.
const width_step = 0.03;

const Index = enum(u32) { low, low_gain, mid, mid_gain, mid_width, high, high_gain };

/// A band's point: which parameters it moves.
const Band = struct { name: []const u8, freq: Index, gain: Index, width: ?Index, shape: biquad.Shape };
const bands = [_]Band{
    .{ .name = "Low", .freq = .low, .gain = .low_gain, .width = null, .shape = .low_shelf },
    .{ .name = "Mid", .freq = .mid, .gain = .mid_gain, .width = .mid_width, .shape = .peak },
    .{ .name = "High", .freq = .high, .gain = .high_gain, .width = null, .shape = .high_shelf },
};

pub const groups = [_]view.Group{
    .{ .name = "Low shelf", .grow = 2, .knobs = &.{ .{ .index = 0, .name = "Freq" }, .{ .index = 1, .name = "Gain" } } },
    .{ .name = "Peak", .grow = 3, .knobs = &.{ .{ .index = 2, .name = "Freq" }, .{ .index = 3, .name = "Gain" }, .{ .index = 4, .name = "Width" } } },
    .{ .name = "High shelf", .grow = 2, .knobs = &.{ .{ .index = 5, .name = "Freq" }, .{ .index = 6, .name = "Gain" } } },
};

/// A point being dragged: where it was when taken.
pub const State = struct { from: [2]f32 = .{ 0, 0 } };

/// Ids for the points' drags, above every parameter index.
const drag_id = 1000;

fn value(values: []const f64, which: Index) f32 {
    return @floatCast(values[@backingInt(which)]);
}

/// Where things sit in the response panel.
const Plot = struct {
    x0: f32,
    x1: f32,
    top: f32,
    bottom: f32,

    fn of(panel: Rect) Plot {
        return .{ .x0 = panel.x + 44, .x1 = panel.x + panel.width - 12, .top = panel.y + 34, .bottom = panel.y + 236 };
    }

    fn mid(self: Plot) f32 {
        return (self.top + self.bottom) / 2;
    }

    fn xOf(self: Plot, freq: f32) f32 {
        return self.x0 + (self.x1 - self.x0) * @log10(freq / low_hz) / decades;
    }

    fn freqAt(self: Plot, at: f32) f32 {
        return low_hz * std.math.pow(f32, 10, decades * (at - self.x0) / (self.x1 - self.x0));
    }

    fn yOf(self: Plot, gain: f32) f32 {
        return self.mid() - (self.bottom - self.top) / 2 * std.math.clamp(gain, -range, range) / range;
    }

    fn gainAt(self: Plot, at: f32) f32 {
        return (self.mid() - at) / ((self.bottom - self.top) / 2) * range;
    }
};

pub fn draw(ui: *Ui, values: []const f64, state: *State, _: []const f32) void {
    const canvas = ui.canvas;
    canvas.clear(style.color.widget);

    // The mark: a curve.
    var mark: [17][2]f32 = undefined;
    for (&mark, 0..) |*p, i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / 16;
        p.* = .{ view.mark_x - 7.5 + 15 * t, view.mark_y + 2.5 * @sin(t * 2 * std.math.pi - 0.4) - 1.5 * t };
    }
    canvas.polyline(&mark, 1.8, ui.accent);
    var texts: [3][16]u8 = undefined;
    var summary: [64]u8 = undefined;
    const summary_text = std.fmt.bufPrint(&summary, "Low {s} \u{b7} Mid {s} \u{b7} High {s}", .{
        params[1].format(&texts[0], values[1]),
        params[3].format(&texts[1], values[3]),
        params[6].format(&texts[2], values[6]),
    }) catch "";
    view.header(ui, width, eq.info.name, summary_text);

    const panel = view.panels(width, height);
    ui.panel(panel, "Response");
    ui.panelNote(panel, "Drag a point: frequency and gain \u{b7} wheel: width");
    const plot: Plot = .of(panel);
    grid(ui, plot);

    // Each band's own curve, faint, and their sum.
    var coefficients: [bands.len]biquad.Coefficients = undefined;
    for (&coefficients, bands) |*c, band| {
        c.* = .design(band.shape, draw_rate, value(values, band.freq), value(values, band.gain), if (band.width) |w| value(values, w) else 1);
    }
    var total: [points][2]f32 = undefined;
    var each: [bands.len][points][2]f32 = undefined;
    for (0..points) |k| {
        const x = plot.x0 + (plot.x1 - plot.x0) * @as(f32, @floatFromInt(k)) / (points - 1);
        const hz = plot.freqAt(x);
        var sum: f32 = 0;
        for (coefficients, 0..) |c, b| {
            const g = biquad.gainDb(c, draw_rate, hz);
            sum += g;
            each[b][k] = .{ x, plot.yOf(g) };
        }
        total[k] = .{ x, plot.yOf(sum) };
    }
    canvas.fillUnder(&total, plot.mid(), ui.accent, 0.14);
    const faint = style.color.raised.mix(ui.accent, 0.35);
    for (&each) |*curve| canvas.polyline(curve, 1, faint);
    canvas.polyline(&total, 2, ui.accent);

    for (bands, 0..) |band, b| point(ui, plot, values, state, band, @intCast(b));
    view.knobRow(ui, width, height, &params, values, &groups);
}

fn grid(ui: *Ui, plot: Plot) void {
    const canvas = ui.canvas;
    const lines = [_]struct { hz: f32, label: []const u8 }{
        .{ .hz = 20, .label = "20" },     .{ .hz = 50, .label = "50" },   .{ .hz = 100, .label = "100" },
        .{ .hz = 200, .label = "200" },   .{ .hz = 500, .label = "500" }, .{ .hz = 1000, .label = "1k" },
        .{ .hz = 2000, .label = "2k" },   .{ .hz = 5000, .label = "5k" }, .{ .hz = 10000, .label = "10k" },
        .{ .hz = 20000, .label = "20k" },
    };
    const face = canvas.fonts.face(.small);
    for (lines) |l| {
        const x = plot.xOf(l.hz);
        canvas.line(x, plot.top, x, plot.bottom, 1, style.color.line, 1);
        canvas.text(.small, x - face.measure(l.label) / 2, plot.bottom + 18, l.label, style.color.soft);
    }
    for ([_]f32{ 12, 6, 0, -6, -12 }) |db| {
        const y = plot.yOf(db);
        canvas.line(plot.x0, y, plot.x1, y, 1, if (db == 0) style.color.hover else style.color.line, 1);
        var label: [8]u8 = undefined;
        const text = std.fmt.bufPrint(&label, "{s}{d:.0}", .{ if (db > 0) "+" else "", db }) catch "";
        canvas.text(.small, plot.x0 - 8 - face.measure(text), y + 3.5, text, style.color.soft);
    }
}

/// A band's point: drawn where its frequency and gain put it, and moved by a drag.
fn point(ui: *Ui, plot: Plot, values: []const f64, state: *State, band: Band, b: u32) void {
    const canvas = ui.canvas;
    const x = plot.xOf(value(values, band.freq));
    const y = plot.yOf(value(values, band.gain));
    const freq_index = @backingInt(band.freq);
    const gain_index = @backingInt(band.gain);
    const freq = params[freq_index];
    const gain = params[gain_index];
    const grab: Rect = .{ .x = x - grab_radius, .y = y - grab_radius, .width = 2 * grab_radius, .height = 2 * grab_radius };

    var at_x = x;
    var at_y = y;
    if (ui.drag(drag_id + b, grab)) |d| {
        if (d.first) {
            state.from = .{ x, y };
            ui.edit(.{ .index = freq_index, .value = freq.position(values[freq_index]), .kind = .begin });
            ui.edit(.{ .index = gain_index, .value = gain.position(values[gain_index]), .kind = .begin });
        } else {
            const hz = std.math.clamp(plot.freqAt(state.from[0] + d.dx), @as(f32, @floatCast(freq.min)), @as(f32, @floatCast(freq.max)));
            const db = std.math.clamp(plot.gainAt(state.from[1] + d.dy), @as(f32, @floatCast(gain.min)), @as(f32, @floatCast(gain.max)));
            at_x = plot.xOf(hz);
            at_y = plot.yOf(db);
            const kind: widgets.Edit.Kind = if (d.last) .end else .change;
            ui.edit(.{ .index = freq_index, .value = freq.position(hz), .kind = kind });
            ui.edit(.{ .index = gain_index, .value = gain.position(db), .kind = kind });
        }
    }
    if (band.width) |w| {
        const notches = ui.wheelOver(grab);
        if (notches != 0) {
            const i = @backingInt(w);
            const to = std.math.clamp(params[i].position(values[i]) + notches * width_step, 0, 1);
            ui.edit(.{ .index = i, .value = to, .kind = .begin });
            ui.edit(.{ .index = i, .value = to, .kind = .end });
        }
    }
    const held = ui.active == drag_id + b;
    canvas.circle(at_x, at_y, halo_radius, ui.accent, if (held) 0.35 else 0.18);
    canvas.circle(at_x, at_y, handle_radius, style.color.widget, 1);
    canvas.ring(at_x, at_y, handle_radius, 2, style.color.text, 1);
    const face = canvas.fonts.face(.small);
    canvas.text(.small, at_x - face.measure(band.name) / 2, at_y - 14, band.name, style.color.text);
}
