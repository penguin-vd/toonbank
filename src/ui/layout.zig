//! Where everything is, from the window's size alone, so drawing, clicking and the probe agree.

const rl = @import("raylib");
const Rect = rl.Rectangle;

pub const default_width = 1180;
pub const default_height = 640;
pub const min_width = 960;
pub const min_height = 400;

pub const toolbar_height = 72;
pub const status_height = 26;
pub const browser_width = 250;
pub const row_height = 40;
pub const file_height = 22;
const header_height = 34;

pub const Layout = struct {
    width: f32,
    height: f32,

    pub fn toolbar(self: Layout) Rect {
        return .{ .x = 0, .y = 0, .width = self.width, .height = toolbar_height };
    }

    pub fn status(self: Layout) Rect {
        return .{ .x = 0, .y = self.height - status_height, .width = self.width, .height = status_height };
    }

    // Toolbar.

    pub fn play(_: Layout) Rect {
        return .{ .x = 14, .y = 12, .width = 96, .height = 48 };
    }

    pub fn tempo(_: Layout) Rect {
        return .{ .x = 130, .y = 12, .width = 120, .height = 48 };
    }

    pub const position_x = 272;

    pub fn patternPrevious(_: Layout) Rect {
        return .{ .x = 440, .y = 24, .width = 28, .height = 34 };
    }

    pub fn patternName(_: Layout) Rect {
        return .{ .x = 472, .y = 24, .width = 150, .height = 34 };
    }

    pub fn patternNext(_: Layout) Rect {
        return .{ .x = 626, .y = 24, .width = 28, .height = 34 };
    }

    pub fn patternAdd(_: Layout) Rect {
        return .{ .x = 660, .y = 24, .width = 28, .height = 34 };
    }

    pub fn meter(self: Layout, channel: usize) Rect {
        const x = @max(720, self.width - 300);
        return .{ .x = x, .y = 18 + @as(f32, @floatFromInt(channel)) * 22, .width = self.width - x - 14, .height = 16 };
    }

    // Browser.

    pub fn browser(self: Layout) Rect {
        return .{
            .x = 0,
            .y = toolbar_height,
            .width = browser_width,
            .height = self.height - toolbar_height - status_height,
        };
    }

    pub fn files(self: Layout) Rect {
        var area = self.browser();
        area.y += header_height;
        area.height -= header_height;
        return area;
    }

    /// The browser's `i`th line, `scroll` pixels down the list.
    pub fn file(self: Layout, i: usize, scroll: f32) Rect {
        const area = self.files();
        return .{
            .x = area.x,
            .y = area.y + @as(f32, @floatFromInt(i)) * file_height - scroll,
            .width = area.width,
            .height = file_height,
        };
    }

    // Channel rack.

    pub fn rack(self: Layout) Rect {
        return .{
            .x = browser_width + 2,
            .y = toolbar_height,
            .width = self.width - browser_width - 2,
            .height = self.height - toolbar_height - status_height,
        };
    }

    pub fn rows(self: Layout) Rect {
        var area = self.rack();
        area.y += header_height;
        area.height -= header_height;
        return area;
    }

    pub fn row(self: Layout, i: usize, scroll: f32) Rect {
        const area = self.rows();
        return .{
            .x = area.x,
            .y = area.y + @as(f32, @floatFromInt(i)) * row_height - scroll,
            .width = area.width,
            .height = row_height,
        };
    }

    pub fn mute(_: Layout, r: Rect) Rect {
        return .{ .x = r.x + 10, .y = r.y + 12, .width = 16, .height = 16 };
    }

    pub fn pan(_: Layout, r: Rect) Rect {
        return .{ .x = r.x + 36, .y = r.y + 6, .width = 28, .height = 28 };
    }

    pub fn volume(_: Layout, r: Rect) Rect {
        return .{ .x = r.x + 70, .y = r.y + 6, .width = 28, .height = 28 };
    }

    pub fn pitch(_: Layout, r: Rect) Rect {
        return .{ .x = r.x + 104, .y = r.y + 6, .width = 28, .height = 28 };
    }

    pub fn name(_: Layout, r: Rect) Rect {
        return .{ .x = r.x + 142, .y = r.y + 5, .width = 150, .height = 30 };
    }

    pub fn step(self: Layout, r: Rect, s: usize) Rect {
        const first = r.x + 304;
        const beat_gap = 6;
        const width = @min(36, (self.width - first - 10 - 3 * beat_gap) / 16);
        return .{
            .x = first + @as(f32, @floatFromInt(s)) * width + @as(f32, @floatFromInt(s / 4)) * beat_gap,
            .y = r.y + 5,
            .width = width - 3,
            .height = 30,
        };
    }
};
