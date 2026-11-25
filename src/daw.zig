//! The headless core of the DAW. No JACK, no window: those live in the executable.

pub const SpscQueue = @import("util/spsc.zig").SpscQueue;
pub const interpolate = @import("dsp/interpolate.zig");
pub const sample = @import("io/sample.zig");
pub const time = @import("engine/time.zig");
pub const messages = @import("engine/messages.zig");
pub const RenderGraph = @import("engine/graph.zig").RenderGraph;
pub const Engine = @import("engine/engine.zig").Engine;
pub const project = @import("model/project.zig");
pub const offline = @import("backend/offline.zig");

test {
    _ = @import("util/spsc.zig");
    _ = interpolate;
    _ = sample;
    _ = time;
    _ = Engine;
    _ = project;
    _ = offline;
}
