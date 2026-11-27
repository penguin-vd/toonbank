//! The mixer: the inserts that channels play into, each with its volume, pan and mute, sending
//! into other inserts and in the end the master, whose own volume and pan make the output.
//! Audio thread.

const std = @import("std");
const graph = @import("graph.zig");
const gain_zig = @import("gain.zig");
const effect = @import("effect.zig");
const Transport = @import("../plugin/types.zig").Transport;
const Workers = @import("workers.zig").Workers;

const Gain = gain_zig.Gain;
const InsertParams = graph.InsertParams;
const Route = graph.Route;
const insert_count = graph.insert_count;
const max_sends = graph.max_sends;

/// The most frames mixed at once; longer blocks are mixed in pieces.
pub const chunk = 256;

pub const Mixer = struct {
    /// What each insert has been given this piece, left and right.
    buses: [insert_count][2][chunk]f32 = undefined,
    params: [insert_count]InsertParams = @splat(.{}),
    gains: [insert_count]Gain = @splat(.fixed(.{ 1, 1 })),
    routes: [insert_count]Route = graph.default_routes,
    order: [insert_count - 1]u8 = graph.default_order,
    /// `order` in layers: first the inserts nothing sends into, then those only the first layer
    /// sends into, and so on. The inserts of a layer run side by side.
    layered: [insert_count - 1]u8 = graph.default_order,
    /// Where each layer ends in `layered`.
    layer_ends: [insert_count]u8 = .{insert_count - 1} ++ @as([insert_count - 1]u8, @splat(0)),
    layer_count: usize = 1,
    /// The layer and piece the workers run.
    piece_layer: []const u8 = &.{},
    piece_frames: usize = 0,
    piece_transport: Transport = .{},
    /// Each send's level, the same left and right.
    sends: [insert_count][max_sends]Gain = @splat(@splat(.fixed(.{ 1, 1 }))),
    effects: [insert_count][effect.max_effects]effect.Processor = @splat(@splat(.{})),
    sample_rate: f32 = 48000,
    /// Highest absolute level after each insert's fader since the last status that got through.
    peaks: [insert_count][2]f32 = @splat(.{ 0, 0 }),

    pub fn setParams(self: *Mixer, index: usize, params: InsertParams, snap: bool) void {
        self.params[index] = params;
        self.gains[index].set(gain_zig.level(params.volume, params.pan, params.muted), snap);
    }

    /// Takes a graph's routing. A send whose target is new starts at its level.
    pub fn setRouting(self: *Mixer, routes: [insert_count]Route, order: [insert_count - 1]u8) void {
        for (routes, &self.routes, &self.sends) |new, old, *gains| {
            for (new.items(), 0..) |send, k| {
                const same = k < old.count and old.sends[k].target == send.target;
                gains[k].set(.{ send.level, send.level }, !same);
            }
        }
        self.routes = routes;
        self.order = order;
        self.layer();
    }

    /// Sorts `order` into layers, keeping its order within each.
    fn layer(self: *Mixer) void {
        var depth: [insert_count]u8 = @splat(0);
        var deepest: u8 = 0;
        for (self.order) |i| for (self.routes[i].items()) |send| {
            if (send.target == graph.master) continue;
            depth[send.target] = @max(depth[send.target], depth[i] + 1);
            deepest = @max(deepest, depth[send.target]);
        };
        var n: usize = 0;
        for (0..@as(usize, deepest) + 1) |d| {
            for (self.order) |i| if (depth[i] == d) {
                self.layered[n] = i;
                n += 1;
            };
            self.layer_ends[d] = @intCast(n);
        }
        self.layer_count = @as(usize, deepest) + 1;
    }

    pub fn setSend(self: *Mixer, insert: usize, send: usize, level: f32) void {
        if (send >= self.routes[insert].count) return;
        self.routes[insert].sends[send].level = level;
        self.sends[insert][send].set(.{ level, level }, false);
    }

    pub fn setEffect(self: *Mixer, insert: usize, slot: usize, settings: effect.Settings) void {
        self.effects[insert][slot].configure(settings);
    }

    pub fn setEffects(self: *Mixer, all: [insert_count][effect.max_effects]effect.Settings) void {
        for (all, 0..) |slots, i| for (slots, 0..) |settings, k| self.setEffect(i, k, settings);
    }

    pub fn setSampleRate(self: *Mixer, sample_rate: u32) void {
        self.sample_rate = @floatFromInt(sample_rate);
    }

    /// Empties the buses for a piece of `frames`.
    pub fn clear(self: *Mixer, frames: usize) void {
        std.debug.assert(frames <= chunk);
        for (&self.buses) |*bus| {
            @memset(bus[0][0..frames], 0);
            @memset(bus[1][0..frames], 0);
        }
    }

    /// Runs every insert into those it sends to, each before its targets, and the master into
    /// `left` and `right`.
    /// The inserts of a layer run side by side on `workers`; their sends are added after, in
    /// order, so the sums don't depend on which finished first.
    pub fn mix(self: *Mixer, left: []f32, right: []f32, transport: Transport, workers: ?*Workers) void {
        const frames = left.len;
        std.debug.assert(frames <= chunk and right.len == frames);
        const master = &self.buses[0];
        var start: usize = 0;
        for (self.layer_ends[0..self.layer_count]) |end| {
            self.piece_layer = self.layered[start..end];
            self.piece_frames = frames;
            self.piece_transport = transport;
            Workers.run(workers, @intCast(end - start), self, runTask);
            for (self.layered[start..end]) |i| self.addSends(i, frames);
            start = end;
        }
        self.run(0, frames, transport);
        @memcpy(left, master[0][0..frames]);
        @memcpy(right, master[1][0..frames]);
    }

    fn runTask(self: *Mixer, n: u32) void {
        self.run(self.piece_layer[n], self.piece_frames, self.piece_transport);
    }

    /// Adds insert `i`'s output into the inserts it sends to.
    fn addSends(self: *Mixer, i: usize, frames: usize) void {
        for (self.routes[i].items(), 0..) |send, k| {
            const gain = &self.sends[i][k];
            const into = &self.buses[send.target];
            for (0..frames) |f| {
                const g = gain.at(gain.elapsed + f + 1)[0];
                into[0][f] += self.buses[i][0][f] * g;
                into[1][f] += self.buses[i][1][f] * g;
            }
        }
        for (&self.sends[i]) |*gain| gain.advance(frames);
    }

    /// Runs insert `i`'s effects on its bus, then its fader and pan, and meters it.
    fn run(self: *Mixer, i: usize, frames: usize, transport: Transport) void {
        const bus = &self.buses[i];
        for (&self.effects[i]) |*processor| processor.process(bus[0][0..frames], bus[1][0..frames], transport);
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
