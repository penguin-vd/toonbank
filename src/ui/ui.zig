//! The immediate-mode context: this frame's input, what is on top under the mouse, clipping, and
//! what widgets must remember between frames.

const std = @import("std");
const rl = @import("raylib");
const theme = @import("theme.zig");
const paint = @import("paint.zig");
const text = @import("text.zig");
const Input = @import("input.zig").Input;
const WindowId = @import("desktop.zig").WindowId;

/// Who is drawing, or who is under the mouse: only the topmost thing there reacts.
pub const Layer = union(enum) {
    none,
    dock,
    window: WindowId,
    /// A menu or dialog over everything.
    overlay,

    pub fn eql(a: Layer, b: Layer) bool {
        return std.meta.eql(a, b);
    }
};

/// Names a widget across frames.
pub const Id = struct {
    kind: enum { none, tempo, pan, volume, pitch, file, search, note, erase, lane, lane_reset, keys, clip, clip_gain, clip_fade_in, clip_fade_out, ruler, scroll, track, pattern_name, insert_name, name, insert_pan, insert_volume, send_level, effect_param, channel_name },
    index: u32 = 0,

    pub const none: Id = .{ .kind = .none };

    pub fn eql(a: Id, b: Id) bool {
        return a.kind == b.kind and a.index == b.index;
    }
};

/// The mouse's shape: what a press or a drag from here would do.
pub const Cursor = enum { arrow, horizontal, vertical, text, draw, paint, select, slice, erase, mute };

pub const DragOptions = struct {
    min: f64,
    max: f64,
    default: f64,
    per_pixel: f64,
    per_notch: f64,
    /// Values land on multiples of this; 0 for any.
    step: f64 = 0,
};

