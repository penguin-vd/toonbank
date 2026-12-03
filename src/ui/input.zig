//! What the UI reacts to, as plain data, so the probe can make it up.

const std = @import("std");
const rl = @import("raylib");

/// A shortcut with Ctrl.
pub const Command = enum { new, open, save, save_as, render, settings, undo, redo, select_all, cut, copy, paste, duplicate, glue, split, help, arrange };

pub const Input = struct {
    mouse: rl.Vector2 = .{ .x = -1, .y = -1 },
    left_pressed: bool = false,
    left_down: bool = false,
    left_released: bool = false,
    right_pressed: bool = false,
    right_down: bool = false,
    wheel: f32 = 0,
    /// A touchpad's or tilt wheel's sideways turn.
    wheel_x: f32 = 0,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    /// A letter pressed with Alt, in lower case.
    alt_letter: ?u8 = null,
    space: bool = false,
    home: bool = false,
    delete: bool = false,
    backspace: bool = false,
    escape: bool = false,
    enter: bool = false,
    /// An arrow key, pressed or repeating.
    arrow: ?enum { left, right, up, down } = null,
    command: ?Command = null,
    /// Characters typed this frame.
    typed: [16]u21 = undefined,
    typed_len: usize = 0,
    /// Seconds since the start.
    time: f64 = 0,
    /// Seconds since the last frame.
    dt: f32 = 1.0 / 60.0,

    pub fn read() Input {
        var self: Input = .{
            .mouse = rl.getMousePosition(),
            .left_pressed = rl.isMouseButtonPressed(.left),
            .left_down = rl.isMouseButtonDown(.left),
            .left_released = rl.isMouseButtonReleased(.left),
            .right_pressed = rl.isMouseButtonPressed(.right),
            .right_down = rl.isMouseButtonDown(.right),
            .wheel = rl.getMouseWheelMoveV().y,
            .wheel_x = rl.getMouseWheelMoveV().x,
            .ctrl = rl.isKeyDown(.left_control) or rl.isKeyDown(.right_control),
            .shift = rl.isKeyDown(.left_shift) or rl.isKeyDown(.right_shift),
            .alt = rl.isKeyDown(.left_alt) or rl.isKeyDown(.right_alt),
            .space = rl.isKeyPressed(.space),
            .home = rl.isKeyPressed(.home),
            .delete = rl.isKeyPressed(.delete),
            .backspace = rl.isKeyPressed(.backspace) or rl.isKeyPressedRepeat(.backspace),
            .escape = rl.isKeyPressed(.escape),
            .enter = rl.isKeyPressed(.enter),
            .arrow = readArrow(),
            .time = rl.getTime(),
            .dt = rl.getFrameTime(),
        };
        if (self.ctrl) self.command = shortcut(self.shift);
        if (rl.isKeyPressed(.f1)) self.command = .help;
        if (self.alt and !self.ctrl) self.alt_letter = readLetter();
        while (self.typed_len < self.typed.len) {
            const c = rl.getCharPressed();
            if (c <= 0) break;
            self.typed[self.typed_len] = @intCast(c);
            self.typed_len += 1;
        }
        return self;
    }

    fn readArrow() @FieldType(Input, "arrow") {
        const keys = [_]struct { rl.KeyboardKey, @typeInfo(@FieldType(Input, "arrow")).optional.child }{
            .{ .left, .left }, .{ .right, .right }, .{ .up, .up }, .{ .down, .down },
        };
        for (keys) |pair| if (rl.isKeyPressed(pair[0]) or rl.isKeyPressedRepeat(pair[0])) return pair[1];
        return null;
    }

    fn readLetter() ?u8 {
        var key: u8 = 'a';
        while (key <= 'z') : (key += 1) {
            if (rl.isKeyPressed(@fromBackingInt(@intCast(std.ascii.toUpper(key))))) return key;
        }
        return null;
    }

    fn shortcut(shift: bool) ?Command {
        if (rl.isKeyPressed(.a)) return .select_all;
        if (rl.isKeyPressed(.x)) return .cut;
        if (rl.isKeyPressed(.c)) return .copy;
        if (rl.isKeyPressed(.v)) return .paste;
        if (rl.isKeyPressed(.b) or rl.isKeyPressedRepeat(.b)) return .duplicate;
        if (rl.isKeyPressed(.s)) return if (shift) .save_as else .save;
        if (rl.isKeyPressed(.o)) return .open;
        if (rl.isKeyPressed(.r)) return .render;
        if (rl.isKeyPressed(.comma)) return .settings;
        if (rl.isKeyPressed(.n)) return .new;
        if (rl.isKeyPressed(.g)) return .glue;
        if (rl.isKeyPressed(.e)) return .split;
        if (rl.isKeyPressed(.y) or rl.isKeyPressedRepeat(.y)) return .redo;
        if (rl.isKeyPressed(.z) or rl.isKeyPressedRepeat(.z)) return if (shift) .redo else .undo;
        return null;
    }

    pub fn characters(self: *const Input) []const u21 {
        return self.typed[0..self.typed_len];
    }
};
