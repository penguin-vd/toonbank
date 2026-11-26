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
    \\  --no-connect     don't connect to the system playback ports
    \\  --help           print this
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
        return options;
    }
};

/// `toonbank --describe-vst2 PATH`: says what the VST2 plugin at PATH is, for the plugin scan,
/// which asks in a process of its own in case the plugin crashes. Ends the process.
fn describeVst2(init: std.process.Init, arena: std.mem.Allocator) !void {
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 or !std.mem.eql(u8, args[1], "--describe-vst2")) return;
    const path = args[2];
    const module = core.vst2.Module.open(arena, path) catch std.process.exit(core.plugin.not_a_plugin);
    const class = (module.describe(path) catch std.process.exit(core.plugin.not_a_plugin)) orelse std.process.exit(core.plugin.not_a_plugin);
    var buffer: [256]u8 = undefined;
    const line = try core.plugin.describeLine(&buffer, class);
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
    // Not `module.close`: some plugins leave threads behind that a closed library would crash.
    std.process.exit(0);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    {
        // Before anything else: it may start toonbank again.
        const home = init.environ_map.get("HOME") orelse ".";
        const path = try core.config.filePath(arena, init.environ_map.get("XDG_CONFIG_HOME"), home);
        const wine = if (core.config.Config.load(arena, init.io, path, home)) |config| config.wine else |_| null;
        core.vst2.prepareEnvironment(init, arena, wine);
    }
    try describeVst2(init, arena);

    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.skip();
    const options = Options.parse(arena, &args) catch |err| {
        std.debug.print("toonbank: {s}\n\n{s}", .{ @errorName(err), usage });
        std.process.exit(2);
    };
    if (options.help) return std.debug.print("{s}", .{usage});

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
    });
    defer app.deinit();
    // VST2 plugins are scanned by this same program, in a process of its own.
    app.plugins.describer = "/proc/self/exe";

    if (options.project) |path| {
        app.openProject(absolute(init.io, arena, path));
        // It has said why.
        if (app.project_path == null) std.process.exit(1);
    }
    // Without a project or samples, the last project opens again.
    const reopened = options.project == null and options.samples.items.len == 0 and app.reopenLast();
    if (options.bpm) |bpm| project.bpm = bpm;
    for (options.samples.items) |path| {
        addChannel(init.io, &project, absolute(init.io, arena, path)) catch |err| {
            std.debug.print("toonbank: can't load {s}: {s}\n", .{ path, @errorName(err) });
            std.process.exit(1);
        };
    }
    // Else what the command line set up is where it starts.
    if (options.project == null and !reopened) try app.history.reset(&project);

    var jack: Jack = undefined;
    jack.open(engine, "toonbank") catch |err| {
        std.debug.print("toonbank: can't open a JACK client ({s}); is PipeWire running?\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer jack.close();

    if (options.play) std.debug.assert(engine.commands.push(.play)); // the queue is still empty
    try jack.activate();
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
