//! The effect widget: one plugin, a mixer effect opened from the mixer's panel or a channel's
//! instrument opened from its channel. A plugin with an editor of its own shows it, embedded,
//! the widget sized to it (`ui/plugin_window.zig`); the title bar switches between it and the
//! plugin's parameters, which are all there is of one without. The title bar also names the
//! plugin and where it plays, and holds an effect's on light.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const text = @import("../text.zig");
const slider = @import("../components/slider.zig").slider;
const button = @import("../components/button.zig");
const window = @import("../components/window.zig");
const TextField = @import("../components/text_field.zig").TextField;
const mixer = @import("mixer.zig");
const ui_zig = @import("../ui.zig");
const App = @import("../app.zig").App;
const plugin_window = @import("../plugin_window.zig");
const WindowId = @import("../desktop.zig").WindowId;

const Rect = rl.Rectangle;
const effect = core.effect;
const metrics = theme.effect;
const Size = core.editor.Size;

/// The title bar's own controls; pure, so the probe can click them.
pub const Bar = struct {
    /// An effect's on light: on or bypassed.
    power: Rect,
    /// The plugin's editor, or its parameters: shown only for a plugin with an editor.
    plugin: Rect,
    parameters: Rect,

    pub fn init(rect: Rect) Bar {
        const y = rect.y + (theme.widget.title_height - metrics.tab_height) / 2;
        const close = window.closeButton(rect);
        const parameters_x = close.x - theme.space.xs - metrics.tab_parameters;
        return .{
            .power = .{ .x = rect.x + theme.space.m, .y = rect.y + (theme.widget.title_height - metrics.power) / 2, .width = metrics.power, .height = metrics.power },
            .plugin = .{ .x = parameters_x - metrics.tab_gap - metrics.tab_plugin, .y = y, .width = metrics.tab_plugin, .height = metrics.tab_height },
            .parameters = .{ .x = parameters_x, .y = y, .width = metrics.tab_parameters, .height = metrics.tab_height },
        };
    }

    /// Whether `point` is on one of them, where a press doesn't move the widget.
    pub fn holds(self: Bar, point: rl.Vector2) bool {
        return rl.checkCollisionPointRec(point, self.power) or rl.checkCollisionPointRec(point, self.plugin) or
            rl.checkCollisionPointRec(point, self.parameters);
    }
};

