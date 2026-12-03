//! Sample voices and channel gains, played into the mixer's inserts. Audio thread.
//!
//! Everything that moves counts frames: a voice's source position comes from its age, fades and
//! gain ramps from the frames since they began. So the output is the same whatever the block size.

const std = @import("std");
const graph_zig = @import("graph.zig");
const hermite4 = @import("../dsp/interpolate.zig").hermite4;
const TempoMap = @import("time.zig").TempoMap;
const Shared = @import("../io/sample.zig").Shared;
const gain_zig = @import("gain.zig");
const chunk = @import("mixer.zig").chunk;

const Gain = gain_zig.Gain;
const balance = gain_zig.balance;

const ChannelParams = graph_zig.ChannelParams;
const RenderGraph = graph_zig.RenderGraph;
const slot_count = graph_zig.slot_count;

pub const max_voices = 128;
pub const ramp_frames = gain_zig.ramp_frames;

const Voice = struct {
    /// Null for a free voice. Borrowed from the graph; see `strays`.
    sample: ?*const Shared = null,
    slot: u8 = 0,
    /// Output frames since the note began.
    age: u64 = 0,
    /// Source frames per output frame, the pitch wheel's bend in it.
    ratio: f64 = 1,
    /// The same without the bend.
    natural: f64 = 1,
    /// The age and source position at the wheel's last move: the source position counts on
    /// from there, so a bend never jumps and never depends on the block size.
    bend_age: u64 = 0,
    bend_source: f64 = 0,
    velocity: f32 = 1,
    /// Where the velocity is going, a step a frame: an audio clip whose gain was changed.
    aim: f32 = 1,
    step: f32 = 0,
    /// The note's own balance.
    pan: [2]f32 = .{ 1, 1 },
    /// The transport tick at which the note ends, if it has a length.
    end: ?u64 = null,
    /// Played by hand, not by the pattern.
    audition: bool = false,
    /// Held on a controller: the key it was played with, until it is let go.
    live: ?u8 = null,
    /// Frames left of the fade out, once cut off.
    fade: ?u32 = null,
    /// Fades in over its first frames: it starts inside its sample.
    rise: bool = false,
    /// The audio clip it plays.
    clip: ?graph_zig.Clip = null,
    /// Read from its sample's end backwards.
    reverse: bool = false,
    /// An audio clip's fades.
    shape: ?Shape = null,
};

/// An audio clip's fades as its voice plays them, in output frames.
pub const Shape = struct {
    /// How far into the clip the voice started.
    into: f64 = 0,
    length: f64,
    fade_in: f64 = 0,
    fade_out: f64 = 0,

    /// The level at `age` frames into the voice.
    fn at(self: Shape, age: u64) f32 {
        const position = self.into + @as(f64, @floatFromInt(age));
        var level: f64 = 1;
        if (position < self.fade_in) level = position / self.fade_in;
        const left = self.length - position;
        // Without a fade out there is nothing to divide by: a voice past its clip's end is
        // let go by its own short fade.
        if (self.fade_out > 0 and left < self.fade_out) level *= @max(0, left) / self.fade_out;
        return @floatCast(level);
    }
};

/// How a note starts.
pub const Note = struct {
    key: u8 = graph_zig.root_key,
    velocity: f32 = 1,
    pan: f32 = 0,
    fine_pitch: f32 = 0,
    end: ?u64 = null,
    audition: bool = false,
    /// The controller's key, for a note held on one.
    live: ?u8 = null,
    /// Output frames of the sample to skip: where in it an audio clip starts.
    skip: f64 = 0,
    rise: bool = false,
    clip: ?graph_zig.Clip = null,
    reverse: bool = false,
    shape: ?Shape = null,
};

