//! The channel rack: a row per channel with its knobs and the pattern's sixteen steps.

const std = @import("std");
const rl = @import("raylib");
const daw = @import("daw");
const widgets = @import("widgets.zig");
const layout_zig = @import("layout.zig");
const Layout = layout_zig.Layout;
const App = @import("app.zig").App;

const ChannelParams = daw.graph.ChannelParams;
const steps = daw.graph.steps_per_pattern;
const max_gain = 1.0;

pub fn frame(app: *App, layout: Layout) void {
    const ui = &app.ui;
    const area = layout.rows();
    const count = app.project.channels.items.len;

    widgets.text("CHANNEL RACK", layout.rack().x + 12, layout.rack().y + 12, 10, widgets.dim);
    if (app.playing) {
        // Which step is sounding.
        const current: usize = @intFromFloat(app.tick / daw.graph.step_ticks);
        const column = layout.step(layout.row(0, 0), @min(current, steps - 1));
        rl.drawRectangleRec(.{ .x = column.x, .y = area.y - 8, .width = column.width, .height = 4 }, widgets.accent);
    }

    // The wheel scrolls the rack, except over a knob it turns.
    var over_knob = false;
    for (0..count) |i| {
        const row = layout.row(i, app.rack_scroll);
        over_knob = over_knob or ui.over(layout.pan(row)) or ui.over(layout.volume(row)) or ui.over(layout.pitch(row));
    }
    if (ui.over(area) and !over_knob) app.rack_scroll -= ui.input.wheel * layout_zig.row_height;
    const content = @as(f32, @floatFromInt(count)) * layout_zig.row_height;
    app.rack_scroll = std.math.clamp(app.rack_scroll, 0, @max(0, content - area.height));

    widgets.beginClip(area);
    defer widgets.endClip();

    if (count == 0) {
        widgets.text("Double-click a sample in the browser, or drag it here.", area.x + 20, area.y + 20, 20, widgets.dim);
        return;
    }
    for (0..count) |i| channel(app, layout, i);
}

fn channel(app: *App, layout: Layout, i: usize) void {
    const ui = &app.ui;
    const area = layout.rows();
    const row = layout.row(i, app.rack_scroll);
    if (row.y + row.height < area.y or row.y > area.y + area.height) return;
    // A row scrolled out of sight can't be clicked.
    const live = ui.over(area);

    const item = &app.project.channels.items[i];
    var params = item.params;
    const index: u32 = item.slot;

    const mute = layout.mute(row);
    if (live and ui.clicked(mute)) params.muted = !params.muted;
    rl.drawCircleV(.{ .x = mute.x + 8, .y = mute.y + 8 }, 7, if (params.muted) widgets.panel else widgets.good);
    if (live and ui.over(mute)) ui.hint("{s}: {s}", .{ item.name, if (params.muted) "muted" else "on" });

    const pan = layout.pan(row);
    if (live or ui.active.eql(.{ .kind = .pan, .index = index })) if (ui.drag(.{ .kind = .pan, .index = index }, pan, params.pan, .{
        .min = -1,
        .max = 1,
        .default = 0,
        .per_pixel = 0.01,
        .per_notch = 0.05,
        .step = 0.01,
    })) |value| {
        params.pan = @floatCast(value);
    };
    widgets.knob(pan, (params.pan + 1) / 2, 0.5, live and ui.over(pan));
    if (live and (ui.over(pan) or ui.active.eql(.{ .kind = .pan, .index = index }))) {
        const percent: i32 = @intFromFloat(@round(params.pan * 100));
        if (percent == 0) ui.hint("Pan: centre", .{}) else ui.hint("Pan: {d}% {s}", .{
            @abs(percent), if (percent < 0) "left" else "right",
        });
    }

    // The knob's travel follows the square root of the gain: more room where it's quiet.
    const volume = layout.volume(row);
    const position: f64 = std.math.sqrt(params.gain / max_gain);
    if (live or ui.active.eql(.{ .kind = .volume, .index = index })) if (ui.drag(.{ .kind = .volume, .index = index }, volume, position, .{
        .min = 0,
        .max = 1,
        .default = std.math.sqrt(ChannelParams.default_gain / max_gain),
        .per_pixel = 0.006,
        .per_notch = 0.03,
    })) |value| {
        params.gain = @floatCast(value * value * max_gain);
    };
    widgets.knob(volume, std.math.sqrt(params.gain / max_gain), 0, live and ui.over(volume));
    if (live and (ui.over(volume) or ui.active.eql(.{ .kind = .volume, .index = index }))) {
        if (params.gain > 0) ui.hint("Volume: {d:.1} dB", .{20 * std.math.log10(params.gain)}) else ui.hint("Volume: off", .{});
    }

    const pitch = layout.pitch(row);
    if (live or ui.active.eql(.{ .kind = .pitch, .index = index })) if (ui.drag(.{ .kind = .pitch, .index = index }, pitch, params.pitch, .{
        .min = -12,
        .max = 12,
        .default = 0,
        .per_pixel = 0.1,
        .per_notch = 1,
        .step = 1,
    })) |value| {
        params.pitch = @floatCast(value);
    };
    widgets.knob(pitch, (params.pitch + 12) / 24, 0.5, live and ui.over(pitch));
    if (live and (ui.over(pitch) or ui.active.eql(.{ .kind = .pitch, .index = index }))) {
        const semitones: i32 = @intFromFloat(params.pitch);
        ui.hint("Pitch: {s}{d} semitones", .{ if (semitones > 0) "+" else "", semitones });
    }

    if (!std.meta.eql(params, item.params)) app.setParams(i, params);

    const name = layout.name(row);
    if (live and ui.clicked(name)) app.selectAndAudition(i);
    const selected = app.selected == i;
    rl.drawRectangleRounded(name, 0.2, 6, if (live and ui.over(name)) widgets.hover else widgets.panel);
    if (selected) rl.drawRectangleRec(.{ .x = name.x, .y = name.y, .width = 3, .height = name.height }, widgets.accent);
    widgets.beginClip(widgets.intersect(area, .{ .x = name.x + 8, .y = name.y, .width = name.width - 12, .height = name.height }));
    widgets.text(item.name, name.x + 8, name.y + 10, 10, if (selected) widgets.accent else widgets.bright);
    widgets.endClip();
    widgets.beginClip(area);
    if (live and ui.over(name)) ui.hint("{s}: click to hear, Delete to remove", .{item.name});

    stepsOf(app, layout, i, row, live);
}

