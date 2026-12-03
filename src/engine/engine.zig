//! The audio engine: transport, graph swapping, note scheduling and metering.
//!
//! `process` and everything it calls run on the audio thread and must never allocate, free,
//! lock, do I/O, log or wait. The other threads reach the engine only through `commands` and
//! `events`; every other field belongs to the audio thread while a backend is running.

const std = @import("std");
const messages = @import("messages.zig");
const midi = @import("midi.zig");
const time = @import("time.zig");
const Sampler = @import("sampler.zig").Sampler;
const mixer_zig = @import("mixer.zig");
const Instruments = @import("instruments.zig").Instruments;
const Transport = @import("../plugin/types.zig").Transport;
const Mixer = mixer_zig.Mixer;
const graph_zig = @import("graph.zig");
const RenderGraph = graph_zig.RenderGraph;
const Workers = @import("workers.zig").Workers;

pub const Engine = struct {
    /// How far the pitch wheel bends a sample either way, in semitones, as on most keyboards.
    pub const bend_range = 2;

    commands: messages.CommandQueue = .{},
    events: messages.EventQueue = .{},

    sample_rate: u32,
    graph: ?*const RenderGraph = null,
    /// A replaced graph, until no voice plays from it and the event queue has room.
    retired: ?*const RenderGraph = null,
    sampler: Sampler = .{},
    mixer: Mixer = .{},
    instruments: Instruments = .{},
    /// Threads that run plugins and inserts side by side; the backend's. None: all here.
    workers: ?*Workers = null,

    playing: bool = false,
    /// Frames the transport has run; only moves while playing.
    position: u64 = 0,
    bpm: f64 = 120,
    tempo: time.TempoMap,
    /// Every note before this tick (counted over all loop passes) has been played.
    next_tick: u64 = 0,
    /// The transport tick at which a loop pass began; moves when the loop's length does, so
    /// ticks keep counting up and sounding notes keep their ends.
    origin: u64 = 0,
    /// The playhead jumped or the song changed: the audio clips it is inside of start there
    /// once the transport runs.
    chase: bool = false,

    peak: [2]f32 = .{ 0, 0 },

    /// Where a controller's notes go.
    midi_target: ?u8 = null,
    /// The sustain pedal is down.
    sustain: bool = false,
    /// Keys let go while the pedal is down, which sound until it comes up.
    sustained: [128]bool = @splat(false),

    /// Told to hold: after this block it holds, once `held` has been sent.
    holding: bool = false,
    /// Plays nothing and touches no plugin until `unhold`.
    held: bool = false,

    pub fn init(sample_rate: u32) Engine {
        return .{
            .sample_rate = sample_rate,
            .tempo = .{ .frames_per_tick = time.framesPerTick(120, sample_rate) },
            .mixer = .{ .sample_rate = @floatFromInt(sample_rate) },
        };
    }

    /// Renders the next block, overwriting `left` and `right` (of equal length, any length).
    pub fn process(self: *Engine, left: []f32, right: []f32) void {
        self.processMidi(left, right, &.{});
    }

    /// `process`, playing what came from controllers during the block, each on its frame.
    /// `input` is sorted by frame.
    pub fn processMidi(self: *Engine, left: []f32, right: []f32, input: []const midi.Event) void {
        std.debug.assert(left.len == right.len);
        self.flushRetired();
        self.handleCommands();

        @memset(left, 0);
        @memset(right, 0);
        if (!self.held) {
            self.render(left, right, input);
            self.meter(left, right);
            // The block that let the notes go has played: the plugins have heard it.
            if (self.holding and self.events.push(.held)) {
                self.holding = false;
                self.held = true;
                self.sampler.silence();
            }
        }
        self.flushRetired();
        self.sendStatus();
    }

    /// Follows a backend whose rate changed, keeping the musical position. Playing notes are cut.
    pub fn setSampleRate(self: *Engine, sample_rate: u32) void {
        if (sample_rate == self.sample_rate) return;
        self.sample_rate = sample_rate;
        self.mixer.setSampleRate(sample_rate);
        self.retime(self.bpm);
        self.sampler.silence();
    }

    /// Ends the song for an offline render, so it rings out instead of looping: the transport
    /// stops, plugins' notes are let go and notes with a length fade, one-shot samples play on.
    /// Call from the thread that runs `process`.
    pub fn finish(self: *Engine) void {
        self.playing = false;
        self.sampler.releaseLengths();
        self.instruments.release(null, false);
    }

    /// The playhead within the loop.
    pub fn playheadTick(self: *const Engine) f64 {
        const graph = self.graph orelse return 0;
        const since = self.tempo.tickAt(self.position) - @as(f64, @floatFromInt(self.origin));
        return @mod(since, @as(f64, @floatFromInt(graph.loop_ticks)));
    }

    /// The playhead as a place in the song: the part that plays may begin later than the song.
    pub fn songTick(self: *const Engine) f64 {
        const graph = self.graph orelse return 0;
        return self.playheadTick() + @as(f64, @floatFromInt(graph.start_tick));
    }

    /// Frees every graph the engine still holds, wherever it is. Only call once the backend has
    /// stopped: this touches audio-thread state from the UI thread.
    pub fn releaseGraphs(self: *Engine, gpa: std.mem.Allocator) void {
        self.sampler.silence();
        while (self.commands.pop()) |command| switch (command) {
            .set_graph => |graph| graph.destroy(gpa),
            else => {},
        };
        while (self.events.pop()) |event| switch (event) {
            .graph_retired => |graph| graph.destroy(gpa),
            else => {},
        };
        if (self.retired) |graph| graph.destroy(gpa);
        if (self.graph) |graph| graph.destroy(gpa);
        self.retired = null;
        self.graph = null;
    }

    fn handleCommands(self: *Engine) void {
        // Bounded, so a UI that keeps pushing can't hold the callback here.
        for (0..messages.CommandQueue.len) |_| {
            const command = self.commands.peek() orelse return;
            // One retired graph at a time: a further swap, and all that follows it, waits.
            if (command == .set_graph and self.retired != null) return;
            _ = self.commands.pop();
            // Held, nothing that reaches into a plugin happens: they belong to another thread.
            if (self.held) switch (command) {
                .set_plugin_param, .set_instrument_param, .audition, .play, .live => continue,
                else => {},
            };
            switch (command) {
                .play => {
                    self.playing = true;
                    self.chase = true;
                },
                .hold => {
                    self.playing = false;
                    self.sampler.release(null);
                    self.instruments.release(null, false);
                    self.letGo(null);
                    self.seek(0);
                    if (!self.held) self.holding = true;
                },
                .unhold => {
                    self.holding = false;
                    self.held = false;
                },
                .stop => {
                    self.playing = false;
                    self.sampler.release(null);
                    self.instruments.release(null, false);
                    self.seek(0);
                },
                .seek => |tick| {
                    self.sampler.release(null);
                    self.instruments.release(null, false);
                    // A place in the song: within the part of it that plays, or its start.
                    const start: u32, const loop: u32 = if (self.graph) |graph| .{ graph.start_tick, graph.loop_ticks } else .{ 0, std.math.maxInt(u32) };
                    self.seek(@floatFromInt(if (tick >= start and tick - start < loop) tick - start else 0));
                },
                .set_graph => |graph| self.swapGraph(graph),
                .set_tempo => |bpm| self.retime(bpm),
                .set_params => |c| self.sampler.setParams(c.slot, c.params, false),
                .set_insert => |c| self.mixer.setParams(c.index, c.params, false),
                .set_send => |c| self.mixer.setSend(c.insert, c.send, c.level),
                .set_effect => |c| self.mixer.setEffect(c.insert, c.slot, c.settings),
                .set_plugin_param => |c| self.mixer.effects[c.insert][c.slot].change(c.id, c.value),
                .set_instrument_param => |c| if (self.graph) |graph| {
                    if (graph.slots[c.slot].plugin) |plugin| if (plugin.instance) |instance| instance.queueChange(c.id, c.value);
                },
                .audition => |c| self.audition(c.slot, c.key),
                .audition_end => |slot| {
                    self.sampler.releaseAuditions(slot);
                    self.instruments.release(slot, true);
                },
                .live => |message| self.play(message),
                .set_midi_target => |slot| self.retarget(slot),
            }
        }
    }

    /// Plays a message from a controller, now.
    fn play(self: *Engine, message: midi.Message) void {
        switch (message) {
            .note_on => |note| {
                _ = self.events.push(.{ .midi_key = .{ .key = note.key, .on = true } });
                // The same key again starts over.
                self.letGo(note.key);
                const slot = self.midi_target orelse return;
                const graph = self.graph orelse return;
                const velocity = @as(f32, @floatFromInt(note.velocity)) / 127;
                if (graph.slots[slot].plugin != null) {
                    const shifted = @as(i32, note.key) + @as(i32, @intFromFloat(@round(self.sampler.params[slot].pitch)));
                    const key: u8 = @intCast(std.math.clamp(shifted, 0, graph_zig.max_key));
                    return self.instruments.start(slot, key, velocity, null, false, note.key);
                }
                const sample = graph.slots[slot].sample orelse return;
                self.sampler.start(slot, sample, .{ .key = note.key, .velocity = velocity, .live = note.key }, self.sample_rate);
            },
            .note_off => |key| {
                _ = self.events.push(.{ .midi_key = .{ .key = key, .on = false } });
                if (self.sustain) self.sustained[key] = true else self.letGo(key);
            },
            .sustain => |down| {
                self.sustain = down;
                if (down) return;
                for (&self.sustained, 0..) |*held, key| if (held.*) {
                    held.* = false;
                    self.letGo(@intCast(key));
                };
            },
            .all_off => {
                _ = self.events.push(.midi_keys_up);
                self.letGo(null);
            },
            .bend => |amount| {
                const slot = self.midi_target orelse return;
                self.bend(slot, amount);
            },
            .control => |c| {
                const slot = self.midi_target orelse return;
                const graph = self.graph orelse return;
                // A sample has no knob to turn; a plugin gets every one.
                if (graph.slots[slot].plugin == null) return;
                self.instruments.control(slot, .{ .cc = .{ .number = c.number, .value = @as(f32, @floatFromInt(c.value)) / 127 } });
            },
        }
    }

    /// Moves the pitch wheel of `slot` to `amount` (-1 to 1): a plugin is told, a sample bends
    /// by up to `bend_range` semitones.
    fn bend(self: *Engine, slot: u8, amount: f32) void {
        self.sampler.bend(slot, amount * bend_range);
        const graph = self.graph orelse return;
        if (graph.slots[slot].plugin != null) self.instruments.control(slot, .{ .bend = amount });
    }

    /// Changes the slot a controller plays; the one it leaves has its wheel put back.
    fn retarget(self: *Engine, slot: ?u8) void {
        if (self.midi_target) |old| if (old != slot) self.bend(old, 0);
        self.midi_target = slot;
    }

    /// Ends what a controller's `key` plays, or all it plays.
    fn letGo(self: *Engine, key: ?u8) void {
        self.sampler.releaseLive(key);
        self.instruments.releaseLive(key);
        if (key) |k| self.sustained[k] = false else self.sustained = @splat(false);
    }

    /// Moves the playhead. Notes from `tick` on play, those before it don't.
    fn seek(self: *Engine, tick: f64) void {
        self.tempo.anchor_frame = self.position;
        self.tempo.anchor_tick = tick;
        self.next_tick = @intFromFloat(@ceil(tick));
        self.origin = 0;
        self.chase = true;
    }

    /// Changes the tempo (or follows the sample rate) without moving the playhead.
    fn retime(self: *Engine, bpm: f64) void {
        const tick = self.tempo.tickAt(self.position);
        self.tempo = .{
            .anchor_tick = tick,
            .anchor_frame = self.position,
            .frames_per_tick = time.framesPerTick(bpm, self.sample_rate),
        };
        self.bpm = bpm;
    }

    fn audition(self: *Engine, slot: u8, key: u8) void {
        const graph = self.graph orelse return;
        if (graph.slots[slot].plugin != null) {
            self.instruments.release(slot, true);
            return self.instruments.start(slot, key, 1, null, true, null);
        }
        const sample = graph.slots[slot].sample orelse return;
        // Auditions don't pile up.
        self.sampler.releaseAuditions(slot);
        self.sampler.start(slot, sample, .{ .key = key, .audition = true }, self.sample_rate);
    }

    fn swapGraph(self: *Engine, new: *const RenderGraph) void {
        const old = self.graph;
        const playhead = self.playheadTick();
        self.graph = new;
        // An emptied slot keeps its settings, so what is still fading there doesn't jump.
        self.instruments.forget(old, new);
        for (new.slots, 0..) |slot, i| {
            if (slot.sample == null and slot.plugin == null) continue;
            const appeared = old == null or (old.?.slots[i].sample == null and old.?.slots[i].plugin == null);
            self.sampler.setParams(i, slot.params, appeared);
            self.sampler.routes[i] = slot.insert;
        }
        for (new.inserts, 0..) |params, i| self.mixer.setParams(i, params, old == null);
        self.mixer.setRouting(new.routes, new.order);
        self.mixer.setEffects(new.effects);
        if (new.bpm != self.bpm) self.retime(new.bpm);
        const previous = old orelse return;
        if (new.mode != previous.mode) {
            // Between the pattern and the song there is no place to keep: start over.
            self.sampler.release(null);
            self.instruments.release(null, false);
            self.seek(0);
        } else if (new.loop_ticks != previous.loop_ticks or new.start_tick != previous.start_tick) {
            // Keep the place in the song, counted from a new origin; outside the part that
            // plays now, go to its start.
            const moved = new.start_tick != previous.start_tick;
            const place = playhead + @as(f64, @floatFromInt(previous.start_tick)) - @as(f64, @floatFromInt(new.start_tick));
            const within = if (!moved)
                @mod(playhead, @as(f64, @floatFromInt(new.loop_ticks)))
            else if (place >= 0 and place < @as(f64, @floatFromInt(new.loop_ticks)))
                place
            else
                0;
            if (moved) {
                self.sampler.release(null);
                self.instruments.release(null, false);
            }
            self.origin = @intFromFloat(@max(0, @round(self.tempo.tickAt(self.position) - within)));
            self.next_tick = @max(self.next_tick, self.origin);
        }
        self.sampler.releaseStrays(new);
        self.sampler.releaseClips(new, self.tempo.frames_per_tick);
        self.chase = true;
        self.retired = previous;
        self.flushRetired();
    }

    fn flushRetired(self: *Engine) void {
        const retired = self.retired orelse return;
        // Its samples stay borrowed until the fading voices are done.
        if (self.sampler.strays(self.graph.?)) return;
        if (self.events.push(.{ .graph_retired = retired })) self.retired = null;
    }

    /// Splits the block at note times and controller messages so every note starts and ends on
    /// its exact frame, and into pieces the mixer's buses hold.
    fn render(self: *Engine, left: []f32, right: []f32, input: []const midi.Event) void {
        var done: usize = 0;
        var next: usize = 0;
        while (done < left.len) {
            while (next < input.len and input[next].frame <= done) : (next += 1) self.play(input[next].message);
            var n = @min(left.len - done, mixer_zig.chunk);
            if (next < input.len) n = @min(n, input[next].frame - done);
            const running = self.playing and self.graph != null;
            if (running) {
                if (self.chase) self.chaseClips(self.graph.?);
                n = @intCast(@min(n, self.playDue(self.graph.?)));
                self.sampler.releaseDue(self.tempo, self.position);
                self.instruments.releaseDue(self.tempo, self.position);
                // Every end left is later than this frame, so the block always moves on.
                if (self.sampler.nextRelease(self.tempo)) |frame| n = @intCast(@min(n, frame - self.position));
                if (self.instruments.nextRelease(self.tempo)) |frame| n = @intCast(@min(n, frame - self.position));
            }
            self.mixer.clear(n);
            const transport = self.transportAt(running);
            // Before the sampler, which moves the channels' gain ramps on.
            if (self.graph) |graph| self.instruments.render(graph, &self.mixer.buses, &self.sampler.gains, &self.sampler.routes, n, transport, self.workers);
            self.sampler.render(&self.mixer.buses, n);
            self.mixer.mix(left[done..][0..n], right[done..][0..n], transport, self.workers);
            if (running) {
                self.position += n;
                // Notes a later graph adds behind the playhead mustn't sound late.
                self.next_tick = @max(self.next_tick, self.tempo.firstTickFrom(self.position));
            }
            done += n;
        }
        // Anything said to come after the block comes at its end.
        for (input[next..]) |event| self.play(event.message);
    }

    /// Where the song is at the current frame, for the plugins.
    pub fn transportAt(self: *const Engine, running: bool) Transport {
        const beats = self.songTick() / time.ppq;
        const bar: f64 = time.bar_ticks / time.ppq;
        return .{
            .bpm = self.bpm,
            .playing = running,
            .frame = self.position,
            .beats = beats,
            .bar_start = @floor(beats / bar) * bar,
            .loop_beats = if (self.graph) |graph| @as(f64, @floatFromInt(graph.loop_ticks)) / time.ppq else 0,
            .bar_beats = @intFromFloat(bar),
        };
    }

    /// Starts the notes due at the current frame; returns the frames until the next one.
    fn playDue(self: *Engine, graph: *const RenderGraph) u64 {
        if (graph.events.len == 0) return std.math.maxInt(u64);
        while (true) {
            const since = self.next_tick - self.origin;
            var pass = since / graph.loop_ticks;
            var index = graph.firstEventFrom(since % graph.loop_ticks);
            if (index == graph.events.len) {
                pass += 1;
                index = 0;
            }
            const tick = graph.events[index].tick;
            const absolute = self.origin + pass * graph.loop_ticks + tick;
            const frame = self.tempo.frameOf(absolute);
            if (frame > self.position) return frame - self.position;
            for (graph.events[index..]) |event| {
                if (event.tick != tick) break;
                if (event.audio) {
                    self.startClip(graph, event, absolute, @as(f64, @floatFromInt(event.offset)) * self.tempo.frames_per_tick, event.offset > 0);
                    continue;
                }
                if (graph.slots[event.slot].plugin != null) {
                    // A plugin's note keeps its length; the channel's pitch moves its key.
                    const shifted = @as(i32, event.key) + @as(i32, @intFromFloat(@round(self.sampler.params[event.slot].pitch)));
                    const key: u8 = @intCast(std.math.clamp(shifted, 0, graph_zig.max_key));
                    self.instruments.start(event.slot, key, event.velocity, absolute + @max(event.length, 1), false, null);
                    continue;
                }
                const sample = graph.slots[event.slot].sample orelse continue;
                self.sampler.start(event.slot, sample, .{
                    .key = event.key,
                    .velocity = event.velocity,
                    .pan = event.pan,
                    .fine_pitch = event.fine_pitch,
                    .end = if (event.length > 0) absolute + event.length else null,
                }, self.sample_rate);
            }
            self.next_tick = absolute + 1;
        }
    }

    /// Starts the audio clips the playhead is inside of, at the frame each has reached, unless
    /// they already sound. Those it is about to reach are `playDue`'s.
    fn chaseClips(self: *Engine, graph: *const RenderGraph) void {
        self.chase = false;
        if (graph.mode != .song) return;
        const now = self.tempo.tickAt(self.position);
        const loop: f64 = @floatFromInt(graph.loop_ticks);
        const since = @max(0, now - @as(f64, @floatFromInt(self.origin)));
        const pass: u64 = @intFromFloat(@floor(since / loop));
        for (graph.events) |event| {
            if (!event.audio) continue;
            const absolute = self.origin + pass * graph.loop_ticks + event.tick;
            if (absolute >= self.next_tick) continue;
            const into = now - @as(f64, @floatFromInt(absolute));
            if (into >= @as(f64, @floatFromInt(event.length))) continue;
            if (self.sampler.playsClip(event.slot, event.clip())) continue;
            const skip = (@as(f64, @floatFromInt(event.offset)) + @max(0, into)) * self.tempo.frames_per_tick;
            self.startClip(graph, event, absolute, skip, true);
        }
    }

    /// Plays audio clip `event`, which begins at transport tick `absolute`, from `skip` frames
    /// into its sample.
    fn startClip(self: *Engine, graph: *const RenderGraph, event: graph_zig.NoteEvent, absolute: u64, skip: f64, rise: bool) void {
        if (graph.slots[event.slot].plugin != null) return;
        const sample = graph.slots[event.slot].sample orelse return;
        const per_tick = self.tempo.frames_per_tick;
        self.sampler.start(event.slot, sample, .{
            .velocity = event.velocity,
            .reverse = event.reverse,
            .shape = .{
                .into = skip - @as(f64, @floatFromInt(event.offset)) * per_tick,
                .length = @as(f64, @floatFromInt(event.length)) * per_tick,
                .fade_in = @as(f64, @floatFromInt(event.fade_in)) * per_tick,
                .fade_out = @as(f64, @floatFromInt(event.fade_out)) * per_tick,
            },
            .end = absolute + event.length,
            .skip = skip,
            .rise = rise,
            .clip = event.clip(),
        }, self.sample_rate);
    }

    fn meter(self: *Engine, left: []const f32, right: []const f32) void {
        for (left) |x| self.peak[0] = @max(self.peak[0], @abs(x));
        for (right) |x| self.peak[1] = @max(self.peak[1], @abs(x));
    }

    fn sendStatus(self: *Engine) void {
        const sent = self.events.push(.{ .status = .{
            .playing = self.playing,
            .tick = self.songTick(),
            .peak = self.peak,
            .inserts = self.mixer.peaks,
        } });
        // A dropped status must not lose a peak.
        if (sent) {
            self.peak = .{ 0, 0 };
            self.mixer.peaks = @splat(.{ 0, 0 });
        }
    }
};
