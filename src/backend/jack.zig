//! JACK (served by pipewire-jack): two output ports fed by the engine, and a MIDI input from
//! controllers that the engine plays.
//!
//! `onProcess` runs on JACK's real-time thread. The other callbacks run on JACK's own threads
//! and only touch atomics.

const std = @import("std");
const c = @import("jack");
const core = @import("core");
const Engine = core.Engine;
const midi = core.midi;

pub const Jack = struct {
    client: *c.jack_client_t,
    ports: [2]*c.jack_port_t,
    midi_in: *c.jack_port_t,
    engine: *Engine,
    /// The block's controller messages; the audio thread's.
    midi_events: [midi.max_events]midi.Event = undefined,
    /// A port came or went, so `connectMidi` may have something to do. Starts set.
    ports_changed: std.atomic.Value(bool) = .init(true),
    sample_rate: std.atomic.Value(u32),
    buffer_size: std.atomic.Value(u32),
    xruns: std.atomic.Value(u32) = .init(0),
    server_gone: std.atomic.Value(bool) = .init(false),
    /// Real-time threads that run plugins and inserts beside the process callback.
    workers: core.Workers = .{},
    worker_threads: [core.workers.max_threads]c.jack_native_thread_t = undefined,
    worker_count: usize = 0,

    /// Opens a client and its ports; no callbacks run before `activate`. JACK keeps `self`'s
    /// address, so it must not move until `close`.
    pub fn open(self: *Jack, engine: *Engine, name: [*:0]const u8) !void {
        var status: c.jack_status_t = 0;
        const client = c.jack_client_open(name, c.JackNoStartServer, &status) orelse
            return error.JackUnavailable;
        errdefer _ = c.jack_client_close(client);

        var ports: [2]*c.jack_port_t = undefined;
        for (&ports, [_][*:0]const u8{ "out_L", "out_R" }) |*port, port_name| {
            port.* = c.jack_port_register(
                client,
                port_name,
                c.JACK_DEFAULT_AUDIO_TYPE,
                c.JackPortIsOutput | c.JackPortIsTerminal,
                0,
            ) orelse return error.JackPortRegistration;
        }
        const midi_in = c.jack_port_register(client, "midi_in", c.JACK_DEFAULT_MIDI_TYPE, c.JackPortIsInput, 0) orelse
            return error.JackPortRegistration;

        self.* = .{
            .client = client,
            .ports = ports,
            .midi_in = midi_in,
            .engine = engine,
            .sample_rate = .init(c.jack_get_sample_rate(client)),
            .buffer_size = .init(c.jack_get_buffer_size(client)),
        };
        engine.setSampleRate(self.sample_rate.load(.monotonic));

        if (c.jack_set_process_callback(client, onProcess, self) != 0 or
            c.jack_set_sample_rate_callback(client, onSampleRate, self) != 0 or
            c.jack_set_buffer_size_callback(client, onBufferSize, self) != 0 or
            c.jack_set_xrun_callback(client, onXrun, self) != 0 or
            c.jack_set_port_registration_callback(client, onPortRegistration, self) != 0)
        {
            return error.JackCallbackRegistration;
        }
        c.jack_on_shutdown(client, onShutdown, self);
    }

    /// `threads` helper threads run plugins and inserts beside the process callback.
    pub fn activate(self: *Jack, threads: usize) !void {
        self.startWorkers(threads);
        if (c.jack_activate(self.client) != 0) return error.JackActivate;
    }

    /// Connects the outputs to the first two physical playback ports; PipeWire lists the default
    /// sink's first. Call after `activate`. Returns how many got connected.
    pub fn connectToPlayback(self: *Jack) u32 {
        const found = c.jack_get_ports(
            self.client,
            null,
            c.JACK_DEFAULT_AUDIO_TYPE,
            c.JackPortIsPhysical | c.JackPortIsInput,
        ) orelse return 0;
        defer c.jack_free(@ptrCast(found));

        var connected: u32 = 0;
        for (self.ports, 0..) |port, i| {
            const target = found[i] orelse break;
            if (c.jack_connect(self.client, c.jack_port_name(port), target) == 0) {
                connected += 1;
                std.log.info("connected {s} -> {s}", .{ c.jack_port_name(port), target });
            }
        }
        return connected;
    }

    /// Connects the MIDI input to every device's output that `filter` (the config's `midi`)
    /// asks for, and lets go of the others, if a port came or went since the last time or
    /// `refreshMidi` was called; `devices` gets the devices there are. UI thread, after
    /// `activate`; call it every frame, so a device plugged in later gets connected too.
    pub fn connectMidi(self: *Jack, filter: ?[]const []const u8, devices: *midi.Devices) void {
        if (!self.ports_changed.swap(false, .monotonic)) return;
        const own = c.jack_port_name(self.midi_in);
        if (c.jack_port_get_connections(self.midi_in)) |connected| {
            defer c.jack_free(@ptrCast(connected));
            var i: usize = 0;
            while (connected[i]) |source| : (i += 1) {
                if (core.config.wantsMidi(filter, std.mem.span(source))) continue;
                // What the user connected by hand from a program is theirs.
                const port = c.jack_port_by_name(self.client, source) orelse continue;
                if (c.jack_port_flags(port) & c.JackPortIsPhysical == 0) continue;
                if (c.jack_disconnect(self.client, source, own) == 0) std.log.info("disconnected {s}", .{source});
            }
        }
        devices.count = 0;
        const found = c.jack_get_ports(
            self.client,
            null,
            c.JACK_DEFAULT_MIDI_TYPE,
            c.JackPortIsPhysical | c.JackPortIsOutput,
        ) orelse return;
        defer c.jack_free(@ptrCast(found));

        var i: usize = 0;
        while (found[i]) |source| : (i += 1) {
            const name = std.mem.span(source);
            devices.add(name);
            if (!core.config.wantsMidi(filter, name)) continue;
            // Already connected says EEXIST, and isn't news.
            if (c.jack_connect(self.client, source, own) == 0) std.log.info("connected {s} -> {s}", .{ name, own });
        }
    }

    /// Makes the next `connectMidi` look again, for a filter that changed.
    pub fn refreshMidi(self: *Jack) void {
        self.ports_changed.store(true, .monotonic);
    }

    /// Percent of each block's time the whole graph takes, as the server measures it.
    pub fn dspLoad(self: *Jack) f32 {
        return c.jack_cpu_load(self.client);
    }

    /// Stops the callbacks and disconnects. The engine is the caller's again afterwards.
    pub fn close(self: *Jack) void {
        _ = c.jack_deactivate(self.client);
        self.engine.workers = null;
        self.workers.stop();
        for (self.worker_threads[0..self.worker_count]) |thread| _ = c.jack_client_stop_thread(self.client, thread);
        _ = c.jack_client_close(self.client);
        self.* = undefined;
    }

    /// Starts `n` workers at just under the process callback's priority, real-time when JACK
    /// is; the engine uses those that started.
    fn startWorkers(self: *Jack, n: usize) void {
        const realtime = c.jack_is_realtime(self.client);
        const priority = @max(1, c.jack_client_real_time_priority(self.client) - 1);
        for (0..@min(n, core.workers.max_threads)) |_| {
            var thread: c.jack_native_thread_t = undefined;
            if (c.jack_client_create_thread(self.client, &thread, priority, realtime, workerMain, &self.workers) != 0) {
                std.log.warn("can't start more than {d} audio worker threads", .{self.worker_count});
                break;
            }
            self.worker_threads[self.worker_count] = thread;
            self.worker_count += 1;
        }
        if (self.worker_count > 0) self.engine.workers = &self.workers;
    }

    fn workerMain(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
        const workers: *core.Workers = @ptrCast(@alignCast(arg.?));
        workers.loop();
        return null;
    }

    // Real-time thread: no allocation, locks, I/O or logging, here or in anything it calls.
    fn onProcess(frames: c.jack_nframes_t, arg: ?*anyopaque) callconv(.c) c_int {
        const self: *Jack = @ptrCast(@alignCast(arg.?));
        const left: [*]f32 = @ptrCast(@alignCast(c.jack_port_get_buffer(self.ports[0], frames).?));
        const right: [*]f32 = @ptrCast(@alignCast(c.jack_port_get_buffer(self.ports[1], frames).?));
        self.engine.setSampleRate(self.sample_rate.load(.monotonic));
        self.engine.processMidi(left[0..frames], right[0..frames], self.readMidi(frames));
        return 0;
    }

    /// The messages the engine plays in this block, in order; JACK sorts them by time.
    fn readMidi(self: *Jack, frames: c.jack_nframes_t) []const midi.Event {
        const buffer = c.jack_port_get_buffer(self.midi_in, frames) orelse return &.{};
        const count = c.jack_midi_get_event_count(buffer);
        var n: usize = 0;
        for (0..count) |i| {
            if (n == self.midi_events.len) break;
            var event: c.jack_midi_event_t = undefined;
            if (c.jack_midi_event_get(&event, buffer, @intCast(i)) != 0) continue;
            const message = midi.parse(event.buffer[0..event.size]) orelse continue;
            self.midi_events[n] = .{ .frame = @min(event.time, frames -| 1), .message = message };
            n += 1;
        }
        return self.midi_events[0..n];
    }

    fn onPortRegistration(port: c.jack_port_id_t, registered: c_int, arg: ?*anyopaque) callconv(.c) void {
        _ = port;
        _ = registered;
        const self: *Jack = @ptrCast(@alignCast(arg.?));
        self.ports_changed.store(true, .monotonic);
    }

    fn onSampleRate(rate: c.jack_nframes_t, arg: ?*anyopaque) callconv(.c) c_int {
        const self: *Jack = @ptrCast(@alignCast(arg.?));
        self.sample_rate.store(rate, .monotonic);
        return 0;
    }

    fn onBufferSize(frames: c.jack_nframes_t, arg: ?*anyopaque) callconv(.c) c_int {
        const self: *Jack = @ptrCast(@alignCast(arg.?));
        self.buffer_size.store(frames, .monotonic);
        return 0;
    }

    fn onXrun(arg: ?*anyopaque) callconv(.c) c_int {
        const self: *Jack = @ptrCast(@alignCast(arg.?));
        _ = self.xruns.fetchAdd(1, .monotonic);
        return 0;
    }

    fn onShutdown(arg: ?*anyopaque) callconv(.c) void {
        const self: *Jack = @ptrCast(@alignCast(arg.?));
        self.server_gone.store(true, .monotonic);
    }
};
