//! The mixer: the inserts that channels play into, each with its volume, pan and mute, summed
//! into the master, whose own volume and pan make the output. Audio thread.

const std = @import("std");
const graph = @import("graph.zig");
const gain_zig = @import("gain.zig");

const Gain = gain_zig.Gain;
const InsertParams = graph.InsertParams;
const insert_count = graph.insert_count;

/// The most frames mixed at once; longer blocks are mixed in pieces.
pub const chunk = 256;

pub const Mixer = struct {
    /// What each insert has been given this piece, left and right.
    buses: [insert_count][2][chunk]f32 = undefined,
    params: [insert_count]InsertParams = @splat(.{}),
    gains: [insert_count]Gain = @splat(.fixed(.{ 1, 1 })),
    /// Highest absolute level after each insert's fader since the last status that got through.
    peaks: [insert_count][2]f32 = @splat(.{ 0, 0 }),

    pub fn setParams(self: *Mixer, index: usize, params: InsertParams, snap: bool) void {
        self.params[index] = params;
        self.gains[index].set(gain_zig.level(params.volume, params.pan, params.muted), snap);
    }

    /// Empties the buses for a piece of `frames`.
    pub fn clear(self: *Mixer, frames: usize) void {
        std.debug.assert(frames <= chunk);
        for (&self.buses) |*bus| {
            @memset(bus[0][0..frames], 0);
            @memset(bus[1][0..frames], 0);
        }
    }

    /// Runs every insert into the master and the master into `left` and `right`.
    pub fn mix(self: *Mixer, left: []f32, right: []f32) void {
        const frames = left.len;
        std.debug.assert(frames <= chunk and right.len == frames);
        const master = &self.buses[0];
        for (1..insert_count) |i| {
            self.run(i, frames);
            for (0..2) |side| {
                for (master[side][0..frames], self.buses[i][side][0..frames]) |*m, x| m.* += x;
            }
        }
        self.run(0, frames);
        @memcpy(left, master[0][0..frames]);
        @memcpy(right, master[1][0..frames]);
    }

    /// Applies insert `i`'s fader and pan to its bus, and meters it.
    fn run(self: *Mixer, i: usize, frames: usize) void {
        const bus = &self.buses[i];
        const gain = &self.gains[i];
        for (0..frames) |f| {
            const g = gain.at(gain.elapsed + f + 1);
            bus[0][f] *= g[0];
            bus[1][f] *= g[1];
            self.peaks[i][0] = @max(self.peaks[i][0], @abs(bus[0][f]));
            self.peaks[i][1] = @max(self.peaks[i][1], @abs(bus[1][f]));
        }
        gain.advance(frames);
    }
};
