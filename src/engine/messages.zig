//! What crosses between the UI and audio threads. Plain values and pointers only.

const SpscQueue = @import("../util/spsc.zig").SpscQueue;
const graph = @import("graph.zig");
const effect = @import("effect.zig");
const midi = @import("midi.zig");

/// UI → audio, applied in order at the start of a block.
pub const Command = union(enum) {
    play,
    /// Stops and returns to the start.
    stop,
    /// Tick within the loop.
    seek: u32,
    /// The engine owns the graph until it hands it back as `graph_retired`.
    set_graph: *const graph.RenderGraph,
    set_tempo: f64,
    set_params: struct { slot: u8, params: graph.ChannelParams },
    set_insert: struct { index: u8, params: graph.InsertParams },
    /// A send's level; which sends there are comes with the graph.
    set_send: struct { insert: u8, send: u8, level: f32 },
    /// An effect's knobs or its switch; which effects there are comes with the graph.
    set_effect: struct { insert: u8, slot: u8, settings: effect.Settings },
    /// A plugin parameter, 0 to 1.
    set_plugin_param: struct { insert: u8, slot: u8, id: u32, value: f64 },
    /// A parameter of the plugin playing a channel, by the channel's slot.
    set_instrument_param: struct { slot: u8, id: u32, value: f64 },
    /// Plays a slot's sample now at a key, in place of that slot's last audition.
    audition: struct { slot: u8, key: u8 = graph.root_key },
    /// Lets go of a slot's audition.
    audition_end: u8,
    /// A message as if from a controller, now: the piano roll's play tool plays the notes under
    /// the mouse this way.
    live: midi.Message,
    /// The slot a controller's notes play on: the selected channel's; null for none.
    set_midi_target: ?u8,
    /// Stops, lets every note go and, after that block, plays nothing and leaves the plugins
    /// alone until `unhold`: another thread may then run them. Answered by `held`.
    hold,
    unhold,
};

/// Audio → UI.
pub const Event = union(enum) {
    /// Sent after every block; dropped if the UI isn't keeping up.
    status: Status,
    /// A replaced graph nothing plays from any more, for the UI to free. Never dropped.
    graph_retired: *const graph.RenderGraph,
    /// A key pressed or let go on a controller; dropped if the UI isn't keeping up.
    midi_key: struct { key: u8, on: bool },
    /// A controller let go of every key.
    midi_keys_up,
    /// The engine holds, after `hold`: it won't touch a plugin until `unhold`. Never dropped.
    held,
};

pub const Status = struct {
    playing: bool,
    /// Playhead within the loop.
    tick: f64,
    /// Highest absolute output sample per channel since the last status that got through.
    peak: [2]f32,
    /// The same after each insert's fader, the master's first.
    inserts: [graph.insert_count][2]f32,
};

pub const CommandQueue = SpscQueue(Command, 256);
pub const EventQueue = SpscQueue(Event, 1024);
