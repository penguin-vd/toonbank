//! JACK output (served by pipewire-jack): two ports fed by the engine.
//!
//! `onProcess` runs on JACK's real-time thread. The other callbacks run on JACK's own threads
//! and only touch atomics.

const std = @import("std");
const c = @import("jack");
const Engine = @import("core").Engine;

pub const Jack = struct {
    client: *c.jack_client_t,
    ports: [2]*c.jack_port_t,
    engine: *Engine,
    sample_rate: std.atomic.Value(u32),
    buffer_size: std.atomic.Value(u32),
    xruns: std.atomic.Value(u32) = .init(0),
    server_gone: std.atomic.Value(bool) = .init(false),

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

        self.* = .{
            .client = client,
            .ports = ports,
            .engine = engine,
            .sample_rate = .init(c.jack_get_sample_rate(client)),
            .buffer_size = .init(c.jack_get_buffer_size(client)),
        };
        engine.setSampleRate(self.sample_rate.load(.monotonic));

        if (c.jack_set_process_callback(client, onProcess, self) != 0 or
            c.jack_set_sample_rate_callback(client, onSampleRate, self) != 0 or
            c.jack_set_buffer_size_callback(client, onBufferSize, self) != 0 or
            c.jack_set_xrun_callback(client, onXrun, self) != 0)
        {
            return error.JackCallbackRegistration;
        }
        c.jack_on_shutdown(client, onShutdown, self);
    }

    pub fn activate(self: *Jack) !void {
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

    /// Percent of each block's time the whole graph takes, as the server measures it.
    pub fn dspLoad(self: *Jack) f32 {
        return c.jack_cpu_load(self.client);
    }

    /// Stops the callbacks and disconnects. The engine is the caller's again afterwards.
    pub fn close(self: *Jack) void {
        _ = c.jack_deactivate(self.client);
        _ = c.jack_client_close(self.client);
        self.* = undefined;
    }

    // Real-time thread: no allocation, locks, I/O or logging, here or in anything it calls.
    fn onProcess(frames: c.jack_nframes_t, arg: ?*anyopaque) callconv(.c) c_int {
        const self: *Jack = @ptrCast(@alignCast(arg.?));
        const left: [*]f32 = @ptrCast(@alignCast(c.jack_port_get_buffer(self.ports[0], frames).?));
        const right: [*]f32 = @ptrCast(@alignCast(c.jack_port_get_buffer(self.ports[1], frames).?));
        self.engine.setSampleRate(self.sample_rate.load(.monotonic));
        self.engine.process(left[0..frames], right[0..frames]);
        return 0;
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
