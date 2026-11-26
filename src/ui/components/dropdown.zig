//! A button that opens a list to choose from, and the list. The list lies over everything as a
//! dialog (`dialogs.Dialog.dropdown`): the button's owner opens it with `App.openDropdown` and
//! reads the choice back with `App.takePick`.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const icons = @import("../icons.zig");
const button = @import("button.zig");
const Ui = @import("../ui.zig").Ui;

const Rect = rl.Rectangle;
const metrics = theme.dropdown;

/// Who opened the list, so the choice goes back to them.
pub const Owner = enum { piano_snap, piano_channel, piano_edit, piano_lane, playlist_snap, mixer_send, mixer_effect, channels_add };

pub const max_items = 64;

pub const Item = struct {
    label_buffer: [48]u8 = undefined,
    label_len: usize = 0,
    /// Beside the label, on the right: a shortcut or a remark.
    hint: [:0]const u8 = "",
    /// A channel's colour, as a dot before the label.
    dot: ?rl.Color = null,
    enabled: bool = true,
    /// A line above it, between groups.
    divided: bool = false,

    pub fn label(self: *const Item) []const u8 {
        return self.label_buffer[0..self.label_len];
    }
};

pub const List = struct {
    owner: Owner,
    /// The button it hangs from.
    anchor: Rect,
    items: [max_items]Item = undefined,
    count: usize = 0,
    /// The item shown as chosen, if any.
    current: ?usize = null,
    width: f32 = metrics.width,

    /// Adds an item; past `max_items` they are left out.
    pub fn add(self: *List, label: []const u8, extra: struct { hint: [:0]const u8 = "", dot: ?rl.Color = null, enabled: bool = true, divided: bool = false }) void {
        if (self.count == max_items) return;
        var item: Item = .{ .hint = extra.hint, .dot = extra.dot, .enabled = extra.enabled, .divided = extra.divided };
        item.label_len = @min(label.len, item.label_buffer.len);
        @memcpy(item.label_buffer[0..item.label_len], label[0..item.label_len]);
        self.items[self.count] = item;
        self.count += 1;
    }

    /// Below the button, or above it where there is no room below; kept inside the window, over
    /// the button if it fits neither way.
    pub fn rect(self: *const List, window_width: f32, window_height: f32) Rect {
        const tall = @as(f32, @floatFromInt(self.count)) * metrics.row_height + 2 * metrics.pad;
        const below = self.anchor.y + self.anchor.height + metrics.gap;
        const above = self.anchor.y - metrics.gap - tall;
        const y = if (below + tall <= window_height)
            below
        else if (above >= 0)
            above
        else
            std.math.clamp(below, 0, @max(0, window_height - tall));
        const w = @max(self.width, self.anchor.width);
        return .{ .x = std.math.clamp(self.anchor.x, 0, @max(0, window_width - w)), .y = y, .width = w, .height = tall };
    }

    pub fn row(area: Rect, n: usize) Rect {
        return .{
            .x = area.x + metrics.pad,
            .y = area.y + metrics.pad + @as(f32, @floatFromInt(n)) * metrics.row_height,
            .width = area.width - 2 * metrics.pad,
            .height = metrics.row_height,
        };
    }

    /// Draws the list in `area`. Returns the item clicked.
    pub fn draw(self: *const List, ui: *Ui, area: Rect) ?usize {
        paint.shadow(area, theme.radius.control);
        paint.rounded(area, theme.radius.control, theme.color.raised);
        var picked: ?usize = null;
        for (self.items[0..self.count], 0..) |*item, n| {
            const line = row(area, n);
            if (item.divided) paint.fill(.{ .x = line.x + metrics.text_pad / 2, .y = line.y, .width = line.width - metrics.text_pad, .height = 1 }, theme.color.line);
            if (item.enabled and ui.over(line)) paint.rounded(line, theme.radius.small, theme.color.hover);
            var label = paint.inset(line, metrics.text_pad);
            if (item.dot) |color| {
                paint.circle(label.x + theme.playlist.dot / 2.0, line.y + line.height / 2, theme.playlist.dot / 2.0, color);
                label.x += theme.playlist.dot + theme.space.s;
                label.width -= theme.playlist.dot + theme.space.s;
            }
            const chosen = if (self.current) |c| c == n else false;
            const color = if (!item.enabled or (self.current != null and !chosen)) theme.color.soft else theme.color.text;
            ui.fonts.drawIn(if (chosen) .strong else .body, item.label(), label, color, .left);
            if (item.hint.len > 0) ui.fonts.drawIn(.label, item.hint, label, theme.color.soft, .right);
            if (item.enabled and ui.pressed(line)) picked = n;
        }
        return picked;
    }
};

/// The button: an optional soft caption, the value, and a chevron. `open` while its list is up.
/// Returns whether it was clicked.
pub fn frame(ui: *Ui, area: Rect, caption: []const u8, value: []const u8, dot: ?rl.Color, open: bool) bool {
    const clicked = button.frame(ui, area, if (open) .raised else .ghost);
    var x = area.x + metrics.text_pad;
    const middle = area.y + area.height / 2;
    if (dot) |color| {
        paint.circle(x + theme.playlist.dot / 2.0, middle, theme.playlist.dot / 2.0, color);
        x += theme.playlist.dot + theme.space.s;
    }
    var buffer: [64]u8 = undefined;
    if (caption.len > 0) {
        const shown = std.fmt.bufPrintSentinel(&buffer, "{s}", .{caption}, 0) catch "";
        ui.fonts.drawIn(.body, shown, .{ .x = x, .y = area.y, .width = area.width, .height = area.height }, theme.color.soft, .left);
        x += ui.fonts.width(.body, shown) + metrics.caption_gap;
    }
    const chevron_x = area.x + area.width - metrics.text_pad - metrics.chevron;
    ui.fonts.drawIn(.strong, value, .{ .x = x, .y = area.y, .width = chevron_x - theme.space.xs - x, .height = area.height }, theme.color.text, .left);
    icons.draw(.down, .{ .x = chevron_x, .y = middle - metrics.chevron / 2, .width = metrics.chevron, .height = metrics.chevron }, theme.color.soft);
    return clicked;
}

/// How wide a button must be to show `caption` and `value` whole.
pub fn width(ui: *const Ui, caption: [:0]const u8, value: [:0]const u8) f32 {
    const gap: f32 = if (caption.len > 0) metrics.caption_gap else 0;
    return ui.fonts.width(.body, caption) + gap + ui.fonts.width(.strong, value) + theme.space.xs + metrics.chevron + 2 * metrics.text_pad;
}
