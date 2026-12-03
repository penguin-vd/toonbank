//! Projects on disk: JSON, `.toonbank`. A project refers to its samples by path: relative to its
//! own folder when they are inside it, from the home folder when there, else absolute. Does file
//! I/O: UI side only.
//!
//! A file is untrusted: what would break the program is refused, values out of a knob's range
//! are pulled into it.

const std = @import("std");
const time = @import("../engine/time.zig");
const graph = @import("../engine/graph.zig");
const model = @import("../model/project.zig");
const effect = @import("../engine/effect.zig");
const plugin_zig = @import("../plugin/plugin.zig");
const clap = @import("../plugin/clap.zig");
const own_plugins = @import("../plugins/plugins.zig");

const Project = model.Project;
const Pattern = model.Pattern;
const bar_ticks = time.bar_ticks;

pub const extension = ".toonbank";
/// The format's version. A newer file is refused rather than half understood.
/// 2: steps are one-shot notes; notes can be muted. Version 1's steps repeated every bar.
/// 3: the mixer, and each channel's insert.
/// 4: an insert's sends.
/// 5: an insert's effects.
/// 6: plugins among them.
/// 7: our own effects as plugins.
/// 8: clips can be muted and begin inside their pattern; tracks have names.
/// 9: audio clips, which play a channel's sample.
/// 10: an audio clip has a gain and fades of its own, and may play backwards; patterns and
/// mixer inserts have names.
const version = 10;
const max_bytes = 64 << 20;
const max_clips = 10_000;

const File = struct {
    toonbank: u32,
    bpm: f64,
    channels: []const Channel = &.{},
    patterns: []const FilePattern = &.{},
    clips: []const Clip = &.{},
    muted_tracks: []const u8 = &.{},
    /// Only the tracks that have one.
    track_names: []const TrackName = &.{},
    /// Only the master and inserts that aren't as they start, fader or sends.
    mixer: []const Insert = &.{},
    /// The part of the song that plays round, in ticks: its start and its end.
    loop: ?[2]u32 = null,
    /// Where the widgets were: only a view, so a file without it opens as the app is.
    widgets: ?[]const Widget = null,
    /// The selected pattern, and what play plays.
    pattern: usize = 0,
    mode: graph.Mode = .pattern,

    const Widget = struct {
        name: []const u8,
        open: bool = false,
        /// Left, top, width and height, if it was moved or resized.
        at: ?[4]f32 = null,
    };

    const Channel = struct {
        slot: u8,
        name: []const u8,
        sample: []const u8,
        gain: f32 = graph.ChannelParams.default_gain,
        pan: f32 = 0,
        pitch: f32 = 0,
        muted: bool = false,
        /// The mixer insert; 0 is the master.
        insert: u8 = graph.master,
        /// For a channel played by a plugin; its `sample` is then empty.
        plugin: ?SavedPlugin = null,
        /// A chosen colour, as a place in the palette.
        color: ?u8 = null,
    };

    const Insert = struct {
        /// 0 is the master.
        index: u8,
        volume: f32 = 1,
        pan: f32 = 0,
        muted: bool = false,
        /// Null: as it starts, to the master.
        sends: ?[]const graph.Send = null,
        effects: []const Effect = &.{},
        /// Its own name; empty, it is named after its first channel.
        name: []const u8 = "",
    };

    const Effect = struct {
        /// "plugin"; before version 7 also "eq" or "compressor", the built-in effects that are
        /// Toony EQ and Toony Comp now.
        kind: []const u8,
        enabled: bool = true,
        /// Before version 7: a built-in's values, in the order of its parameters.
        values: []const f32 = &.{},
        plugin: ?SavedPlugin = null,
    };

    const SavedPlugin = struct {
        /// The `.vst3` bundle, VST2 `.so` or `.clap`, as a sample's path is written; our own
        /// plugins' is `plugin.own_bundle`.
        bundle: []const u8,
        /// The class, as 32 hex digits.
        class: []const u8,
        name: []const u8,
        /// The plugin's own state, in base64.
        state: []const u8 = "",
    };

    const FilePattern = struct {
        /// Only the channels with something in this pattern.
        channels: []const Part = &.{},
        /// Empty is "Pattern n".
        name: []const u8 = "",
        color: ?u8 = null,
    };

    const Part = struct {
        slot: u8,
        /// Version 1 only: the lit steps, 0 to 15, repeated every bar of the pattern.
        steps: []const u8 = &.{},
        notes: []const Note = &.{},
    };

    /// A clip as saved: without the selection.
    const Clip = struct {
        pattern: u16,
        track: u8,
        start: u32,
        length: u32,
        offset: u32 = 0,
        muted: bool = false,
        /// An audio clip's channel, by slot; its `pattern` is then unused.
        channel: ?u8 = null,
        /// An audio clip's own level; 1 is as the file is.
        gain: f32 = 1,
        reverse: bool = false,
        fade_in: u32 = 0,
        fade_out: u32 = 0,
    };

    const TrackName = struct {
        track: u8,
        name: []const u8,
    };

    /// A note as saved: without the selection.
    const Note = struct {
        tick: u32,
        length: u32,
        key: u8,
        velocity: f32 = 1,
        pan: f32 = 0,
        fine_pitch: f32 = 0,
        one_shot: bool = false,
        muted: bool = false,
    };
};

