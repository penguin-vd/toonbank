//! Text for our plugins' windows: Geist (vendored, OFL), rasterized by stb_truetype into a
//! cache of the printable ASCII glyphs and a few more, one cache per type style. Made when a
//! window opens, on the main thread.

const std = @import("std");
const c = @import("stb_truetype");
const style = @import("style.zig");

const regular = @embedFile("Geist-Regular.ttf");
const semibold = @embedFile("Geist-SemiBold.ttf");

/// The characters cached: printable ASCII, then a few the windows use.
const extras = [_]u21{ 0xb7, 0x2026, 0x2013 };
const ascii_first = 32;
const ascii_count = 95;
const glyph_count = ascii_count + extras.len;

pub const Glyph = struct {
    /// Coverage, 0 to 255, `width` by `height`. Owned.
    alpha: []u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    /// From the pen to the bitmap's top-left.
    x: i32 = 0,
    y: i32 = 0,
    advance: f32 = 0,
};

pub const Face = struct {
    glyphs: [glyph_count]Glyph,
    ascent: f32,
    descent: f32,

    fn init(gpa: std.mem.Allocator, data: []const u8, size: f32) !Face {
        var info: c.stbtt_fontinfo = undefined;
        if (c.stbtt_InitFont(&info, data.ptr, c.stbtt_GetFontOffsetForIndex(data.ptr, 0)) == 0) return error.BadFont;
        const scale = c.stbtt_ScaleForMappingEmToPixels(&info, size);
        var ascent: c_int = 0;
        var descent: c_int = 0;
        var line_gap: c_int = 0;
        c.stbtt_GetFontVMetrics(&info, &ascent, &descent, &line_gap);
        var self: Face = .{ .glyphs = @splat(.{}), .ascent = @as(f32, @floatFromInt(ascent)) * scale, .descent = @as(f32, @floatFromInt(descent)) * scale };
        errdefer self.deinit(gpa);
        for (&self.glyphs, 0..) |*g, i| {
            const code: c_int = @intCast(if (i < ascii_count) ascii_first + i else extras[i - ascii_count]);
            var advance: c_int = 0;
            var bearing: c_int = 0;
            c.stbtt_GetCodepointHMetrics(&info, code, &advance, &bearing);
            var x0: c_int = 0;
            var y0: c_int = 0;
            var x1: c_int = 0;
            var y1: c_int = 0;
            c.stbtt_GetCodepointBitmapBox(&info, code, scale, scale, &x0, &y0, &x1, &y1);
            const w: u32 = @intCast(@max(0, x1 - x0));
            const h: u32 = @intCast(@max(0, y1 - y0));
            g.* = .{ .width = w, .height = h, .x = x0, .y = y0, .advance = @as(f32, @floatFromInt(advance)) * scale };
            if (w == 0 or h == 0) continue;
            g.alpha = try gpa.alloc(u8, w * h);
            c.stbtt_MakeCodepointBitmap(&info, g.alpha.ptr, @intCast(w), @intCast(h), @intCast(w), scale, scale, code);
        }
        return self;
    }

    fn deinit(self: *Face, gpa: std.mem.Allocator) void {
        for (&self.glyphs) |*g| {
            gpa.free(g.alpha);
            g.alpha = &.{};
        }
    }

    pub fn glyph(self: *const Face, code: u21) ?*const Glyph {
        if (code >= ascii_first and code < ascii_first + ascii_count) return &self.glyphs[code - ascii_first];
        for (extras, 0..) |extra, i| if (extra == code) return &self.glyphs[ascii_count + i];
        return null;
    }

    /// How wide `text` is.
    pub fn measure(self: *const Face, text: []const u8) f32 {
        var width: f32 = 0;
        var it = (std.unicode.Utf8View.init(text) catch return 0).iterator();
        while (it.nextCodepoint()) |code| {
            if (self.glyph(code)) |g| width += g.advance;
        }
        return width;
    }

    /// The line's height: from the ascent to the descent.
    pub fn height(self: *const Face) f32 {
        return self.ascent - self.descent;
    }
};

/// A face for every type style.
pub const Fonts = struct {
    faces: [std.enums.values(style.Type).len]Face,

    pub fn init(gpa: std.mem.Allocator) !Fonts {
        var self: Fonts = undefined;
        var made: usize = 0;
        errdefer for (self.faces[0..made]) |*f| f.deinit(gpa);
        for (std.enums.values(style.Type), 0..) |kind, i| {
            self.faces[i] = try .init(gpa, if (kind.semibold()) semibold else regular, kind.size());
            made += 1;
        }
        return self;
    }

    pub fn deinit(self: *Fonts, gpa: std.mem.Allocator) void {
        for (&self.faces) |*f| f.deinit(gpa);
    }

    pub fn face(self: *const Fonts, kind: style.Type) *const Face {
        return &self.faces[@backingInt(kind)];
    }
};
