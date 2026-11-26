//! A left and right gain that moves in a straight line to wherever a knob last put it, counted
//! in frames so the output doesn't depend on the block size. Audio thread.

/// Length of a gain change, and of a cut-off voice's fade: short, but without a click.
pub const ramp_frames = 128;

pub const Gain = struct {
    from: [2]f32 = .{ 0, 0 },
    to: [2]f32 = .{ 0, 0 },
    elapsed: u32 = ramp_frames,

    /// Standing still at `target`.
    pub fn fixed(target: [2]f32) Gain {
        return .{ .from = target, .to = target };
    }

    /// The gain `frames` after the ramp began.
    pub fn at(self: Gain, frames: usize) [2]f32 {
        if (frames >= ramp_frames) return self.to;
        const t = @as(f32, @floatFromInt(frames)) / ramp_frames;
        return .{
            self.from[0] + (self.to[0] - self.from[0]) * t,
            self.from[1] + (self.to[1] - self.from[1]) * t,
        };
    }

    /// Heads for `target` from wherever it is now; `snap` jumps there.
    pub fn set(self: *Gain, target: [2]f32, snap: bool) void {
        if (snap) {
            self.* = fixed(target);
        } else if (target[0] != self.to[0] or target[1] != self.to[1]) {
            self.* = .{ .from = self.at(self.elapsed), .to = target, .elapsed = 0 };
        }
    }

    /// `frames` more have gone by.
    pub fn advance(self: *Gain, frames: usize) void {
        self.elapsed = @intCast(@min(@as(usize, self.elapsed) + frames, ramp_frames));
    }
};

/// Left and right levels for a pan from -1 (left) to 1 (right). The centre leaves a stereo
/// signal as it is.
pub fn balance(pan: f32) [2]f32 {
    return .{ @min(1, 1 - pan), @min(1, 1 + pan) };
}

/// Volume, pan and mute as one left and right level.
pub fn level(volume: f32, pan: f32, muted: bool) [2]f32 {
    const v: f32 = if (muted) 0 else volume;
    const sides = balance(pan);
    return .{ v * sides[0], v * sides[1] };
}
