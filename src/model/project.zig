//! Project data, owned by the UI thread, and its compiler to a `RenderGraph`.

const std = @import("std");
const time = @import("../engine/time.zig");
const graph_zig = @import("../engine/graph.zig");
pub const Shared = @import("../io/sample.zig").Shared;

const RenderGraph = graph_zig.RenderGraph;
const ChannelParams = graph_zig.ChannelParams;
pub const InsertParams = graph_zig.InsertParams;
pub const Route = graph_zig.Route;
pub const Send = graph_zig.Send;
pub const effect = @import("../engine/effect.zig");
pub const insert_count = graph_zig.insert_count;
const NoteEvent = graph_zig.NoteEvent;
const max_channels = graph_zig.max_channels;
const step_ticks = graph_zig.step_ticks;
const bar_ticks = time.bar_ticks;

pub const Mode = graph_zig.Mode;

pub const min_bpm = 10.0;
pub const max_bpm = 522.0; // the range of a typical DAW
pub const default_bpm = 120.0;
pub const max_patterns = 999;
pub const max_pattern_bars = 64;
pub const max_tracks = 32;
pub const max_song_bars = 999;

pub const Channel = struct {
    /// Kept for life; see `graph.max_channels`.
    slot: u8,
    /// Owned.
    name: [:0]const u8,
    /// Where the sample came from, absolute. Owned. What a saved project remembers.
    path: [:0]const u8,
    /// Null while it is still loading, or if its file can't be loaded: the channel is silent.
    sample: ?*Shared,
    params: ChannelParams = .{},
    /// The mixer insert it plays into; the master is 0.
    insert: u8 = graph_zig.master,
    /// A plugin instrument that plays its notes, in place of a sample. Shared.
    plugin: ?*effect.Plugin = null,
};

/// A note drawn in the piano roll.
pub const Note = struct {
    /// From the start of the pattern.
    tick: u32,
    length: u32,
    key: u8,
    velocity: f32 = 1,
    /// -1 left, 1 right.
    pan: f32 = 0,
    /// In cents.
    fine_pitch: f32 = 0,
    /// Plays its whole sample, however long the note is: what a step in the channels widget makes.
    one_shot: bool = false,
    /// Kept, but silent.
    muted: bool = false,
    /// Chosen in the piano roll. Only a view of the song: not saved, compared or played.
    selected: bool = false,

    /// Whether two notes are the same part of the song, selected or not.
    pub fn same(a: Note, b: Note) bool {
        var x = a;
        var y = b;
        x.selected = false;
        y.selected = false;
        return std.meta.eql(x, y);
    }
};

/// `ticks` rounded up to whole bars.
pub fn wholeBars(ticks: u32) u32 {
    return (ticks + bar_ticks - 1) / bar_ticks * bar_ticks;
}

/// Per channel, indexed by slot: its notes, which set the pattern's length. A step in the
/// channels widget is a one-shot note on the root key, a step long, in the first bar.
pub const Pattern = struct {
    notes: [max_channels]std.ArrayList(Note) = @splat(.empty),

    fn deinit(self: *Pattern, gpa: std.mem.Allocator) void {
        for (&self.notes) |*list| list.deinit(gpa);
    }

    /// Whole bars up to the end of the last note, at least one.
    pub fn length(self: *const Pattern) u32 {
        var end: u32 = 1;
        for (self.notes) |list| {
            for (list.items) |note| end = @max(end, note.tick + note.length);
        }
        return wholeBars(end);
    }
};

/// A pattern placed on the playlist. Longer than its pattern, it repeats it; shorter, it cuts it.
/// Or an audio clip: a channel's sample, played once at its own speed.
pub const Clip = struct {
    /// Unused by an audio clip.
    pattern: u16,
    track: u8,
    start: u32,
    length: u32,
    /// Where in its pattern (or its sample) it begins, in ticks: the second half of a sliced clip.
    offset: u32 = 0,
    /// For an audio clip: the slot of the channel whose sample it plays.
    audio: ?u8 = null,
    muted: bool = false,
    /// In the playlist; not part of the song.
    selected: bool = false,

    pub fn end(self: Clip) u32 {
        return self.start + self.length;
    }

    /// Whether two clips are the same part of the song, selected or not.
    pub fn same(a: Clip, b: Clip) bool {
        var x = a;
        var y = b;
        x.selected = false;
        y.selected = false;
        return std.meta.eql(x, y);
    }
};

/// A playlist track's name; empty is "Track n".
pub const TrackName = struct {
    pub const max_len = 24;
    bytes: [max_len]u8 = undefined,
    len: u8 = 0,

    pub fn get(self: *const TrackName) []const u8 {
        return self.bytes[0..self.len];
    }

    /// Cut to `max_len` bytes, on a whole character.
    pub fn set(self: *TrackName, name: []const u8) void {
        var len = @min(name.len, max_len);
        while (len > 0 and len < name.len and (name[len] & 0xc0) == 0x80) len -= 1;
        @memcpy(self.bytes[0..len], name[0..len]);
        self.len = @intCast(len);
    }

    pub fn eql(a: TrackName, b: TrackName) bool {
        return std.mem.eql(u8, a.get(), b.get());
    }
};

