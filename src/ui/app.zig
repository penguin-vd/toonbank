//! The window. UI thread: it owns the project, learns about the engine only through the event
//! queue and changes it only through commands. No audio device here, so the probe can run it.

const std = @import("std");
const rl = @import("raylib");
const daw = @import("daw");
const widgets = @import("widgets.zig");
const input = @import("input.zig");
const layout_zig = @import("layout.zig");
const rack = @import("rack.zig");
const Browser = @import("browser.zig").Browser;

const Layout = layout_zig.Layout;
const Project = daw.project.Project;
const Loader = daw.loader.Loader;
const ChannelParams = daw.graph.ChannelParams;
const ppq = daw.time.ppq;

/// What the backend says about itself, for the status bar.
pub const Audio = struct {
    sample_rate: u32,
    buffer_size: u32,
    xruns: u32,
    gone: bool,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    engine: *daw.Engine,
    project: *Project,
    loader: Loader,
    browser: Browser,
    ui: input.Ui = .{},
    audio: ?Audio = null,

    // The engine's last report.
    playing: bool = false,
    tick: f64 = 0,
    meters: [2]widgets.Meter = .{ .{}, .{} },

    /// The project changed in a way that needs a new graph.
    dirty: bool = true,
    /// A slot to audition once the engine has the graph that holds its sample.
    pending_trigger: ?u8 = null,

    selected: ?usize = null,
    rack_scroll: f32 = 0,

    /// Something that went wrong, shown for a while.
    message_buffer: [256]u8 = undefined,
    message_len: usize = 0,
    message_seconds: f32 = 0,

    /// `browse` is the folder the browser opens in.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, engine: *daw.Engine, project: *Project, browse: []const u8) !App {
        return .{
            .gpa = gpa,
            .engine = engine,
            .project = project,
            .loader = .{ .gpa = gpa, .io = io },
            .browser = try .init(gpa, io, browse),
        };
    }

    /// Leaves the engine's graphs alone: stop the backend, then `Engine.releaseGraphs`.
    pub fn deinit(self: *App) void {
        self.loader.deinit();
        self.browser.deinit();
        self.* = undefined;
    }

    /// One frame: takes in what happened, handles the input, draws, and sends what changed.
    /// Call between raylib's begin and end of drawing.
    pub fn frame(self: *App, in: input.Input, width: f32, height: f32) void {
        const layout: Layout = .{ .width = width, .height = height };
        self.ui.begin(in);
        self.takeEvents();
        self.takeLoads();
        self.keys();

        rl.clearBackground(widgets.background);
        rack.frame(self, layout);
        const action = self.browser.frame(&self.ui, layout);
        self.browserAction(action, layout);
        self.toolbar(layout);
        self.statusBar(layout);
        if (self.browser.draggedName()) |name| {
            const mouse = self.ui.input.mouse;
            const label_width: f32 = @floatFromInt(rl.measureText(name, 10) + 16);
            rl.drawRectangleRounded(.{ .x = mouse.x + 10, .y = mouse.y + 6, .width = label_width, .height = 22 }, 0.3, 4, widgets.hover);
            widgets.text(name, mouse.x + 18, mouse.y + 12, 10, widgets.bright);
        }

        self.flush();
        self.ui.end();
    }

    /// Changes a channel's knobs without a new graph.
    pub fn setParams(self: *App, index: usize, params: ChannelParams) void {
        const channel = &self.project.channels.items[index];
        channel.params = params;
        self.sendOrRebuild(.{ .set_params = .{ .slot = channel.slot, .params = params } });
    }

    pub fn selectAndAudition(self: *App, index: usize) void {
        self.selected = index;
        self.pending_trigger = self.project.channels.items[index].slot;
    }

    fn takeEvents(self: *App) void {
        var peak: [2]f32 = .{ 0, 0 };
        while (self.engine.events.pop()) |event| switch (event) {
            .status => |status| {
                self.playing = status.playing;
                self.tick = status.tick;
                for (&peak, status.peak) |*p, x| p.* = @max(p.*, x);
            },
            .graph_retired => |graph| graph.destroy(self.gpa),
        };
        for (&self.meters, peak) |*meter, p| meter.update(p, self.ui.input.dt);
    }

    fn takeLoads(self: *App) void {
        self.message_seconds -= self.ui.input.dt;
        while (self.loader.poll()) |result| {
            defer self.gpa.free(result.path);
            const file = std.fs.path.basename(result.path);
            const sample = result.sample catch |err| {
                self.fail("can't load {s}: {s}", .{ file, @errorName(err) });
                continue;
            };
            defer sample.release(self.gpa);
            self.use(std.fs.path.stem(file), sample, result.purpose) catch |err| {
                self.fail("can't use {s}: {s}", .{ file, @errorName(err) });
            };
        }
    }

    fn use(self: *App, name: []const u8, sample: *daw.sample.Shared, purpose: daw.loader.Purpose) !void {
        switch (purpose) {
            .preview => {
                self.project.setPreview(sample);
                self.pending_trigger = daw.graph.preview_slot;
            },
            .add => self.selected = try self.project.addChannel(name, sample),
            .replace => |slot| {
                // The channel may be gone by the time its sample has decoded.
                const index = for (self.project.channels.items, 0..) |channel, i| {
                    if (channel.slot == slot) break i;
                } else return;
                try self.project.setSample(index, name, sample);
                self.selectAndAudition(index);
            },
        }
        self.dirty = true;
    }

    fn keys(self: *App) void {
        const in = self.ui.input;
        if (in.space) self.togglePlay();
        if (in.home) self.send(.{ .seek = 0 });
        if (in.delete) if (self.selected) |index| {
            self.project.removeChannel(index);
            self.selected = null;
            self.dirty = true;
        };
    }

    fn browserAction(self: *App, action: @import("browser.zig").Action, layout: Layout) void {
        const path, const purpose: daw.loader.Purpose = switch (action) {
            .none => return,
            .preview => |path| .{ path, .preview },
            .add => |path| .{ path, .add },
            .drop => |path| blk: {
                if (!self.ui.over(layout.rows())) return;
                for (self.project.channels.items, 0..) |channel, i| {
                    if (self.ui.over(layout.row(i, self.rack_scroll))) break :blk .{ path, .{ .replace = channel.slot } };
                }
                break :blk .{ path, .add };
            },
        };
        self.loader.request(path, purpose) catch |err| self.fail("can't load: {s}", .{@errorName(err)});
    }

    fn toolbar(self: *App, layout: Layout) void {
        const ui = &self.ui;
        rl.drawRectangleRec(layout.toolbar(), widgets.background);

        const play = layout.play();
        if (ui.clicked(play)) self.togglePlay();
        widgets.button(play, if (self.playing) "Stop" else "Play", 20, self.playing, ui.over(play));
        if (ui.over(play)) ui.hint("Space: play or stop", .{});

        const tempo = layout.tempo();
        if (ui.drag(.{ .kind = .bpm }, tempo, self.project.bpm, .{
            .min = daw.project.min_bpm,
            .max = daw.project.max_bpm,
            .default = 120,
            .per_pixel = 0.5,
            .per_notch = 1,
            .step = 1,
        })) |bpm| {
            self.project.bpm = bpm;
            self.sendOrRebuild(.{ .set_tempo = bpm });
        }
        if (ui.over(tempo) or ui.active.kind == .bpm) {
            rl.drawRectangleRounded(tempo, 0.2, 4, widgets.panel);
            ui.hint("Tempo: drag or scroll, double click for 120", .{});
        }
        var buffer: [64]u8 = undefined;
        widgets.readout(tempo.x + 8, 14, "BPM", widgets.format(&buffer, "{d:.2}", .{self.project.bpm}));

        const total: u32 = @intFromFloat(@max(0, self.tick));
        const beat = total / ppq;
        widgets.readout(Layout.position_x, 14, "BAR : BEAT : TICK", widgets.format(&buffer, "{d}:{d}:{d:0>3}", .{
            beat / 4 + 1, beat % 4 + 1, total % ppq,
        }));

        self.patterns(layout);

        for (&self.meters, 0..) |*meter, i| {
            meter.draw(layout.meter(i));
            // Clicking either meter clears both clip lights.
            if (ui.clicked(layout.meter(i))) for (&self.meters) |*m| {
                m.clipped = false;
            };
            if (ui.over(layout.meter(i))) ui.hint("Output level: click to clear the clip lights", .{});
        }
    }

    fn patterns(self: *App, layout: Layout) void {
        const ui = &self.ui;
        const project = self.project;
        const previous = layout.patternPrevious();
        const next = layout.patternNext();
        const add = layout.patternAdd();
        const before = project.current;
        if (ui.clicked(previous) and project.current > 0) project.current -= 1;
        if (ui.clicked(next) and project.current + 1 < project.patterns.items.len) project.current += 1;
        if (ui.over(layout.patternName()) and ui.input.wheel != 0) {
            if (ui.input.wheel > 0 and project.current > 0) project.current -= 1;
            if (ui.input.wheel < 0 and project.current + 1 < project.patterns.items.len) project.current += 1;
        }
        if (ui.clicked(add)) project.addPattern() catch |err| self.fail("can't add a pattern: {s}", .{@errorName(err)});
        if (project.current != before) self.dirty = true;

        widgets.text("PATTERN", previous.x, 10, 10, widgets.dim);
        widgets.button(previous, "<", 20, false, ui.over(previous));
        widgets.button(next, ">", 20, false, ui.over(next));
        widgets.button(add, "+", 20, false, ui.over(add));
        var buffer: [48]u8 = undefined;
        widgets.button(layout.patternName(), widgets.format(&buffer, "{d} of {d}", .{
            project.current + 1, project.patterns.items.len,
        }), 20, false, false);
        if (ui.over(add)) ui.hint("New empty pattern", .{});
    }

    fn statusBar(self: *App, layout: Layout) void {
        const bar = layout.status();
        rl.drawRectangleRec(bar, widgets.panel_dark);
        var buffer: [256]u8 = undefined;

        var right = bar.width - 10;
        if (self.audio) |audio| {
            const state = if (audio.gone)
                "Audio server shut down: restart the DAW"
            else
                widgets.format(&buffer, "JACK  {d} Hz  {d} frames  {d} xruns", .{
                    audio.sample_rate, audio.buffer_size, audio.xruns,
                });
            right -= @floatFromInt(rl.measureText(state, 10));
            widgets.text(state, right, bar.y + 8, 10, if (audio.gone) widgets.alert else widgets.dim);
        }

        widgets.beginClip(.{ .x = 0, .y = bar.y, .width = right - 20, .height = bar.height });
        defer widgets.endClip();
        if (self.message_seconds > 0) {
            const message = widgets.format(&buffer, "{s}", .{self.message_buffer[0..self.message_len]});
            widgets.text(message, 10, bar.y + 8, 10, widgets.alert);
        } else if (self.ui.hint_len > 0) {
            const hint = widgets.format(&buffer, "{s}", .{self.ui.hint_buffer[0..self.ui.hint_len]});
            widgets.text(hint, 10, bar.y + 8, 10, widgets.bright);
        } else if (self.loader.busy()) {
            widgets.text("Loading...", 10, bar.y + 8, 10, widgets.dim);
        }
    }

    /// Sends the graph if the project needs one, then any audition waiting for it.
    fn flush(self: *App) void {
        if (self.dirty) {
            const graph = self.project.compile(self.gpa) catch |err| {
                self.fail("can't update the audio: {s}", .{@errorName(err)});
                return;
            };
            // A full queue means the audio thread is behind: try again next frame.
            if (!self.engine.commands.push(.{ .set_graph = graph })) return graph.destroy(self.gpa);
            self.dirty = false;
        }
        if (self.pending_trigger) |slot| {
            if (self.engine.commands.push(.{ .trigger = slot })) self.pending_trigger = null;
        }
    }

    fn togglePlay(self: *App) void {
        self.send(if (self.playing) .stop else .play);
    }

    fn send(self: *App, command: daw.messages.Command) void {
        // Only full if the audio thread has stopped taking commands.
        if (!self.engine.commands.push(command)) self.fail("the audio engine isn't responding", .{});
    }

    /// For a change the next graph carries too.
    fn sendOrRebuild(self: *App, command: daw.messages.Command) void {
        if (!self.engine.commands.push(command)) self.dirty = true;
    }

    pub fn fail(self: *App, comptime fmt: []const u8, args: anytype) void {
        const message = widgets.format(&self.message_buffer, fmt, args);
        self.message_len = message.len;
        self.message_seconds = 6;
        std.log.warn("{s}", .{message});
    }
};
