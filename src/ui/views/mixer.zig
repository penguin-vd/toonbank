//! The mixer widget: a strip for the master, then one for each insert, with its name, pan,
//! meters, fader, level and mute. An insert is named and coloured after the first channel
//! playing into it. The inserts scroll sideways; the master stays. Beside them, a panel lists
//! the chosen insert's effects, which open in the effect widget, and where it sends its sound.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const text = @import("../text.zig");
const knob = @import("../components/knob.zig");
const button = @import("../components/button.zig");
const dropdown = @import("../components/dropdown.zig");
const icons = @import("../icons.zig");
const fader_zig = @import("../components/fader.zig");
const Meter = @import("../components/meter.zig").Meter;
const ui_zig = @import("../ui.zig");
const App = @import("../app.zig").App;
const scrollbar = @import("../components/scrollbar.zig");

const Rect = rl.Rectangle;
const InsertParams = core.graph.InsertParams;
const insert_count = core.graph.insert_count;
const metrics = theme.mixer;

/// The strips' area within the widget's content, left of the panel.
pub fn list(content: Rect) Rect {
    return .{
        .x = content.x + metrics.pad,
        .y = content.y,
        .width = content.width - 2 * metrics.pad - metrics.panel_width - metrics.panel_gap,
        .height = content.height - metrics.pad,
    };
}

/// The panel beside the strips; pure, so the probe can click it. It lists the chosen insert's
/// effects, then its sends.
pub const Panel = struct {
    area: Rect,
    /// The effects' rows: one each, and one to add another while there is room.
    effect_rows: usize,

    pub fn init(content: Rect, effect_rows: usize) Panel {
        const strips = list(content);
        const x = strips.x + strips.width + metrics.panel_gap;
        return .{
            .area = .{ .x = x, .y = strips.y + metrics.strip_pad, .width = metrics.panel_width, .height = strips.height - metrics.strip_pad },
            .effect_rows = effect_rows,
        };
    }

    /// For insert `i` as the project has it.
    pub fn of(content: Rect, app: *const App, i: usize) Panel {
        const count = app.project.effectCount(i);
        return .init(content, count + @intFromBool(count < core.effect.max_effects));
    }

    pub fn title(self: Panel) Rect {
        return .{ .x = self.area.x, .y = self.area.y, .width = self.area.width, .height = metrics.panel_title };
    }

    fn labelAt(self: Panel, y: f32) Rect {
        return .{ .x = self.area.x, .y = y, .width = self.area.width, .height = metrics.panel_label };
    }

    fn rowAt(self: Panel, top: Rect, k: usize) Rect {
        return .{
            .x = self.area.x,
            .y = top.y + top.height + @as(f32, @floatFromInt(k)) * metrics.send_height,
            .width = self.area.width,
            .height = metrics.send_height,
        };
    }

    pub fn effectsLabel(self: Panel) Rect {
        return self.labelAt(self.area.y + metrics.panel_title + metrics.part_gap);
    }

    /// Effect `k`'s row; the one after the last adds an effect.
    pub fn effect(self: Panel, k: usize) Rect {
        return self.rowAt(self.effectsLabel(), k);
    }

    pub fn sendsLabel(self: Panel) Rect {
        const last = self.effect(self.effect_rows);
        return self.labelAt(last.y + metrics.part_gap);
    }

    /// Send `k`'s row; the one after the last adds a send.
    pub fn send(self: Panel, k: usize) Rect {
        return self.rowAt(self.sendsLabel(), k);
    }

    /// Where a send's level is dragged: all of its row but the remove button.
    pub fn level(row: Rect) Rect {
        return .{ .x = row.x, .y = row.y, .width = row.width - metrics.send_remove - theme.space.xs, .height = row.height };
    }

    pub fn remove(row: Rect) Rect {
        return .{ .x = row.x + row.width - metrics.send_remove, .y = @round(row.y + (row.height - metrics.send_remove) / 2), .width = metrics.send_remove, .height = metrics.send_remove };
    }

    /// An effect's on light, at the left of its row.
    pub fn light(row: Rect) Rect {
        return .{ .x = row.x, .y = @round(row.y + (row.height - metrics.light_area) / 2), .width = metrics.light_area, .height = metrics.light_area };
    }

    /// Opens the effect: its row between the light and the remove button.
    pub fn name(row: Rect) Rect {
        const x = row.x + metrics.light_area + theme.space.xs;
        return .{ .x = x, .y = row.y, .width = remove(row).x - theme.space.xs - x, .height = row.height };
    }
};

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
    if (app.project.insert_names[index].len > 0) return app.project.insert_names[index].get();
    for (app.project.channels.items) |channel| {
        if (channel.insert == index) return channel.name;
    }
    return text.format(buffer, "Insert {d}", .{index});
}