pub const LoadError = error{ NotAProject, NewerVersion, BadProject };

/// Writes `project` to `path`, replacing it in one step: a failure leaves the old file.
pub fn save(gpa: std.mem.Allocator, io: std.Io, project: *const Project, path: []const u8, home: []const u8) !void {
    const text = try encode(gpa, project, std.fs.path.dirname(path) orelse ".", home);
    defer gpa.free(text);
    var file = try std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .make_path = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.replace(io);
}

/// Reads a project. Its channels wait for their samples: `sample` is null throughout.
pub fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8, home: []const u8) !Project {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes));
    defer gpa.free(text);
    return decode(gpa, text, std.fs.path.dirname(path) orelse ".", home);
}

pub fn encode(gpa: std.mem.Allocator, project: *const Project, folder: []const u8, home: []const u8) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const channels = try arena.alloc(File.Channel, project.channels.items.len);
    for (channels, project.channels.items) |*out, channel| out.* = .{
        .slot = channel.slot,
        .name = channel.name,
        .sample = try shorten(arena, channel.path, folder, home),
        .gain = channel.params.gain,
        .pan = channel.params.pan,
        .pitch = channel.params.pitch,
        .muted = channel.params.muted,
        .insert = channel.insert,
        .color = channel.color,
        .plugin = if (channel.plugin) |plugin| try savePlugin(arena, plugin, folder, home) else null,
    };

    var inserts: std.ArrayList(File.Insert) = .empty;
    for (project.inserts, &project.routes, &project.effects, 0..) |params, *route, *slots, i| {
        const routed = !route.eql(graph.default_routes[i]);
        const count = project.effectCount(i);
        const name = project.insert_names[i].get();
        if (std.meta.eql(params, graph.InsertParams{}) and !routed and count == 0 and name.len == 0) continue;
        const effects = try arena.alloc(File.Effect, count);
        for (effects, slots[0..count]) |*out, *settings| {
            out.* = .{
                .kind = @tagName(settings.kind),
                .enabled = settings.enabled,
            };
            if (settings.plugin) |plugin| out.plugin = try savePlugin(arena, plugin, folder, home);
        }
        try inserts.append(arena, .{
            .index = @intCast(i),
            .name = name,
            .volume = params.volume,
            .pan = params.pan,
            .muted = params.muted,
            .sends = if (routed) route.items() else null,
            .effects = effects,
        });
    }

    const patterns = try arena.alloc(File.FilePattern, project.patterns.items.len);
    for (patterns, project.patterns.items) |*out, *pattern| {
        var parts: std.ArrayList(File.Part) = .empty;
        for (project.channels.items) |channel| {
            const from = pattern.notes[channel.slot].items;
            if (from.len == 0) continue;
            const notes = try arena.alloc(File.Note, from.len);
            for (notes, from) |*saved, note| saved.* = .{
                .tick = note.tick,
                .length = note.length,
                .key = note.key,
                .velocity = note.velocity,
                .pan = note.pan,
                .fine_pitch = note.fine_pitch,
                .one_shot = note.one_shot,
                .muted = note.muted,
            };
            try parts.append(arena, .{ .slot = channel.slot, .notes = notes });
        }
        out.* = .{ .channels = parts.items, .name = pattern.name.get(), .color = pattern.color };
    }

    var muted: std.ArrayList(u8) = .empty;
    for (project.muted_tracks, 0..) |is_muted, track| if (is_muted) try muted.append(arena, @intCast(track));
    var names: std.ArrayList(File.TrackName) = .empty;
    for (&project.track_names, 0..) |*name, track| if (name.len > 0) try names.append(arena, .{ .track = @intCast(track), .name = name.get() });
    const clips = try arena.alloc(File.Clip, project.clips.items.len);
    for (clips, project.clips.items) |*out, clip| out.* = .{
        .pattern = clip.pattern,
        .track = clip.track,
        .start = clip.start,
        .length = clip.length,
        .offset = clip.offset,
        .muted = clip.muted,
        .channel = clip.audio,
        .gain = clip.gain,
        .reverse = clip.reverse,
        .fade_in = clip.fade_in,
        .fade_out = clip.fade_out,
    };

    const file: File = .{
        .toonbank = version,
        .bpm = project.bpm,
        .channels = channels,
        .patterns = patterns,
        .clips = clips,
        .muted_tracks = muted.items,
        .track_names = names.items,
        .mixer = inserts.items,
        .pattern = project.current,
        .mode = project.mode,
        .loop = project.loop,
        .widgets = if (project.widgets) |places| blk: {
            const all = std.enums.values(model.Widget);
            const widgets = try arena.alloc(File.Widget, all.len);
            for (widgets, all) |*out, widget| out.* = .{ .name = @tagName(widget), .open = places.get(widget).open, .at = places.get(widget).at };
            break :blk widgets;
        } else null,
    };
    return std.json.Stringify.valueAlloc(gpa, file, .{ .whitespace = .indent_2 });
}