fn stepsOf(app: *App, layout: Layout, i: usize, row: rl.Rectangle, live: bool) void {
    const ui = &app.ui;
    for (0..steps) |s| {
        const area = layout.step(row, s);
        // Left paints steps on, right paints them off, along the whole stroke.
        if (live and ui.over(area)) {
            if (ui.input.left_pressed) ui.active = .{ .kind = .paint_on };
            if (ui.input.right_pressed) ui.active = .{ .kind = .paint_off };
        }
        const on_stroke = ui.active.kind == .paint_on and ui.input.left_down;
        const off_stroke = ui.active.kind == .paint_off and ui.input.right_down;
        if ((on_stroke or off_stroke) and live and crossed(ui.last_mouse, ui.input.mouse, area, ui.input.left_pressed or ui.input.right_pressed)) {
            if (app.project.setStep(i, s, on_stroke)) app.dirty = true;
        }

        const lit = app.project.step(i, s);
        const off = if ((s / 4) % 2 == 0) widgets.step_off else widgets.step_off_alt;
        rl.drawRectangleRounded(area, 0.2, 4, if (lit) widgets.accent else off);
        const sounding = app.playing and s == @as(usize, @intFromFloat(app.tick / daw.graph.step_ticks));
        if (sounding) rl.drawRectangleRec(area, .init(255, 255, 255, 40));
        if (live and ui.over(area)) ui.hint("Step {d}: left click on, right click off", .{s + 1});
    }
}

/// Whether the mouse passed over `area` on its way from `from` to `to`.
fn crossed(from: rl.Vector2, to: rl.Vector2, area: rl.Rectangle, just_pressed: bool) bool {
    if (just_pressed) return rl.checkCollisionPointRec(to, area);
    const distance = @max(@abs(to.x - from.x), @abs(to.y - from.y));
    const samples: usize = @intFromFloat(std.math.clamp(@ceil(distance / 4), 1, 512));
    for (1..samples + 1) |n| {
        const t = @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(samples));
        const point: rl.Vector2 = .{ .x = from.x + (to.x - from.x) * t, .y = from.y + (to.y - from.y) * t };
        if (rl.checkCollisionPointRec(point, area)) return true;
    }
    return false;
}
