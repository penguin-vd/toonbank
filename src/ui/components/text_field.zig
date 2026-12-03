//! A one-line text field, with a search icon unless told otherwise. Click to type, Escape to
//! clear.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const icons = @import("../icons.zig");
const ui_zig = @import("../ui.zig");
const Ui = ui_zig.Ui;

pub const TextField = struct {
    /// Long enough for a path.
    buffer: [256]u8 = undefined,
    len: usize = 0,
    /// A magnifying glass before the text.
    icon: bool = true,

    /// Replaces the text, as much of it as fits, never half a character.
    pub fn set(self: *TextField, string: []const u8) void {
        var n = @min(string.len, self.buffer.len);
        while (n > 0 and n < string.len and string[n] & 0xc0 == 0x80) n -= 1;
        @memcpy(self.buffer[0..n], string[0..n]);
        self.len = n;
    }

    pub fn text(self: *const TextField) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn clear(self: *TextField) void {
        self.len = 0;
    }

    /// Returns whether the text changed.
    pub fn frame(self: *TextField, ui: *Ui, id: ui_zig.Id, area: rl.Rectangle, placeholder: []const u8) bool {
        if (ui.pressed(area)) ui.focus = id;
        if (ui.over(area)) ui.cursor = .text;
        var focused = ui.focus.eql(id);
        const before = self.len;
        var changed = false;
        if (focused) {
            for (ui.input.characters()) |c| changed = self.append(c) or changed;
            if (ui.input.backspace) self.removeLast();
            if (ui.input.escape) self.clear();
            if (ui.input.escape or ui.input.enter) {
                ui.focus = .none;
                focused = false;
            }
        }
        changed = changed or self.len != before;

        paint.rounded(area, theme.radius.control, if (ui.over(area) or focused) theme.color.hover else theme.color.raised);
        const pad = theme.space.m;
        const size = theme.field.icon;
        var taken: f32 = 0;
        if (self.icon) {
            icons.draw(.search, .{ .x = area.x + pad, .y = area.y + (area.height - size) / 2, .width = size, .height = size }, theme.color.soft);
            taken = size + theme.space.s;
        }
        const inner: rl.Rectangle = .{
            .x = area.x + pad + taken,
            .y = area.y,
            .width = area.width - 2 * pad - taken,
            .height = area.height,
        };
        if (self.len == 0) {
            ui.fonts.drawIn(.body, placeholder, inner, theme.color.soft, .left);
        } else {
            ui.fonts.drawIn(.body, self.text(), inner, theme.color.text, .left);
        }
        if (focused and @mod(ui.input.time, 2 * theme.field.blink_seconds) < theme.field.blink_seconds) {
            var shown: [257]u8 = undefined;
            @memcpy(shown[0..self.len], self.text());
            shown[self.len] = 0;
            const x = @min(inner.x + ui.fonts.width(.body, shown[0..self.len :0]) + 1, inner.x + inner.width);
            paint.fill(paint.centred(.{ .x = x, .y = area.y, .width = theme.field.caret_width, .height = area.height }, theme.field.caret_width, area.height / 2), theme.color.text);
        }
        return changed;
    }

    fn append(self: *TextField, codepoint: u21) bool {
        var encoded: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(codepoint, &encoded) catch return false;
        if (self.len + n > self.buffer.len) return false;
        @memcpy(self.buffer[self.len..][0..n], encoded[0..n]);
        self.len += n;
        return true;
    }

    fn removeLast(self: *TextField) void {
        if (self.len == 0) return;
        self.len -= 1;
        while (self.len > 0 and self.buffer[self.len] & 0xc0 == 0x80) self.len -= 1;
    }
};