pub fn decode(gpa: std.mem.Allocator, text: []const u8, folder: []const u8, home: []const u8) !Project {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };
    // The version first, so a newer file is called that and not broken.
    const header = std.json.parseFromSliceLeaky(struct { toonbank: u32 }, arena, text, options) catch
        return error.NotAProject;
    if (header.toonbank > version) return error.NewerVersion;
    const file = std.json.parseFromSliceLeaky(File, arena, text, options) catch return error.BadProject;

    if (!std.math.isFinite(file.bpm)) return error.BadProject;
    if (file.channels.len > graph.max_channels) return error.BadProject;
    if (file.patterns.len == 0 or file.patterns.len > model.max_patterns) return error.BadProject;
    if (file.clips.len > max_clips) return error.BadProject;

    var project: Project = .{ .gpa = gpa, .bpm = std.math.clamp(file.bpm, model.min_bpm, model.max_bpm) };
    errdefer project.deinit();

    var used: [graph.max_channels]bool = @splat(false);
    for (file.channels) |channel| {
        if (channel.slot >= graph.max_channels or used[channel.slot]) return error.BadProject;
        // Names and paths end at their first zero byte everywhere else.
        if (std.mem.findScalar(u8, channel.name, 0) != null) return error.BadProject;
        if (std.mem.findScalar(u8, channel.sample, 0) != null) return error.BadProject;
        used[channel.slot] = true;
        const path = if (channel.plugin != null) "" else try resolve(arena, channel.sample, folder, home);
        const i = try project.addChannel(channel.name, path, null);
        if (channel.plugin) |saved| project.channels.items[i].plugin = try loadPlugin(gpa, arena, saved, folder, home);
        project.channels.items[i].slot = channel.slot;
        project.channels.items[i].params = .{
            .gain = within(channel.gain, 0, 1),
            .pan = within(channel.pan, -1, 1),
            .pitch = within(channel.pitch, -graph.ChannelParams.pitch_range, graph.ChannelParams.pitch_range),
            .muted = channel.muted,
        };
        if (channel.insert >= graph.insert_count) return error.BadProject;
        project.channels.items[i].insert = channel.insert;
        project.channels.items[i].color = channel.color;
    }
    for (file.mixer) |insert| {
        if (insert.index >= graph.insert_count) return error.BadProject;
        project.insert_names[insert.index].set(insert.name);
        project.inserts[insert.index] = .{
            .volume = within(insert.volume, 0, graph.InsertParams.max_volume),
            .pan = within(insert.pan, -1, 1),
            .muted = insert.muted,
        };
        if (insert.effects.len > effect.max_effects) return error.BadProject;
        for (insert.effects, 0..) |saved, k| {
            var settings: effect.Settings = .{ .kind = .plugin, .enabled = saved.enabled };
            if (try own_plugins.fromBuiltin(gpa, saved.kind, saved.values)) |builtin| {
                // A built-in effect of before version 7: one of our own plugins now.
                errdefer gpa.free(builtin.state);
                const plugin = try effect.Plugin.create(gpa, plugin_zig.own_bundle, clap.cidOf(builtin.id), builtin.name);
                plugin.state = builtin.state;
                settings.plugin = plugin;
            } else {
                const kind = std.meta.stringToEnum(effect.Kind, saved.kind) orelse return error.BadProject;
                if (kind != .plugin) return error.BadProject;
                settings.plugin = try loadPlugin(gpa, arena, saved.plugin orelse return error.BadProject, folder, home);
            }
            project.effects[insert.index][k] = settings;
        }
        const sends = insert.sends orelse continue;
        if (sends.len > graph.max_sends or (insert.index == graph.master and sends.len > 0)) return error.BadProject;
        var route: graph.Route = .{};
        for (sends) |send| {
            if (send.target >= graph.insert_count or send.target == insert.index) return error.BadProject;
            for (route.items()) |earlier| if (earlier.target == send.target) return error.BadProject;
            route.sends[route.count] = .{ .target = send.target, .level = within(send.level, 0, graph.InsertParams.max_volume) };
            route.count += 1;
        }
        project.routes[insert.index] = route;
    }
    if (project.mixOrder() == null) return error.BadProject;

    try project.patterns.ensureTotalCapacity(gpa, file.patterns.len);
    const longest = model.max_pattern_bars * bar_ticks;
    for (file.patterns) |from| {
        project.patterns.appendAssumeCapacity(.{});
        const pattern: *Pattern = &project.patterns.items[project.patterns.items.len - 1];
        pattern.name.set(from.name);
        pattern.color = from.color;
        for (from.channels) |part| {
            if (part.slot >= graph.max_channels or !used[part.slot]) return error.BadProject;
            for (part.notes) |note| {
                if (note.key > graph.max_key or note.length == 0) return error.BadProject;
                if (note.tick >= longest or note.length > longest - note.tick) return error.BadProject;
                try pattern.notes[part.slot].append(gpa, .{
                    .tick = note.tick,
                    .length = note.length,
                    .key = note.key,
                    .velocity = within(note.velocity, 0, 1),
                    .pan = within(note.pan, -1, 1),
                    .fine_pitch = within(note.fine_pitch, -100, 100),
                    .one_shot = note.one_shot,
                    .muted = note.muted,
                });
            }
        }
        // Version 1's steps: one-shot notes, in every bar the notes reach.
        const bars = pattern.length();
        for (from.channels) |part| {
            for (part.steps) |s| {
                if (s >= graph.steps_per_bar) return error.BadProject;
                var bar: u32 = 0;
                while (bar < bars) : (bar += bar_ticks) {
                    try pattern.notes[part.slot].append(gpa, .{
                        .tick = bar + @as(u32, s) * graph.step_ticks,
                        .length = graph.step_ticks,
                        .key = graph.root_key,
                        .one_shot = true,
                    });
                }
            }
        }
    }

    const song = model.max_song_bars * bar_ticks;
    for (file.clips) |clip| {
        if (clip.pattern >= project.patterns.items.len or clip.track >= model.max_tracks) return error.BadProject;
        if (clip.length == 0 or clip.start >= song or clip.length > song - clip.start) return error.BadProject;
        if (clip.channel) |slot| if (slot >= graph.max_channels or !used[slot]) return error.BadProject;
        if (!(clip.gain >= 0 and clip.gain <= model.max_clip_gain)) return error.BadProject;
        var added: model.Clip = .{
            .pattern = clip.pattern,
            .track = clip.track,
            .start = clip.start,
            .length = clip.length,
            .muted = clip.muted,
            .audio = clip.channel,
            .gain = if (clip.channel != null) clip.gain else 1,
            .reverse = clip.channel != null and clip.reverse,
            .fade_in = if (clip.channel != null) @min(clip.fade_in, clip.length) else 0,
            .fade_out = if (clip.channel != null) @min(clip.fade_out, clip.length) else 0,
        };
        added.offset = project.wrapOffset(added, clip.offset);
        try project.clips.append(gpa, added);
    }
    for (file.muted_tracks) |track| {
        if (track >= model.max_tracks) return error.BadProject;
        project.muted_tracks[track] = true;
    }
    for (file.track_names) |named| {
        if (named.track >= model.max_tracks) return error.BadProject;
        project.track_names[named.track].set(named.name);
    }
    project.current = @min(file.pattern, project.patterns.items.len - 1);
    project.mode = file.mode;
    if (file.loop) |part| {
        if (part[0] >= part[1] or part[1] > song) return error.BadProject;
        project.loop = part;
    }
    if (file.widgets) |widgets| {
        var places: std.EnumArray(model.Widget, model.WidgetPlace) = .initFill(.{});
        // A widget this version doesn't know is left out.
        for (widgets) |widget| {
            const which = std.meta.stringToEnum(model.Widget, widget.name) orelse continue;
            if (widget.at) |at| for (at) |value| if (!std.math.isFinite(value)) return error.BadProject;
            places.set(which, .{ .open = widget.open, .at = widget.at });
        }
        project.widgets = places;
    }
    return project;
}