/// An insert's colour: the master's is the accent, an insert takes its first channel's.
pub fn insertColor(app: *const App, index: usize) rl.Color {
    if (index == core.graph.master) return theme.color.accent;
    for (app.project.channels.items) |channel| {
        if (channel.insert == index) return theme.channelColor(app.project.channelHue(channel.slot));
    }
    return theme.color.soft;
}

/// What a right click on an insert's strip offers, in order.
pub const StripItem = enum { rename, reset };

pub const Mixer = struct {
    /// The insert whose menu is open, and the one whose name is being typed, in `name`.
    menu: usize = 0,
    naming: ?usize = null,
    name: @import("../components/text_field.zig").TextField = .{ .icon = false },
    scroll: f32 = 0,
    /// The strip last clicked.
    selected: usize = core.graph.master,
    meters: [insert_count][2]Meter = @splat(.{ .{}, .{} }),
    /// The inserts the open "Send to" list offers, in its order.
    choices: [insert_count]u8 = undefined,
    /// The plugins the open "Add effect" list offers after our own, as indices into the
    /// plugin host's offers.
    plugin_choices: [dropdown.max_items]usize = undefined,
    /// The item of "Add effect" that scans for plugins again.
    rescan_item: ?usize = null,

    pub fn update(self: *Mixer, peaks: [insert_count][2]f32, dt: f32) void {
        for (&self.meters, peaks) |*pair, peak| {
            pair[0].update(peak[0], dt);
            pair[1].update(peak[1], dt);
        }
    }

    pub fn frame(self: *Mixer, app: *App, content: Rect) void {
        const ui = &app.ui;
        if (app.takePick(.mixer_strip)) |n| switch (@as(StripItem, @fromBackingInt(@intCast(n)))) {
            .rename => {
                self.naming = self.menu;
                self.name.set(app.project.insert_names[self.menu].get());
                ui.focus = .{ .kind = .insert_name, .index = @intCast(self.menu) };
            },
            .reset => app.setInsert(self.menu, .{}),
        };
        if (self.naming) |i| if (!ui.focus.eql(.{ .kind = .insert_name, .index = @intCast(i) })) {
            self.naming = null;
        };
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
        scrollbar.frame(ui, .{ .kind = .scroll, .index = 5 }, scrollbar.outside(inserts, .bottom), &self.scroll, inserts.width, width);

        self.panel(app, content);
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

    /// The chosen insert's effects and sends.
    fn panel(self: *Mixer, app: *App, content: Rect) void {
        const i = self.selected;
        if (app.takePick(.mixer_send)) |n| app.addSend(i, self.choices[n]);
        if (app.takePick(.mixer_effect)) |n| {
            // Our own come first, then the plugins found.
            const own = app.plugins.ownOffers();
            if (n == self.rescan_item) {
                app.rescanPlugins();
            } else if (n < own.len) app.addPluginEffect(i, own[n]) else app.addPluginEffect(i, app.plugins.offers.items[self.plugin_choices[n - own.len]]);
        }
        const at: Panel = .of(content, app, i);

        const ui = &app.ui;
        var buffer: [24]u8 = undefined;
        ui.fonts.drawIn(.strong, insertName(app, i, &buffer), at.title(), insertColor(app, i), .left);
        self.effectList(app, at);

        if (i == core.graph.master) {
            ui.fonts.drawIn(.label, "Plays out of the speakers.", at.sendsLabel(), theme.color.soft, .left);
            return;
        }
        ui.fonts.drawIn(.label, "Sends", at.sendsLabel(), theme.color.soft, .left);
        const route = app.project.routes[i];
        var removed: ?usize = null;
        for (route.items(), 0..) |send, k| {
            const row = at.send(k);
            const area = Panel.level(row);
            const id: ui_zig.Id = .{ .kind = .send_level, .index = @intCast(k) };
            if (ui.drag(id, area, fader_zig.positionOf(send.level), .{
                .min = 0,
                .max = @min(1, fader_zig.positionOf(InsertParams.max_volume)),
                .default = fader_zig.unity,
                .per_pixel = metrics.send_per_pixel,
                .per_notch = metrics.fader_per_notch,
            })) |position| app.setSend(i, k, fader_zig.volumeOf(@floatCast(position)));
            const level = app.project.routes[i].sends[k].level;
            if (ui.engaged(id, area)) paint.rounded(area, theme.radius.control, theme.color.raised);
            const inner = paint.inset(area, theme.space.s);
            var name: [24]u8 = undefined;
            ui.fonts.drawIn(.body, insertName(app, send.target, &name), inner, theme.color.text, .left);
            var db: [16]u8 = undefined;
            var shown: [24]u8 = undefined;
            ui.fonts.drawIn(.label, text.format(&shown, "{s} dB", .{fader_zig.decibels(&db, level)}), inner, theme.color.soft, .right);
            if (ui.engaged(id, area)) ui.tooltip("Drag or scroll the level; double click for 0 dB", .{});
            if (button.icon(ui, Panel.remove(row), .ghost, .close, metrics.send_remove / 2)) removed = k;
            if (ui.over(Panel.remove(row))) ui.tooltip("Stop sending here", .{});
        }
        if (removed) |k| app.removeSend(i, k);

        var count: usize = 0;
        for (0..insert_count) |target| {
            if (!app.project.canSend(i, target)) continue;
            self.choices[count] = @intCast(target);
            count += 1;
        }
        if (route.count == core.graph.max_sends or count == 0) return;
        const add = at.send(route.count);
        if (addRow(ui, add, "Send to\u{2026}")) {
            var menu: dropdown.List = .{ .owner = .mixer_send, .anchor = add };
            for (self.choices[0..count]) |target| {
                var name: [24]u8 = undefined;
                menu.add(insertName(app, target, &name), .{ .dot = insertColor(app, target) });
            }
            app.openDropdown(menu);
        }
    }

    /// The insert's effects in order: a light that switches each on and off, its name, which
    /// opens its knobs, and a button to take it out; then a row to add one.
    fn effectList(self: *Mixer, app: *App, at: Panel) void {
        const ui = &app.ui;
        const i = self.selected;
        ui.fonts.drawIn(.label, "Effects", at.effectsLabel(), theme.color.soft, .left);
        const count = app.project.effectCount(i);
        var removed: ?usize = null;
        for (app.project.effects[i][0..count], 0..) |settings, k| {
            const row = at.effect(k);
            const shown = app.showsEffect(i, k);
            paint.rounded(row, theme.radius.control, if (shown or ui.over(Panel.name(row))) theme.color.hover else theme.color.raised);
            const light = Panel.light(row);
            if (ui.pressed(light)) {
                var switched = settings;
                switched.enabled = !settings.enabled;
                app.setEffect(i, k, switched);
            }
            const on = app.project.effects[i][k].enabled;
            paint.circle(light.x + light.width / 2 + theme.space.xs, light.y + light.height / 2, metrics.light / 2.0, if (on) theme.color.meter else theme.color.hover);
            if (ui.over(light)) ui.tooltip("{s}", .{if (on) "On: click to bypass" else "Bypassed: click to turn on"});
            const name = Panel.name(row);
            ui.fonts.drawIn(.body, settings.label(), name, if (on) theme.color.text else theme.color.soft, .left);
            if (ui.pressed(name)) app.openEffect(i, k);
            if (ui.over(name)) ui.tooltip("Click for its knobs", .{});
            if (button.icon(ui, Panel.remove(row), .ghost, .close, metrics.send_remove / 2)) removed = k;
            if (ui.over(Panel.remove(row))) ui.tooltip("Take the effect out", .{});
        }
        if (removed) |k| app.removeEffect(i, k);
        if (count == core.effect.max_effects) return;
        const add = at.effect(count);
        if (addRow(ui, add, "Add effect")) {
            app.scanPlugins();
            var menu: dropdown.List = .{ .owner = .mixer_effect, .anchor = add, .width = theme.dropdown.wide };
            // Our own CLAP plugins, linked in: built in, to the user.
            for (app.plugins.ownOffers()) |offer| menu.add(offer.class.label(), .{ .hint = "built in" });
            var n: usize = 0;
            for (app.plugins.offers.items, 0..) |offer, k| {
                // The last item is the scan's.
                if (offer.class.kind == .instrument or menu.count == dropdown.max_items - 1) continue;
                menu.add(offer.class.label(), .{ .hint = offer.format().label(), .divided = n == 0 });
                self.plugin_choices[n] = k;
                n += 1;
            }
            self.rescan_item = null;
            if (app.plugins.scanning()) {
                menu.add("Looking for plugins…", .{ .enabled = false, .divided = true });
            } else {
                self.rescan_item = menu.count;
                menu.add("Rescan plugins", .{ .divided = true });
            }
            app.openDropdown(menu);
        }
    }

    /// A ghost row with a plus and `label`; returns whether it was clicked.
    fn addRow(ui: *ui_zig.Ui, area: Rect, label: []const u8) bool {
        const clicked = button.frame(ui, area, .ghost);
        const inner = paint.inset(area, theme.space.s);
        icons.draw(.plus, .{ .x = inner.x, .y = area.y + (area.height - metrics.mute) / 2, .width = metrics.mute, .height = metrics.mute }, theme.color.soft);
        ui.fonts.drawIn(.body, label, .{ .x = inner.x + metrics.mute + theme.space.s, .y = inner.y, .width = inner.width, .height = inner.height }, theme.color.soft, .left);
        return clicked;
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
        if (ui.input.right_pressed and ui.over(at.area)) {
            self.selected = i;
            self.menu = i;
            var menu: dropdown.List = .context(.mixer_strip, ui.input.mouse);
            // The master keeps its name.
            menu.add("Rename", .{ .enabled = i != core.graph.master });
            menu.add("Reset its fader and pan", .{ .enabled = !std.meta.eql(params, core.graph.InsertParams{}) });
            app.openDropdown(menu);
        }
        if (self.naming != null and self.naming.? == i) {
            // Empty again, it is named after its first channel.
            if (self.name.frame(ui, .{ .kind = .insert_name, .index = index }, at.name, "Name")) {
                app.project.insert_names[i].set(self.name.text());
                app.touch();
            }
        } else {
            ui.pushClip(paint.inset(at.name, metrics.meter_gap));
            ui.fonts.drawIn(.label, name, at.name, color, .centre);
            ui.popClip();
            if (ui.over(at.name)) ui.tooltip("{s}: right click for more", .{name});
        }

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
        @import("../components/mute.zig").draw(at.mute, !params.muted);
        if (ui.over(at.mute)) ui.tooltip("{s}: click to {s}", .{ name, if (params.muted) "unmute" else "mute" });

        if (!std.meta.eql(params, app.project.inserts[i])) app.setInsert(i, params);
    }
};
