//! The bar along the bottom, the "toonbank" itself: logo, tempo and position on the left,
//! pattern and transport in the middle, the widget switches and output meters on the right.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("theme.zig");
const paint = @import("paint.zig");
const text = @import("text.zig");
const icons = @import("icons.zig");
const button = @import("components/button.zig");
const logo = @import("components/logo.zig");
const Meter = @import("components/meter.zig").Meter;
const desktop = @import("desktop.zig");
const App = @import("app.zig").App;

const Rect = rl.Rectangle;
const Fonts = text.Fonts;
const ppq = core.time.ppq;
const metrics = theme.dock;
const switches = desktop.floating;

/// Where everything in the dock is, from the window's size alone, so the probe can click it.
pub const Layout = struct {
    area: Rect,
    /// Whether there is room for the name beside the logo's icon.
    named: bool,
    logo: Rect,
    tempo: Rect,
    position: Rect,
    previous: Rect,
    pattern: Rect,
    next: Rect,
    add: Rect,
    mode: Rect,
    stop: Rect,
    play: Rect,
    switches: [switches.len]Rect,
    meters: [2]Rect,
    status: Rect,

    /// The switch that opens and closes `id`, a floating widget.
    pub fn switchOf(self: Layout, id: desktop.WindowId) Rect {
        return self.switches[std.mem.findScalar(desktop.WindowId, &switches, id).?];
    }

    /// What opens the project menu: the logo, and the name beside it when there is room.
    pub fn project(self: Layout) Rect {
        const width = if (self.named) metrics.logo_width else self.logo.width;
        return .{
            .x = self.logo.x - metrics.logo_pad,
            .y = self.logo.y - metrics.logo_pad,
            .width = width + metrics.logo_pad,
            .height = self.logo.height + 2 * metrics.logo_pad,
        };
    }

    pub fn init(width: f32, height: f32) Layout {
        const margin = theme.desktop.margin;
        const area: Rect = .{
            .x = margin,
            .y = height - metrics.height - margin,
            .width = width - 2 * margin,
            .height = metrics.height,
        };
        const middle = area.y + area.height / 2;
        const row = struct {
            fn f(x: f32, mid: f32, w: f32, h: f32) Rect {
                return .{ .x = @round(x), .y = @round(mid - h / 2), .width = w, .height = h };
            }
        }.f;

        const icon_size = metrics.stop;
        const logo_area = row(area.x + metrics.pad, middle, icon_size, icon_size);
        var tempo = row(logo_area.x + metrics.logo_width + metrics.group_gap, middle, metrics.tempo_width, metrics.play_height);
        var position = row(tempo.x + tempo.width + metrics.group_gap, middle, metrics.position_width, metrics.play_height);

        const right_width = switches.len * metrics.toggle + metrics.group_gap + metrics.meter_width;
        const right = area.x + area.width - metrics.pad - right_width;

        // The middle group sits in the centre of the window, unless a neighbour is in the way.
        const gap = theme.space.s;
        const middle_width = 3 * metrics.chevron + metrics.pattern_width + metrics.group_gap +
            metrics.stop + gap + metrics.play_width + gap + metrics.mode_width;
        const centred = (width - middle_width) / 2;
        // In a narrow window the logo is its icon alone.
        const full = position.x + position.width + metrics.group_gap;
        const named = full + middle_width + metrics.group_gap <= right;
        const shift: f32 = if (named) 0 else metrics.logo_width - metrics.stop;
        tempo.x -= shift;
        position.x -= shift;
        const lowest = full - shift;
        var x = @max(lowest, @min(centred, right - metrics.group_gap - middle_width));
        const previous = row(x, middle, metrics.chevron, metrics.chevron);
        x += metrics.chevron;
        const pattern = row(x, middle, metrics.pattern_width, metrics.chevron);
        x += metrics.pattern_width;
        const next = row(x, middle, metrics.chevron, metrics.chevron);
        x += metrics.chevron;
        const add = row(x, middle, metrics.chevron, metrics.chevron);
        x += metrics.chevron + metrics.group_gap;
        const stop = row(x, middle, metrics.stop, metrics.stop);
        x += metrics.stop + gap;
        const play = row(x, middle, metrics.play_width, metrics.play_height);
        x += metrics.play_width + gap;
        const mode = row(x, middle, metrics.mode_width, metrics.play_height);

        var toggles: [switches.len]Rect = undefined;
        for (&toggles, 0..) |*toggle, i| {
            toggle.* = row(right + @as(f32, @floatFromInt(i)) * metrics.toggle, middle, metrics.toggle, metrics.toggle);
        }
        const meter_x = right + switches.len * metrics.toggle + metrics.group_gap;
        const meter_h = metrics.meter_height;
        const first: Rect = .{ .x = meter_x, .y = middle - metrics.meter_rise, .width = metrics.meter_width, .height = meter_h };
        var second = first;
        second.y += meter_h + theme.space.xs;
        const status: Rect = .{ .x = meter_x, .y = second.y + meter_h + theme.space.xs, .width = metrics.meter_width, .height = metrics.status_height };

        return .{
            .area = area,
            .named = named,
            .logo = logo_area,
            .tempo = tempo,
            .position = position,
            .previous = previous,
            .pattern = pattern,
            .next = next,
            .add = add,
            .mode = mode,
            .stop = stop,
            .play = play,
            .switches = toggles,
            .meters = .{ first, second },
            .status = status,
        };
    }
};

