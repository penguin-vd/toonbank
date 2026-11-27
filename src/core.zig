//! The headless core of toonbank. No JACK, no window: those live in the executable.

pub const SpscQueue = @import("util/spsc.zig").SpscQueue;
pub const interpolate = @import("dsp/interpolate.zig");
pub const biquad = @import("dsp/biquad.zig");
pub const compressor = @import("dsp/compressor.zig");
pub const sample = @import("io/sample.zig");
pub const loader = @import("io/loader.zig");
pub const wav_writer = @import("io/wav_writer.zig");
pub const config = @import("io/config.zig");
pub const state = @import("io/state.zig");
pub const project_file = @import("io/project_file.zig");
pub const history = @import("model/history.zig");
pub const time = @import("engine/time.zig");
pub const messages = @import("engine/messages.zig");
pub const midi = @import("engine/midi.zig");
pub const graph = @import("engine/graph.zig");
pub const sampler = @import("engine/sampler.zig");
pub const effect = @import("engine/effect.zig");
pub const Engine = @import("engine/engine.zig").Engine;
pub const project = @import("model/project.zig");
pub const notes = @import("model/notes.zig");
pub const offline = @import("backend/offline.zig");
pub const vst3 = @import("plugin/vst3.zig");
pub const vst2 = @import("plugin/vst2.zig");
pub const clap = @import("plugin/clap.zig");
pub const own_plugins = @import("plugins/plugins.zig");
pub const plugin = @import("plugin/plugin.zig");
pub const editor = @import("plugin/editor.zig");

test {
    _ = @import("util/spsc.zig");
    _ = interpolate;
    _ = biquad;
    _ = compressor;
    _ = sample;
    _ = loader;
    _ = wav_writer;
    _ = config;
    _ = state;
    _ = project_file;
    _ = history;
    _ = time;
    _ = midi;
    _ = Engine;
    _ = effect;
    _ = project;
    _ = notes;
    _ = offline;
    _ = vst3;
    _ = vst2;
    _ = clap;
    _ = own_plugins;
    _ = plugin;
    _ = plugin.scan_cache;
    _ = editor;
}