pub const Project = struct {
    gpa: std.mem.Allocator,
    bpm: f64 = default_bpm,
    /// In rack order.
    channels: std.ArrayList(Channel) = .empty,
    /// Never empty.
    patterns: std.ArrayList(Pattern) = .empty,
    /// The pattern shown, and played in pattern mode.
    current: usize = 0,
    /// The playlist, in no particular order; later ones are drawn on top.
    clips: std.ArrayList(Clip) = .empty,
    muted_tracks: [max_tracks]bool = @splat(false),
    track_names: [max_tracks]TrackName = @splat(.{}),
    /// The mixer's master and inserts, and where each sends its output.
    inserts: [insert_count]InsertParams = @splat(.{}),
    routes: [insert_count]Route = graph_zig.default_routes,
    /// Each insert's effects, filled from the first slot on.
    effects: [insert_count][effect.max_effects]effect.Settings = @splat(@splat(.{})),
    /// Whether the transport plays the current pattern or the playlist.
    mode: Mode = .pattern,
    /// The file being auditioned from the browser.
    preview: ?*Shared = null,

    pub fn init(gpa: std.mem.Allocator) !Project {
        var project: Project = .{ .gpa = gpa };
        try project.patterns.append(gpa, .{});
        return project;
    }

    pub fn deinit(self: *Project) void {
        for (self.channels.items) |channel| self.freeChannel(channel);
        self.channels.deinit(self.gpa);
        for (self.patterns.items) |*pattern| pattern.deinit(self.gpa);
        self.patterns.deinit(self.gpa);
        self.clips.deinit(self.gpa);
        if (self.preview) |sample| sample.release(self.gpa);
        for (self.effects) |slots| for (slots) |settings| if (settings.plugin) |plugin| plugin.release(self.gpa);
        self.* = undefined;
    }

    /// Adds a channel at the bottom of the rack, taking a reference to `sample`, playing into
    /// the first insert no channel uses (the master once none is left). Returns its index.
    pub fn addChannel(self: *Project, name: []const u8, path: []const u8, sample: ?*Shared) !usize {
        const slot = self.freeSlot() orelse return error.RackFull;
        const insert = self.freeInsert();
        try self.channels.ensureUnusedCapacity(self.gpa, 1);
        const owned_name = try self.gpa.dupeSentinel(u8, name, 0);
        errdefer self.gpa.free(owned_name);
        const owned_path = try self.gpa.dupeSentinel(u8, path, 0);
        self.channels.appendAssumeCapacity(.{
            .slot = slot,
            .name = owned_name,
            .path = owned_path,
            .sample = if (sample) |s| s.retain() else null,
            .insert = insert,
        });
        return self.channels.items.len - 1;
    }

    /// Whether `from`'s output reaches `to`, through any sends.
    pub fn reaches(self: *const Project, from: usize, to: usize) bool {
        if (from == to) return true;
        var seen: [insert_count]bool = @splat(false);
        return self.reachesFrom(from, to, &seen);
    }

    fn reachesFrom(self: *const Project, from: usize, to: usize, seen: *[insert_count]bool) bool {
        if (seen[from]) return false;
        seen[from] = true;
        for (self.routes[from].items()) |send| {
            if (send.target == to or self.reachesFrom(send.target, to, seen)) return true;
        }
        return false;
    }

    /// Whether `from` may send to `to`: not the master's, not twice, not round in a loop.
    pub fn canSend(self: *const Project, from: usize, to: usize) bool {
        if (from == graph_zig.master or from == to) return false;
        const route = self.routes[from];
        if (route.count == graph_zig.max_sends) return false;
        for (route.items()) |send| if (send.target == to) return false;
        return !self.reaches(to, from);
    }

    pub fn addSend(self: *Project, from: usize, to: u8) bool {
        if (!self.canSend(from, to)) return false;
        const route = &self.routes[from];
        route.sends[route.count] = .{ .target = to };
        route.count += 1;
        return true;
    }

    pub fn removeSend(self: *Project, from: usize, send: usize) void {
        const route = &self.routes[from];
        std.debug.assert(send < route.count);
        std.mem.copyForwards(Send, route.sends[send .. route.count - 1], route.sends[send + 1 .. route.count]);
        route.count -= 1;
        route.sends[route.count] = .{};
    }

    /// The inserts but the master, each before every insert it sends to; null if they loop.
    pub fn mixOrder(self: *const Project) ?[insert_count - 1]u8 {
        var feeding: [insert_count]u8 = @splat(0);
        for (self.routes[1..]) |route| for (route.items()) |send| {
            feeding[send.target] += 1;
        };
        var order: [insert_count - 1]u8 = undefined;
        var done: [insert_count]bool = @splat(false);
        for (&order) |*next| {
            const free = for (1..insert_count) |i| {
                if (!done[i] and feeding[i] == 0) break i;
            } else return null;
            done[free] = true;
            next.* = @intCast(free);
            for (self.routes[free].items()) |send| feeding[send.target] -= 1;
        }
        return order;
    }

    /// Puts a `kind` of effect in the insert's first empty slot. Says whether there was one.
    /// Puts `plugin` (whose reference it takes over) in the insert's first empty slot.
    pub fn addPlugin(self: *Project, insert: usize, plugin: *effect.Plugin) bool {
        for (&self.effects[insert]) |*slot| {
            if (slot.kind != .none) continue;
            slot.* = .{ .kind = .plugin, .plugin = plugin };
            return true;
        }
        plugin.release(self.gpa);
        return false;
    }

    /// Takes the effect out; those after it move up.
    pub fn removeEffect(self: *Project, insert: usize, slot: usize) void {
        const slots = &self.effects[insert];
        if (slots[slot].plugin) |plugin| plugin.release(self.gpa);
        std.mem.copyForwards(effect.Settings, slots[slot .. slots.len - 1], slots[slot + 1 ..]);
        slots[slots.len - 1] = .{};
    }

    /// How many effects the insert holds.
    pub fn effectCount(self: *const Project, insert: usize) usize {
        for (self.effects[insert], 0..) |slot, k| if (slot.kind == .none) return k;
        return effect.max_effects;
    }

    /// The first insert no channel plays into, else the master.
    pub fn freeInsert(self: *const Project) u8 {
        var used: [insert_count]bool = @splat(false);
        for (self.channels.items) |channel| used[channel.insert] = true;
        for (1..insert_count) |i| if (!used[i]) return @intCast(i);
        return graph_zig.master;
    }

    /// Puts another sample on a channel, keeping its steps, notes and settings.
    pub fn setSample(self: *Project, index: usize, name: []const u8, path: []const u8, sample: *Shared) !void {
        const owned_name = try self.gpa.dupeSentinel(u8, name, 0);
        errdefer self.gpa.free(owned_name);
        const owned_path = try self.gpa.dupeSentinel(u8, path, 0);
        const channel = &self.channels.items[index];
        _ = sample.retain();
        self.freeChannel(channel.*);
        channel.name = owned_name;
        channel.path = owned_path;
        channel.sample = sample;
        // A sample replaces a plugin too.
        channel.plugin = null;
    }

    /// Gives the loaded `sample` to the channels still waiting for the file at `path`.
    pub fn fillSample(self: *Project, path: []const u8, sample: *Shared) bool {
        var filled = false;
        for (self.channels.items) |*channel| {
            if (channel.sample != null or !std.mem.eql(u8, channel.path, path)) continue;
            channel.sample = sample.retain();
            filled = true;
        }
        return filled;
    }

    /// A copy sharing the samples, without the audition: a point in the undo history.
    pub fn clone(self: *const Project, gpa: std.mem.Allocator) !Project {
        var copy: Project = .{
            .gpa = gpa,
            .bpm = self.bpm,
            .current = self.current,
            .muted_tracks = self.muted_tracks,
            .track_names = self.track_names,
            .inserts = self.inserts,
            .routes = self.routes,
            .effects = self.effects,
            .mode = self.mode,
        };
        // Shared, not copied: the copy holds references of its own.
        for (copy.effects) |slots| for (slots) |settings| if (settings.plugin) |plugin| {
            _ = plugin.retain();
        };
        errdefer copy.deinit();
        try copy.clips.appendSlice(gpa, self.clips.items);
        try copy.patterns.ensureTotalCapacity(gpa, self.patterns.items.len);
        for (self.patterns.items) |*pattern| {
            copy.patterns.appendAssumeCapacity(.{});
            const into = &copy.patterns.items[copy.patterns.items.len - 1];
            for (&into.notes, pattern.notes) |*list, from| try list.appendSlice(gpa, from.items);
        }
        for (self.channels.items) |channel| {
            const i = try copy.addChannel(channel.name, channel.path, channel.sample);
            copy.channels.items[i].slot = channel.slot;
            copy.channels.items[i].params = channel.params;
            copy.channels.items[i].insert = channel.insert;
            if (channel.plugin) |plugin| copy.channels.items[i].plugin = plugin.retain();
        }
        return copy;
    }

    /// Whether two projects would be saved the same. What is merely being looked at or played
    /// (the selected pattern, the mode, the audition) and whether samples have loaded don't count.
    pub fn sameContent(a: *const Project, b: *const Project) bool {
        if (a.bpm != b.bpm or !std.mem.eql(bool, &a.muted_tracks, &b.muted_tracks)) return false;
        if (a.channels.items.len != b.channels.items.len or a.patterns.items.len != b.patterns.items.len) return false;
        if (a.clips.items.len != b.clips.items.len) return false;
        for (a.track_names, b.track_names) |x, y| if (!x.eql(y)) return false;
        if (!std.meta.eql(a.inserts, b.inserts)) return false;
        for (a.routes, b.routes) |x, y| if (!x.eql(y)) return false;
        for (a.effects, b.effects) |x, y| for (x, y) |l, r| if (!l.eql(r)) return false;
        for (a.clips.items, b.clips.items) |x, y| if (!x.same(y)) return false;
        for (a.channels.items, b.channels.items) |x, y| {
            if (x.slot != y.slot or x.insert != y.insert or !std.meta.eql(x.params, y.params)) return false;
            if (!effect.samePlugin(x.plugin, y.plugin)) return false;
            if (!std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, x.path, y.path)) return false;
        }
        for (a.patterns.items, b.patterns.items) |*x, *y| {
            for (x.notes, y.notes) |left, right| {
                if (left.items.len != right.items.len) return false;
                for (left.items, right.items) |l, r| if (!l.same(r)) return false;
            }
        }
        return true;
    }

    /// Takes over `other`'s content, keeping what is being looked at and auditioned.
    pub fn adopt(self: *Project, other: Project) void {
        const current = self.current;
        const mode = self.mode;
        const preview = self.preview;
        self.preview = null;
        self.deinit();
        self.* = other;
        self.current = @min(current, self.patterns.items.len - 1);
        self.mode = mode;
        self.preview = preview;
    }

    /// Removes the channel, and the audio clips that play it.
    pub fn removeChannel(self: *Project, index: usize) void {
        const channel = self.channels.orderedRemove(index);
        var i = self.clips.items.len;
        while (i > 0) {
            i -= 1;
            if (self.clips.items[i].audio == channel.slot) _ = self.clips.orderedRemove(i);
        }
        for (self.patterns.items) |*pattern| {
            pattern.notes[channel.slot].clearAndFree(self.gpa);
        }
        self.freeChannel(channel);
    }

    pub fn currentPattern(self: *const Project) *Pattern {
        return &self.patterns.items[self.current];
    }

    /// Whether a note starts on step `s` of the first bar.
    pub fn step(self: *const Project, index: usize, s: usize) bool {
        const tick: u32 = @intCast(s * step_ticks);
        for (self.notes(index)) |note| if (note.tick == tick) return true;
        return false;
    }

    /// On: a one-shot note on the root key. Off: every note starting there. Returns whether it
    /// changed anything.
    pub fn setStep(self: *Project, index: usize, s: usize, on: bool) bool {
        if (self.step(index, s) == on) return false;
        const tick: u32 = @intCast(s * step_ticks);
        if (on) {
            _ = self.addNote(index, .{ .tick = tick, .length = step_ticks, .key = graph_zig.root_key, .one_shot = true }) catch return false;
            return true;
        }
        const list = &self.currentPattern().notes[self.channels.items[index].slot];
        var n = list.items.len;
        while (n > 0) {
            n -= 1;
            if (list.items[n].tick == tick) _ = list.orderedRemove(n);
        }
        return true;
    }

    /// A channel's notes in the current pattern. Valid until one is added.
    pub fn notes(self: *const Project, index: usize) []Note {
        return self.currentPattern().notes[self.channels.items[index].slot].items;
    }

    /// Returns the note's index.
    pub fn addNote(self: *Project, index: usize, note: Note) !usize {
        std.debug.assert(note.length > 0 and note.tick + note.length <= max_pattern_bars * bar_ticks);
        const list = &self.currentPattern().notes[self.channels.items[index].slot];
        try list.append(self.gpa, note);
        return list.items.len - 1;
    }

    pub fn removeNote(self: *Project, index: usize, note: usize) void {
        _ = self.currentPattern().notes[self.channels.items[index].slot].orderedRemove(note);
    }

    /// Adds an empty pattern and selects it.
    pub fn addPattern(self: *Project) !void {
        if (self.patterns.items.len == max_patterns) return error.TooManyPatterns;
        try self.patterns.append(self.gpa, .{});
        self.current = self.patterns.items.len - 1;
    }

    /// Appends a copy of pattern `index`; returns the copy's index.
    pub fn copyPattern(self: *Project, index: usize) !usize {
        if (self.patterns.items.len == max_patterns) return error.TooManyPatterns;
        var copied: Pattern = .{};
        errdefer copied.deinit(self.gpa);
        for (&copied.notes, self.patterns.items[index].notes) |*list, from| try list.appendSlice(self.gpa, from.items);
        try self.patterns.append(self.gpa, copied);
        return self.patterns.items.len - 1;
    }

    /// The index of the channel in `slot`.
    pub fn channelIn(self: *const Project, slot: u8) ?usize {
        for (self.channels.items, 0..) |channel, i| if (channel.slot == slot) return i;
        return null;
    }

    /// How long the sample of the channel in `slot` plays at the tempo, in ticks; null while it
    /// has none.
    pub fn audioLength(self: *const Project, slot: u8) ?u32 {
        const index = self.channelIn(slot) orelse return null;
        const sample = self.channels.items[index].sample orelse return null;
        return self.ticksOf(sample);
    }

    /// How long `sample` plays at the tempo, in ticks, rounded up.
    pub fn ticksOf(self: *const Project, sample: *const Shared) u32 {
        // The margin keeps a length that is whole ticks from rounding up past it.
        const ticks = @ceil(sample.sample.seconds() * self.bpm / 60 * time.ppq - 1e-6);
        return @intFromFloat(std.math.clamp(ticks, 1, max_song_bars * bar_ticks));
    }

    /// `offset` within what the clip plays: a pattern repeats, a sample doesn't.
    pub fn wrapOffset(self: *const Project, clip: Clip, offset: u32) u32 {
        if (clip.audio != null) return offset;
        return offset % self.patterns.items[clip.pattern].length();
    }

    /// Places `sample` (from `path`) as an audio clip at `start` on `track`, as long as it plays.
    /// It plays through the channel that has the file, or a new one, named `name`. Returns the
    /// clip's index.
    pub fn addAudioClip(self: *Project, name: []const u8, path: []const u8, sample: *Shared, track: u8, start: u32) !usize {
        const index = for (self.channels.items, 0..) |channel, i| {
            if (channel.plugin != null) continue;
            if (channel.sample == sample or (path.len > 0 and std.mem.eql(u8, channel.path, path))) break i;
        } else try self.addChannel(name, path, sample);
        const channel = &self.channels.items[index];
        if (channel.sample == null) channel.sample = sample.retain();
        const slot = channel.slot;
        const at = @min(start, max_song_bars * bar_ticks - 1);
        const length = @min(self.ticksOf(sample), max_song_bars * bar_ticks - at);
        return self.addClip(.{ .pattern = 0, .track = track, .start = at, .length = length, .audio = slot });
    }

    /// Returns the clip's index.
    pub fn addClip(self: *Project, clip: Clip) !usize {
        std.debug.assert(clip.pattern < self.patterns.items.len and clip.track < max_tracks);
        std.debug.assert(clip.length > 0 and clip.end() <= max_song_bars * bar_ticks);
        try self.clips.append(self.gpa, clip);
        return self.clips.items.len - 1;
    }

    pub fn removeClip(self: *Project, index: usize) void {
        _ = self.clips.orderedRemove(index);
    }

    /// Mutes every track but `track`; if that is how they are already, unmutes them all.
    pub fn soloTrack(self: *Project, track: usize) void {
        var soloed = true;
        for (self.muted_tracks, 0..) |m, t| if (m != (t != track)) {
            soloed = false;
        };
        for (&self.muted_tracks, 0..) |*m, t| m.* = !soloed and t != track;
    }

    /// Whole bars up to the end of the last clip, at least one.
    pub fn songLength(self: *const Project) u32 {
        var end: u32 = 1;
        for (self.clips.items) |clip| end = @max(end, clip.end());
        return wholeBars(end);
    }

    /// Takes a reference to `sample`.
    pub fn setPreview(self: *Project, sample: *Shared) void {
        _ = sample.retain();
        if (self.preview) |old| old.release(self.gpa);
        self.preview = sample;
    }

    /// The current pattern or the song, as the engine plays it. The caller owns the graph until
    /// the engine takes it.
    pub fn compile(self: *const Project, gpa: std.mem.Allocator) !*RenderGraph {
        return self.compileAs(gpa, self.mode);
    }

    /// `compile`, for the pattern or the song whichever the project is in.
    pub fn compileAs(self: *const Project, gpa: std.mem.Allocator, mode: Mode) !*RenderGraph {
        if (!(self.bpm >= min_bpm and self.bpm <= max_bpm)) return error.TempoOutOfRange;

        var events: std.ArrayList(NoteEvent) = .empty;
        errdefer events.deinit(gpa);
        const loop = switch (mode) {
            .pattern => blk: {
                const pattern = self.currentPattern();
                try self.place(gpa, &events, pattern, 0, 0, pattern.length());
                break :blk pattern.length();
            },
            .song => blk: {
                for (self.clips.items) |clip| {
                    if (self.muted_tracks[clip.track] or clip.muted) continue;
                    if (clip.audio) |slot| {
                        if (self.channelIn(slot) == null) continue;
                        try events.append(gpa, .{ .tick = clip.start, .slot = slot, .length = clip.length, .audio = true, .offset = clip.offset });
                        continue;
                    }
                    const pattern = &self.patterns.items[clip.pattern];
                    // A clip that begins inside its pattern starts its first pass before itself.
                    var from = @as(i64, clip.start) - clip.offset % pattern.length();
                    while (from < clip.end()) : (from += pattern.length()) {
                        try self.place(gpa, &events, pattern, from, clip.start, clip.end());
                    }
                }
                break :blk self.songLength();
            },
        };
        // Stable, so notes on the same tick keep their order.
        std.mem.sort(NoteEvent, events.items, {}, struct {
            fn earlier(_: void, a: NoteEvent, b: NoteEvent) bool {
                return a.tick < b.tick;
            }
        }.earlier);

        const graph = try gpa.create(RenderGraph);
        errdefer gpa.destroy(graph);
        graph.* = .{
            .mode = mode,
            .bpm = self.bpm,
            .loop_ticks = loop,
            .inserts = self.inserts,
            .routes = self.routes,
            .effects = self.effects,
            .order = self.mixOrder() orelse return error.RoutingLoop,
            .events = try events.toOwnedSlice(gpa),
        };
        // Nothing can fail from here, so the references can't leak.
        for (graph.effects) |slots| for (slots) |settings| if (settings.plugin) |plugin| {
            _ = plugin.retain();
        };
        for (self.channels.items) |channel| {
            graph.slots[channel.slot] = .{
                .sample = if (channel.sample) |sample| sample.retain() else null,
                .params = channel.params,
                .insert = channel.insert,
                .plugin = if (channel.plugin) |plugin| plugin.retain() else null,
            };
        }
        if (self.preview) |sample| graph.slots[graph_zig.preview_slot] = .{ .sample = sample.retain() };
        return graph;
    }

    /// One pass of `pattern` from tick `from`, its notes from `begin` up to `end`.
    fn place(
        self: *const Project,
        gpa: std.mem.Allocator,
        events: *std.ArrayList(NoteEvent),
        pattern: *const Pattern,
        from: i64,
        begin: u32,
        end: u32,
    ) !void {
        for (self.channels.items) |channel| {
            for (pattern.notes[channel.slot].items) |note| {
                const at = from + note.tick;
                if (at < begin or at >= end or note.muted) continue;
                const tick: u32 = @intCast(at);
                // A one-shot plays on past the clip's end, as a whole sample does; a plugin has
                // no whole sample, so its notes always end.
                const whole = note.one_shot and channel.plugin == null;
                try events.append(gpa, .{
                    .tick = tick,
                    .slot = channel.slot,
                    .length = if (whole) 0 else @min(note.length, end - tick),
                    .key = note.key,
                    .velocity = note.velocity,
                    .pan = note.pan,
                    .fine_pitch = note.fine_pitch,
                });
            }
        }
    }

    fn freeSlot(self: *const Project) ?u8 {
        var used: u64 = 0;
        for (self.channels.items) |channel| used |= @as(u64, 1) << @intCast(channel.slot);
        const slot = @ctz(~used);
        return if (slot < max_channels) @intCast(slot) else null;
    }

    fn freeChannel(self: *Project, channel: Channel) void {
        self.gpa.free(channel.name);
        self.gpa.free(channel.path);
        if (channel.sample) |sample| sample.release(self.gpa);
        if (channel.plugin) |plugin| plugin.release(self.gpa);
    }

    /// Adds a channel played by `plugin` (whose reference it takes over), named after it.
    pub fn addInstrument(self: *Project, plugin: *effect.Plugin) !usize {
        const i = self.addChannel(plugin.name, "", null) catch |err| {
            plugin.release(self.gpa);
            return err;
        };
        self.channels.items[i].plugin = plugin;
        return i;
    }
};

