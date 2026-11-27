const std = @import("std");
const rl = @import("raylib");
const core = @import("core");
const Jack = @import("backend/jack.zig").Jack;
const App = @import("ui/app.zig").App;
const Source = @import("ui/views/browser.zig").Source;
const Input = @import("ui/input.zig").Input;
const Fonts = @import("ui/text.zig").Fonts;
const theme = @import("ui/theme.zig");
const text = @import("ui/text.zig");

/// Only matters where the driver ignores V-sync: above any monitor here, so it never fights it.
const frame_cap = 360;

const usage =
    \\usage: toonbank [project.toonbank] [sample.wav ...] [options]
    \\
    \\Each sample becomes a channel in the rack. The browser's folders are set in
    \\~/.config/toonbank/config.json.
    \\
    \\  --bpm <tempo>    tempo, 10 to 522 (default 120, or the project's)
    \\  --library <dir>  a folder for the browser, instead of the config file's; repeatable
    \\  --plugins <dir>  a folder of VST 3 and VST 2 plugins, instead of the usual ones; repeatable
    \\  --play           start playing right away
    \\  --no-connect     don't connect to the system playback ports or MIDI devices
    \\  --help           print this
    \\
    \\toonbank project.toonbank --render out.wav [options]
    \\
    \\Renders the project to a WAV file without a window or a sound card, and reports its
    \\level and how long the blocks and each plugin took.
    \\
    \\  --song, --pattern     what to render (default: the project's mode)
    \\  --format 16|24|float  the samples (default 24)
    \\  --cut                 stop at the end instead of ringing out
    \\  --block <frames>      the block size to time, 1 to 4096 (default 256)
    \\  --threads <n>         helper threads for the plugins (default: the config's, else a core
    \\                        each but one)
    \\
;

const Options = struct {
    project: ?[]const u8 = null,
    samples: std.ArrayList([]const u8) = .empty,
    bpm: ?f64 = null,
    library: std.ArrayList([]const u8) = .empty,
    plugins: std.ArrayList([]const u8) = .empty,
    play: bool = false,
    connect: bool = true,
    help: bool = false,
    /// Render to this file and quit.
    render: ?[]const u8 = null,
    mode: ?core.project.Mode = null,
    format: core.wav_writer.Format = .pcm24,
    ring_out: bool = true,
    block: usize = 256,
    threads: ?usize = null,

    fn parse(arena: std.mem.Allocator, args: *std.process.Args.Iterator) !Options {
        var options: Options = .{};
        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--bpm")) {
                options.bpm = try std.fmt.parseFloat(f64, args.next() orelse return error.MissingValue);
            } else if (std.mem.eql(u8, arg, "--library")) {
                try options.library.append(arena, args.next() orelse return error.MissingValue);
            } else if (std.mem.eql(u8, arg, "--plugins")) {
                try options.plugins.append(arena, args.next() orelse return error.MissingValue);
            } else if (std.mem.eql(u8, arg, "--play")) {
                options.play = true;
            } else if (std.mem.eql(u8, arg, "--no-connect")) {
                options.connect = false;
            } else if (std.mem.eql(u8, arg, "--render")) {
                options.render = args.next() orelse return error.MissingValue;
            } else if (std.mem.eql(u8, arg, "--song") or std.mem.eql(u8, arg, "--pattern")) {
                options.mode = if (arg[2] == 's') .song else .pattern;
            } else if (std.mem.eql(u8, arg, "--format")) {
                const value = args.next() orelse return error.MissingValue;
                options.format = if (std.mem.eql(u8, value, "16")) .pcm16 else if (std.mem.eql(u8, value, "24")) .pcm24 else if (std.mem.eql(u8, value, "float")) .float32 else return error.UnknownFormat;
            } else if (std.mem.eql(u8, arg, "--cut")) {
                options.ring_out = false;
            } else if (std.mem.eql(u8, arg, "--threads")) {
                options.threads = try std.fmt.parseInt(usize, args.next() orelse return error.MissingValue, 10);
            } else if (std.mem.eql(u8, arg, "--block")) {
                options.block = try std.fmt.parseInt(usize, args.next() orelse return error.MissingValue, 10);
                if (options.block == 0 or options.block > core.offline.Export.max_block) return error.BadBlockSize;
            } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                options.help = true;
            } else if (std.mem.startsWith(u8, arg, "--")) {
                return error.UnknownArgument;
            } else if (std.mem.endsWith(u8, arg, core.project_file.extension)) {
                if (options.project != null) return error.MoreThanOneProject;
                options.project = arg;
            } else try options.samples.append(arena, arg);
        }
        if (options.bpm) |bpm| {
            if (!(bpm >= core.project.min_bpm and bpm <= core.project.max_bpm)) return error.TempoOutOfRange;
        }
        if (options.render != null and options.project == null) return error.NoProjectToRender;
        return options;
    }
};

