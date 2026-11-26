//! What a plugin window draws and how it is played: an immediate-mode `Ui` over the canvas,
//! with the mouse as the window last saw it, and the knob. A plugin's view calls these every
//! frame; the edits they make go to the framework, which tells the host.

const std = @import("std");
const canvas_zig = @import("canvas.zig");
const style = @import("style.zig");

pub const Canvas = canvas_zig.Canvas;
pub const Rect = canvas_zig.Rect;
pub const Color = canvas_zig.Color;

/// The mouse, as the window saw it since the last frame.
pub const Input = struct {
    x: f32 = -1,
    y: f32 = -1,
    down: bool = false,
    pressed: bool = false,
    released: bool = false,
    double: bool = false,
    /// Notches, up positive.
    wheel: f32 = 0,
    fine: bool = false,

    /// Forgets what happened once: the next frame starts fresh.
    pub fn settle(self: *Input) void {
        self.pressed = false;
        self.released = false;
        self.double = false;
        self.wheel = 0;
    }
};

/// A parameter change made in the window: the start of a drag, a value, or its end.
pub const Edit = struct {
    index: u32,
    /// The knob's position, 0 to 1.
    value: f64,
    kind: Kind,

    pub const Kind = enum { begin, change, end };
};

pub const max_edits = 64;

pub const Ui = struct {
    canvas: *Canvas,
    input: Input,
    accent: Color,
    /// The parameter a drag holds, from its press to its release.
    active: ?u32 = null,
    drag_y: f32 = 0,
    drag_from: f32 = 0,
    edits: [max_edits]Edit = undefined,
    edit_count: usize = 0,

    fn edit(self: *Ui, e: Edit) void {
        if (self.edit_count == max_edits) return;
        self.edits[self.edit_count] = e;
        self.edit_count += 1;
    }

    /// The edits of this frame, then forgotten.
    pub fn takeEdits(self: *Ui) []const Edit {
        defer self.edit_count = 0;
        return self.edits[0..self.edit_count];
    }

    /// A knob for parameter `index` at `position` (0 to 1) in a column at `x`, `y`: the dial,
    /// its name, and `shown`. Drag it up and down (Shift for fine), turn the wheel over it,
    /// double-click it for `default`. Gives a new position, if it moved.
    pub fn knob(self: *Ui, index: u32, x: f32, y: f32, name: []const u8, shown: []const u8, position: f32, default: f32) ?f32 {
        const k = style.knob;
        const dial: Rect = .{ .x = x + (k.width - k.size) / 2, .y = y, .width = k.size, .height = k.size };
        const over = dial.contains(self.input.x, self.input.y);
        var moved: ?f32 = null;

        if (over and self.input.double) {
            moved = default;
            self.edit(.{ .index = index, .value = default, .kind = .begin });
            self.edit(.{ .index = index, .value = default, .kind = .end });
        } else if (over and self.input.pressed and self.active == null) {
            self.active = index;
            self.drag_y = self.input.y;
            self.drag_from = position;
            self.edit(.{ .index = index, .value = position, .kind = .begin });
        } else if (over and self.input.wheel != 0 and self.active == null) {
            const step = k.wheel_step / (if (self.input.fine) k.fine else 1);
            moved = std.math.clamp(position + self.input.wheel * step, 0, 1);
            self.edit(.{ .index = index, .value = moved.?, .kind = .begin });
            self.edit(.{ .index = index, .value = moved.?, .kind = .end });
        }
        if (self.active == index) {
            const range = k.drag_range * (if (self.input.fine) k.fine else 1);
            const to = std.math.clamp(self.drag_from + (self.drag_y - self.input.y) / range, 0, 1);
            if (to != position) {
                moved = to;
                self.edit(.{ .index = index, .value = to, .kind = .change });
            }
            if (!self.input.down or self.input.released) {
                self.active = null;
                self.edit(.{ .index = index, .value = moved orelse position, .kind = .end });
            }
        }

        const now = moved orelse position;
        const cx = dial.x + k.size / 2;
        const cy = dial.y + k.size / 2;
        const at = k.start + k.sweep * now;
        self.canvas.arc(cx, cy, k.radius, k.start, k.start + k.sweep, k.track, style.color.hover, 1);
        self.canvas.arc(cx, cy, k.radius, k.start, at, k.track, self.accent, 1);
        const a = canvas_zig.pointAt(cx, cy, k.needle_from, at);
        const b = canvas_zig.pointAt(cx, cy, k.needle_to, at);
        self.canvas.line(a[0], a[1], b[0], b[1], k.needle, style.color.text, 1);
        self.canvas.textIn(.label, .{ .x = x, .y = dial.y + k.size + 3, .width = k.width, .height = 14 }, name, style.color.text, .centre);
        self.canvas.textIn(.small, .{ .x = x, .y = dial.y + k.size + 18, .width = k.width, .height = 13 }, shown, style.color.soft, .centre);
        return moved;
    }

    /// A panel: a raised, rounded area with a caption in its corner.
    pub fn panel(self: *Ui, rect: Rect, caption: []const u8) void {
        self.canvas.fill(rect, style.radius.panel, style.color.raised);
        const face = self.canvas.fonts.face(.caption);
        self.canvas.text(.caption, rect.x + style.caption_inset, rect.y + style.caption_top + face.ascent, caption, style.color.soft);
    }

    /// A caption at the top right of a panel.
    pub fn panelNote(self: *Ui, rect: Rect, note: []const u8) void {
        const face = self.canvas.fonts.face(.caption);
        const width = face.measure(note);
        self.canvas.text(.caption, rect.x + rect.width - style.caption_inset - width, rect.y + style.caption_top + face.ascent, note, style.color.soft);
    }
};