const testing = std.testing;

fn testSample() !*Shared {
    const data = try testing.allocator.dupe(f32, &.{ 1, 0.5 });
    return .create(testing.allocator, .{ .sample_rate = 48000, .channels = 1, .left = data, .right = data });
}

test "compiles the current pattern's steps into sorted events" {
    const sample = try testSample();
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    const kick = try project.addChannel("kick", "", sample);
    const hat = try project.addChannel("hat", "", sample);
    try testing.expect(project.setStep(hat, 2, true));
    try testing.expect(project.setStep(kick, 4, true));
    try testing.expect(project.setStep(kick, 0, true));
    try testing.expect(!project.setStep(kick, 0, true));

    const graph = try project.compile(testing.allocator);
    defer graph.destroy(testing.allocator);
    try testing.expectEqualSlices(NoteEvent, &.{
        .{ .tick = 0, .slot = 0 },
        .{ .tick = 2 * step_ticks, .slot = 1 },
        .{ .tick = 4 * step_ticks, .slot = 0 },
    }, graph.events);
    try testing.expectEqual(bar_ticks, graph.loop_ticks);
    try testing.expectEqual(5, sample.refs); // ours, two channels, the graph's two

    try project.addPattern();
    const empty = try project.compile(testing.allocator);
    defer empty.destroy(testing.allocator);
    try testing.expectEqual(0, empty.events.len);
}

