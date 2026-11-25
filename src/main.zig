const std = @import("std");
const rl = @import("raylib");
const daw = @import("daw");
const Jack = @import("backend/jack.zig").Jack;
const ui = @import("ui/app.zig");

const usage =
    \\usage: daw <sample.wav> [options]
    \\
    \\  --bpm <tempo>    tempo, 10 to 522 (default 120)
    \\  --beats <n>      loop length in beats (default: the sample, rounded to whole beats)
    \\  --play           start playing right away
    \\  --no-connect     don't connect to the system playback ports
    \\
;

const Options = struct {
    path: []const u8,
    bpm: f64 = 120,
    beats: ?u32 = null,
    play: bool = false,
    connect: bool = true,

    fn parse(args: *std.process.Args.Iterator) !Options {
        var path: ?[]const u8 = null;
        var options: Options = .{ .path = undefined };
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--bpm")) {
                options.bpm = try std.fmt.parseFloat(f64, args.next() orelse return error.MissingValue);
            } else if (std.mem.eql(u8, arg, "--beats")) {
                options.beats = try std.fmt.parseInt(u32, args.next() orelse return error.MissingValue, 10);
            } else if (std.mem.eql(u8, arg, "--play")) {
                options.play = true;
            } else if (std.mem.eql(u8, arg, "--no-connect")) {
                options.connect = false;
            } else if (std.mem.startsWith(u8, arg, "--") or path != null) {
                return error.UnknownArgument;
            } else path = arg;
        }
        options.path = path orelse return error.NoSample;
        if (!(options.bpm >= daw.project.min_bpm and options.bpm <= daw.project.max_bpm)) return error.TempoOutOfRange;
        if (options.beats) |n| if (n < 1 or n > daw.project.max_loop_beats) return error.LoopOutOfRange;
        return options;
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    _ = args.skip();
    const options = Options.parse(&args) catch |err| {
        std.debug.print("daw: {s}\n\n{s}", .{ @errorName(err), usage });
        std.process.exit(2);
    };

    var sample = daw.sample.loadWav(gpa, init.io, options.path) catch |err| {
        std.debug.print("daw: can't load {s}: {s}\n", .{ options.path, @errorName(err) });
        std.process.exit(1);
    };
    defer sample.deinit(gpa);

    const project: daw.project.Project = .{
        .bpm = options.bpm,
        .loop_beats = options.beats orelse daw.project.defaultLoopBeats(sample.seconds(), options.bpm),
        .sample = &sample,
    };
    std.log.info("{s}: {d} Hz, {d} channel(s), {d:.2} s, loops every {d} beat(s) at {d} BPM", .{
        options.path, sample.sample_rate, sample.channels, sample.seconds(), project.loop_beats, project.bpm,
    });

    // Teardown runs bottom-up: JACK stops first, then the engine's graphs go, then the sample.
    const engine = try gpa.create(daw.Engine);
    defer gpa.destroy(engine);
    engine.* = .init(48000);
    defer engine.releaseGraphs(gpa);

    var jack: Jack = undefined;
    jack.open(engine, "daw") catch |err| {
        std.debug.print("daw: can't open a JACK client ({s}); is PipeWire running?\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer jack.close();

    {
        const graph = try project.compile(gpa);
        // Nothing consumes the queue yet and it is empty, so this fits.
        std.debug.assert(engine.commands.push(.{ .set_graph = graph }));
    }
    if (options.play) std.debug.assert(engine.commands.push(.play));

    try jack.activate();
    if (options.connect and jack.connectToPlayback() < 2) {
        std.log.warn("couldn't connect both outputs to playback ports; connect them by hand", .{});
    }

    rl.setTraceLogLevel(.warning);
    rl.initWindow(ui.width, ui.height, "daw");
    if (!rl.isWindowReady()) return error.NoWindow;
    defer rl.closeWindow();
    rl.setTargetFPS(60);

    const name = try init.arena.allocator().dupeSentinel(u8, std.fs.path.basename(options.path), 0);
    var app: ui.App = .{
        .gpa = gpa,
        .engine = engine,
        .jack = &jack,
        .sample_name = name,
        .bpm = project.bpm,
        .loop_beats = project.loop_beats,
    };
    while (!rl.windowShouldClose()) {
        app.poll();
        app.frame();
    }
}
