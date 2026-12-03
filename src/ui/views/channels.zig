//! The channels widget: a row per channel with its mute, knobs, the mixer insert it plays into,
//! and a picture of its notes in the pattern that opens the piano roll. A right click on a row
//! opens the channel's menu.

const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const text = @import("../text.zig");
const icons = @import("../icons.zig");
const knob = @import("../components/knob.zig");
const slider = @import("../components/slider.zig").slider;
const button = @import("../components/button.zig");
const mute = @import("../components/mute.zig");
const window = @import("../components/window.zig");
const dropdown = @import("../components/dropdown.zig");
const mixer = @import("mixer.zig");
const ui_zig = @import("../ui.zig");
const TextField = @import("../components/text_field.zig").TextField;
const App = @import("../app.zig").App;
const scrollbar = @import("../components/scrollbar.zig");

const Rect = rl.Rectangle;
const Fonts = text.Fonts;
const ChannelParams = core.graph.ChannelParams;
const metrics = theme.channels;
const max_inserts = core.graph.insert_count - 1;

/// The title bar's controls, pure so the probe can click them.
pub const Bar = struct {
    /// The pattern the rows show, beside the title.
    pattern: Rect,
    /// Adds a channel played by a plugin instrument.
    add: Rect,

    pub fn init(rect: Rect) Bar {
        const x = rect.x + theme.widget.title_pad + theme.widget.title_width;
        const y = rect.y + (theme.widget.title_height - theme.dropdown.height) / 2;
        const close = window.closeButton(rect);
        const add_x = close.x - theme.space.s - metrics.add_width;
        return .{
            .pattern = .{ .x = x, .y = y, .width = @max(0, add_x - x), .height = theme.dropdown.height },
            .add = .{ .x = add_x, .y = y, .width = metrics.add_width, .height = theme.dropdown.height },
        };
    }

    /// Whether `point` is on one of them, where a press doesn't move the widget.
    pub fn holds(self: Bar, point: rl.Vector2) bool {
        return rl.checkCollisionPointRec(point, self.add);
    }
};

/// How many inserts the insert list offers besides the master: as many as there are channels,
/// and at least up to the highest in use.
pub fn shownInserts(app: *const App) usize {
    var highest: usize = 0;
    for (app.project.channels.items) |channel| highest = @max(highest, channel.insert);
    return std.math.clamp(@max(app.project.channels.items.len, highest), 1, max_inserts);
}

/// The insert list's item for `insert`: the master first, then the inserts in order.
pub fn insertItem(insert: u8) usize {
    return if (insert == core.graph.master) 0 else insert;
}

/// The rows' area within the widget's content, below the column names.
pub fn list(content: Rect) Rect {
    return .{
        .x = content.x + metrics.pad,
        .y = content.y + metrics.header_height,
        .width = content.width - 2 * metrics.pad,
        .height = content.height - metrics.header_height - metrics.pad,
    };
}

/// Where a row's parts are; pure, so the probe can click them.
pub const Row = struct {
    area: Rect,
    mute: Rect,
    /// The channel's icon; with the name, a click selects and auditions it.
    tile: Rect,
    name: Rect,
    pan: Rect,
    volume: Rect,
    pitch: Rect,
    insert: Rect,
    /// Only a plugin's channel has it.
    editor: Rect,
    /// The picture of its notes, which opens the piano roll.
    notes: Rect,

    pub fn init(content: Rect, i: usize, scroll: f32) Row {
        const rows = list(content);
        const area: Rect = .{
            .x = rows.x,
            .y = rows.y + @as(f32, @floatFromInt(i)) * (metrics.row_height + metrics.row_gap) - scroll,
            .width = rows.width,
            .height = metrics.row_height,
        };
        var x = area.x + metrics.row_inset;
        const place = struct {
            fn f(at: *f32, row: Rect, w: f32, h: f32, gap: f32) Rect {
                const r: Rect = .{ .x = at.*, .y = @round(row.y + (row.height - h) / 2), .width = w, .height = h };
                at.* += w + gap;
                return r;
            }
        }.f;
        const light = place(&x, area, metrics.mute_width, metrics.icon_button, theme.space.xs);
        const tile = place(&x, area, metrics.icon_button, metrics.icon_button, metrics.gap);
        const name_width = std.math.clamp(@round(area.width * metrics.name_share), metrics.name_min, metrics.name_max);
        const name = place(&x, area, name_width, area.height, metrics.gap);
        const pan = place(&x, area, metrics.knob, metrics.knob, metrics.gap);
        const volume = place(&x, area, metrics.slider_width, theme.slider.height, metrics.gap);
        const pitch = place(&x, area, metrics.knob, metrics.knob, metrics.gap);
        const insert = place(&x, area, metrics.insert_width, theme.dropdown.height, theme.space.xs);
        const editor = place(&x, area, metrics.editor_button, metrics.editor_button, theme.space.s);
        const end = area.x + area.width - theme.space.xs;
        return .{
            .area = area,
            .mute = light,
            .tile = tile,
            .name = name,
            .pan = pan,
            .volume = volume,
            .pitch = pitch,
            .insert = insert,
            .editor = editor,
            .notes = .{ .x = x, .y = @round(area.y + (area.height - metrics.notes_height) / 2), .width = @max(metrics.notes_min, end - x), .height = metrics.notes_height },
        };
    }

    /// Where the click selects the channel: its icon and its name.
    pub fn selects(self: Row) Rect {
        return .{ .x = self.tile.x, .y = self.area.y, .width = self.name.x + self.name.width - self.tile.x, .height = self.area.height };
    }
};