test "notes lengthen a pattern by whole bars; steps are notes in the first bar" {
    const sample = try testSample();
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    const c = try project.addChannel("c", "", sample);
    _ = project.setStep(c, 0, true);
    try testing.expectEqual(bar_ticks, project.currentPattern().length());
    _ = try project.addNote(c, .{ .tick = 0, .length = bar_ticks, .key = 64 });
    try testing.expectEqual(bar_ticks, project.currentPattern().length());
    _ = try project.addNote(c, .{ .tick = bar_ticks + 10, .length = 100, .key = 67, .velocity = 0.5 });
    try testing.expectEqual(2 * bar_ticks, project.currentPattern().length());

    const graph = try project.compile(testing.allocator);
    defer graph.destroy(testing.allocator);
    try testing.expectEqualSlices(NoteEvent, &.{
        .{ .tick = 0, .slot = 0 },
        .{ .tick = 0, .slot = 0, .length = bar_ticks, .key = 64 },
        .{ .tick = bar_ticks + 10, .slot = 0, .length = 100, .key = 67, .velocity = 0.5 },
    }, graph.events);

    project.removeNote(c, 2);
    try testing.expectEqual(bar_ticks, project.currentPattern().length());
    // Clearing a step clears whatever starts there.
    try testing.expect(project.setStep(c, 0, false));
    try testing.expectEqual(0, project.notes(c).len);
}

