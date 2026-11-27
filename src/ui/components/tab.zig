//! A tab, or one of a few options side by side: raised when chosen, else soft text on nothing
//! until the mouse is on it. Says whether it was clicked this frame.

const rl = @import("raylib");
const theme = @import("../theme.zig");
const button = @import("button.zig");
const Ui = @import("../ui.zig").Ui;

pub fn draw(ui: *Ui, area: rl.Rectangle, active: bool, label: []const u8) bool {
    const clicked = button.frame(ui, area, if (active) .raised else .ghost);
    ui.fonts.drawIn(.strong, label, area, if (active) theme.color.text else theme.color.soft, .centre);
    return clicked;
}
