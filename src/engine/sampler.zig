//! Sample playback. Audio thread.

const Sample = @import("../io/sample.zig").Sample;
const hermite4 = @import("../dsp/interpolate.zig").hermite4;

/// Adds the sample into `left`/`right`, starting `offset` output frames after its trigger.
/// The source position is computed from that offset every frame, never accumulated, so the
/// output is the same however the caller splits it into blocks.
pub fn render(sample: *const Sample, output_rate: u32, offset: u64, left: []f32, right: []f32) void {
    const ratio = @as(f64, @floatFromInt(sample.sample_rate)) / @as(f64, @floatFromInt(output_rate));
    const end: f64 = @floatFromInt(sample.frames());
    for (left, right, 0..) |*l, *r, i| {
        const source = @as(f64, @floatFromInt(offset + i)) * ratio;
        if (source >= end) break;
        const index: usize = @intFromFloat(source);
        const t: f32 = @floatCast(source - @as(f64, @floatFromInt(index)));
        l.* += read(sample.left, index, t);
        r.* += read(sample.right, index, t);
    }
}

/// Silence lies before and after the sample.
fn read(data: []const f32, index: usize, t: f32) f32 {
    const y0 = if (index > 0) data[index - 1] else 0;
    const y2 = if (index + 1 < data.len) data[index + 1] else 0;
    const y3 = if (index + 2 < data.len) data[index + 2] else 0;
    return hermite4(y0, data[index], y2, y3, t);
}
