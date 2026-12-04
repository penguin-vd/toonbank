//! The bar along the bottom, the "toonbank" itself, in two groups. On the left, the song: the
//! logo and the project's name, stop and play, tempo and position, what play plays (the song or
//! a pattern, each a tile with a little picture of itself) and the snap. On the right, the app:
//! the widget switches and the output meters.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("theme.zig");
const paint = @import("paint.zig");
const text = @import("text.zig");
const icons = @import("icons.zig");
const button = @import("components/button.zig");
const dropdown = @import("components/dropdown.zig");
const snap = @import("components/snap.zig");
const logo = @import("components/logo.zig");
const pattern_picture = @import("components/pattern_picture.zig");
const Meter = @import("components/meter.zig").Meter;
const desktop = @import("desktop.zig");
const App = @import("app.zig").App;
const Ui = @import("ui.zig").Ui;

const Rect = rl.Rectangle;
const Fonts = text.Fonts;
const ppq = core.time.ppq;
const metrics = theme.dock;
const switches = desktop.floating;

/// Where everything in the dock is, from the window's size alone, so the probe can click it.
pub const Layout = struct {
    area: Rect,
    /// Whether there is room for the project's name beside the logo, and for the song's picture.
    named: bool,
    logo: Rect,
    /// The logo and the name: opens the project menu.
    project: Rect,
    stop: Rect,
    play: Rect,
    tempo: Rect,
    position: Rect,
    song: Rect,
    pattern: Rect,
    snap: Rect,
    /// The computer keyboard plays notes.
    typing: Rect,
    switches: [switches.len]Rect,
    meters: [2]Rect,
    status: Rect,

    /// The switch that opens and closes `id`, a floating widget.
    pub fn switchOf(self: Layout, id: desktop.WindowId) Rect {
        return self.switches[std.mem.findScalar(desktop.WindowId, &switches, id).?];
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
            fn f(x: *f32, mid: f32, w: f32, h: f32, gap: f32) Rect {
                const r: Rect = .{ .x = @round(x.*), .y = @round(mid - h / 2), .width = w, .height = h };
                x.* += w + gap;
                return r;
            }
        }.f;

        const right_width = (switches.len + 1) * metrics.toggle + metrics.small_gap + metrics.group_gap + metrics.meter_width;
        const right = area.x + area.width - metrics.pad - right_width;
        // In a narrow window the logo is its icon alone and the song's tile its name.
        const left_width = metrics.project_width + metrics.stop + metrics.play_width + metrics.tempo_width +
            metrics.position_width + metrics.song_width + metrics.pattern_width + metrics.snap_width +
            2 * metrics.small_gap + 3 * metrics.group_gap + metrics.tile_gap;
        const named = area.x + metrics.pad + left_width <= right - metrics.group_gap;

        var x = area.x + metrics.pad;
        const project_width: f32 = if (named) metrics.project_width else metrics.logo + 2 * metrics.project_pad;
        const project = row(&x, middle, project_width, metrics.tile_height, metrics.small_gap);
        const logo_area: Rect = .{ .x = project.x + metrics.project_pad, .y = @round(middle - metrics.logo / 2), .width = metrics.logo, .height = metrics.logo };
        const stop = row(&x, middle, metrics.stop, metrics.stop, metrics.small_gap);
        const play = row(&x, middle, metrics.play_width, metrics.stop, metrics.group_gap);
        const tempo = row(&x, middle, metrics.tempo_width, metrics.tile_height, 0);
        const position = row(&x, middle, metrics.position_width, metrics.tile_height, metrics.group_gap);
        const song = row(&x, middle, if (named) metrics.song_width else metrics.song_narrow, metrics.tile_height, metrics.tile_gap);
        const pattern = row(&x, middle, metrics.pattern_width, metrics.tile_height, metrics.group_gap);
        const snap_area = row(&x, middle, metrics.snap_width, metrics.tile_height, 0);

        var at = right;
        const typing = row(&at, middle, metrics.toggle, metrics.toggle_height, metrics.small_gap);
        var toggles: [switches.len]Rect = undefined;
        for (&toggles) |*toggle| toggle.* = row(&at, middle, metrics.toggle, metrics.toggle_height, 0);
        const meter_x = at + metrics.group_gap;
        const meter_h = metrics.meter_height;
        const first: Rect = .{ .x = meter_x, .y = middle - metrics.meter_rise, .width = metrics.meter_width, .height = meter_h };
        var second = first;
        second.y += meter_h + theme.space.xs;
        const status: Rect = .{ .x = meter_x, .y = second.y + meter_h + theme.space.xs, .width = metrics.meter_width, .height = metrics.status_height };

        return .{
            .area = area,
            .named = named,
            .logo = logo_area,
            .project = project,
            .stop = stop,
            .play = play,
            .tempo = tempo,
            .position = position,
            .song = song,
            .pattern = pattern,
            .snap = snap_area,
            .typing = typing,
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

        if (button.icon(ui, at.stop, .raised, .stop, metrics.toggle_icon)) app.send(.stop);
        if (button.icon(ui, at.play, if (app.playing) .accent else .raised, .play, metrics.toggle_icon)) app.togglePlay();
        if (ui.over(at.play) or ui.over(at.stop)) ui.tooltip("Space: play or stop", .{});

        tempo(app, at.tempo);
        position(app, at.position);

        songTile(app, at);
        patternTile(app, at);
        snapButton(app, at.snap);

        typingSwitch(app, at.typing);
        for (switches, at.switches) |id, area| widgetSwitch(app, id, area);
        self.output(app, at);
    }

    /// The logo, the project's name beside it and a dot while it has unsaved changes. Clicking
    /// opens the project menu.
    fn projectButton(app: *App, at: Layout) void {
        const ui = &app.ui;
        if (button.frame(ui, at.project, .ghost)) app.openMenu();
        logo.icon(at.logo);
        const unsaved = app.unsaved();
        if (ui.over(at.project)) ui.tooltip("{s}{s}: project menu", .{ app.projectName(), if (unsaved) " (unsaved)" else "" });
        if (!at.named) {
            // No room for the name: the dot alone still says there are changes.
            if (unsaved) paint.circle(at.logo.x + at.logo.width, at.logo.y, metrics.toggle_dot, theme.color.accent);
            return;
        }
        const x = at.logo.x + at.logo.width + metrics.logo_gap;
        const chevron = theme.dropdown.chevron;
        const end = at.project.x + at.project.width - metrics.project_pad - chevron;
        var room = end - x - theme.space.s;
        if (unsaved) room -= metrics.toggle_dot + theme.space.s;
        var buffer: [160]u8 = undefined;
        const name = text.format(&buffer, "{s}", .{app.projectName()});
        const shown = @min(room, ui.fonts.width(.strong, name));
        const middle = at.project.y + at.project.height / 2;
        ui.fonts.drawIn(.strong, name, .{ .x = x, .y = at.project.y, .width = shown, .height = at.project.height }, theme.color.text, .left);
        var after = x + shown + theme.space.s;
        if (unsaved) {
            paint.circle(after + metrics.toggle_dot / 2.0, middle, metrics.toggle_dot / 2.0 + 0.5, theme.color.soft);
            after += metrics.toggle_dot + theme.space.s;
        }
        icons.draw(.down, .{ .x = @min(after, end), .y = middle - chevron / 2, .width = chevron, .height = chevron }, theme.color.soft);
    }

    /// Where the playhead is, in bars and beats or in minutes and seconds; a click switches.
    fn position(app: *App, area: Rect) void {
        const ui = &app.ui;
        if (button.frame(ui, area, .ghost)) app.clock = !app.clock;
        if (ui.over(area)) ui.tooltip("Click: show {s}", .{if (app.clock) "bars and beats" else "minutes and seconds"});
        var buffer: [32]u8 = undefined;
        const tick = @max(0, app.tick);
        // Room for the widest digits, so the unit stays put while the position runs.
        if (app.clock) {
            const seconds: u32 = @intFromFloat(tick / ppq * 60 / app.project.bpm);
            number(app, area, text.format(&buffer, "{d}:{d:0>2}", .{ seconds / 60, seconds % 60 }), "0:00", "min");
        } else {
            const beat = @as(u32, @intFromFloat(tick)) / ppq;
            number(app, area, text.format(&buffer, "{d}.{d}", .{ beat / 4 + 1, beat % 4 + 1 }), "0.0", "bar");
        }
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

    /// A tile of what play can play: lit while it is what plays.
    fn tile(ui: *Ui, area: Rect, lit: bool) bool {
        return button.frame(ui, area, if (lit) .raised else .ghost);
    }

    /// The song: a little picture of the playlist. A click plays the song.
    fn songTile(app: *App, at: Layout) void {
        const ui = &app.ui;
        const lit = app.project.mode == .song;
        if (tile(ui, at.song, lit)) app.setMode(.song);
        if (ui.over(at.song)) ui.tooltip("Play the song: the whole playlist", .{});
        var x = at.song.x + metrics.tile_pad;
        if (at.named) {
            const area: Rect = .{ .x = x, .y = at.song.y + (at.song.height - metrics.picture_height) / 2, .width = metrics.picture_width, .height = metrics.picture_height };
            // Framed like the pattern's picture, so an empty playlist still shows where it goes.
            paint.rounded(area, theme.radius.small, paint.faded(theme.color.soft, theme.opacity.tint));
            songPicture(app, paint.inset(area, theme.space.xs / 2), lit);
            x += metrics.picture_width + theme.space.s;
        }
        ui.fonts.drawIn(.strong, "Song", .{ .x = x, .y = at.song.y, .width = at.song.x + at.song.width - x, .height = at.song.height }, if (lit) theme.color.text else theme.color.soft, .left);
    }

    /// The playlist's clips in miniature: a bar of each, on its track.
    fn songPicture(app: *App, area: Rect, lit: bool) void {
        const project = app.project;
        var end: u32 = 1;
        var tracks: u32 = 1;
        for (project.clips.items) |clip| {
            end = @max(end, clip.end());
            tracks = @max(tracks, clip.track + 1);
        }
        const rows: f32 = @floatFromInt(@min(tracks, metrics.picture_rows));
        const line = @min(metrics.picture_line, area.height / rows);
        for (project.clips.items) |clip| {
            if (clip.track >= metrics.picture_rows) continue;
            const x = area.x + @as(f32, @floatFromInt(clip.start)) / @as(f32, @floatFromInt(end)) * area.width;
            const w = @as(f32, @floatFromInt(clip.length)) / @as(f32, @floatFromInt(end)) * area.width;
            const color = if (lit) theme.patternColor(app.project.patternHue(clip.pattern)) else paint.faded(theme.patternColor(app.project.patternHue(clip.pattern)), theme.opacity.muted);
            paint.rounded(.{ .x = @round(x), .y = @round(area.y + @as(f32, @floatFromInt(clip.track)) * line), .width = @max(1, w - 1), .height = line - 1 }, 1, color);
        }
    }

    /// The pattern play plays in pattern mode: its picture and name. A click plays it; another
    /// lists them all, and the wheel goes through them.
    fn patternTile(app: *App, at: Layout) void {
        const ui = &app.ui;
        const project = app.project;
        const lit = project.mode == .pattern;
        const open = app.dropdownOpen(.patterns);
        if (app.takePick(.patterns)) |n| {
            if (n < project.patterns.items.len) app.selectPattern(n) else app.addPattern();
            app.setMode(.pattern);
        }
        if (tile(ui, at.pattern, lit or open)) {
            if (!lit) app.setMode(.pattern) else {
                var list: dropdown.List = .{ .owner = .patterns, .anchor = at.pattern, .current = project.current, .columns = metrics.patterns_columns, .picture = .{ .context = app, .draw = drawTilePicture } };
                for (0..project.patterns.items.len) |k| {
                    if (list.count == dropdown.max_items - 1) break;
                    var buffer: [24]u8 = undefined;
                    list.add(project.patternName(k, &buffer), .{});
                }
                list.add("+  New", .{ .divided = true });
                app.openDropdown(list);
            }
        }
        if (ui.over(at.pattern)) {
            if (ui.input.wheel > 0) app.selectPattern(project.current -| 1);
            if (ui.input.wheel < 0) app.selectPattern(project.current + 1);
            ui.tooltip("Pattern {d} of {d}: {s}, scroll to change", .{ project.current + 1, project.patterns.items.len, if (lit) "click for all" else "click to play it" });
        }
        const color = theme.patternColor(app.project.patternHue(project.current));
        const picture: Rect = .{ .x = at.pattern.x + metrics.tile_pad, .y = at.pattern.y + (at.pattern.height - metrics.picture_height) / 2, .width = metrics.picture_width, .height = metrics.picture_height };
        paint.rounded(picture, theme.radius.small, paint.faded(color, theme.opacity.tint));
        pattern_picture.draw(app.project, project.current, paint.inset(picture, theme.space.xs / 2), if (lit) color else paint.faded(color, theme.opacity.muted));
        const chevron = theme.dropdown.chevron;
        const end = at.pattern.x + at.pattern.width - metrics.tile_pad - chevron;
        const x = picture.x + picture.width + theme.space.s;
        var buffer: [24]u8 = undefined;
        ui.fonts.drawIn(.strong, project.patternName(project.current, &buffer), .{ .x = x, .y = at.pattern.y, .width = end - x, .height = at.pattern.height }, if (lit) theme.color.text else theme.color.soft, .left);
        icons.draw(.up, .{ .x = end, .y = at.pattern.y + (at.pattern.height - chevron) / 2, .width = chevron, .height = chevron }, theme.color.soft);
    }

    /// A pattern's tile in the list; the last tile, a new pattern, has none.
    fn drawTilePicture(context: *const anyopaque, n: usize, area: Rect) void {
        const app: *const App = @ptrCast(@alignCast(context));
        if (n >= app.project.patterns.items.len) return;
        const color = theme.patternColor(app.project.patternHue(n));
        paint.rounded(area, theme.radius.small, paint.faded(color, theme.opacity.tint));
        pattern_picture.draw(app.project, n, paint.inset(area, theme.space.xs / 2), color);
    }

    /// The snap for the playlist and the piano roll: a ruler as fine as it, and its name. A click
    /// lists them all; the wheel goes finer or coarser.
    fn snapButton(app: *App, area: Rect) void {
        const ui = &app.ui;
        if (app.takePick(.snap)) |n| app.snap = n;
        const open = app.dropdownOpen(.snap);
        if (button.frame(ui, area, if (open) .raised else .ghost)) {
            var list: dropdown.List = .{ .owner = .snap, .anchor = area, .current = app.snap, .picture = .{ .context = app, .draw = drawSnapRuler }, .picture_width = theme.snap.list_ruler };
            for (snap.settings) |setting| list.add(setting.label, .{ .hint = setting.hint });
            list.width = theme.dropdown.wide;
            app.openDropdown(list);
        }
        const setting = snap.settings[app.snap];
        if (ui.over(area)) {
            if (ui.input.wheel != 0) app.snap = snap.wheeled(app.snap, ui.input.wheel);
            ui.tooltip("Snap for the playlist and the piano roll: {s}. Scroll for finer or coarser", .{setting.label});
        }
        const inner = paint.inset(area, theme.space.s);
        const label_height = Fonts.height(.caption);
        const top = area.y + (area.height - metrics.ruler_height - theme.space.xs - label_height) / 2;
        snap.ruler(.{ .x = inner.x, .y = top, .width = inner.width, .height = metrics.ruler_height }, setting.ticks, theme.color.text);
        const label: Rect = .{ .x = inner.x, .y = top + metrics.ruler_height + theme.space.xs, .width = inner.width, .height = label_height };
        ui.fonts.drawIn(.caption, "Snap", label, theme.color.soft, .left);
        ui.fonts.drawIn(.caption, setting.label, label, theme.color.text, .right);
    }

    fn drawSnapRuler(context: *const anyopaque, n: usize, area: Rect) void {
        _ = context;
        const height = theme.snap.list_ruler_height;
        snap.ruler(.{ .x = area.x, .y = area.y + (area.height - height) / 2, .width = area.width, .height = height }, snap.settings[n].ticks, theme.color.soft);
    }

    /// Opens or closes a widget: its icon, and a dot under it while it is open.
    /// Whether the computer keyboard plays notes, as in FL Studio.
    fn typingSwitch(app: *App, area: Rect) void {
        const ui = &app.ui;
        if (button.frame(ui, area, .ghost)) app.toggleTyping();
        lamp(area, .keyboard, app.typing);
        if (ui.over(area)) ui.tooltip("{s} the computer keyboard as a piano: Z and Q rows", .{if (app.typing) "Stop playing" else "Play"});
    }

    fn widgetSwitch(app: *App, id: desktop.WindowId, area: Rect) void {
        const ui = &app.ui;
        if (button.frame(ui, area, .ghost)) app.toggleWidget(id);
        const open = app.desktop.isOpen(id);
        const symbol: icons.Icon = switch (id) {
            .browser => .browser,
            .channels => .channels,
            .playlist => .playlist,
            .piano => .piano,
            .mixer => .mixer,
            else => unreachable, // plugin widgets open from the mixer or a channel, not the dock
        };
        lamp(area, symbol, open);
        if (ui.over(area)) ui.tooltip("{s} {s}", .{ if (open) "Hide the" else "Show the", id.title() });
    }

    /// A switch's icon, lit with a dot below while it is on.
    fn lamp(area: Rect, symbol: icons.Icon, on: bool) void {
        const size = metrics.toggle_icon;
        const top = area.y + (area.height - size - metrics.toggle_dot_gap - metrics.toggle_dot) / 2;
        icons.draw(symbol, .{ .x = area.x + (area.width - size) / 2, .y = top, .width = size, .height = size }, if (on) theme.color.accent else theme.color.soft);
        if (on) {
            const dot = metrics.toggle_dot / 2.0;
            paint.circle(area.x + area.width / 2, top + size + metrics.toggle_dot_gap + dot, dot, theme.color.accent);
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