/// A plugin as it is saved: where, which, and its state now.
fn savePlugin(arena: std.mem.Allocator, plugin: *effect.Plugin, folder: []const u8, home: []const u8) !File.SavedPlugin {
    const state = try plugin.currentState(arena) orelse &.{};
    const encoder = std.base64.standard.Encoder;
    const text = try arena.alloc(u8, encoder.calcSize(state.len));
    return .{
        .bundle = try shorten(arena, plugin.bundle, folder, home),
        .class = try std.fmt.allocPrint(arena, "{x}", .{&plugin.cid}),
        .name = plugin.name,
        .state = encoder.encode(text, state),
    };
}

/// A plugin as saved, waiting to be made, with its state.
fn loadPlugin(gpa: std.mem.Allocator, arena: std.mem.Allocator, saved: File.SavedPlugin, folder: []const u8, home: []const u8) !*effect.Plugin {
    var cid: [16]u8 = undefined;
    if (saved.class.len != 32) return error.BadProject;
    _ = std.fmt.hexToBytes(&cid, saved.class) catch return error.BadProject;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(saved.state) catch return error.BadProject;
    const state = try gpa.alloc(u8, size);
    errdefer gpa.free(state);
    decoder.decode(state, saved.state) catch return error.BadProject;
    const plugin = try effect.Plugin.create(gpa, try resolve(arena, saved.bundle, folder, home), cid, saved.name);
    plugin.state = state;
    return plugin;
}

