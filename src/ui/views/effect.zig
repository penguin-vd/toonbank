//! The effect widget: one mixer effect's knobs and its switch, opened from the mixer's panel,
//! or a plugin instrument's parameters, opened from its channel. It names what it shows in its
//! title.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const text = @import("../text.zig");
const knob = @import("../components/knob.zig");
const slider = @import("../components/slider.zig").slider;
const button = @import("../components/button.zig");
const icons = @import("../icons.zig");
const TextField = @import("../components/text_field.zig").TextField;
const mixer = @import("mixer.zig");
const ui_zig = @import("../ui.zig");
const App = @import("../app.zig").App;

const Rect = rl.Rectangle;
const effect = core.effect;
const metrics = theme.effect;

/// Where the widget's parts are; pure, so the probe can click them.
pub const Layout = struct {
    content: Rect,

    pub fn init(content: Rect) Layout {
        return .{ .content = paint.inset(content, metrics.pad) };
    }

    /// The switch: a light and On or Bypassed.
    pub fn power(self: Layout) Rect {
        return .{ .x = self.content.x, .y = self.content.y, .width = metrics.power_width, .height = metrics.power_height };
    }

    /// Knob `n`'s cell, as many across as fit.
    pub fn knob(self: Layout, n: usize) Rect {
        const columns: usize = @max(1, @as(usize, @intFromFloat(self.content.width / metrics.cell_width)));
        const top = self.power().y + metrics.power_height + metrics.gap;
        return .{
            .x = self.content.x + @as(f32, @floatFromInt(n % columns)) * metrics.cell_width,
            .y = top + @as(f32, @floatFromInt(n / columns)) * metrics.cell_height,
            .width = metrics.cell_width,
            .height = metrics.cell_height,
        };
    }

    /// Opens the plugin's own window: at the right, beside the switch.
    pub fn window(self: Layout) Rect {
        const beside = self.power();
        return .{ .x = self.content.x + self.content.width - metrics.window_button, .y = beside.y, .width = metrics.window_button, .height = beside.height };
    }

    /// Filters a plugin's parameters by name: between the switch and the window button.
    pub fn search(self: Layout) Rect {
        const beside = self.power();
        const x = beside.x + beside.width + metrics.gap;
        const end = self.window().x - metrics.gap;
        return .{ .x = x, .y = beside.y, .width = @max(0, end - x), .height = beside.height };
    }

    /// Where a plugin's parameters are listed: below the switch.
    pub fn params(self: Layout) Rect {
        const top = self.power().y + metrics.power_height + metrics.gap;
        return .{ .x = self.content.x, .y = top, .width = self.content.width, .height = self.content.y + self.content.height - top };
    }

    /// Parameter row `n` of a plugin, scrolled.
    pub fn param(self: Layout, n: usize, scroll: f32) Rect {
        const list = self.params();
        return .{ .x = list.x, .y = list.y + @as(f32, @floatFromInt(n)) * metrics.param_height - scroll, .width = list.width, .height = metrics.param_height };
    }

    /// The row's slider, between its name and its value.
    pub fn paramSlider(row: Rect) Rect {
        const x = row.x + @round(row.width * metrics.param_name_share);
        const w = row.width - (x - row.x) - metrics.param_value_width - theme.space.s;
        return .{ .x = x, .y = @round(row.y + (row.height - theme.slider.height) / 2), .width = @max(0, w), .height = theme.slider.height };
    }

    /// The knob itself within its cell.
    pub fn dial(cell: Rect) Rect {
        return .{ .x = @round(cell.x + (cell.width - metrics.knob) / 2), .y = cell.y, .width = metrics.knob, .height = metrics.knob };
    }
};

pub const Target = struct { insert: usize, slot: usize };

/// Where a plugin's parameter changes go.
const Where = union(enum) { effect: Target, channel: u8 };

