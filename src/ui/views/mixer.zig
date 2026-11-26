//! The mixer widget: a strip for the master, then one for each insert, with its name, pan,
//! meters, fader, level and mute. An insert is named and coloured after the first channel
//! playing into it. The inserts scroll sideways; the master stays.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const text = @import("../text.zig");
const knob = @import("../components/knob.zig");
const fader_zig = @import("../components/fader.zig");
const Meter = @import("../components/meter.zig").Meter;
const ui_zig = @import("../ui.zig");
const App = @import("../app.zig").App;

const Rect = rl.Rectangle;
const InsertParams = core.graph.InsertParams;
const insert_count = core.graph.insert_count;
const metrics = theme.mixer;

/// The strips' area within the widget's content.
pub fn list(content: Rect) Rect {
    return .{
        .x = content.x + metrics.pad,
        .y = content.y,
        .width = content.width - 2 * metrics.pad,
        .height = content.height - metrics.pad,
    };
}

/// Where the inserts scroll: right of the master.
pub fn insertsArea(content: Rect) Rect {
    const strips = list(content);
    const x = strips.x + metrics.strip_width + metrics.master_gap;
    return .{ .x = x, .y = strips.y, .width = strips.x + strips.width - x, .height = strips.height };
}

/// Where a strip's parts are; pure, so the probe can click them.
pub const Strip = struct {
    area: Rect,
    name: Rect,
    pan: Rect,
    meters: [2]Rect,
    fader: Rect,
    value: Rect,
    mute: Rect,

    pub fn init(content: Rect, index: usize, scroll: f32) Strip {
        const strips = list(content);
        const x = if (index == 0)
            strips.x
        else
            insertsArea(content).x + @as(f32, @floatFromInt(index - 1)) * (metrics.strip_width + metrics.strip_gap) - scroll;
        const area: Rect = .{ .x = x, .y = strips.y, .width = metrics.strip_width, .height = strips.height };
        const middle = area.x + area.width / 2;
        var y = area.y + metrics.strip_pad;
        const name: Rect = .{ .x = area.x, .y = y, .width = area.width, .height = metrics.name_height };
        y += name.height + metrics.part_gap;
        const pan: Rect = .{ .x = @round(middle - metrics.knob / 2), .y = y, .width = metrics.knob, .height = metrics.knob };
        y += pan.height + metrics.part_gap;
        const bottom = area.y + area.height - metrics.strip_pad;
        const mute: Rect = .{ .x = @round(middle - metrics.mute / 2), .y = bottom - metrics.mute, .width = metrics.mute, .height = metrics.mute };
        const value: Rect = .{ .x = area.x, .y = mute.y - metrics.part_gap - metrics.value_height, .width = area.width, .height = metrics.value_height };
        const travel = @max(metrics.handle_height, value.y - metrics.part_gap - y);
        const pair = 2 * metrics.meter_width + metrics.meter_gap;
        const left = @round(middle - (pair + metrics.fader_gap + metrics.fader_width) / 2);
        const fader: Rect = .{ .x = left + pair + metrics.fader_gap, .y = y, .width = metrics.fader_width, .height = travel };
        // The meters run along the fader's middle part: where its handle's centre can be.
        const meter_y = y + metrics.handle_height / 2;
        const meter_h = travel - metrics.handle_height;
        return .{
            .area = area,
            .name = name,
            .pan = pan,
            .meters = .{
                .{ .x = left, .y = meter_y, .width = metrics.meter_width, .height = meter_h },
                .{ .x = left + metrics.meter_width + metrics.meter_gap, .y = meter_y, .width = metrics.meter_width, .height = meter_h },
            },
            .fader = fader,
            .value = value,
            .mute = mute,
        };
    }
};

/// An insert's name: "Master", the first channel playing into it, or its number.
pub fn insertName(app: *const App, index: usize, buffer: []u8) []const u8 {
    if (index == core.graph.master) return "Master";
    for (app.project.channels.items) |channel| {
        if (channel.insert == index) return channel.name;
    }
    return text.format(buffer, "Insert {d}", .{index});
}

/// An insert's colour: the master's is the accent, an insert takes its first channel's.
pub fn insertColor(app: *const App, index: usize) rl.Color {
    if (index == core.graph.master) return theme.color.accent;
    for (app.project.channels.items) |channel| {
        if (channel.insert == index) return theme.channelColor(channel.slot);
    }
    return theme.color.soft;
}

