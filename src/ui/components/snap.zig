//! The snap setting in a widget's title bar: a dropdown of grid sizes.

const rl = @import("raylib");
const dropdown = @import("dropdown.zig");
const Ui = @import("../ui.zig").Ui;

pub const Setting = struct {
    label: [:0]const u8,
    /// In ticks; 1 is no snapping.
    ticks: u32,
    /// Said beside it in the list.
    hint: [:0]const u8 = "",
};

/// The button, at the right end of `area` and as wide as it needs. Returns the list to open
/// when it is clicked.
pub fn button(ui: *Ui, area: rl.Rectangle, owner: dropdown.Owner, settings: []const Setting, index: usize, open: bool) ?dropdown.List {
    const at = place(ui, area, settings[index]);
    if (!dropdown.frame(ui, at, "Snap", settings[index].label, null, open)) return null;
    var list: dropdown.List = .{ .owner = owner, .anchor = at, .current = index };
    for (settings) |setting| list.add(setting.label, .{ .hint = setting.hint });
    return list;
}

/// Where the button for `setting` sits in `area`.
pub fn place(ui: *const Ui, area: rl.Rectangle, setting: Setting) rl.Rectangle {
    const w = @min(area.width, dropdown.width(ui, "Snap", setting.label));
    return .{ .x = area.x + area.width - w, .y = area.y, .width = w, .height = area.height };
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