/// Where the parameters' parts are; pure, so the probe can click them.
pub const Layout = struct {
    content: Rect,

    pub fn init(content: Rect) Layout {
        return .{ .content = paint.inset(content, metrics.pad) };
    }

    /// Filters a plugin's parameters by name: above them.
    pub fn search(self: Layout) Rect {
        return .{ .x = self.content.x, .y = self.content.y, .width = self.content.width, .height = metrics.search_height };
    }

    /// Where a plugin's parameters are listed: below the search.
    pub fn params(self: Layout) Rect {
        const top = self.content.y + metrics.search_height + metrics.gap;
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
};

/// Where the plugin's editor goes in the widget's content: its corner, as large as it is.
pub fn editorRect(content: Rect, size: Size) Rect {
    return .{
        .x = content.x,
        .y = content.y,
        .width = @min(content.width, @as(f32, @floatFromInt(size.width))),
        .height = @min(content.height, @as(f32, @floatFromInt(size.height))),
    };
}

pub const Target = struct { insert: usize, slot: usize };

/// Where a plugin's parameter changes go.
const Where = union(enum) { effect: Target, channel: u8 };

pub const View = enum { plugin, parameters };

pub const Effect = struct {
    /// The effect shown.
    target: ?Target = null,
    /// Or the channel, by slot, whose plugin instrument is shown.
    instrument: ?u8 = null,
    /// The plugin's editor or its parameters.
    view: View = .plugin,
    /// The size of the editor shown, while it is open.
    editor: ?Size = null,
    /// A plugin whose editor wouldn't open: not tried again while it is shown.
    failed: ?*const effect.Plugin = null,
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

    /// The plugin shown, and where its changes go.
    fn showing(self: Effect, app: *const App) ?struct { plugin: *effect.Plugin, where: Where } {
        if (self.channel(app)) |item| return .{ .plugin = item.plugin.?, .where = .{ .channel = item.slot } };
        const at = self.valid(app) orelse return null;
        const plugin = app.project.effects[at.insert][at.slot].plugin orelse return null;
        return .{ .plugin = plugin, .where = .{ .effect = at } };
    }

    /// Whether it shows the same plugin as `other` would.
    pub fn same(self: Effect, other: Effect) bool {
        return std.meta.eql(self.target, other.target) and self.instrument == other.instrument;
    }

    /// Before the widgets are laid out: opens the editor of the plugin widget `id` shows, off
    /// the screen, and gives the widget its size (the size its corner was dragged to, if the
    /// editor can take it), or lets it be sized freely for a plugin without an editor.
    pub fn fit(self: *Effect, app: *App, id: WindowId) void {
        self.editor = null;
        if (!app.desktop.isOpen(id)) return app.desktop.fit(id, null);
        const what = self.showing(app) orelse return app.desktop.fit(id, null);
        const instance = what.plugin.instance orelse return app.desktop.fit(id, null);
        if (!instance.hasEditor() or self.failed == what.plugin) return app.desktop.fit(id, null);
        // Where it will be: an editor learns its place on the screen as it opens (yabridge
        // tells Wine then), so it opens there.
        const content = window.content(app.desktop.rect(id, app.area));
        var size = app.plugin_windows.ensure(what.plugin, .{ .x = content.x, .y = content.y }) catch |err| {
            self.failed = what.plugin;
            app.fail("Can't open {s}'s editor: {s}", .{ what.plugin.name, @errorName(err) });
            return app.desktop.fit(id, null);
        };
        const resizable = app.plugin_windows.canResize(what.plugin);
        if (app.desktop.takeWish(id)) |wish| if (resizable) {
            size = app.plugin_windows.resize(what.plugin, .{
                .width = @intFromFloat(@max(1, wish.x)),
                .height = @intFromFloat(@max(1, wish.y - theme.widget.title_height)),
            });
        };
        self.editor = size;
        app.desktop.fit(id, .{ .size = .{
            .x = @floatFromInt(size.width),
            .y = @as(f32, @floatFromInt(size.height)) + theme.widget.title_height,
        }, .resizable = resizable });
    }

    /// The plugin's name and where it plays: "Toony Comp", "snare"; or a channel's instrument
    /// and the channel.
    pub fn title(self: Effect, app: *const App, buffer: []u8) struct { name: []const u8, place: []const u8 } {
        if (self.channel(app)) |item| return .{ .name = item.plugin.?.name, .place = item.name };
        const at = self.valid(app) orelse return .{ .name = "Effect", .place = "" };
        return .{ .name = app.project.effects[at.insert][at.slot].label(), .place = mixer.insertName(app, at.insert, buffer) };
    }

    /// The whole widget but its frame: the title bar's parts, then the editor or the parameters.
    pub fn frame(self: *Effect, app: *App, rect: Rect, id: WindowId) void {
        const ui = &app.ui;
        const content = window.content(rect);
        const what = self.showing(app) orelse {
            ui.fonts.drawIn(.body, "Open an effect from the mixer.", content, theme.color.soft, .centre);
            return;
        };
        self.bar(app, rect, what.where);
        const view: View = if (self.editor != null) self.view else .parameters;
        ui.pushClip(content);
        defer ui.popClip();
        if (self.editor) |size| {
            const at = editorRect(content, size);
            const show: plugin_window.Show = if (view == .parameters)
                .hidden
            else if (app.covers(id, at))
                .frozen
            else
                .live;
            const picture = app.plugin_windows.place(what.plugin, at, show);
            if (show == .frozen) {
                if (picture) |texture| paint.picture(texture, at) else ui.fonts.drawIn(.body, what.plugin.name, at, theme.color.soft, .centre);
            }
        }
        if (view == .parameters) self.pluginParams(app, .init(content), what.where, what.plugin, id.effectIndex().?);
    }

    /// The on light, the name and where it plays, and Plugin and Parameters.
    fn bar(self: *Effect, app: *App, rect: Rect, where: Where) void {
        const ui = &app.ui;
        const parts: Bar = .init(rect);
        var x = rect.x + theme.widget.title_pad;
        switch (where) {
            .effect => |at| {
                var settings = app.project.effects[at.insert][at.slot];
                if (ui.pressed(parts.power)) {
                    settings.enabled = !settings.enabled;
                    app.setEffect(at.insert, at.slot, settings);
                }
                const middle = paint.middleOf(parts.power);
                paint.circle(middle.x, middle.y, theme.mixer.light / 2.0, if (settings.enabled) theme.color.meter else theme.color.hover);
                if (ui.over(parts.power)) ui.tooltip("{s}", .{if (settings.enabled) "Click to bypass" else "Click to turn on"});
                x = parts.power.x + parts.power.width + theme.space.xs;
            },
            .channel => {},
        }
        var buffer: [64]u8 = undefined;
        const heading = self.title(app, &buffer);
        const on = switch (where) {
            .effect => |at| app.project.effects[at.insert][at.slot].enabled,
            .channel => true,
        };
        const end = if (self.editor != null) parts.plugin.x - theme.space.s else window.closeButton(rect).x - theme.space.s;
        var name: [128]u8 = undefined;
        const name_z = text.format(&name, "{s}", .{heading.name});
        const name_width = @min(ui.fonts.width(.title, name_z), @max(0, end - x));
        const line: Rect = .{ .x = x, .y = rect.y, .width = name_width, .height = theme.widget.title_height };
        ui.fonts.drawIn(.title, heading.name, line, if (on) theme.color.text else theme.color.soft, .left);
        const place_x = x + name_width + theme.space.s;
        ui.fonts.drawIn(.body, heading.place, .{ .x = place_x, .y = rect.y, .width = @max(0, end - place_x), .height = theme.widget.title_height }, theme.color.soft, .left);

        if (self.editor == null) return;
        for ([_]View{ .plugin, .parameters }, [_]Rect{ parts.plugin, parts.parameters }, [_][]const u8{ "Plugin", "Parameters" }) |view, area, label| {
            const active = self.view == view;
            if (button.frame(ui, area, if (active) .raised else .ghost)) self.view = view;
            ui.fonts.drawIn(.strong, label, area, if (active) theme.color.text else theme.color.soft, .centre);
        }
    }

    /// A plugin's parameters as rows: name, a slider of its value from 0 to 1, and the value as
    /// the plugin writes it. The wheel scrolls them, except over a slider.
    /// Widget `widget`'s: its search and sliders are told apart from other widgets' by it.
    fn pluginParams(self: *Effect, app: *App, layout: Layout, where: Where, plugin: *effect.Plugin, widget: usize) void {
        const ui = &app.ui;
        const list = layout.params();
        const instance = plugin.instance orelse {
            var buffer: [256]u8 = undefined;
            ui.fonts.drawIn(.body, text.format(&buffer, "Not loaded: {s}", .{plugin.bundle}), list, theme.color.alert, .left);
            return;
        };
        if (self.filter.frame(ui, .{ .kind = .search, .index = @intCast(1 + widget) }, layout.search(), "Find a parameter")) self.scroll = 0;
        const wanted = self.filter.text();
        var shown: usize = 0;
        for (instance.params()) |param| shown += @intFromBool(visible(param, wanted));
        var over_slider = false;
        var n: usize = 0;
        for (instance.params()) |param| {
            if (!visible(param, wanted)) continue;
            defer n += 1;
            over_slider = over_slider or ui.over(Layout.paramSlider(layout.param(n, self.scroll)));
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
            const row = layout.param(n, self.scroll);
            if (row.y + row.height < list.y or row.y > list.y + list.height) continue;
            ui.fonts.drawIn(.body, param.label(), .{ .x = row.x, .y = row.y, .width = row.width * metrics.param_name_share - theme.space.s, .height = row.height }, theme.color.text, .left);
            const now = instance.value(param.id);
            const id: ui_zig.Id = .{ .kind = .effect_param, .index = @intCast(widget << 16 | index) };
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
};