pub const Mixer = struct {
    scroll: f32 = 0,
    /// The strip last clicked.
    selected: usize = core.graph.master,
    meters: [insert_count][2]Meter = @splat(.{ .{}, .{} }),

    pub fn update(self: *Mixer, peaks: [insert_count][2]f32, dt: f32) void {
        for (&self.meters, peaks) |*pair, peak| {
            pair[0].update(peak[0], dt);
            pair[1].update(peak[1], dt);
        }
    }

    pub fn frame(self: *Mixer, app: *App, content: Rect) void {
        const ui = &app.ui;
        const inserts = insertsArea(content);

        // The wheel scrolls the inserts, except over a control it turns.
        var over_control = false;
        for (0..insert_count) |i| {
            const at: Strip = .init(content, i, self.scroll);
            over_control = over_control or ui.over(at.pan) or ui.over(at.fader);
        }
        if (ui.over(list(content)) and !over_control) self.scroll -= (ui.input.wheel + ui.input.wheel_x) * metrics.strip_width;
        const width = @as(f32, insert_count - 1) * (metrics.strip_width + metrics.strip_gap) - metrics.strip_gap;
        self.scroll = std.math.clamp(self.scroll, 0, @max(0, width - inserts.width));

        ui.pushClip(list(content));
        self.drawStrip(app, Strip.init(content, 0, self.scroll), 0);
        ui.popClip();
        ui.pushClip(inserts);
        defer ui.popClip();
        for (1..insert_count) |i| {
            const at: Strip = .init(content, i, self.scroll);
            if (at.area.x + at.area.width < inserts.x or at.area.x > inserts.x + inserts.width) continue;
            self.drawStrip(app, at, i);
        }
    }

    fn drawStrip(self: *Mixer, app: *App, at: Strip, i: usize) void {
        const ui = &app.ui;
        var params = app.project.inserts[i];
        const index: u32 = @intCast(i);
        const color = if (params.muted) theme.color.soft else insertColor(app, i);
        if (self.selected == i) paint.rounded(at.area, theme.radius.control, theme.color.raised);

        var buffer: [24]u8 = undefined;
        const name = insertName(app, i, &buffer);
        if (ui.pressed(at.name)) self.selected = i;
        ui.pushClip(paint.inset(at.name, metrics.meter_gap));
        ui.fonts.drawIn(.label, name, at.name, color, .centre);
        ui.popClip();
        if (ui.over(at.name)) ui.tooltip("{s}", .{name});

        const pan_id: ui_zig.Id = .{ .kind = .insert_pan, .index = index };
        if (knob.knob(ui, pan_id, at.pan, params.pan, .{
            .min = -1,
            .max = 1,
            .default = 0,
            .step = 0.01,
            .per_pixel = theme.feel.pan_per_pixel,
            .per_notch = theme.feel.pan_per_notch,
        })) |value| params.pan = @floatCast(value);
        if (ui.engaged(pan_id, at.pan)) {
            const percent: i32 = @intFromFloat(@round(params.pan * 100));
            if (percent == 0) ui.tooltip("Pan: centre", .{}) else ui.tooltip("Pan: {d}% {s}", .{
                @abs(percent), if (percent < 0) "left" else "right",
            });
        }

        self.meters[i][0].drawUp(at.meters[0], color);
        self.meters[i][1].drawUp(at.meters[1], color);
        const volume_id: ui_zig.Id = .{ .kind = .insert_volume, .index = index };
        if (fader_zig.fader(ui, volume_id, at.fader, params.volume, InsertParams.max_volume)) |volume| params.volume = volume;
        var level: [16]u8 = undefined;
        const db = fader_zig.decibels(&level, params.volume);
        if (ui.engaged(volume_id, at.fader)) ui.tooltip("Volume: {s} dB", .{db});
        ui.fonts.drawIn(.caption, db, at.value, theme.color.soft, .centre);

        if (ui.pressed(at.mute)) params.muted = !params.muted;
        paint.rounded(at.mute, theme.radius.small, if (params.muted) theme.color.hover else theme.color.meter);
        if (ui.over(at.mute)) ui.tooltip("{s}: click to {s}", .{ name, if (params.muted) "unmute" else "mute" });

        if (!std.meta.eql(params, app.project.inserts[i])) app.setInsert(i, params);
    }
};