test "muted notes are silent, and selection is no change" {
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    const c = try project.addChannel("c", "", null);
    _ = try project.addNote(c, .{ .tick = 0, .length = 10, .key = 60, .muted = true });
    _ = try project.addNote(c, .{ .tick = 5, .length = 10, .key = 62 });
    const graph = try project.compile(testing.allocator);
    defer graph.destroy(testing.allocator);
    try testing.expectEqual(1, graph.events.len);
    try testing.expectEqual(62, graph.events[0].key);

    var copy = try project.clone(testing.allocator);
    defer copy.deinit();
    project.notes(c)[1].selected = true;
    try testing.expect(project.sameContent(&copy));
    project.notes(c)[1].muted = true;
    try testing.expect(!project.sameContent(&copy));
}

test "a song places clips, repeating and cutting their patterns" {
    const sample = try testSample();
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    const c = try project.addChannel("c", "", sample);
    _ = try project.addNote(c, .{ .tick = 0, .length = 2000, .key = 60 });
    try project.addPattern();
    _ = project.setStep(c, 8, true);
    // The note's pattern for a bar and a half, the step's from bar 3, and one on a muted track.
    _ = try project.addClip(.{ .pattern = 0, .track = 0, .start = 0, .length = bar_ticks + 960 });
    _ = try project.addClip(.{ .pattern = 1, .track = 1, .start = 2 * bar_ticks, .length = bar_ticks });
    _ = try project.addClip(.{ .pattern = 1, .track = 2, .start = 4 * bar_ticks, .length = bar_ticks });
    project.muted_tracks[2] = true;
    project.mode = .song;

    const graph = try project.compile(testing.allocator);
    defer graph.destroy(testing.allocator);
    try testing.expectEqual(5 * bar_ticks, graph.loop_ticks); // muted clips still count
    try testing.expectEqualSlices(NoteEvent, &.{
        .{ .tick = 0, .slot = 0, .length = 2000, .key = 60 },
        .{ .tick = bar_ticks, .slot = 0, .length = 960, .key = 60 }, // cut with the clip
        .{ .tick = 2 * bar_ticks + 8 * step_ticks, .slot = 0 },
    }, graph.events);
}