/// What a right click on a channel offers, in order.
pub const MenuItem = enum { piano, plugin, rename, color, solo, duplicate, delete };

/// The column names, at the x of the first row's parts.
const columns = [_]struct { label: [:0]const u8, part: enum { name, pan, volume, pitch, insert } }{
    .{ .label = "Channel", .part = .name },
    .{ .label = "Pan", .part = .pan },
    .{ .label = "Volume", .part = .volume },
    .{ .label = "Pitch", .part = .pitch },
    .{ .label = "Mixer insert", .part = .insert },
};

pub const Channels = struct {
    scroll: f32 = 0,
    /// The plugins the open "Add" list offers, as indices into the plugin host's offers.
    choices: [dropdown.max_items]usize = undefined,
    /// The item of "Add" that scans for plugins again.
    rescan_item: ?usize = null,
    /// The channel whose insert list is open.
    routing: usize = 0,
    /// The slot of the channel whose menu is open.
    menu: u8 = 0,
    /// The slot of the channel whose name is being typed, in `name`.
    naming: ?u8 = null,
    name: TextField = .{ .icon = false },
    /// The slot of the channel held by its name: dragged past another, it takes its place.
    held: ?u8 = null,

    pub fn frame(self: *Channels, app: *App, rect: Rect) void {
        const ui = &app.ui;
        const bar: Bar = .init(rect);
        var name_buffer: [24]u8 = undefined;
        ui.fonts.drawIn(.body, app.project.patternName(app.project.current, &name_buffer), bar.pattern, theme.color.soft, .left);

        if (app.takePick(.channels_add)) |n| {
            if (n == self.rescan_item) app.rescanPlugins() else app.addInstrumentChannel(app.plugins.offers.items[self.choices[n]]);
        }
        if (button.frame(ui, bar.add, if (app.dropdownOpen(.channels_add)) .raised else .ghost)) {
            app.scanPlugins();
            var menu: dropdown.List = .{ .owner = .channels_add, .anchor = bar.add, .width = theme.dropdown.wide };
            for (app.plugins.offers.items, 0..) |offer, k| {
                // The last item is the scan's.
                if (offer.class.kind != .instrument or menu.count == dropdown.max_items - 1) continue;
                self.choices[menu.count] = k;
                menu.add(offer.class.label(), .{ .hint = offer.format().label() });
            }
            self.rescan_item = null;
            if (app.plugins.scanning()) {
                menu.add("Looking for plugins…", .{ .enabled = false, .divided = menu.count > 0 });
            } else {
                if (menu.count == 0) menu.add("No plugin instruments found", .{ .enabled = false });
                self.rescan_item = menu.count;
                menu.add("Rescan plugins", .{ .divided = true });
            }
            app.openDropdown(menu);
        }
        const plus = paint.inset(bar.add, theme.space.s);
        icons.draw(.plus, .{ .x = plus.x, .y = bar.add.y + (bar.add.height - metrics.icon) / 2, .width = metrics.icon, .height = metrics.icon }, theme.color.soft);
        ui.fonts.drawIn(.strong, "Add", .{ .x = plus.x + metrics.icon + theme.space.xs, .y = bar.add.y, .width = plus.width, .height = bar.add.height }, theme.color.text, .left);
        if (ui.over(bar.add)) ui.tooltip("Add a channel played by a plugin", .{});

        if (app.takePick(.channel_insert)) |n| {
            if (self.routing < app.project.channels.items.len) {
                const shown = shownInserts(app);
                const insert: u8 = if (n == 0) core.graph.master else if (n <= shown) @intCast(n) else app.project.freeInsert();
                app.route(self.routing, insert);
            }
        }

        if (app.takePick(.channel_menu)) |n| self.menuItem(app, @fromBackingInt(@intCast(n)));
        if (self.naming) |slot| if (!ui.focus.eql(.{ .kind = .channel_name, .index = slot })) {
            self.naming = null;
        };

        const content = window.content(rect);
        ui.pushClip(content);
        defer ui.popClip();
        const rows = list(content);
        const count = app.project.channels.items.len;
        if (count > 0) self.header(app, content);

        // The wheel scrolls the rows, except over a control it turns.
        var over_control = false;
        for (0..count) |i| {
            const row: Row = .init(content, i, self.scroll);
            over_control = over_control or ui.over(row.pan) or ui.over(row.volume) or ui.over(row.pitch);
        }
        if (ui.over(rows) and !over_control) self.scroll -= ui.input.wheel * metrics.row_height;
        const height = @as(f32, @floatFromInt(count)) * (metrics.row_height + metrics.row_gap);
        self.scroll = std.math.clamp(self.scroll, 0, @max(0, height - rows.height));
        scrollbar.frame(ui, .{ .kind = .scroll, .index = 6 }, scrollbar.outside(rows, .right), &self.scroll, rows.height, height);

        if (self.held) |slot| {
            const from = app.project.channelIn(slot);
            if (!ui.input.left_down or from == null) {
                self.held = null;
            } else if (@abs(ui.input.mouse.y - ui.grab.y) > theme.feel.drag_threshold) {
                const over = @floor((ui.input.mouse.y - rows.y + self.scroll) / (metrics.row_height + metrics.row_gap));
                const to: usize = @intFromFloat(std.math.clamp(over, 0, @as(f32, @floatFromInt(count - 1))));
                if (to != from.?) {
                    app.project.moveChannel(from.?, to);
                    app.selected = to;
                    app.touch();
                }
            }
        }

        ui.pushClip(rows);
        defer ui.popClip();
        if (count == 0) {
            ui.fonts.drawIn(.body, "Double-click a sample in the Browser, or drag it here.", rows, theme.color.soft, .centre);
            return;
        }
        for (0..count) |i| {
            const row: Row = .init(content, i, self.scroll);
            if (row.area.y + row.area.height < rows.y or row.area.y > rows.y + rows.height) continue;
            self.channel(app, i, row);
        }
    }

    fn menuItem(self: *Channels, app: *App, item: MenuItem) void {
        const index = app.project.channelIn(self.menu) orelse return;
        switch (item) {
            .piano => app.openPiano(index),
            .plugin => app.openInstrument(index),
            .rename => {
                self.naming = self.menu;
                self.name.set(app.project.channels.items[index].name);
                app.ui.focus = .{ .kind = .channel_name, .index = self.menu };
            },
            .color => app.pickColor(.{ .channel = self.menu }),
            .solo => app.soloChannel(index),
            .duplicate => app.copyChannel(index),
            .delete => app.removeChannel(index),
        }
    }

    /// The column names above the rows.
    fn header(self: *const Channels, app: *App, content: Rect) void {
        _ = self;
        const first: Row = .init(content, 0, 0);
        for (columns) |column| {
            const part = switch (column.part) {
                .name => first.selects(),
                .pan => first.pan,
                .volume => first.volume,
                .pitch => first.pitch,
                .insert => first.insert,
            };
            const centred = column.part == .pan or column.part == .volume or column.part == .pitch;
            const slack: f32 = if (centred) theme.space.l else 0;
            app.ui.fonts.drawIn(.caption, column.label, .{ .x = part.x - slack, .y = content.y, .width = part.width + 2 * slack, .height = metrics.header_height }, theme.color.soft, if (centred) .centre else .left);
        }
    }

    fn channel(self: *Channels, app: *App, i: usize, row: Row) void {
        const ui = &app.ui;
        const item = &app.project.channels.items[i];
        var params = item.params;
        const slot: u32 = item.slot;
        const color = theme.channelColor(app.project.channelHue(slot));

        if (app.selected == i) paint.rounded(row.area, theme.radius.control, theme.color.raised);

        if (ui.input.right_pressed and ui.over(row.area)) {
            app.selected = i;
            self.menu = item.slot;
            var menu: dropdown.List = .context(.channel_menu, ui.input.mouse);
            for (std.enums.values(MenuItem)) |entry| menu.add(switch (entry) {
                .piano => "Open in the piano roll",
                .plugin => "Its plugin's parameters",
                .rename => "Rename",
                .color => "Colour\u{2026}",
                .solo => "Solo",
                .duplicate => "Duplicate",
                .delete => "Delete",
            }, .{
                .hint = if (entry == .delete) "Del" else "",
                .divided = entry == .rename or entry == .delete,
                // A plugin's channel can't be copied: its plugin would be shared.
                .enabled = switch (entry) {
                    .plugin => item.plugin != null,
                    .duplicate => item.plugin == null,
                    else => true,
                },
            });
            app.openDropdown(menu);
        }

        if (mute.light(ui, row.mute, !params.muted)) params.muted = !params.muted;
        if (ui.over(row.mute)) ui.tooltip("{s}: click to {s}", .{ item.name, if (params.muted) "unmute" else "mute" });
        const shown = if (params.muted) theme.color.soft else color;
        paint.rounded(row.tile, theme.radius.control, paint.faded(shown, theme.opacity.tint));
        icons.draw(if (item.plugin != null) .plug else .sound, paint.centred(row.tile, metrics.icon, metrics.icon), shown);

        if (ui.pressed(row.selects())) {
            self.held = item.slot;
            ui.grab = ui.input.mouse;
            if (item.plugin != null and ui.doubleClick(.{ .kind = .channel_name, .index = slot })) app.openInstrument(i) else app.selectAndAudition(i);
        }

        const title_height = Fonts.height(.strong);
        const detail_height = Fonts.height(.caption);
        const top = row.name.y + (row.name.height - title_height - detail_height) / 2;
        const naming = self.naming != null and self.naming.? == item.slot;
        if (naming) {
            const field: Rect = .{ .x = row.name.x - theme.space.xs, .y = @round(row.name.y + (row.name.height - theme.dropdown.height) / 2), .width = row.name.width, .height = theme.dropdown.height };
            if (self.name.frame(ui, .{ .kind = .channel_name, .index = slot }, field, "Channel name") and self.name.text().len > 0) {
                app.project.renameChannel(i, self.name.text()) catch |err| app.fail("Can't rename: {s}", .{@errorName(err)});
                app.touch();
            }
            // The name may be another piece of memory now.
            return self.rest(app, i, row, params, shown);
        }
        ui.fonts.drawIn(.strong, item.name, .{ .x = row.name.x, .y = top, .width = row.name.width, .height = title_height }, if (params.muted) theme.color.soft else theme.color.text, .left);
        var buffer: [48]u8 = undefined;
        var failed = false;
        const detail = if (item.plugin) |plugin| blk: {
            failed = plugin.instance == null;
            break :blk if (failed) "Plugin not found" else switch (core.plugin.Format.of(plugin.bundle)) {
                .vst3 => "VST 3 instrument",
                .vst2 => "VST 2 instrument",
                .clap => "CLAP instrument",
            };
        } else if (item.sample) |sample|
            text.format(&buffer, "Sampler \u{b7} {d:.2} s", .{sample.sample.seconds()})
        else blk: {
            failed = !app.loader.busy();
            break :blk if (failed) "Sample not found" else "Loading\u{2026}";
        };
        ui.fonts.drawIn(.caption, detail, .{ .x = row.name.x, .y = top + title_height, .width = row.name.width, .height = detail_height }, if (failed) theme.color.alert else theme.color.soft, .left);
        if (ui.over(row.selects())) {
            if (item.plugin) |plugin| {
                if (failed) ui.tooltip("Not found: {s}", .{plugin.bundle}) else ui.tooltip("Double-click for its parameters, right click for more", .{});
            } else if (failed) ui.tooltip("Not found: {s}. Drag a file here to replace it", .{item.path}) else ui.tooltip("Click to hear, right click for more", .{});
        }
        self.rest(app, i, row, params, shown);
    }

    /// A row's knobs, insert, plugin button and notes.
    fn rest(self: *Channels, app: *App, i: usize, row: Row, shown_params: ChannelParams, shown: rl.Color) void {
        const ui = &app.ui;
        const item = &app.project.channels.items[i];
        var params = shown_params;
        self.knobs(app, i, row, &params, shown);
        if (!std.meta.eql(params, item.params)) app.setParams(i, params);
        self.insertButton(app, i, row);

        if (item.plugin != null) {
            if (button.frame(ui, row.editor, .ghost)) app.openInstrument(i);
            icons.draw(.window, paint.centred(row.editor, metrics.icon, metrics.icon), if (ui.over(row.editor)) theme.color.text else theme.color.soft);
            if (ui.over(row.editor)) ui.tooltip("{s}'s parameters and window", .{item.name});
        }
        notesOf(app, i, row.notes, shown);
    }

    /// Pan, volume and pitch.
    fn knobs(self: *Channels, app: *App, i: usize, row: Row, params: *ChannelParams, shown: rl.Color) void {
        _ = self;
        const ui = &app.ui;
        const slot: u32 = app.project.channels.items[i].slot;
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
    }

    /// The mixer insert the channel plays into; a click lists the others.
    fn insertButton(self: *Channels, app: *App, i: usize, row: Row) void {
        const ui = &app.ui;
        const current = app.project.channels.items[i].insert;
        if (button.frame(ui, row.insert, .raised)) {
            self.routing = i;
            app.selected = i;
            var menu: dropdown.List = .{ .owner = .channel_insert, .anchor = row.insert, .current = insertItem(current) };
            var names: [24]u8 = undefined;
            menu.add("Master", .{ .dot = mixer.insertColor(app, core.graph.master) });
            for (1..shownInserts(app) + 1) |k| {
                var label: [40]u8 = undefined;
                menu.add(text.format(&label, "{d}  {s}", .{ k, mixer.insertName(app, k, &names) }), .{ .dot = mixer.insertColor(app, k) });
            }
            menu.add("A free insert", .{ .divided = true });
            app.openDropdown(menu);
        }
        if (ui.over(row.insert)) ui.tooltip("The mixer insert {s} plays into", .{app.project.channels.items[i].name});
        const inner = paint.inset(row.insert, theme.space.s);
        var number: [8]u8 = undefined;
        const label = if (current == core.graph.master) "M" else text.format(&number, "{d}", .{current});
        ui.fonts.drawIn(.caption, label, .{ .x = inner.x, .y = row.insert.y, .width = metrics.insert_number, .height = row.insert.height }, theme.color.soft, .left);
        var buffer: [24]u8 = undefined;
        const chevron = theme.dropdown.chevron;
        const name_x = inner.x + metrics.insert_number;
        ui.fonts.drawIn(.body, mixer.insertName(app, current, &buffer), .{ .x = name_x, .y = row.insert.y, .width = inner.x + inner.width - chevron - theme.space.xs - name_x, .height = row.insert.height }, theme.color.text, .left);
        icons.draw(.down, .{ .x = inner.x + inner.width - chevron, .y = row.insert.y + (row.insert.height - chevron) / 2, .width = chevron, .height = chevron }, theme.color.soft);
    }

    /// A picture of the channel's notes in the pattern: a click opens them in the piano roll.
    fn notesOf(app: *App, i: usize, area: Rect, color: rl.Color) void {
        const ui = &app.ui;
        paint.rounded(area, theme.radius.small, if (ui.over(area)) theme.color.hover else theme.color.raised);
        if (ui.pressed(area)) app.openPiano(i);
        const notes = app.project.notes(i);
        if (ui.over(area)) ui.tooltip("{s} in the piano roll ({d} note{s})", .{ app.project.channels.items[i].name, notes.len, if (notes.len == 1) "" else "s" });
        const length: f32 = @floatFromInt(app.project.currentPattern().length());
        // A line per beat, and the bars stronger.
        const beats: usize = @intFromFloat(length / core.time.ppq);
        for (1..beats) |b| {
            const x = @round(area.x + @as(f32, @floatFromInt(b)) / @as(f32, @floatFromInt(beats)) * area.width);
            paint.fill(.{ .x = x, .y = area.y, .width = 1, .height = area.height }, if (b % 4 == 0) theme.color.hover else theme.color.line);
        }
        if (notes.len == 0) {
            // Said only where the mouse is: on every empty row it is noise.
            if (ui.over(area)) ui.fonts.drawIn(.caption, "Nothing in this pattern \u{b7} click to draw", paint.inset(area, theme.space.s), theme.color.soft, .left);
            return;
        }
        // The keys in use, spread over a few rows.
        var low: u8 = 255;
        var high: u8 = 0;
        for (notes) |note| {
            low = @min(low, note.key);
            high = @max(high, note.key);
        }
        const inner = paint.inset(area, theme.space.xs);
        const span: f32 = @floatFromInt(@max(1, high - low));
        for (notes) |note| {
            const x = inner.x + @as(f32, @floatFromInt(note.tick)) / length * inner.width;
            const w = @max(metrics.note_weight, @as(f32, @floatFromInt(note.length)) / length * inner.width - 1);
            const share: f32 = if (high == low) 0.5 else @as(f32, @floatFromInt(high - note.key)) / span;
            const y = inner.y + share * (inner.height - metrics.note_weight);
            paint.fill(.{ .x = x, .y = @round(y), .width = @min(w, inner.x + inner.width - x), .height = metrics.note_weight }, color);
        }
    }
};
