//! Buttons. Each draws itself and says whether it was clicked this frame.

const rl = @import("raylib");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");
const icons = @import("../icons.zig");
const Ui = @import("../ui.zig").Ui;

pub const Kind = enum {
    /// No background until the mouse is on it.
    ghost,
    raised,
    /// Something that is on.
    accent,

    /// What goes on top of this background.
    pub fn foreground(self: Kind) rl.Color {
        return if (self == .accent) theme.color.on_accent else theme.color.text;
    }
};

/// Just the background and the click; the caller draws what goes on it.
pub fn frame(ui: *Ui, area: rl.Rectangle, kind: Kind) bool {
    const over = ui.over(area);
    const background: ?rl.Color = switch (kind) {
        .ghost => if (over) theme.color.raised else null,
        .raised => if (over) theme.color.hover else theme.color.raised,
        .accent => theme.color.accent,
    };
    if (background) |color| paint.rounded(area, theme.radius.control, color);
    return ui.pressed(area);
}

/// With text in the middle.
pub fn labelled(ui: *Ui, area: rl.Rectangle, kind: Kind, label: []const u8) bool {
    const clicked = frame(ui, area, kind);
    ui.fonts.drawIn(.strong, label, area, kind.foreground(), .centre);
    return clicked;
}

/// With an icon of `size` in the middle.
pub fn icon(ui: *Ui, area: rl.Rectangle, kind: Kind, symbol: icons.Icon, size: f32) bool {
    const clicked = frame(ui, area, kind);
    const color = if (kind == .ghost and !ui.over(area)) theme.color.soft else kind.foreground();
    icons.draw(symbol, paint.centred(area, size, size), color);
    return clicked;
}