test "a clip can begin inside its pattern, and a muted one is silent" {
    const sample = try testSample();
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    const c = try project.addChannel("c", "", sample);
    _ = project.setStep(c, 0, true);
    _ = project.setStep(c, 12, true);
    // The second half of a bar's pattern, then the whole of it again; and a muted clip.
    _ = try project.addClip(.{ .pattern = 0, .track = 0, .start = bar_ticks, .length = bar_ticks + bar_ticks / 2, .offset = bar_ticks / 2 });
    _ = try project.addClip(.{ .pattern = 0, .track = 1, .start = 0, .length = bar_ticks, .muted = true });
    project.mode = .song;

    const graph = try project.compile(testing.allocator);
    defer graph.destroy(testing.allocator);
    try testing.expectEqualSlices(NoteEvent, &.{
        .{ .tick = bar_ticks + 4 * step_ticks, .slot = 0 },
        .{ .tick = 3 * bar_ticks / 2, .slot = 0 },
        .{ .tick = 3 * bar_ticks / 2 + 12 * step_ticks, .slot = 0 },
    }, graph.events);
}

test "a removed channel's slot comes back empty" {
    const sample = try testSample();
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    _ = try project.addChannel("a", "", sample);
    _ = try project.addChannel("b", "", sample);
    _ = project.setStep(0, 3, true);
    _ = try project.addNote(0, .{ .tick = 0, .length = 10, .key = 60 });
    project.removeChannel(0);
    const c = try project.addChannel("c", "", sample);
    try testing.expectEqual(0, project.channels.items[c].slot);
    try testing.expect(!project.step(c, 3));
    try testing.expectEqual(0, project.notes(c).len);
    try project.setSample(c, "d", "", sample); // the same sample again must survive the swap
    try testing.expectEqual(3, sample.refs);
}

