//! What crosses between the UI and audio threads. Plain values and pointers only.

const SpscQueue = @import("../util/spsc.zig").SpscQueue;
const RenderGraph = @import("graph.zig").RenderGraph;

/// UI → audio.
pub const Command = union(enum) {
    play,
    /// Stops and returns to the start.
    stop,
    /// Tick within the loop.
    seek: u32,
    /// The engine owns the graph until it hands it back as `graph_retired`.
    set_graph: *const RenderGraph,
};

/// Audio → UI.
pub const Event = union(enum) {
    /// Sent after every block; dropped if the UI isn't keeping up.
    status: Status,
    /// A replaced graph, for the UI to free. Never dropped.
    graph_retired: *const RenderGraph,
};

pub const Status = struct {
    playing: bool,
    /// Playhead within the loop.
    tick: f64,
    /// Highest absolute output sample per channel since the last status that got through.
    peak: [2]f32,
};

pub const CommandQueue = SpscQueue(Command, 256);
pub const EventQueue = SpscQueue(Event, 1024);
