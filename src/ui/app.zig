//! The window: transport, tempo, playhead and output meter. UI thread. It learns about the
//! engine only through the event queue and changes it only through commands.

const std = @import("std");
const rl = @import("raylib");
const daw = @import("daw");
const Jack = @import("../backend/jack.zig").Jack;
const widgets = @import("widgets.zig");

pub const width = 860;
pub const height = 340;

const ppq = daw.time.ppq;

pub const App = struct {
    gpa: std.mem.Allocator,
    engine: *daw.Engine,
    jack: *Jack,
    sample_name: [:0]const u8,
    bpm: f64,
    loop_beats: u32,

    // The engine's last report.
    playing: bool = false,
    tick: f64 = 0,
    meters: [2]widgets.Meter = .{ .{}, .{} },

    // A drag on the timeline, and the tick it last asked for.
    seeking: bool = false,
    last_seek: u32 = 0,

    /// Takes in everything the audio thread sent since the last frame.
    pub fn poll(self: *App) void {
        var peak: [2]f32 = .{ 0, 0 };
        while (self.engine.events.pop()) |event| switch (event) {
            .status => |status| {
                self.playing = status.playing;
                self.tick = status.tick;
                for (&peak, status.peak) |*p, x| p.* = @max(p.*, x);
            },
            .graph_retired => |graph| self.gpa.destroy(graph),
        };
        const dt = rl.getFrameTime();
        for (&self.meters, peak) |*meter, p| meter.update(p, dt);
    }

    pub fn frame(self: *App) void {
        if (rl.isKeyPressed(.space)) self.toggle();
        if (rl.isKeyPressed(.home)) self.send(.{ .seek = 0 });

        rl.beginDrawing();
        defer rl.endDrawing();
        rl.clearBackground(widgets.background);

        const label: [:0]const u8 = if (self.playing) "Stop" else "Play";
        if (widgets.button(.{ .x = 24, .y = 24, .width = 120, .height = 56 }, label, self.playing)) self.toggle();

        var buffer: [128]u8 = undefined;
        widgets.readout(172, 24, "BPM", format(&buffer, "{d:.2}", .{self.bpm}));

        const total: u32 = @intFromFloat(@max(0, self.tick));
        const beat = total / ppq;
        widgets.readout(340, 24, "BAR : BEAT : TICK", format(&buffer, "{d}:{d}:{d:0>3}", .{
            beat / 4 + 1, beat % 4 + 1, total % ppq,
        }));
        widgets.readout(590, 24, "LOOP", format(&buffer, "{d} beat{s}", .{
            self.loop_beats, if (self.loop_beats == 1) "" else "s",
        }));

        widgets.text(self.sample_name, 24, 104, 20, widgets.dim);
        self.timeline(.{ .x = 24, .y = 134, .width = width - 48, .height = 80 });

        for (self.meters, [_][:0]const u8{ "L", "R" }, 0..) |meter, name, i| {
            const y: f32 = 236 + @as(f32, @floatFromInt(i)) * 26;
            widgets.text(name, 24, @intFromFloat(y + 1), 18, widgets.dim);
            meter.draw(.{ .x = 48, .y = y, .width = width - 72, .height = 18 });
        }
        // Clicking either meter clears the clip lights.
        if (widgets.clicked(.{ .x = 48, .y = 236, .width = width - 72, .height = 44 })) {
            for (&self.meters) |*meter| meter.clipped = false;
        }

        if (self.jack.server_gone.load(.monotonic)) {
            widgets.text("Audio server shut down: restart the DAW", 24, 308, 18, widgets.alert);
        } else {
            widgets.text(format(&buffer, "JACK  {d} Hz  {d} frames  {d} xruns", .{
                self.jack.sample_rate.load(.monotonic),
                self.jack.buffer_size.load(.monotonic),
                self.jack.xruns.load(.monotonic),
            }), 24, 308, 18, widgets.dim);
            widgets.text("Space: play/stop   click timeline: seek", width - 372, 308, 18, widgets.dim);
        }
    }

    /// Beat grid with the playhead; click or drag to seek.
    fn timeline(self: *App, area: rl.Rectangle) void {
        rl.drawRectangleRec(area, widgets.panel);
        const loop_ticks: f32 = @floatFromInt(self.loop_beats * ppq);

        // With many beats, mark only the bars.
        const step: u32 = if (self.loop_beats <= 64) 1 else 4 * ((self.loop_beats + 255) / 256);
        var beat: u32 = 0;
        while (beat < self.loop_beats) : (beat += step) {
            const x = area.x + area.width * @as(f32, @floatFromInt(beat)) / @as(f32, @floatFromInt(self.loop_beats));
            const bar = beat % 4 == 0;
            rl.drawRectangleRec(
                .{ .x = x, .y = area.y, .width = if (bar) 2 else 1, .height = area.height },
                if (bar) widgets.grid_bar else widgets.grid_beat,
            );
        }

        const head = area.x + area.width * @as(f32, @floatCast(self.tick)) / loop_ticks;
        rl.drawRectangleRec(.{ .x = head - 1, .y = area.y - 4, .width = 3, .height = area.height + 8 }, widgets.accent);

        const mouse = rl.getMousePosition();
        if (rl.isMouseButtonPressed(.left) and rl.checkCollisionPointRec(mouse, area)) self.seeking = true;
        if (!rl.isMouseButtonDown(.left)) self.seeking = false;
        if (self.seeking) {
            const part = std.math.clamp((mouse.x - area.x) / area.width, 0, 1);
            const tick: u32 = @intFromFloat(@min(part * loop_ticks, loop_ticks - 1));
            // Only when it moves: holding still mustn't pin the playhead while playing.
            if (rl.isMouseButtonPressed(.left) or tick != self.last_seek) {
                self.last_seek = tick;
                self.send(.{ .seek = tick });
            }
        }
    }

    fn toggle(self: *App) void {
        self.send(if (self.playing) .stop else .play);
    }

    fn send(self: *App, command: daw.messages.Command) void {
        // Only full if the audio thread has stopped taking commands; then there's nothing to do.
        if (!self.engine.commands.push(command)) std.log.warn("command queue full", .{});
    }
};

fn format(buffer: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, fmt, args, 0) catch "…";
}