/// NaN, which no range holds, becomes the low end.
fn within(value: f32, low: f32, high: f32) f32 {
    return if (std.math.isNan(value)) low else std.math.clamp(value, low, high);
}

/// `path` as a project in `folder` writes it.
fn shorten(arena: std.mem.Allocator, path: []const u8, folder: []const u8, home: []const u8) ![]const u8 {
    if (inside(path, folder)) |rest| return rest;
    if (inside(path, home)) |rest| return std.fmt.allocPrint(arena, "~/{s}", .{rest});
    return path;
}

fn resolve(arena: std.mem.Allocator, path: []const u8, folder: []const u8, home: []const u8) ![]const u8 {
    // Our own plugins are linked in.
    if (effect.isOwnPlugin(path)) return path;
    if (std.mem.startsWith(u8, path, "~/")) return std.fs.path.join(arena, &.{ home, path[2..] });
    if (std.fs.path.isAbsolute(path)) return path;
    return std.fs.path.join(arena, &.{ folder, path });
}

/// What of `path` lies below `folder`.
fn inside(path: []const u8, folder: []const u8) ?[]const u8 {
    const base = std.mem.trimEnd(u8, folder, "/");
    if (base.len == 0 or !std.mem.startsWith(u8, path, base)) return null;
    if (path.len <= base.len + 1 or path[base.len] != '/') return null;
    return path[base.len + 1 ..];
}

