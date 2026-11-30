//! The light that mutes something: lit while it plays, dim while muted. The same for channels,
//! playlist tracks and MIDI inputs (lit while listened to).

const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const Ui = @import("../ui.zig").Ui;

/// Draws the light in the middle of `area`. Returns whether `area` was clicked.
pub fn light(ui: *Ui, area: rl.Rectangle, on: bool) bool {
    draw(area, on);
    return ui.pressed(area);
}

/// The light alone, for a row that is clicked as a whole.
pub fn draw(area: rl.Rectangle, on: bool) void {
    const middle = paint.middleOf(area);
    paint.circle(middle.x, middle.y, theme.mute.dot / 2, if (on) theme.color.meter else theme.color.hover);
}