/// `toonbank --describe PATH`: says what the plugins in the file at PATH are, for the plugin
/// scan, which asks in a process of its own in case a plugin crashes. Ends the process.
fn describePlugin(init: std.process.Init, arena: std.mem.Allocator) !void {
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 or !std.mem.eql(u8, args[1], "--describe")) return;
    std.process.exit(core.plugin.describe(arena, init.io, args[2]));
}

/// `toonbank project --render out.wav`: no window, no JACK. Writes the report to stdout.
fn renderProject(init: std.process.Init, project: []const u8, out: []const u8, options: Options, threads: usize) !void {
    const home = init.environ_map.get("HOME") orelse ".";
    var report = core.render_file.run(init.gpa, init.io, project, out, .{
        .render = .{
            .format = options.format,
            .ring_out = options.ring_out,
            .block = options.block,
            .timed = true,
            .threads = threads,
        },
        .mode = options.mode,
        .home = home,
    }) catch |err| {
        std.debug.print("toonbank: can't render {s}: {s}\n", .{ project, @errorName(err) });
        std.process.exit(1);
    };
    defer report.deinit();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try report.write(&stdout.interface, out);
    try stdout.interface.flush();
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    // What toonbank itself needs from the config; the app reads the folders on its own.
    const settings: ?core.config.Config = blk: {
        const home = init.environ_map.get("HOME") orelse ".";
        const path = try core.config.filePath(arena, init.environ_map.get("XDG_CONFIG_HOME"), home);
        break :blk core.config.Config.load(arena, init.io, path, home) catch null;
    };
    // Before anything else: it may start toonbank again.
    const latency: ?[]const u8 = if (settings) |config| if (config.buffer) |frames|
        try std.fmt.allocPrint(arena, "{d}/48000", .{frames})
    else
        null else null;
    core.vst2.prepareEnvironment(init, arena, if (settings) |config| config.wine else null, latency);
    try describePlugin(init, arena);

    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.skip();
    const options = Options.parse(arena, &args) catch |err| {
        std.debug.print("toonbank: {s}\n\n{s}", .{ @errorName(err), usage });
        std.process.exit(2);
    };
    if (options.help) return std.debug.print("{s}", .{usage});
    // The command line, else the config, else as many as suit the machine.
    const configured: ?u32 = if (settings) |config| config.threads else null;
    const threads: usize = options.threads orelse if (configured) |n| n else core.Workers.suggested();
    if (options.render) |out| return renderProject(init, options.project.?, out, options, threads);

    // Teardown runs bottom-up: JACK stops first, then the engine's graphs go, then the project.
    var project: core.project.Project = try .init(gpa);
    defer project.deinit();

    const engine = try gpa.create(core.Engine);
    defer gpa.destroy(engine);
    engine.* = .init(48000);
    defer engine.releaseGraphs(gpa);

    const home = init.environ_map.get("HOME") orelse ".";
    const config = try core.config.filePath(arena, init.environ_map.get("XDG_CONFIG_HOME"), home);
    var app: App = try .init(gpa, init.io, engine, &project, .{
        .library = if (options.library.items.len > 0)
            .{ .folders = options.library.items }
        else
            .{ .config = .{ .path = config, .home = home } },
        .projects = .{ .config = config },
        .state_path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(config) orelse ".", core.state.file_name }),
        .home = home,
        .plugins = if (options.plugins.items.len > 0) options.plugins.items else try core.plugin.standardFolders(arena, home),
        // A run with folders of its own looks only there.
        .extra_plugins = if (options.plugins.items.len > 0) &.{} else if (settings) |c| c.plugins else &.{},
        .config_path = config,
        .midi = if (settings) |c| c.midi else null,
        // A run with folders of its own doesn't touch the list of the usual ones.
        .plugin_cache = if (options.plugins.items.len > 0) null else try core.plugin.scan_cache.filePath(arena, init.environ_map.get("XDG_CACHE_HOME"), home),
    });
    defer app.deinit();
    // Plugins are scanned by this same program, in a process of its own.
    app.plugins.describer = "/proc/self/exe";

    // A project with samples or a tempo to add opens now, the window waiting; one alone opens
    // once the window shows that it does.
    const add_to = options.samples.items.len > 0 or options.bpm != null;
    if (options.project) |path| {
        const full = absolute(init.io, arena, path);
        if (add_to) {
            app.openProject(full);
            // It has said why.
            if (app.project_path == null) std.process.exit(1);
        } else app.openLater(full);
    }
    // Without a project or samples, the last project opens again.
    // After a crash, the autosave is offered first; restored or not, then the last project.
    const asked = app.startSession(options.project == null and !add_to);
    if (options.project == null and !add_to and !asked) _ = app.reopenLastLater();
    if (options.bpm) |bpm| project.bpm = bpm;
    for (options.samples.items) |path| {
        addChannel(init.io, &project, absolute(init.io, arena, path)) catch |err| {
            std.debug.print("toonbank: can't load {s}: {s}\n", .{ path, @errorName(err) });
            std.process.exit(1);
        };
    }
    // Else what the command line set up is where it starts.
    // A project opened later resets it again; one that won't open leaves this.
    if (options.project == null or !add_to) try app.history.reset(&project);

    var jack: Jack = undefined;
    jack.open(engine, "toonbank") catch |err| {
        std.debug.print("toonbank: can't open a JACK client ({s}); is PipeWire running?\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer jack.close();

    if (options.play) std.debug.assert(engine.commands.push(.play)); // the queue is still empty
    try jack.activate(threads);
    if (options.connect and jack.connectToPlayback() < 2) {
        std.log.warn("couldn't connect both outputs to playback ports; connect them by hand", .{});
    }

    rl.setTraceLogLevel(.warning);
    // Multisampling smooths the rounded corners, knobs and lines; V-sync draws at the monitor's
    // refresh rate.
    rl.setConfigFlags(.{ .window_resizable = true, .msaa_4x_hint = true, .vsync_hint = true });
    rl.initWindow(theme.window.width, theme.window.height, "toonbank");
    if (!rl.isWindowReady()) return error.NoWindow;
    defer rl.closeWindow();
    rl.setWindowMinSize(theme.window.min_width, theme.window.min_height);
    rl.setExitKey(.null); // Escape mustn't throw away the project
    // Plugins' editors embed in this window: on X11, raylib's handle points at its id.
    const handle: *const c_ulong = @ptrCast(@alignCast(rl.getWindowHandle()));
    app.plugin_windows.host = handle.*;
    var fonts: Fonts = try .load();
    defer fonts.unload();
    app.ui.fonts = &fonts;
    rl.setTargetFPS(frame_cap);

    var shown: [192]u8 = undefined;
    var title: [192]u8 = @splat(0);
    while (!app.quit) {
        // Asks about unsaved changes before it quits.
        if (rl.windowShouldClose()) app.request(.quit);
        const wanted = text.format(&shown, "toonbank \u{2014} {s}{s}", .{
            app.projectName(), if (app.unsaved()) " \u{2022}" else "",
        });
        if (!std.mem.eql(u8, wanted, std.mem.sliceTo(&title, 0))) {
            @memcpy(title[0 .. wanted.len + 1], wanted[0 .. wanted.len + 1]);
            rl.setWindowTitle(title[0..wanted.len :0]);
        }
        app.audio = .{
            .sample_rate = jack.sample_rate.load(.monotonic),
            .buffer_size = jack.buffer_size.load(.monotonic),
            .xruns = jack.xruns.load(.monotonic),
            .dsp_load = jack.dspLoad(),
            .gone = jack.server_gone.load(.monotonic),
        };
        if (app.midi_changed) {
            app.midi_changed = false;
            jack.refreshMidi();
        }
        if (options.connect) jack.connectMidi(app.midi_filter, &app.midi_devices);
        rl.beginDrawing();
        defer rl.endDrawing();
        app.frame(Input.read(), @floatFromInt(rl.getScreenWidth()), @floatFromInt(rl.getScreenHeight()));
    }
}

/// `path` from the root, as projects keep it; as given if there is nothing there.
fn absolute(io: std.Io, arena: std.mem.Allocator, path: []const u8) []const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch path;
}

fn addChannel(io: std.Io, project: *core.project.Project, path: []const u8) !void {
    const sample = try core.sample.Shared.load(project.gpa, io, path);
    defer sample.release(project.gpa);
    _ = try project.addChannel(std.fs.path.stem(path), path, sample);
}
