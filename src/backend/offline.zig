//! Renders the engine into memory, no audio device: for tests now, WAV export later.

const std = @import("std");
const Engine = @import("../engine/engine.zig").Engine;
const midi = @import("../engine/midi.zig");

pub const Buffer = struct {
    left: []f32,
    right: []f32,

    pub fn deinit(self: *Buffer, gpa: std.mem.Allocator) void {
        gpa.free(self.left);
        gpa.free(self.right);
        self.* = undefined;
    }
};

/// Runs `engine` for `frames` frames in blocks of `block_size`, as a sound card would.
/// The engine keeps its state, so a second call continues where the first stopped.
pub fn render(gpa: std.mem.Allocator, engine: *Engine, frames: usize, block_size: usize) !Buffer {
    return renderMidi(gpa, engine, frames, block_size, &.{});
}

/// `render`, with controller messages at frames counted from the start of this call, sorted.
pub fn renderMidi(gpa: std.mem.Allocator, engine: *Engine, frames: usize, block_size: usize, input: []const midi.Event) !Buffer {
    std.debug.assert(block_size > 0);
    const left = try gpa.alloc(f32, frames);
    errdefer gpa.free(left);
    const right = try gpa.alloc(f32, frames);

    var done: usize = 0;
    while (done < frames) {
        const n = @min(block_size, frames - done);
        var block: [midi.max_events]midi.Event = undefined;
        var count: usize = 0;
        for (input) |event| {
            if (event.frame < done or event.frame >= done + n or count == block.len) continue;
            block[count] = .{ .frame = @intCast(event.frame - done), .message = event.message };
            count += 1;
        }
        engine.processMidi(left[done..][0..n], right[done..][0..n], block[0..count]);
        done += n;
    }
    return .{ .left = left, .right = right };
}
