//! The channels widget: a row per channel with its mute, knobs and the pattern's sixteen steps.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const text = @import("../text.zig");
const icons = @import("../icons.zig");
const knob = @import("../components/knob.zig");
const slider = @import("../components/slider.zig").slider;
const ui_zig = @import("../ui.zig");
const App = @import("../app.zig").App;

const Rect = rl.Rectangle;
const Fonts = text.Fonts;
const ChannelParams = core.graph.ChannelParams;
const steps = core.graph.steps_per_pattern;
const metrics = theme.channels;

/// The rows' area within the widget's content.
pub fn list(content: Rect) Rect {
    return .{
        .x = content.x + metrics.pad,
        .y = content.y,
        .width = content.width - 2 * metrics.pad,
        .height = content.height - metrics.pad,
    };
}

/// Where a row's parts are; pure, so the probe can click them.
pub const Row = struct {
    area: Rect,
    mute: Rect,
    name: Rect,
    pan: Rect,
    volume: Rect,
    pitch: Rect,
    steps_x: f32,
    step_width: f32,

    pub fn init(content: Rect, i: usize, scroll: f32) Row {
        const rows = list(content);
        const area: Rect = .{
            .x = rows.x,
            .y = rows.y + @as(f32, @floatFromInt(i)) * metrics.row_height - scroll,
            .width = rows.width,
            .height = metrics.row_height,
        };
        var x = area.x + metrics.row_inset;
        const place = struct {
            fn f(at: *f32, row: Rect, w: f32, h: f32) Rect {
                const r: Rect = .{ .x = at.*, .y = @round(row.y + (row.height - h) / 2), .width = w, .height = h };
                at.* += w + metrics.gap;
                return r;
            }
        }.f;
        const mute = place(&x, area, metrics.icon_button, metrics.icon_button);
        const name_width = std.math.clamp(@round(area.width * metrics.name_share), metrics.name_min, metrics.name_max);
        const name = place(&x, area, name_width, area.height);
        const pan = place(&x, area, metrics.knob, metrics.knob);
        const volume = place(&x, area, metrics.slider_width, theme.slider.height);
        const pitch = place(&x, area, metrics.knob, metrics.knob);
        x += theme.space.xs;
        const room = area.x + area.width - theme.space.xs - x;
        const gaps = (steps - 4) * metrics.step_gap + 3 * metrics.beat_gap;
        return .{
            .area = area,
            .mute = mute,
            .name = name,
            .pan = pan,
            .volume = volume,
            .pitch = pitch,
            .steps_x = x,
            .step_width = std.math.clamp(@floor((room - gaps) / steps), metrics.step_min, metrics.step_max),
        };
    }

    pub fn step(self: Row, s: usize) Rect {
        const beats: f32 = @floatFromInt(s / 4);
        const within: f32 = @floatFromInt(s - s / 4);
        return .{
            .x = self.steps_x + @as(f32, @floatFromInt(s)) * self.step_width +
                within * metrics.step_gap + beats * metrics.beat_gap,
            .y = @round(self.area.y + (self.area.height - metrics.step_height) / 2),
            .width = self.step_width,
            .height = metrics.step_height,
        };
    }
};

