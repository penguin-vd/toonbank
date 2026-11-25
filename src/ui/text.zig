//! Geist, rasterised once per type style at the size it is drawn, so it stays sharp.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("theme.zig");

const Style = theme.TextStyle;

/// Large enough that raylib's whole-pixel advances are as good as exact.
const metrics_size = 256;

/// Geist's ascender to descender is 1.3 times its CSS size; raylib sizes a font by that height.
const line_per_size = 1.3;

const regular = @embedFile("Geist-Regular.ttf");
const semibold = @embedFile("Geist-SemiBold.ttf");
const bold = @embedFile("Geist-Bold.ttf");

/// Latin-1 and the punctuation we use, so accented file names show.
const codepoints = blk: {
    const extras = [_]i32{ 0x2013, 0x2014, 0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2026, 0x2039, 0x203a, 0x2192 };
    // Without the soft hyphen (173), which Geist has no glyph for.
    var list: [(127 - 32) + (256 - 160) - 1 + extras.len]i32 = undefined;
    var n = 0;
    for (32..127) |c| {
        list[n] = c;
        n += 1;
    }
    for (160..256) |c| {
        if (c == 173) continue;
        list[n] = c;
        n += 1;
    }
    for (extras) |c| {
        list[n] = c;
        n += 1;
    }
    break :blk list;
};

pub const Align = enum { left, centre, right };

pub const Fonts = struct {
    fonts: std.EnumArray(Style, rl.Font),

    /// Needs the window to be open.
    pub fn load() !Fonts {
        var self: Fonts = .{ .fonts = .initUndefined() };
        var loaded: usize = 0;
        errdefer for (std.enums.values(Style)[0..loaded]) |style| rl.unloadFont(self.fonts.get(style));
        for (std.enums.values(Style)) |style| {
            const data = switch (style.spec().weight) {
                .regular => regular,
                .semibold => semibold,
                .bold => bold,
            };
            const font = try rl.loadFontFromMemory(".ttf", data, @intFromFloat(pixelSize(style)), &codepoints);
            try roundAdvances(font, data);
            rl.setTextureFilter(font.texture, .bilinear);
            self.fonts.set(style, font);
            loaded += 1;
        }
        return self;
    }

    /// raylib cuts every glyph's advance down to whole pixels, which cramps small text unevenly
    /// (a space loses a quarter of its width). Round them to the nearest pixel instead.
    fn roundAdvances(font: rl.Font, data: []const u8) !void {
        const exact = try rl.loadFontData(data, metrics_size, &codepoints, .default);
        defer rl.unloadFontData(exact);
        const scale = @as(f32, @floatFromInt(font.baseSize)) / metrics_size;
        const glyphs = font.glyphs[0..@intCast(font.glyphCount)];
        for (glyphs) |*glyph| {
            for (exact) |large| {
                if (large.value != glyph.value) continue;
                glyph.advanceX = @intFromFloat(@round(@as(f32, @floatFromInt(large.advanceX)) * scale));
                break;
            }
        }
    }

    pub fn unload(self: *Fonts) void {
        for (std.enums.values(Style)) |style| rl.unloadFont(self.fonts.get(style));
        self.* = undefined;
    }

    pub fn height(style: Style) f32 {
        return pixelSize(style);
    }

    pub fn width(self: *const Fonts, style: Style, string: [:0]const u8) f32 {
        return rl.measureTextEx(self.fonts.get(style), string, pixelSize(style), style.spec().tracking).x;
    }

    /// With its line box starting at (x, y).
    pub fn draw(self: *const Fonts, style: Style, string: [:0]const u8, x: f32, y: f32, color: rl.Color) void {
        const at: rl.Vector2 = .{ .x = @round(x), .y = @round(y) };
        rl.drawTextEx(self.fonts.get(style), string, at, pixelSize(style), style.spec().tracking, color);
    }

    /// On one line in the middle of `area`'s height, cut short with an ellipsis if too wide.
    pub fn drawIn(self: *const Fonts, style: Style, string: []const u8, area: rl.Rectangle, color: rl.Color, alignment: Align) void {
        var buffer: [512]u8 = undefined;
        const shown = self.fit(&buffer, style, string, area.width);
        const w = self.width(style, shown);
        const x = switch (alignment) {
            .left => area.x,
            .centre => area.x + (area.width - w) / 2,
            .right => area.x + area.width - w,
        };
        self.draw(style, shown, x, area.y + (area.height - pixelSize(style)) / 2, color);
    }

    /// `string`, or as much of it as fits in `max` with an ellipsis, as a C string in `buffer`.
    fn fit(self: *const Fonts, buffer: *[512]u8, style: Style, string: []const u8, max: f32) [:0]const u8 {
        const ellipsis = "\u{2026}";
        var len = @min(string.len, buffer.len - ellipsis.len - 1);
        // Never cut a character in half.
        while (len > 0 and len < string.len and string[len] & 0xc0 == 0x80) len -= 1;
        @memcpy(buffer[0..len], string[0..len]);
        buffer[len] = 0;
        if (len == string.len and self.width(style, buffer[0..len :0]) <= max) return buffer[0..len :0];
        while (len > 0) {
            len -= 1;
            while (len > 0 and buffer[len] & 0xc0 == 0x80) len -= 1;
            // The ellipsis overwrites only bytes at and after the cut.
            @memcpy(buffer[len..][0..ellipsis.len], ellipsis);
            buffer[len + ellipsis.len] = 0;
            const cut = buffer[0 .. len + ellipsis.len :0];
            if (self.width(style, cut) <= max) return cut;
        }
        buffer[0] = 0;
        return buffer[0..0 :0];
    }

    fn pixelSize(style: Style) f32 {
        return @round(style.spec().size * line_per_size);
    }
};

/// Formats into `buffer` as a C string; cut short if it doesn't fit.
pub fn format(buffer: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    var writer: std.Io.Writer = .fixed(buffer[0 .. buffer.len - 1]);
    writer.print(fmt, args) catch {};
    const len = writer.buffered().len;
    buffer[len] = 0;
    return buffer[0..len :0];
}
