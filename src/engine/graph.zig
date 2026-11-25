//! What the audio thread plays. Compiled by the model on the UI thread, immutable afterwards,
//! and handed over by pointer. Milestone 1: one sample, retriggered every loop.

const Sample = @import("../io/sample.zig").Sample;

pub const RenderGraph = struct {
    bpm: f64,
    loop_ticks: u32,
    /// Borrowed: the sample outlives every graph that points at it.
    sample: *const Sample,
};