pub const Sampler = struct {
    voices: [max_voices]Voice = @splat(.{}),
    params: [slot_count]ChannelParams = @splat(.{}),
    gains: [slot_count]Gain = @splat(.{}),
    /// The insert each slot plays into.
    routes: [slot_count]u8 = @splat(graph_zig.master),
    /// The pitch wheel's bend of each slot, in semitones.
    bends: [slot_count]f32 = @splat(0),

    /// `snap` for a channel that wasn't there before: nothing to ramp from.
    pub fn setParams(self: *Sampler, slot: usize, params: ChannelParams, snap: bool) void {
        self.params[slot] = params;
        self.gains[slot].set(gain_zig.level(params.gain, params.pan, params.muted), snap);
    }

    /// Starts a note. With every voice busy, the oldest is cut off for it, one playing an audio
    /// clip only if all of them do.
    pub fn start(self: *Sampler, slot: u8, sample: *const Shared, note: Note, output_rate: u32) void {
        var chosen = &self.voices[0];
        for (&self.voices) |*voice| {
            if (voice.sample == null) {
                chosen = voice;
                break;
            }
            const older = voice.age > chosen.age;
            if ((voice.clip == null) == (chosen.clip == null)) {
                if (older) chosen = voice;
            } else if (voice.clip == null) chosen = voice;
        }
        const semitones = @as(f64, @floatFromInt(note.key)) - graph_zig.root_key +
            self.params[slot].pitch + note.fine_pitch / 100.0;
        const pitch = std.math.pow(f64, 2, semitones / 12.0);
        const natural = @as(f64, @floatFromInt(sample.sample.sample_rate)) /
            @as(f64, @floatFromInt(output_rate)) * pitch;
        const ratio = natural * bendRatio(self.bends[slot]);
        chosen.* = .{
            .sample = sample,
            .slot = slot,
            .ratio = ratio,
            .natural = natural,
            .bend_source = note.skip * ratio,
            .rise = note.rise,
            .clip = note.clip,
            .reverse = note.reverse,
            .shape = note.shape,
            .velocity = note.velocity,
            .aim = note.velocity,
            .pan = balance(note.pan),
            .end = note.end,
            .audition = note.audition,
            .live = note.live,
        };
    }

    /// Bends every voice of `slot`, and the notes it starts later, by `semitones`, from now.
    pub fn bend(self: *Sampler, slot: u8, semitones: f32) void {
        if (self.bends[slot] == semitones) return;
        self.bends[slot] = semitones;
        const ratio = bendRatio(semitones);
        for (&self.voices) |*voice| {
            if (voice.sample == null or voice.slot != slot) continue;
            voice.bend_source = sourceOf(voice.*);
            voice.bend_age = voice.age;
            voice.ratio = voice.natural * ratio;
        }
    }

    fn bendRatio(semitones: f32) f64 {
        return std.math.pow(f64, 2, @as(f64, semitones) / 12.0);
    }

    /// Where in its sample a voice is.
    fn sourceOf(voice: Voice) f64 {
        return voice.bend_source + @as(f64, @floatFromInt(voice.age - voice.bend_age)) * voice.ratio;
    }

    /// Lets go of the notes whose end has come by `frame`.
    pub fn releaseDue(self: *Sampler, tempo: TempoMap, frame: u64) void {
        for (&self.voices) |*voice| {
            if (voice.sample == null or voice.fade != null) continue;
            const end = voice.end orelse continue;
            if (tempo.frameOf(end) <= frame) voice.fade = ramp_frames;
        }
    }

    /// The frame at which the next sounding note ends.
    pub fn nextRelease(self: *const Sampler, tempo: TempoMap) ?u64 {
        var next: ?u64 = null;
        for (self.voices) |voice| {
            if (voice.sample == null or voice.fade != null) continue;
            const frame = tempo.frameOf(voice.end orelse continue);
            if (next == null or frame < next.?) next = frame;
        }
        return next;
    }

    pub fn releaseAuditions(self: *Sampler, slot: u8) void {
        for (&self.voices) |*voice| {
            if (voice.sample != null and voice.audition and voice.slot == slot and voice.fade == null) {
                voice.fade = ramp_frames;
            }
        }
    }

    /// Fades out every voice, or only those of `slot`; a key held on a controller sounds on.
    pub fn release(self: *Sampler, slot: ?u8) void {
        for (&self.voices) |*voice| {
            if (voice.sample == null or voice.fade != null or voice.live != null) continue;
            if (slot == null or voice.slot == slot.?) voice.fade = ramp_frames;
        }
    }

    /// Fades out the notes that have an end; one-shots play on to the end of their sample.
    pub fn releaseLengths(self: *Sampler) void {
        for (&self.voices) |*voice| {
            if (voice.sample == null or voice.fade != null or voice.end == null) continue;
            voice.fade = ramp_frames;
        }
    }

    /// Lets go of what a controller's `key` plays, on any slot, or of all it plays.
    pub fn releaseLive(self: *Sampler, key: ?u8) void {
        for (&self.voices) |*voice| {
            if (voice.sample == null or voice.fade != null) continue;
            const held = voice.live orelse continue;
            if (key == null or held == key.?) voice.fade = ramp_frames;
        }
    }

    pub fn silence(self: *Sampler) void {
        for (&self.voices) |*voice| voice.sample = null;
    }

    /// Whether a voice that isn't fading plays audio clip `clip` on `slot`.
    pub fn playsClip(self: *const Sampler, slot: u8, clip: graph_zig.Clip) bool {
        for (self.voices) |voice| {
            if (voice.sample == null or voice.fade != null or voice.slot != slot) continue;
            if (std.meta.eql(voice.clip, clip)) return true;
        }
        return false;
    }

    /// Fades out the voices playing an audio clip `graph` doesn't have, and moves the others to
    /// the gain and the fades their clip has in it.
    pub fn releaseClips(self: *Sampler, graph: *const RenderGraph, frames_per_tick: f64) void {
        for (&self.voices) |*voice| {
            if (voice.sample == null or voice.fade != null) continue;
            const clip = voice.clip orelse continue;
            const event = graph.clipEvent(voice.slot, clip) orelse {
                voice.fade = ramp_frames;
                continue;
            };
            if (voice.shape) |*shape| {
                shape.fade_in = @as(f64, @floatFromInt(event.fade_in)) * frames_per_tick;
                shape.fade_out = @as(f64, @floatFromInt(event.fade_out)) * frames_per_tick;
            }
            if (event.velocity == voice.aim) continue;
            voice.aim = event.velocity;
            voice.step = (event.velocity - voice.velocity) / ramp_frames;
        }
    }

    /// Fades out the voices playing a sample `graph` no longer has in their slot.
    pub fn releaseStrays(self: *Sampler, graph: *const RenderGraph) void {
        for (&self.voices) |*voice| {
            if (isStray(voice.*, graph) and voice.fade == null) voice.fade = ramp_frames;
        }
    }

    /// Whether any voice still borrows a sample that only an earlier graph holds.
    pub fn strays(self: *const Sampler, graph: *const RenderGraph) bool {
        for (self.voices) |voice| if (isStray(voice, graph)) return true;
        return false;
    }

    fn isStray(voice: Voice, graph: *const RenderGraph) bool {
        const sample = voice.sample orelse return false;
        return graph.slots[voice.slot].sample != sample;
    }

    pub fn activeVoices(self: *const Sampler) usize {
        var count: usize = 0;
        for (self.voices) |voice| count += @intFromBool(voice.sample != null);
        return count;
    }

    /// Adds `frames` of every voice into the bus of its slot's insert.
    pub fn render(self: *Sampler, buses: *[graph_zig.insert_count][2][chunk]f32, frames: usize) void {
        for (&self.voices) |*voice| {
            if (voice.sample == null) continue;
            const bus = &buses[self.routes[voice.slot]];
            renderVoice(voice, self.gains[voice.slot], bus[0][0..frames], bus[1][0..frames]);
        }
        for (&self.gains) |*gain| gain.advance(frames);
    }

    fn renderVoice(voice: *Voice, gain: Gain, left: []f32, right: []f32) void {
        const data = voice.sample.?.sample;
        const end: f64 = @floatFromInt(data.frames());
        for (left, right, 0..) |*l, *r, i| {
            const source = sourceOf(voice.*);
            if (source >= end) {
                voice.sample = null;
                return;
            }
            if (voice.velocity != voice.aim) {
                voice.velocity += voice.step;
                if ((voice.step > 0) == (voice.velocity >= voice.aim)) voice.velocity = voice.aim;
            }
            var level = voice.velocity;
            if (voice.fade) |remaining| {
                if (remaining == 0) {
                    voice.sample = null;
                    return;
                }
                level *= @as(f32, @floatFromInt(remaining)) / ramp_frames;
                voice.fade = remaining - 1;
            }
            if (voice.rise and voice.age < ramp_frames) level *= @as(f32, @floatFromInt(voice.age)) / ramp_frames;
            if (voice.shape) |shape| level *= shape.at(voice.age);
            // Backwards, the same frames from the other end.
            const place = if (voice.reverse) @max(0, end - 1 - source) else source;
            const index: usize = @intFromFloat(place);
            const t: f32 = @floatCast(place - @as(f64, @floatFromInt(index)));
            const g = gain.at(gain.elapsed + i + 1);
            l.* += read(data.left, index, t) * level * g[0] * voice.pan[0];
            r.* += read(data.right, index, t) * level * g[1] * voice.pan[1];
            voice.age += 1;
        }
    }

    /// Silence lies before and after the sample.
    fn read(data: []const f32, index: usize, t: f32) f32 {
        const y0 = if (index > 0) data[index - 1] else 0;
        const y2 = if (index + 1 < data.len) data[index + 1] else 0;
        const y3 = if (index + 2 < data.len) data[index + 2] else 0;
        return hermite4(y0, data[index], y2, y3, t);
    }
};