const testing = std.testing;

/// A project using everything a file holds.
fn example() !Project {
    const gpa = testing.allocator;
    var project: Project = try .init(gpa);
    errdefer project.deinit();
    project.bpm = 174.5;
    const kick = try project.addChannel("kick", "/home/someone/Samples/kick.wav", null);
    const bass = try project.addChannel("bässline \"808\"", "/home/someone/music/song/sounds/bass.wav", null);
    _ = try project.addChannel("loop", "/srv/loops/loop.wav", null);
    project.removeChannel(kick); // leaves slot 0 free
    project.channels.items[bass - 1].params = .{ .gain = 0.25, .pan = -0.5, .pitch = 7, .muted = true };
    project.channels.items[bass - 1].insert = 3;
    project.inserts[3] = .{ .volume = 0.5, .pan = 0.25, .muted = true };
    project.inserts[0].volume = 1.5;
    _ = project.addSend(4, 3);
    project.routes[4].sends[1].level = 0.25;
    project.removeSend(5, 0); // silent
    const comp = try effect.Plugin.create(gpa, plugin_zig.own_bundle, clap.cidOf(own_plugins.comp.info.id), own_plugins.comp.info.name);
    try testing.expect(project.addPlugin(3, comp));
    project.effects[3][0].enabled = false;
    const fx = try effect.Plugin.create(gpa, "/home/someone/.vst3/Fx.vst3", @splat(0xab), "Fx");
    fx.state = try gpa.dupe(u8, "the plugin's own bytes");
    try testing.expect(project.addPlugin(6, fx));
    const synth = try effect.Plugin.create(gpa, "/home/someone/.vst3/Synth.vst3", @splat(0x5e), "Synth");
    synth.state = try gpa.dupe(u8, "a patch");
    _ = try project.addInstrument(synth);
    _ = project.setStep(0, 0, true);
    _ = project.setStep(0, 15, true);
    try project.addPattern();
    _ = try project.addNote(1, .{ .tick = 4000, .length = 240, .key = 67, .velocity = 0.5, .pan = 0.25, .fine_pitch = -12, .muted = true });
    _ = try project.addClip(.{ .pattern = 1, .track = 3, .start = bar_ticks, .length = 2 * bar_ticks });
    _ = try project.addClip(.{ .pattern = 0, .track = 1, .start = 0, .length = bar_ticks / 2, .offset = bar_ticks / 2, .muted = true, .selected = true });
    // An audio clip, sliced: its offset is into the sample, past the pattern's length.
    _ = try project.addClip(.{ .pattern = 0, .track = 5, .start = bar_ticks, .length = 9000, .offset = 5000, .audio = project.channels.items[bass - 1].slot, .gain = 0.5, .reverse = true, .fade_in = 100, .fade_out = 2000 });
    project.muted_tracks[3] = true;
    project.track_names[1].set("Drums");
    project.loop = .{ bar_ticks, 3 * bar_ticks };
    project.widgets = .initFill(.{});
    project.widgets.?.set(.piano, .{ .open = true, .at = .{ 300, 20, 800, 500 } });
    project.insert_names[4].set("Drum bus");
    project.patterns.items[1].name.set("Chorus");
    project.patterns.items[1].color = 3;
    project.channels.items[0].color = 5;
    project.mode = .song;
    return project;
}

