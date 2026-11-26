//! The mixer: the inserts that channels play into, each with its volume, pan and mute, sending
//! into other inserts and in the end the master, whose own volume and pan make the output.
//! Audio thread.

const std = @import("std");
const graph = @import("graph.zig");
const gain_zig = @import("gain.zig");
const effect = @import("effect.zig");
const Transport = @import("../plugin/types.zig").Transport;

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
    }

    pub fn setSend(self: *Mixer, insert: usize, send: usize, level: f32) void {
        if (send >= self.routes[insert].count) return;
        self.routes[insert].sends[send].level = level;
        self.sends[insert][send].set(.{ level, level }, false);
    }

    pub fn setEffect(self: *Mixer, insert: usize, slot: usize, settings: effect.Settings) void {
        self.effects[insert][slot].configure(settings, self.sample_rate);
    }

    pub fn setEffects(self: *Mixer, all: [insert_count][effect.max_effects]effect.Settings) void {
        for (all, 0..) |slots, i| for (slots, 0..) |settings, k| self.setEffect(i, k, settings);
    }

    /// Redesigns the filters for another rate.
    pub fn setSampleRate(self: *Mixer, sample_rate: u32) void {
        self.sample_rate = @floatFromInt(sample_rate);
        for (&self.effects) |*slots| for (slots) |*processor| processor.configure(processor.settings, self.sample_rate);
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
    pub fn mix(self: *Mixer, left: []f32, right: []f32, transport: Transport) void {
        const frames = left.len;
        std.debug.assert(frames <= chunk and right.len == frames);
        const master = &self.buses[0];
        for (self.order) |i| {
            self.run(i, frames, transport);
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
        self.run(0, frames, transport);
        @memcpy(left, master[0][0..frames]);
        @memcpy(right, master[1][0..frames]);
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