pub const Channels = struct {
    scroll: f32 = 0,

    pub fn frame(self: *Channels, app: *App, content: Rect) void {
        const ui = &app.ui;
        const rows = list(content);
        const count = app.project.channels.items.len;

        // The wheel scrolls the rows, except over a control it turns.
        var over_control = false;
        for (0..count) |i| {
            const row: Row = .init(content, i, self.scroll);
            over_control = over_control or ui.over(row.pan) or ui.over(row.volume) or ui.over(row.pitch);
        }
        if (ui.over(rows) and !over_control) self.scroll -= ui.input.wheel * metrics.row_height;
        const height = @as(f32, @floatFromInt(count)) * metrics.row_height;
        self.scroll = std.math.clamp(self.scroll, 0, @max(0, height - rows.height));

        ui.pushClip(rows);
        defer ui.popClip();
        if (count == 0) {
            ui.fonts.drawIn(.body, "Double-click a sample in the browser, or drag it here.", rows, theme.color.soft, .centre);
            return;
        }
        for (0..count) |i| {
            const row: Row = .init(content, i, self.scroll);
            if (row.area.y + row.area.height < rows.y or row.area.y > rows.y + rows.height) continue;
            channel(app, i, row, rows);
        }
    }

    fn channel(app: *App, i: usize, row: Row, visible: Rect) void {
        const ui = &app.ui;
        const item = &app.project.channels.items[i];
        var params = item.params;
        const slot: u32 = item.slot;
        const color = theme.channelColor(slot);

        if (app.selected == i) paint.rounded(row.area, theme.radius.control, theme.color.raised);

        if (ui.pressed(row.mute)) params.muted = !params.muted;
        const shown = if (params.muted) theme.color.soft else color;
        paint.rounded(row.mute, theme.radius.control, if (params.muted) theme.color.hover else paint.faded(color, theme.opacity.tint));
        icons.draw(.sound, paint.centred(row.mute, metrics.icon, metrics.icon), shown);
        if (ui.over(row.mute)) ui.tooltip("{s}: click to {s}", .{ item.name, if (params.muted) "unmute" else "mute" });

        if (ui.pressed(row.name)) app.selectAndAudition(i);
        const title_height = Fonts.height(.strong);
        const detail_height = Fonts.height(.caption);
        const top = row.name.y + (row.name.height - title_height - detail_height) / 2;
        ui.fonts.drawIn(.strong, item.name, .{ .x = row.name.x, .y = top, .width = row.name.width, .height = title_height }, theme.color.text, .left);
        var buffer: [48]u8 = undefined;
        const detail = text.format(&buffer, "Sampler \u{b7} {d:.2} s", .{item.sample.sample.seconds()});
        ui.fonts.drawIn(.caption, detail, .{ .x = row.name.x, .y = top + title_height, .width = row.name.width, .height = detail_height }, theme.color.soft, .left);
        if (ui.over(row.name)) ui.tooltip("Click to hear, Delete to remove", .{});

        const pan_id: ui_zig.Id = .{ .kind = .pan, .index = slot };
        if (knob.knob(ui, pan_id, row.pan, params.pan, .{
            .min = -1,
            .max = 1,
            .default = 0,
            .step = 0.01,
            .per_pixel = theme.feel.pan_per_pixel,
            .per_notch = theme.feel.pan_per_notch,
        })) |value| params.pan = @floatCast(value);
        if (ui.engaged(pan_id, row.pan)) {
            const percent: i32 = @intFromFloat(@round(params.pan * 100));
            if (percent == 0) ui.tooltip("Pan: centre", .{}) else ui.tooltip("Pan: {d}% {s}", .{
                @abs(percent), if (percent < 0) "left" else "right",
            });
        }

        // The slider's travel follows the square root of the gain: more room where it's quiet.
        const volume_id: ui_zig.Id = .{ .kind = .volume, .index = slot };
        if (slider(ui, volume_id, row.volume, std.math.sqrt(params.gain), .{
            .default = std.math.sqrt(@as(f32, ChannelParams.default_gain)),
            .per_notch = theme.feel.knob_per_notch,
            .fill = shown,
        })) |position| params.gain = position * position;
        if (ui.engaged(volume_id, row.volume)) {
            if (params.gain > 0) {
                ui.tooltip("Volume: {d:.1} dB", .{20 * std.math.log10(params.gain)});
            } else ui.tooltip("Volume: off", .{});
        }

        const pitch_id: ui_zig.Id = .{ .kind = .pitch, .index = slot };
        if (knob.knob(ui, pitch_id, row.pitch, params.pitch, .{
            .min = -ChannelParams.pitch_range,
            .max = ChannelParams.pitch_range,
            .default = 0,
            .step = 1,
            .per_pixel = theme.feel.pitch_per_pixel,
            .per_notch = 1,
        })) |value| params.pitch = @floatCast(value);
        if (ui.engaged(pitch_id, row.pitch)) {
            const semitones: i32 = @intFromFloat(params.pitch);
            ui.tooltip("Pitch: {s}{d} semitones", .{ if (semitones > 0) "+" else "", semitones });
        }

        if (!std.meta.eql(params, item.params)) app.setParams(i, params);
        stepsOf(app, i, row, visible, shown);
    }

    fn stepsOf(app: *App, i: usize, row: Row, visible: Rect, color: rl.Color) void {
        const ui = &app.ui;
        const current: ?usize = if (app.playing) @intFromFloat(app.tick / core.graph.step_ticks) else null;
        for (0..steps) |s| {
            const area = row.step(s);
            // Left paints steps on, right paints them off, along the whole stroke.
            if (ui.over(area) and !ui.press_taken) {
                if (ui.input.left_pressed) ui.active = .{ .kind = .paint_on };
                if (ui.input.right_pressed) ui.active = .{ .kind = .paint_off };
            }
            const on_stroke = ui.active.kind == .paint_on and ui.input.left_down;
            const off_stroke = ui.active.kind == .paint_off and ui.input.right_down;
            if ((on_stroke or off_stroke) and ui.layer.eql(ui.pointer)) {
                const just_pressed = ui.input.left_pressed or ui.input.right_pressed;
                const from = if (just_pressed) ui.input.mouse else ui.last_mouse;
                if (crossed(from, ui.input.mouse, paint.intersect(area, visible))) {
                    if (app.project.setStep(i, s, on_stroke)) app.dirty = true;
                }
            }

            const lit = app.project.step(i, s);
            paint.rounded(area, theme.radius.small, if (lit) color else theme.color.hover);
            if (current == s) paint.outline(area, theme.radius.small, metrics.playing_ring, theme.color.accent);
            if (ui.over(area)) ui.tooltip("Step {d}: left click on, right click off", .{s + 1});
        }
    }

    /// Whether the mouse passed over `area` on its way from `from` to `to`.
    fn crossed(from: rl.Vector2, to: rl.Vector2, area: Rect) bool {
        if (area.width <= 0 or area.height <= 0) return false;
        const distance = @max(@abs(to.x - from.x), @abs(to.y - from.y));
        // Samples closer together than the narrowest step.
        const samples: usize = @intFromFloat(std.math.clamp(@ceil(distance / 4), 1, 512));
        for (0..samples + 1) |n| {
            const t = @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(samples));
            const point: rl.Vector2 = .{ .x = from.x + (to.x - from.x) * t, .y = from.y + (to.y - from.y) * t };
            if (rl.checkCollisionPointRec(point, area)) return true;
        }
        return false;
    }
};