test "a project comes back as it was saved" {
    const gpa = testing.allocator;
    var project = try example();
    defer project.deinit();
    const text = try encode(gpa, &project, "/home/someone/music/song", "/home/someone");
    defer gpa.free(text);
    try testing.expect(std.mem.find(u8, text, "\"sounds/bass.wav\"") != null);
    try testing.expect(std.mem.find(u8, text, "\"/srv/loops/loop.wav\"") != null);
    try testing.expect(std.mem.find(u8, text, "selected") == null);

    var back = try decode(gpa, text, "/home/someone/music/song", "/home/someone");
    defer back.deinit();
    try testing.expect(project.sameContent(&back));
    const plugin = back.effects[6][0].plugin.?;
    try testing.expectEqualStrings("/home/someone/.vst3/Fx.vst3", plugin.bundle);
    try testing.expectEqualStrings("the plugin's own bytes", plugin.state.?);
    const synth_back = back.channels.items[back.channels.items.len - 1].plugin.?;
    try testing.expectEqualStrings("a patch", synth_back.state.?);
    try testing.expectEqualStrings("", back.channels.items[back.channels.items.len - 1].path);
    try testing.expectEqual(1, back.current);
    try testing.expectEqual(project.widgets.?.get(.piano), back.widgets.?.get(.piano));
    try testing.expect(!back.widgets.?.get(.mixer).open);
    try testing.expectEqual(.song, back.mode);
    const audio = back.clips.items[back.clips.items.len - 1];
    try testing.expectEqual(5000, audio.offset);
    try testing.expectEqual(project.channels.items[0].slot, audio.audio.?);

    // Moved along with its folder, the project finds what moved with it.
    var moved = try decode(gpa, text, "/media/stick/song", "/home/other");
    defer moved.deinit();
    try testing.expectEqualStrings("/media/stick/song/sounds/bass.wav", moved.channels.items[0].path);
}

test "saving replaces the file" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(folder);
    const path = try std.fs.path.join(gpa, &.{ folder, "new", "song" ++ extension });
    defer gpa.free(path);
    var project = try example();
    defer project.deinit();
    try save(gpa, testing.io, &project, path, "/home/someone");
    project.bpm = 100;
    try save(gpa, testing.io, &project, path, "/home/someone");
    var back = try load(gpa, testing.io, path, "/home/someone");
    defer back.deinit();
    try testing.expectEqual(100, back.bpm);
}

test "refuses what isn't a sound project" {
    const gpa = testing.allocator;
    const cases = [_]struct { []const u8, anyerror }{
        .{ "RIFF....", error.NotAProject },
        .{ "{\"bpm\": 120}", error.NotAProject },
        .{ "{\"toonbank\": 11}", error.NewerVersion },
        .{ "{\"toonbank\": 9, \"bpm\": 120, \"patterns\": [{}], \"clips\": [{\"pattern\": 0, \"channel\": 3, \"track\": 0, \"start\": 0, \"length\": 1}]}", error.BadProject }, // no such channel
        .{ "{\"toonbank\": 5, \"bpm\": 120, \"patterns\": [{}], \"mixer\": [{\"index\": 1, \"effects\": [{\"kind\": \"fuzz\"}]}]}", error.BadProject },
        .{ "{\"toonbank\": 4, \"bpm\": 120, \"patterns\": [{}], \"mixer\": [{\"index\": 1, \"sends\": [{\"target\": 2}]}, {\"index\": 2, \"sends\": [{\"target\": 1}]}]}", error.BadProject }, // a loop
        .{ "{\"toonbank\": 3, \"bpm\": 120, \"patterns\": [{}], \"mixer\": [{\"index\": 33}]}", error.BadProject },
        .{ "{\"toonbank\": 1, \"bpm\": 120}", error.BadProject }, // no pattern
        .{ "{\"toonbank\": 1, \"bpm\": 120, \"patterns\": [{}], \"channels\": [{\"slot\": 64, \"name\": \"x\", \"sample\": \"x\"}]}", error.BadProject },
        .{ "{\"toonbank\": 1, \"bpm\": 120, \"patterns\": [{}], \"clips\": [{\"pattern\": 1, \"track\": 0, \"start\": 0, \"length\": 1}]}", error.BadProject },
        .{ "{\"toonbank\": 1, \"bpm\": 120, \"patterns\": [{\"channels\": [{\"slot\": 0}]}]}", error.BadProject }, // no such channel
        .{ "{\"toonbank\": 1, \"bpm\": 120, \"patterns\": [{}], \"clips\": [{\"pattern\": 0, \"track\": 0, \"start\": 4294967295, \"length\": 2}]}", error.BadProject },
    };
    for (cases) |case| try testing.expectError(case[1], decode(gpa, case[0], "/", "/home/someone"));
}

