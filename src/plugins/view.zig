//! What every Toony plugin's window shares: the header with its name and a summary, and the
//! row of knob groups along the bottom, as the designs on the canvas have them. A plugin's view
//! draws its own mark and its own panels between them.

const std = @import("std");
const framework = @import("framework.zig");
const widgets = @import("gui/widgets.zig");
const style = @import("gui/style.zig");

const Ui = widgets.Ui;
const Rect = widgets.Rect;

/// The knob row's height, from the panels to the window's foot.
pub const knob_area = 128;
/// Where the panels go: under the header, over the knobs.
pub fn panels(width: f32, height: f32) Rect {
    return .{ .x = style.pad, .y = style.header_height, .width = width - 2 * style.pad, .height = height - style.header_height - knob_area };
}

/// The middle of the mark, left in the header.
pub const mark_x = 25;
pub const mark_y = style.header_height / 2;

/// The plugin's name beside its mark, and `summary` on the right.
pub fn header(ui: *Ui, width: f32, name: []const u8, summary: []const u8) void {
    ui.canvas.textIn(.title, .{ .x = 44, .y = 0, .width = 240, .height = style.header_height }, name, style.color.text, .left);
    ui.canvas.textIn(.caption, .{ .x = width - 16 - 360, .y = 0, .width = 360, .height = style.header_height }, summary, style.color.soft, .right);
}

pub const Knob = struct {
    /// Into the plugin's `params`.
    index: u32,
    /// Shorter than the parameter's own name, where the group says the rest ("Gain" under
    /// "Low shelf").
    name: ?[]const u8 = null,
};

pub const Group = struct { name: []const u8, grow: f32, knobs: []const Knob };

/// The knob groups along the bottom of a window `width` by `height`, their widths shared by
/// `grow`, the knobs spread evenly in each.
pub fn knobRow(ui: *Ui, width: f32, height: f32, params: []const framework.Param, values: []const f64, groups: []const Group) void {
    const rect: Rect = .{ .x = style.pad, .y = height - knob_area + 10, .width = width - 2 * style.pad, .height = knob_area - 22 };
    var total: f32 = 0;
    for (groups) |g| total += g.grow;
    const usable = rect.width - style.gap * @as(f32, @floatFromInt(groups.len - 1));
    var x = rect.x;
    for (groups) |g| {
        const w = usable * g.grow / total;
        ui.canvas.textIn(.caption, .{ .x = x + 4, .y = rect.y, .width = w, .height = 14 }, g.name, style.color.soft, .left);
        const count: f32 = @floatFromInt(g.knobs.len);
        const around = (w - count * style.knob.width) / count;
        for (g.knobs, 0..) |k, n| {
            const param = params[k.index];
            var shown: [32]u8 = undefined;
            const kx = x + around / 2 + @as(f32, @floatFromInt(n)) * (style.knob.width + around);
            const now: f32 = @floatCast(param.position(values[k.index]));
            const default: f32 = @floatCast(param.position(param.default));
            _ = ui.knob(k.index, kx, rect.y + 20, k.name orelse param.name, param.format(&shown, values[k.index]), now, default);
        }
        x += w + style.gap;
    }
}

/// Where knob `n` of group `g` sits, for tests and the probe: its dial's middle.
pub fn knobAt(width: f32, height: f32, groups: []const Group, g: usize, n: usize) [2]f32 {
    var total: f32 = 0;
    for (groups) |group| total += group.grow;
    const usable = width - 2 * style.pad - style.gap * @as(f32, @floatFromInt(groups.len - 1));
    var x: f32 = style.pad;
    for (groups[0..g]) |group| x += usable * group.grow / total + style.gap;
    const w = usable * groups[g].grow / total;
    const count: f32 = @floatFromInt(groups[g].knobs.len);
    const around = (w - count * style.knob.width) / count;
    const kx = x + around / 2 + @as(f32, @floatFromInt(n)) * (style.knob.width + around);
    return .{ kx + style.knob.width / 2, height - knob_area + 10 + 20 + style.knob.size / 2 };
}