pub const Effect = struct {
    /// The effect shown.
    target: ?Target = null,
    /// Or the channel, by slot, whose plugin instrument is shown.
    instrument: ?u8 = null,
    /// How far a plugin's parameters are scrolled.
    scroll: f32 = 0,
    /// Shows only the plugin parameters whose name holds it.
    filter: TextField = .{},

    /// Whether the effect shown is still there.
    pub fn valid(self: Effect, app: *const App) ?Target {
        const at = self.target orelse return null;
        if (app.project.effects[at.insert][at.slot].kind == .none) return null;
        return at;
    }

    /// The channel shown, while it is there and played by a plugin.
    pub fn channel(self: Effect, app: *const App) ?*core.project.Channel {
        const slot = self.instrument orelse return null;
        for (app.project.channels.items) |*item| {
            if (item.slot == slot) return if (item.plugin != null) item else null;
        }
        return null;
    }

    /// "kick · Equalizer", or the instrument's channel.
    pub fn title(self: Effect, app: *const App, buffer: []u8) []const u8 {
        if (self.channel(app)) |item| return text.format(buffer, "{s}", .{item.name});
        const at = self.valid(app) orelse return "Effect";
        var name: [24]u8 = undefined;
        return text.format(buffer, "{s} \u{b7} {s}", .{ mixer.insertName(app, at.insert, &name), app.project.effects[at.insert][at.slot].label() });
    }

    pub fn frame(self: *Effect, app: *App, content: Rect) void {
        const ui = &app.ui;
        if (self.channel(app)) |item| {
            const layout: Layout = .init(content);
            windowButton(app, layout, item.plugin.?);
            return self.pluginParams(app, layout, layout.params(), .{ .channel = item.slot }, item.plugin.?);
        }
        const at = self.valid(app) orelse {
            ui.fonts.drawIn(.body, "Open an effect from the mixer.", content, theme.color.soft, .centre);
            return;
        };
        const layout: Layout = .init(content);
        var settings = app.project.effects[at.insert][at.slot];

        const power = layout.power();
        if (ui.pressed(power)) settings.enabled = !settings.enabled;
        const middle = power.y + power.height / 2;
        paint.circle(power.x + theme.mixer.light / 2.0, middle, theme.mixer.light / 2.0, if (settings.enabled) theme.color.meter else theme.color.hover);
        ui.fonts.drawIn(.body, if (settings.enabled) "On" else "Bypassed", .{
            .x = power.x + theme.mixer.light + theme.space.s,
            .y = power.y,
            .width = power.width,
            .height = power.height,
        }, if (settings.enabled) theme.color.text else theme.color.soft, .left);
        if (ui.over(power)) ui.tooltip("{s}", .{if (settings.enabled) "Click to bypass" else "Click to turn on"});

        if (settings.kind == .plugin) {
            if (!settings.eql(app.project.effects[at.insert][at.slot])) app.setEffect(at.insert, at.slot, settings);
            windowButton(app, layout, settings.plugin.?);
            return self.pluginParams(app, layout, layout.params(), .{ .effect = at }, settings.plugin.?);
        }
        for (settings.kind.params(), 0..) |param, n| {
            const cell = layout.knob(n);
            const dial = Layout.dial(cell);
            const id: ui_zig.Id = .{ .kind = .effect_param, .index = @intCast(n) };
            if (knob.knob(ui, id, dial, param.position(settings.values[n]), .{
                .min = 0,
                .max = 1,
                .default = param.position(param.default),
                .per_pixel = theme.feel.knob_per_pixel,
                .per_notch = theme.feel.knob_per_notch,
            })) |position| settings.values[n] = param.valueAt(@floatCast(position));
            const caption: Rect = .{ .x = cell.x, .y = dial.y + dial.height + metrics.gap, .width = cell.width, .height = metrics.caption };
            ui.fonts.drawIn(.label, param.name, caption, theme.color.soft, .centre);
            var value: [24]u8 = undefined;
            const shown = formatValue(&value, param, settings.values[n]);
            ui.fonts.drawIn(.label, shown, .{ .x = caption.x, .y = caption.y + caption.height, .width = caption.width, .height = caption.height }, theme.color.text, .centre);
            if (ui.engaged(id, dial)) ui.tooltip("{s}: {s}", .{ param.name, shown });
        }
        if (!settings.eql(app.project.effects[at.insert][at.slot])) app.setEffect(at.insert, at.slot, settings);
    }

    /// A plugin's parameters as rows: name, a slider of its value from 0 to 1, and the value as
    /// the plugin writes it. The wheel scrolls them, except over a slider.
    fn pluginParams(self: *Effect, app: *App, layout: Layout, list: Rect, where: Where, plugin: *effect.Plugin) void {
        const ui = &app.ui;
        const shift = list.y - layout.params().y;
        const instance = plugin.instance orelse {
            var buffer: [256]u8 = undefined;
            ui.fonts.drawIn(.body, text.format(&buffer, "Not loaded: {s}", .{plugin.bundle}), list, theme.color.alert, .left);
            return;
        };
        if (self.filter.frame(ui, .{ .kind = .search, .index = 1 }, layout.search(), "Find a parameter")) self.scroll = 0;
        const wanted = self.filter.text();
        var shown: usize = 0;
        for (instance.params()) |param| shown += @intFromBool(visible(param, wanted));
        var over_slider = false;
        var n: usize = 0;
        for (instance.params()) |param| {
            if (!visible(param, wanted)) continue;
            defer n += 1;
            over_slider = over_slider or ui.over(Layout.paramSlider(paramAt(layout, n, self.scroll, shift)));
        }
        if (ui.over(list) and !over_slider) self.scroll -= ui.input.wheel * metrics.param_height * 3;
        const height = @as(f32, @floatFromInt(shown)) * metrics.param_height;
        self.scroll = std.math.clamp(self.scroll, 0, @max(0, height - list.height));

        ui.pushClip(list);
        defer ui.popClip();
        n = 0;
        for (instance.params(), 0..) |param, index| {
            if (!visible(param, wanted)) continue;
            defer n += 1;
            const row = paramAt(layout, n, self.scroll, shift);
            if (row.y + row.height < list.y or row.y > list.y + list.height) continue;
            ui.fonts.drawIn(.body, param.label(), .{ .x = row.x, .y = row.y, .width = row.width * metrics.param_name_share - theme.space.s, .height = row.height }, theme.color.text, .left);
            const now = instance.value(param.id);
            const id: ui_zig.Id = .{ .kind = .effect_param, .index = @intCast(index) };
            if (slider(ui, id, Layout.paramSlider(row), @floatCast(now), .{
                .default = @floatCast(param.default),
                .per_notch = theme.feel.knob_per_notch,
                .fill = switch (where) {
                    .effect => |at| mixer.insertColor(app, at.insert),
                    .channel => |slot| theme.channelColor(slot),
                },
            })) |position| switch (where) {
                .effect => |at| app.setPluginParam(at.insert, at.slot, param.id, position),
                .channel => |slot| app.setInstrumentParam(slot, param.id, position),
            };
            var value: [64]u8 = undefined;
            const written = instance.display(&value, param.id, instance.value(param.id));
            ui.fonts.drawIn(.label, written, .{ .x = row.x + row.width - metrics.param_value_width, .y = row.y, .width = metrics.param_value_width, .height = row.height }, theme.color.soft, .right);
        }
        if (shown == 0) ui.fonts.drawIn(.body, if (wanted.len > 0) "No parameter by that name." else "This plugin shows no parameters.", list, theme.color.soft, .left);
    }

    fn visible(param: core.plugin.Param, wanted: []const u8) bool {
        return param.shown and (wanted.len == 0 or std.ascii.findIgnoreCase(param.label(), wanted) != null);
    }

    /// "Window": opens the plugin's own editor, or closes it.
    fn windowButton(app: *App, layout: Layout, plugin: *effect.Plugin) void {
        const ui = &app.ui;
        const instance = plugin.instance orelse return;
        // Our own plugins have none: their parameters are all there is.
        if (!instance.hasEditor()) return;
        const area = layout.window();
        const open = app.plugin_windows.isOpen(plugin);
        if (button.frame(ui, area, if (open) .raised else .ghost)) app.togglePluginWindow(plugin, plugin.name);
        ui.fonts.drawIn(.strong, if (open) "Close window" else "Window", area, theme.color.text, .centre);
        if (ui.over(area)) ui.tooltip("{s}", .{if (open) "Close the plugin's own window" else "Open the plugin's own window"});
    }

    fn paramAt(layout: Layout, n: usize, scroll: f32, shift: f32) Rect {
        var row = layout.param(n, scroll);
        row.y += shift;
        return row;
    }

    fn formatValue(buffer: []u8, param: effect.Param, value: f32) []const u8 {
        return switch (param.unit) {
            .hertz => if (value >= 1000) text.format(buffer, "{d:.1} kHz", .{value / 1000}) else text.format(buffer, "{d:.0} Hz", .{value}),
            .decibels => text.format(buffer, "{s}{d:.1} dB", .{ if (value > 0.05) "+" else "", value }),
            .ratio => text.format(buffer, "{d:.1}:1", .{value}),
            .milliseconds => if (value < 10) text.format(buffer, "{d:.1} ms", .{value}) else text.format(buffer, "{d:.0} ms", .{value}),
            .width => text.format(buffer, "{d:.2}", .{value}),
        };
    }
};
