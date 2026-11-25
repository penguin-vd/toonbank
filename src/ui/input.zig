//! What the UI reacts to, as plain data, so the probe can make it up; and what immediate-mode
//! widgets must remember between frames.

const std = @import("std");
const rl = @import("raylib");

pub const Input = struct {
    mouse: rl.Vector2 = .{ .x = -1, .y = -1 },
    left_pressed: bool = false,
    left_down: bool = false,
    left_released: bool = false,
    right_pressed: bool = false,
    right_down: bool = false,
    wheel: f32 = 0,
    space: bool = false,
    home: bool = false,
    delete: bool = false,
    /// Seconds since the start.
    time: f64 = 0,
    /// Seconds since the last frame.
    dt: f32 = 1.0 / 60.0,

    pub fn read() Input {
        return .{
            .mouse = rl.getMousePosition(),
            .left_pressed = rl.isMouseButtonPressed(.left),
            .left_down = rl.isMouseButtonDown(.left),
            .left_released = rl.isMouseButtonReleased(.left),
            .right_pressed = rl.isMouseButtonPressed(.right),
            .right_down = rl.isMouseButtonDown(.right),
            .wheel = rl.getMouseWheelMove(),
            .space = rl.isKeyPressed(.space),
            .home = rl.isKeyPressed(.home),
            .delete = rl.isKeyPressed(.delete),
            .time = rl.getTime(),
            .dt = rl.getFrameTime(),
        };
    }
};

/// Names a widget across frames.
pub const Id = struct {
    kind: enum { none, bpm, pan, volume, pitch, paint_on, paint_off, file },
    index: u32 = 0,

    pub const none: Id = .{ .kind = .none };

    pub fn eql(a: Id, b: Id) bool {
        return a.kind == b.kind and a.index == b.index;
    }
};

pub const Ui = struct {
    input: Input = .{},
    /// The widget that holds the mouse while a button is down.
    active: Id = .none,
    /// Where it was grabbed, and the value it had then.
    grab: rl.Vector2 = .{ .x = 0, .y = 0 },
    grab_value: f64 = 0,
    /// The mouse a frame ago, for strokes that move further than a widget between frames.
    last_mouse: rl.Vector2 = .{ .x = -1, .y = -1 },

    clicked_id: Id = .none,
    clicked_at: f64 = -1,

    /// Describes what the mouse is on, for the status bar.
    hint_buffer: [160]u8 = undefined,
    hint_len: usize = 0,

    const double_click_seconds = 0.35;

    pub fn begin(self: *Ui, input: Input) void {
        self.input = input;
        self.hint_len = 0;
    }

    pub fn end(self: *Ui) void {
        if (!self.input.left_down and !self.input.right_down) self.active = .none;
        self.last_mouse = self.input.mouse;
    }

    pub fn over(self: *const Ui, area: rl.Rectangle) bool {
        return rl.checkCollisionPointRec(self.input.mouse, area);
    }

    pub fn clicked(self: *const Ui, area: rl.Rectangle) bool {
        return self.input.left_pressed and self.over(area);
    }

    /// Call once per click on `id`: whether it completes a double click.
    pub fn doubleClick(self: *Ui, id: Id) bool {
        const double = self.clicked_id.eql(id) and self.input.time - self.clicked_at < double_click_seconds;
        self.clicked_id = if (double) .none else id;
        self.clicked_at = self.input.time;
        return double;
    }

    /// A value dragged up and down or turned with the wheel; double click resets it. Returns the
    /// new value when it changes.
    pub fn drag(self: *Ui, id: Id, area: rl.Rectangle, value: f64, options: DragOptions) ?f64 {
        var new = value;
        if (self.clicked(area)) {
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

    pub const DragOptions = struct {
        min: f64,
        max: f64,
        default: f64,
        per_pixel: f64,
        per_notch: f64,
        /// Values land on multiples of this; 0 for any.
        step: f64 = 0,
    };

    fn snap(value: f64, step: f64) f64 {
        return if (step > 0) @round(value / step) * step else value;
    }

    pub fn hint(self: *Ui, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.hint_buffer, fmt, args) catch return;
        self.hint_len = text.len;
    }
};