test "reads version 1's steps as one-shot notes in every bar" {
    var project = try decode(testing.allocator,
        \\{"toonbank": 1, "bpm": 120, "channels": [{"slot": 0, "name": "x", "sample": "x.wav"}],
        \\ "patterns": [{"channels": [{"slot": 0, "steps": [0, 8],
        \\   "notes": [{"tick": 7000, "length": 100, "key": 64}]}]}]}
    , "/songs", "/home/someone");
    defer project.deinit();
    const notes = project.notes(0);
    try testing.expectEqual(5, notes.len); // the note, and two steps in each of its two bars
    try testing.expect(!notes[0].one_shot and notes[1].one_shot and notes[1].key == graph.root_key);
    try testing.expectEqual(bar_ticks + 8 * graph.step_ticks, notes[4].tick);
}

test "reads version 6's built-in equalizer and compressor as Toony EQ and Toony Comp" {
    const gpa = testing.allocator;
    var project = try decode(gpa,
        \\{"toonbank": 6, "bpm": 120, "patterns": [{}],
        \\ "mixer": [{"index": 3, "effects": [
        \\   {"kind": "eq", "values": [100, 0, 1000, -4.5, 1, 8000, 0]},
        \\   {"kind": "compressor", "enabled": false, "values": [-30]}]}]}
    , "/songs", "/home/someone");
    defer project.deinit();
    const eq = project.effects[3][0].plugin.?;
    try testing.expectEqualStrings(plugin_zig.own_bundle, eq.bundle);
    try testing.expectEqualStrings("Toony EQ", eq.name);
    try testing.expectEqualSlices(u8, &clap.cidOf(own_plugins.eq.info.id), &eq.cid);
    // Its mid gain (id 3) as it was.
    const at = 12 + 3 * 12;
    try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, eq.state.?[at..][0..4], .little));
    try testing.expectEqual(@as(f64, -4.5), @as(f64, @bitCast(std.mem.readInt(u64, eq.state.?[at + 4 ..][0..8], .little))));
    const comp = project.effects[3][1];
    try testing.expect(!comp.enabled and std.mem.eql(u8, comp.plugin.?.name, "Toony Comp"));
    // The values it didn't have take their defaults: a ratio of 4.
    const ratio = 12 + 1 * 12;
    try testing.expectEqual(@as(f64, 4), @as(f64, @bitCast(std.mem.readInt(u64, comp.plugin.?.state.?[ratio + 4 ..][0..8], .little))));
}

test "pulls knob values into their range" {
    var project = try decode(testing.allocator,
        \\{"toonbank": 1, "bpm": 9000, "patterns": [{}],
        \\ "channels": [{"slot": 2, "name": "x", "sample": "x.wav", "gain": 50, "pan": -3}]}
    , "/songs", "/home/someone");
    defer project.deinit();
    try testing.expectEqual(model.max_bpm, project.bpm);
    try testing.expectEqual(1, project.channels.items[0].params.gain);
    try testing.expectEqual(-1, project.channels.items[0].params.pan);
    try testing.expectEqualStrings("/songs/x.wav", project.channels.items[0].path);
}

test "our own plugins' file is kept as it is, not taken as a path" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const own = @import("../plugin/plugin.zig").own_bundle;
    const kept = try shorten(arena.allocator(), own, "/home/someone/Projects", "/home/someone");
    try testing.expectEqualStrings(own, try resolve(arena.allocator(), kept, "/home/someone/Projects", "/home/someone"));
}