test "the rack fills up" {
    const sample = try testSample();
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    for (0..max_channels) |_| _ = try project.addChannel("x", "", sample);
    try testing.expectError(error.RackFull, project.addChannel("x", "", sample));
}

test "compile validates the tempo" {
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    project.bpm = std.math.nan(f64);
    try testing.expectError(error.TempoOutOfRange, project.compile(testing.allocator));
}

test "a channel without its sample is silent until it is filled in" {
    const sample = try testSample();
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    const c = try project.addChannel("c", "/samples/c.wav", null);
    _ = project.setStep(c, 0, true);
    const silent = try project.compile(testing.allocator);
    defer silent.destroy(testing.allocator);
    try testing.expectEqual(null, silent.slots[0].sample);

    try testing.expect(!project.fillSample("/samples/other.wav", sample));
    try testing.expect(project.fillSample("/samples/c.wav", sample));
    try testing.expect(!project.fillSample("/samples/c.wav", sample));
    try testing.expectEqual(2, sample.refs);
}

test "a new channel plays into the first insert no channel uses" {
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    for (0..3) |_| _ = try project.addChannel("c", "", null);
    try testing.expectEqual(3, project.channels.items[2].insert);
    project.channels.items[0].insert = graph_zig.master;
    try testing.expectEqual(1, project.channels.items[try project.addChannel("d", "", null)].insert);
    for (0..graph_zig.insert_count) |_| _ = try project.addChannel("e", "", null);
    try testing.expectEqual(graph_zig.master, project.channels.items[project.channels.items.len - 1].insert);
}

