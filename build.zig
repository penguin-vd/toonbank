const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Zig's own linker rejects the .sframe sections in GCC 16's crt1.o, so link with LLD.
    const use_lld = b.option(bool, "use_lld", "Link with LLD") orelse true;

    // The headless core: model, engine, DSP, decoding and the offline backend. It links neither
    // JACK nor raylib, so it can be tested anywhere.
    const dr_wav = b.addTranslateC(.{
        .root_source_file = b.path("vendor/dr_libs/dr_wav.h"),
        .target = target,
        .optimize = optimize,
    });
    dr_wav.defineCMacro("DR_WAV_NO_STDIO", null);

    const core = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    core.addImport("dr_wav", dr_wav.createModule());
    // Steinberg's VST 3 interfaces as C: hosting plugins needs only these declarations.
    const vst3 = b.addTranslateC(.{
        .root_source_file = b.path("vendor/vst3_c_api/vst3_c_api.h"),
        .target = target,
        .optimize = optimize,
    });
    core.addImport("vst3", vst3.createModule());
    // CLAP's headers (MIT), for hosting CLAP plugins.
    const clap = b.addTranslateC(.{
        .root_source_file = b.path("vendor/clap/include/clap/clap.h"),
        .target = target,
        .optimize = optimize,
    });
    const clap_module = clap.createModule();
    // Xlib's declarations, for the windows plugins draw their own editors in: toonbank's
    // (`ui/plugin_window.zig`) and our own plugins' (`plugins/gui/window.zig`, which loads libX11
    // only when a window opens, so the core links nothing new).
    const x11 = b.addTranslateC(.{
        .root_source_file = b.path("src/ui/x11_c.h"),
        .target = target,
        .optimize = optimize,
    });
    const x11_mod = x11.createModule();
    // stb_truetype, for the text in our plugins' windows.
    const stb = b.addTranslateC(.{
        .root_source_file = b.path("src/plugins/gui/stb_c.h"),
        .target = target,
        .optimize = optimize,
    });
    const stb_mod = stb.createModule();
    addPluginDeps(b, core, clap_module, x11_mod, stb_mod);
    core.addCSourceFile(.{ .file = b.path("vendor/dr_libs/dr_wav.c") });

    // JACK (served by pipewire-jack).
    const jack = b.addTranslateC(.{
        .root_source_file = b.path("src/backend/jack_c.h"),
        .target = target,
        .optimize = optimize,
    });
    jack.linkSystemLibrary("jack", .{});

    // Always optimised: a Debug raylib traps on GLFW's own UB, and we never debug it.
    const raylib_dep = b.dependency("raylib_zig", .{
        .target = target,
        .optimize = .fast,
    });
    hoistSystemLibs(b, raylib_dep.artifact("raylib"), raylib_dep.module("raylib"));

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root.addImport("core", core);
    addFonts(b, root);
    root.addImport("jack", jack.createModule());
    root.addImport("raylib", raylib_dep.module("raylib"));
    root.addImport("x11", x11_mod);
    root.linkLibrary(raylib_dep.artifact("raylib"));

    const exe = b.addExecutable(.{
        .name = "toonbank",
        .root_module = root,
        .use_llvm = true,
        .use_lld = use_lld,
    });
    b.installArtifact(exe);

    // Our own plugins as one `.clap` for other hosts: zig-out/clap/toonbank.clap. The same
    // code is linked into toonbank (`src/plugins`).
    const own_clap = b.addLibrary(.{
        .linkage = .dynamic,
        .name = "toonbank-clap",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/clap_export.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .use_llvm = true,
        .use_lld = use_lld,
    });
    addPluginDeps(b, own_clap.root_module, clap_module, x11_mod, stb_mod);
    const install_clap = b.addInstallFileWithDir(own_clap.getEmittedBin(), .{ .custom = "clap" }, "toonbank.clap");
    b.getInstallStep().dependOn(&install_clap.step);

    // The same UI in a hidden window with made-up input and no audio device (src/probe.zig).
    const probe_mod = b.createModule(.{
        .root_source_file = b.path("src/probe.zig"),
        .target = target,
        .optimize = optimize,
    });
    probe_mod.addImport("core", core);
    addFonts(b, probe_mod);
    probe_mod.addImport("raylib", raylib_dep.module("raylib"));
    probe_mod.addImport("x11", x11_mod);
    probe_mod.linkLibrary(raylib_dep.artifact("raylib"));
    const probe = b.addExecutable(.{
        .name = "probe",
        .root_module = probe_mod,
        .use_llvm = true,
        .use_lld = use_lld,
    });
    const probe_cmd = b.addRunArtifact(probe);
    probe_cmd.setCwd(b.path("."));
    probe_cmd.addPassthruArgs();
    probe_cmd.has_side_effects = true;
    b.step("probe", "Drive the UI in a hidden window; fails on a broken interaction or a leak").dependOn(&probe_cmd.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run toonbank").dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run the headless tests");
    const test_vst3 = b.option([]const u8, "test-vst3", "A .vst3 bundle for the plugin test to load (else it is skipped)");
    const test_vst2 = b.option([]const u8, "test-vst2", "A VST2 .so for the plugin test to load (else it is skipped)");
    const test_clap = b.option([]const u8, "test-clap", "A .clap for the plugin test to load (else it is skipped)");
    const render_tests = b.createModule(.{
        .root_source_file = b.path("tests/render_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    render_tests.addImport("core", core);
    for ([_]*std.Build.Module{ core, render_tests }) |module| {
        const tests = b.addTest(.{
            .root_module = module,
            .use_llvm = true,
            .use_lld = use_lld,
        });
        const run = b.addRunArtifact(tests);
        // Plugins for the VST 3, VST2 and CLAP tests to load; without them those tests are skipped.
        // yabridge's bridges (and Wine) talk on stderr, which fails a test step: into a file
        // (relative to the build root, where the tests run).
        if (test_vst3 != null or test_vst2 != null) {
            run.setEnvironmentVariable("YABRIDGE_DEBUG_FILE", ".zig-cache/yabridge.log");
        }
        if (test_vst3) |path| {
            run.setEnvironmentVariable("TOONBANK_TEST_VST3", path);
            run.has_side_effects = true;
        }
        if (test_clap) |path| {
            run.setEnvironmentVariable("TOONBANK_TEST_CLAP", path);
            run.has_side_effects = true;
        }
        if (test_vst2) |path| {
            run.setEnvironmentVariable("TOONBANK_TEST_VST2", path);
            // As `main.zig` does: old plugins ask for an executable stack.
            run.setEnvironmentVariable("GLIBC_TUNABLES", "glibc.rtld.execstack=2");
            run.has_side_effects = true;
        }
        test_step.dependOn(&run.step);
    }
}

/// What our own plugins need, linked into toonbank (the core) or built as `toonbank.clap`.
fn addPluginDeps(b: *std.Build, module: *std.Build.Module, clap: *std.Build.Module, x11: *std.Build.Module, stb: *std.Build.Module) void {
    module.addImport("clap", clap);
    module.addImport("x11", x11);
    module.addImport("stb_truetype", stb);
    module.addCSourceFile(.{ .file = b.path("vendor/stb/stb_truetype.c") });
    addFonts(b, module);
}

// `@embedFile("Geist-Regular.ttf")` in src/ui/text.zig.
fn addFonts(b: *std.Build, module: *std.Build.Module) void {
    for ([_][]const u8{ "Geist-Regular.ttf", "Geist-SemiBold.ttf", "Geist-Bold.ttf" }) |name| {
        module.addAnonymousImport(name, .{ .root_source_file = b.path(b.pathJoin(&.{ "vendor/geist", name })) });
    }
}

// raylib's build links GL and X11 into its static library, and Zig packs those .so files into the
// archive; LLD then warns about members that aren't objects, and Zig fails the first link on that
// warning. The bindings' module, which everything importing raylib links, takes them instead.
fn hoistSystemLibs(b: *std.Build, lib: *std.Build.Step.Compile, into: *std.Build.Module) void {
    var kept: std.ArrayList(std.Build.Module.LinkObject) = .empty;
    for (lib.root_module.link_objects.items) |object| switch (object) {
        .system_lib => into.link_objects.append(b.allocator, object) catch @panic("OOM"),
        else => kept.append(b.allocator, object) catch @panic("OOM"),
    };
    lib.root_module.link_objects = kept;
}
