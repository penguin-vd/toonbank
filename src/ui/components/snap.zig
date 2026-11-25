//! The snap setting in a widget's title bar: click for the next, right click for the previous.

const rl = @import("raylib");
const theme = @import("../theme.zig");
const text = @import("../text.zig");
const button = @import("button.zig");
const Ui = @import("../ui.zig").Ui;

pub const Setting = struct {
    label: [:0]const u8,
    /// In ticks; 1 is no snapping.
    ticks: u32,
};

/// Moves `index` through `settings`.
pub fn snap(ui: *Ui, area: rl.Rectangle, settings: []const Setting, index: *usize) void {
    if (button.frame(ui, area, .ghost)) index.* = (index.* + 1) % settings.len;
    if (ui.over(area)) {
        if (ui.input.right_pressed) index.* = (index.* + settings.len - 1) % settings.len;
        ui.tooltip("Snap: click for the next, right click for the previous", .{});
    }
    var buffer: [32]u8 = undefined;
    const label = text.format(&buffer, "Snap  {s}", .{settings[index.*].label});
    ui.fonts.drawIn(.body, label, area, theme.color.text, .right);
}

/// `tick` moved down to a multiple of `step`.
pub fn floor(tick: f64, step: u32) u32 {
    const grid: f64 = @floatFromInt(step);
    return @intFromFloat(@max(0, @floor(tick / grid) * grid));
}

/// `tick` moved to the nearest multiple of `step`.
pub fn round(tick: f64, step: u32) u32 {
    const grid: f64 = @floatFromInt(step);
    return @intFromFloat(@max(0, @round(tick / grid) * grid));
}
