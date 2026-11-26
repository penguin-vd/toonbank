//! Our own plugins, all CLAP: linked into toonbank, and the same code built as
//! `zig-out/clap/toonbank.clap` for other hosts.

const framework = @import("framework.zig");

pub const reverb = @import("reverb.zig");

/// The `clap_entry` of all of them, as one file holds it.
pub const entry = &Entry.entry;
const Entry = framework.Entry(&.{reverb});

test {
    _ = framework;
    _ = @import("../dsp/reverb.zig");
}

const std = @import("std");
const clap = @import("../plugin/clap.zig");

test "our reverb through our CLAP host: parameters, text, state, and a tail" {
    const gpa = std.testing.allocator;
    const module = try clap.Module.openLinked(gpa, entry, "toonbank:own.clap");
    defer module.close(gpa);
    try std.testing.expectEqual(@as(usize, 1), module.classes.items.len);
    const class = module.classes.items[0];
    try std.testing.expectEqualStrings("Toony Reverb", class.label());
    try std.testing.expect(class.kind == .effect);

    const instance = try clap.Instance.create(gpa, module, class.cid, 48000);
    defer instance.destroy(gpa);
    try std.testing.expectEqual(reverb.params.len, instance.params.len);
    var text: [64]u8 = undefined;
    try std.testing.expectEqualStrings("2.50 s", instance.display(&text, 1, instance.value(1)));
    try std.testing.expectEqualStrings("30 %", instance.display(&text, 5, instance.value(5)));

    // All wet, then an impulse: the echoes go on after it.
    instance.setValue(5, 1);
    instance.queueChange(5, 1);
    var left: [256]f32 = @splat(0);
    var right: [256]f32 = @splat(0);
    left[0] = 1;
    right[0] = 1;
    instance.process(&left, &right, &.{}, .{});
    var energy: f32 = 0;
    for (0..40) |_| {
        @memset(&left, 0);
        @memset(&right, 0);
        instance.process(&left, &right, &.{}, .{});
        for (left, right) |l, r| energy += l * l + r * r;
    }
    try std.testing.expect(energy > 1e-4);

    // Its state keeps the value set.
    const state = try instance.saveState(gpa);
    defer gpa.free(state);
    const other = try clap.Instance.create(gpa, module, class.cid, 48000);
    defer other.destroy(gpa);
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), other.value(5), 1e-9);
    try other.loadState(state);
    try std.testing.expectApproxEqAbs(@as(f64, 1), other.value(5), 1e-9);
}