test "sends never loop, and mix before what they feed" {
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    try testing.expect(project.addSend(1, 2));
    try testing.expect(project.addSend(2, 3));
    try testing.expect(!project.addSend(3, 1)); // round in a loop
    try testing.expect(!project.addSend(1, 2)); // twice
    try testing.expect(!project.addSend(graph_zig.master, 4));
    try testing.expect(project.reaches(1, 3) and !project.reaches(3, 1));
    // 3 feeds 1, which feeds 2: mixed in that order, whatever their numbers.
    project.routes = graph_zig.default_routes;
    try testing.expect(project.addSend(3, 1));
    try testing.expect(project.addSend(1, 2));
    try testing.expect(!project.canSend(2, 3));
    const order = project.mixOrder().?;
    const at = struct {
        fn f(o: []const u8, insert: u8) usize {
            return std.mem.findScalar(u8, o, insert).?;
        }
    }.f;
    try testing.expect(at(&order, 3) < at(&order, 1) and at(&order, 1) < at(&order, 2));
    project.removeSend(1, 0); // the master
    try testing.expectEqual(2, project.routes[1].items()[0].target);
}

test "an audio clip plays its file through a channel of its own, once per file" {
    // A second's sample: two beats at 120 BPM.
    const data = try testing.allocator.alloc(f32, 48000);
    @memset(data, 0.5);
    const sample = try Shared.create(testing.allocator, .{ .sample_rate = 48000, .channels = 1, .left = data, .right = data });
    defer sample.release(testing.allocator);
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    _ = try project.addChannel("kick", "/samples/kick.wav", null);
    const first = try project.addAudioClip("violin", "/stems/violin.wav", sample, 2, bar_ticks);
    const again = try project.addAudioClip("violin", "/stems/violin.wav", sample, 3, 0);
    try testing.expectEqual(2, project.channels.items.len);
    const slot = project.channels.items[1].slot;
    try testing.expectEqual(2, project.channels.items[1].insert); // an insert of its own
    try testing.expectEqual(slot, project.clips.items[first].audio.?);
    try testing.expectEqual(slot, project.clips.items[again].audio.?);
    try testing.expectEqual(2 * time.ppq, project.clips.items[first].length);

    project.mode = .song;
    project.clips.items[again].offset = 100;
    const graph = try project.compile(testing.allocator);
    defer graph.destroy(testing.allocator);
    try testing.expectEqualSlices(NoteEvent, &.{
        .{ .tick = 0, .slot = slot, .length = 2 * time.ppq, .audio = true, .offset = 100 },
        .{ .tick = bar_ticks, .slot = slot, .length = 2 * time.ppq, .audio = true },
    }, graph.events);
    try testing.expect(graph.hasClip(slot, graph.events[1].clip()));
    try testing.expect(!graph.hasClip(slot, .{ .tick = bar_ticks, .length = 1, .offset = 0 }));
    try testing.expectEqual(2 * bar_ticks, graph.loop_ticks); // it runs into the second bar

    // Its offset isn't a pattern's: it goes on past the pattern's length.
    try testing.expectEqual(bar_ticks + 5, project.wrapOffset(project.clips.items[first], bar_ticks + 5));
    // The channel goes, and its clips with it.
    project.removeChannel(1);
    try testing.expectEqual(0, project.clips.items.len);
}

test "a track solos, and again brings the others back" {
    var project: Project = try .init(testing.allocator);
    defer project.deinit();
    project.muted_tracks[5] = true;
    project.soloTrack(2);
    for (project.muted_tracks, 0..) |m, t| try testing.expectEqual(t != 2, m);
    project.soloTrack(2);
    for (project.muted_tracks) |m| try testing.expect(!m);
}