pub const Dock = struct {
    meters: [2]Meter = .{ .{}, .{} },

    pub fn frame(self: *Dock, app: *App, at: Layout) void {
        paint.shadow(at.area, theme.radius.widget);
        paint.rounded(at.area, theme.radius.widget, theme.color.widget);

        const ui = &app.ui;
        projectButton(app, at);

        tempo(app, at.tempo);
        var buffer: [32]u8 = undefined;
        const total: u32 = @intFromFloat(@max(0, app.tick));
        const beat = total / ppq;
        // Room for the widest digits, so the unit stays put while the position runs.
        number(app, at.position, text.format(&buffer, "{d}.{d}", .{ beat / 4 + 1, beat % 4 + 1 }), "0.0", "bar");

        patterns(app, at);

        if (button.icon(ui, at.stop, .raised, .stop, metrics.toggle_icon)) app.send(.stop);
        if (button.icon(ui, at.play, if (app.playing) .accent else .raised, .play, metrics.toggle_icon)) app.togglePlay();
        if (ui.over(at.play) or ui.over(at.stop)) ui.tooltip("Space: play or stop", .{});
        modeSwitch(app, at.mode);

        for (switches, at.switches) |id, area| widgetSwitch(app, id, area);
        self.output(app, at);
    }

    /// The logo, the project's name under it and a dot while it has unsaved changes. Clicking
    /// opens the project menu.
    fn projectButton(app: *App, at: Layout) void {
        const ui = &app.ui;
        const area = at.project();
        if (button.frame(ui, area, .ghost)) app.openMenu();
        logo.icon(at.logo);
        var buffer: [160]u8 = undefined;
        const unsaved = app.unsaved();
        const name = text.format(&buffer, "{s}{s}", .{ app.projectName(), if (unsaved) "  \u{2022}" else "" });
        if (ui.over(area)) ui.tooltip("{s}{s}: project menu", .{ app.projectName(), if (unsaved) " (unsaved)" else "" });
        if (!at.named) {
            // No room for the name: the dot alone still says there are changes.
            if (unsaved) paint.circle(at.logo.x + at.logo.width, at.logo.y, metrics.toggle_dot, theme.color.accent);
            return;
        }
        const x = at.logo.x + at.logo.width + metrics.logo_gap;
        logo.wordmark(ui, x, at.logo.y + metrics.word_top);
        ui.fonts.drawIn(.caption, name, .{
            .x = x,
            .y = at.logo.y + metrics.project_top,
            .width = area.x + area.width - x,
            .height = metrics.project_height,
        }, if (unsaved) theme.color.text else theme.color.soft, .left);
    }

    fn tempo(app: *App, area: Rect) void {
        const ui = &app.ui;
        if (ui.drag(.{ .kind = .tempo }, area, app.project.bpm, .{
            .min = core.project.min_bpm,
            .max = core.project.max_bpm,
            .default = core.project.default_bpm,
            .per_pixel = theme.feel.tempo_per_pixel,
            .per_notch = 1,
            .step = 1,
        })) |bpm| app.setTempo(bpm);
        if (ui.engaged(.{ .kind = .tempo }, area)) {
            paint.rounded(area, theme.radius.control, theme.color.raised);
            ui.tooltip("Tempo: drag or scroll, double click for 120", .{});
        }
        var buffer: [32]u8 = undefined;
        const bpm = app.project.bpm;
        const value = if (bpm == @round(bpm))
            text.format(&buffer, "{d}", .{@as(u32, @intFromFloat(bpm))})
        else
            text.format(&buffer, "{d:.1}", .{bpm});
        number(app, area, value, "", "bpm");
    }

    /// A large value with its small unit on the same baseline, at least `room` wide.
    fn number(app: *App, area: Rect, value: [:0]const u8, room: [:0]const u8, unit: [:0]const u8) void {
        const fonts = app.ui.fonts;
        const x = area.x + metrics.number_pad;
        const y = area.y + (area.height - Fonts.height(.display)) / 2;
        fonts.draw(.display, value, x, y, theme.color.text);
        const width = @max(fonts.width(.display, value), fonts.width(.display, room));
        const baseline = y + (Fonts.height(.display) - Fonts.height(.body)) * metrics.baseline;
        fonts.draw(.body, unit, x + width + metrics.unit_gap, baseline, theme.color.soft);
    }

    fn patterns(app: *App, at: Layout) void {
        const ui = &app.ui;
        const project = app.project;
        const small = metrics.chevron / 2;
        if (button.icon(ui, at.previous, .ghost, .previous, small)) app.selectPattern(project.current -| 1);
        if (button.icon(ui, at.next, .ghost, .next, small)) app.selectPattern(project.current + 1);
        if (button.icon(ui, at.add, .ghost, .plus, small)) app.addPattern();
        if (ui.over(at.add)) ui.tooltip("New empty pattern", .{});
        if (ui.over(at.pattern)) {
            if (ui.input.wheel > 0) app.selectPattern(project.current -| 1);
            if (ui.input.wheel < 0) app.selectPattern(project.current + 1);
            ui.tooltip("Pattern {d} of {d}", .{ project.current + 1, project.patterns.items.len });
        }
        var buffer: [32]u8 = undefined;
        const name = text.format(&buffer, "Pattern {d}", .{project.current + 1});
        ui.fonts.drawIn(.strong, name, at.pattern, theme.color.text, .centre);
    }

    /// Pattern or Song: what play plays.
    fn modeSwitch(app: *App, area: Rect) void {
        const ui = &app.ui;
        const song = app.project.mode == .song;
        if (button.frame(ui, area, .ghost)) app.setMode(if (song) .pattern else .song);
        var top: Rect = .{ .x = area.x + theme.space.s, .y = area.y + (area.height - 2 * metrics.mode_line) / 2, .width = area.width - theme.space.s, .height = metrics.mode_line };
        ui.fonts.drawIn(.strong, "Pattern", top, if (song) theme.color.soft else theme.color.accent, .left);
        top.y += metrics.mode_line;
        ui.fonts.drawIn(.strong, "Song", top, if (song) theme.color.accent else theme.color.soft, .left);
        if (ui.over(area)) ui.tooltip("Play the current pattern, or the whole playlist", .{});
    }

    /// Opens or closes a widget: its icon, its name, and a dot while it is open.
    fn widgetSwitch(app: *App, id: desktop.WindowId, area: Rect) void {
        const ui = &app.ui;
        if (button.frame(ui, area, .ghost)) app.toggleWidget(id);
        const open = app.desktop.isOpen(id);
        const color = if (open) theme.color.accent else theme.color.soft;
        const size = metrics.toggle_icon;
        const symbol: icons.Icon = switch (id) {
            .browser => .browser,
            .channels => .channels,
            .playlist => .playlist,
            .piano => .piano,
            .mixer => .mixer,
            else => unreachable, // plugin widgets open from the mixer or a channel, not the dock
        };
        const top = area.y + metrics.toggle_icon_top;
        icons.draw(symbol, .{ .x = area.x + (area.width - size) / 2, .y = top, .width = size, .height = size }, color);
        const label: Rect = .{ .x = area.x, .y = top + size + metrics.toggle_label_gap, .width = area.width, .height = metrics.toggle_label_height };
        ui.fonts.drawIn(.caption, id.title(), label, if (open) theme.color.text else theme.color.soft, .centre);
        if (open) {
            const dot = metrics.toggle_dot / 2.0;
            paint.circle(area.x + area.width / 2, area.y + area.height - dot - metrics.toggle_dot_bottom, dot, theme.color.accent);
        }
    }

    fn output(self: *Dock, app: *App, at: Layout) void {
        const ui = &app.ui;
        for (&self.meters, at.meters) |*meter, area| meter.draw(area);
        // The whole block clears the clip lights; the bars alone are thin targets.
        const block: Rect = .{
            .x = at.meters[0].x,
            .y = at.meters[0].y - theme.space.xs,
            .width = at.meters[0].width,
            .height = at.status.y + at.status.height - at.meters[0].y + theme.space.xs,
        };
        if (ui.pressed(block)) for (&self.meters) |*meter| {
            meter.clipped = false;
        };
        const audio = app.audio orelse return;
        if (ui.over(block)) ui.tooltip("{d} Hz, {d} frames, {d} xruns, {d} fps. Click to clear the clip lights", .{
            audio.sample_rate, audio.buffer_size, audio.xruns, rl.getFPS(),
        });
        var buffer: [48]u8 = undefined;
        const status, const color = if (audio.gone)
            .{ @as([:0]const u8, "audio stopped"), theme.color.alert }
        else if (audio.xruns > 0)
            .{ text.format(&buffer, "{d} xruns \u{b7} {d}", .{ audio.xruns, audio.buffer_size }), theme.color.warn }
        else
            .{ text.format(&buffer, "DSP {d:.0}% \u{b7} {d}", .{ audio.dsp_load, audio.buffer_size }), theme.color.soft };
        ui.fonts.drawIn(.caption, status, at.status, color, .left);
    }
};