pub const Ui = struct {
    input: Input = .{},
    /// Set once the window exists.
    fonts: *const text.Fonts = undefined,

    layer: Layer = .none,
    pointer: Layer = .none,
    clips: [8]rl.Rectangle = undefined,
    clip_depth: usize = 0,
    /// This frame's press already moved or resized a window.
    press_taken: bool = false,

    /// The widget that holds the mouse while a button is down.
    active: Id = .none,
    /// Where it was grabbed, and the value it had then.
    grab: rl.Vector2 = .{ .x = 0, .y = 0 },
    grab_value: f64 = 0,
    /// The mouse a frame ago, for strokes that move further than a widget between frames.
    last_mouse: rl.Vector2 = .{ .x = -1, .y = -1 },
    /// The text field that gets the keys.
    focus: Id = .none,

    clicked_id: Id = .none,
    clicked_at: f64 = -1,

    /// The mouse's shape this frame; whoever is under it sets it.
    cursor: Cursor = .arrow,

    /// Describes what the mouse is on; drawn beside it.
    tooltip_buffer: [160]u8 = undefined,
    tooltip_len: usize = 0,

    pub fn begin(self: *Ui, input: Input) void {
        self.input = input;
        self.tooltip_len = 0;
        self.cursor = .arrow;
        self.press_taken = false;
        self.clip_depth = 0;
        self.layer = .none;
        // A click anywhere takes the keys away; the field clicked takes them back.
        if (input.left_pressed) self.focus = .none;
    }

    pub fn end(self: *Ui) void {
        std.debug.assert(self.clip_depth == 0);
        if (!self.input.left_down and !self.input.right_down) self.active = .none;
        self.last_mouse = self.input.mouse;
    }

    /// Whether the mouse is on `area`, in the topmost layer there and inside the current clip.
    pub fn over(self: *const Ui, area: rl.Rectangle) bool {
        if (!self.layer.eql(self.pointer)) return false;
        if (self.clip_depth > 0 and !rl.checkCollisionPointRec(self.input.mouse, self.clips[self.clip_depth - 1])) return false;
        return rl.checkCollisionPointRec(self.input.mouse, area);
    }

    pub fn pressed(self: *const Ui, area: rl.Rectangle) bool {
        return self.input.left_pressed and !self.press_taken and self.over(area);
    }

    /// Drawing and the mouse stay inside `area` (and any clip around it) until `popClip`.
    pub fn pushClip(self: *Ui, area: rl.Rectangle) void {
        const inner = if (self.clip_depth > 0) paint.intersect(self.clips[self.clip_depth - 1], area) else area;
        self.clips[self.clip_depth] = inner;
        self.clip_depth += 1;
        scissor(inner);
    }

    pub fn popClip(self: *Ui) void {
        self.clip_depth -= 1;
        if (self.clip_depth > 0) scissor(self.clips[self.clip_depth - 1]) else rl.endScissorMode();
    }

    fn scissor(area: rl.Rectangle) void {
        rl.beginScissorMode(
            @intFromFloat(area.x),
            @intFromFloat(area.y),
            @intFromFloat(@max(0, area.width)),
            @intFromFloat(@max(0, area.height)),
        );
    }

    /// Whether a held button's stroke passed over `area` this frame, even jumping across it.
    /// Only in the layer under the mouse, and only the part of `area` inside the clip.
    pub fn stroked(self: *const Ui, area: rl.Rectangle) bool {
        if (!self.layer.eql(self.pointer)) return false;
        const visible = if (self.clip_depth > 0) paint.intersect(self.clips[self.clip_depth - 1], area) else area;
        if (visible.width <= 0 or visible.height <= 0) return false;
        const to = self.input.mouse;
        const just_pressed = self.input.left_pressed or self.input.right_pressed;
        const from = if (just_pressed) to else self.last_mouse;
        const distance = @max(@abs(to.x - from.x), @abs(to.y - from.y));
        // Samples closer together than the smallest thing painted.
        const samples: usize = @intFromFloat(std.math.clamp(@ceil(distance / 4), 1, 512));
        for (0..samples + 1) |n| {
            const t = @as(f32, @floatFromInt(n)) / @as(f32, @floatFromInt(samples));
            const point: rl.Vector2 = .{ .x = from.x + (to.x - from.x) * t, .y = from.y + (to.y - from.y) * t };
            if (rl.checkCollisionPointRec(point, visible)) return true;
        }
        return false;
    }

    /// Call once per click on `id`: whether it completes a double click.
    pub fn doubleClick(self: *Ui, id: Id) bool {
        const double = self.clicked_id.eql(id) and
            self.input.time - self.clicked_at < theme.feel.double_click_seconds;
        self.clicked_id = if (double) .none else id;
        self.clicked_at = self.input.time;
        return double;
    }

    /// A value dragged up and down or turned with the wheel; double click resets it. Returns the
    /// new value when it changes.
    pub fn drag(self: *Ui, id: Id, area: rl.Rectangle, value: f64, options: DragOptions) ?f64 {
        var new = value;
        // Only while it is held: over a knob the mouse would hide its needle.
        if (self.active.eql(id)) self.cursor = .vertical;
        if (self.pressed(area)) {
            if (self.doubleClick(id)) {
                new = options.default;
            } else {
                self.active = id;
                self.grab = self.input.mouse;
                self.grab_value = value;
            }
        } else if (self.active.eql(id) and self.input.left_down) {
            // Measured from where it was grabbed, so moving back there gives the old value back.
            const dragged = self.grab.y - self.input.mouse.y;
            new = if (dragged == 0) self.grab_value else snap(self.grab_value + dragged * options.per_pixel, options.step);
        }
        if (self.over(area) and self.input.wheel != 0) {
            new = snap(new + self.input.wheel * options.per_notch, options.step);
        }
        new = std.math.clamp(new, options.min, options.max);
        return if (new != value) new else null;
    }

    fn snap(value: f64, step: f64) f64 {
        return if (step > 0) @round(value / step) * step else value;
    }

    /// Under the mouse, or being dragged: worth describing.
    pub fn engaged(self: *const Ui, id: Id, area: rl.Rectangle) bool {
        return self.active.eql(id) or (self.active.kind == .none and self.over(area));
    }

    pub fn tooltip(self: *Ui, comptime fmt: []const u8, args: anytype) void {
        const written = text.format(&self.tooltip_buffer, fmt, args);
        self.tooltip_len = written.len;
    }

    /// Draws the tooltip; call after everything else.
    pub fn drawTooltip(self: *Ui, width: f32, height: f32) void {
        if (self.tooltip_len == 0) return;
        const label = self.tooltip_buffer[0..self.tooltip_len :0];
        const w = self.fonts.width(.label, label) + 2 * theme.tooltip.pad;
        const mouse = self.input.mouse;
        // Below and right of the mouse, but never off the window.
        const x = @max(0, @min(mouse.x + theme.tooltip.offset, width - w));
        const below = mouse.y + theme.tooltip.offset;
        const y = if (below + theme.tooltip.height <= height) below else mouse.y - theme.tooltip.offset - theme.tooltip.height;
        const area: rl.Rectangle = .{ .x = @round(x), .y = @round(y), .width = w, .height = theme.tooltip.height };
        paint.shadow(area, theme.radius.control);
        paint.rounded(area, theme.radius.control, theme.color.hover);
        self.fonts.drawIn(.label, label, area, theme.color.text, .centre);
    }
};
