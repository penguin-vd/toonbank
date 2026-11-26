//! Our own plugins, all CLAP: linked into toonbank, and the same code built as
//! `zig-out/clap/toonbank.clap` for other hosts.

const framework = @import("framework.zig");

pub const reverb = @import("reverb.zig");
pub const eq = @import("eq.zig");
pub const comp = @import("comp.zig");

/// The `clap_entry` of all of them, as one file holds it. In the order "Add effect" lists them.
pub const entry = &Entry.entry;
const Entry = framework.Entry(&.{ eq, comp, reverb });

/// What an effect that was built into toonbank before (a project file's "eq" or "compressor",
/// with its values in its parameters' order) is now: one of ours, by name, and its state.
pub const Builtin = struct {
    id: []const u8,
    name: []const u8,
    /// Owned.
    state: []u8,
};

pub fn fromBuiltin(gpa: std.mem.Allocator, kind: []const u8, saved: []const f32) !?Builtin {
    inline for (.{ .{ "eq", eq }, .{ "compressor", comp } }) |pair| {
        if (std.mem.eql(u8, kind, pair[0])) {
            const P = pair[1];
            var values: [P.params.len]f64 = undefined;
            for (&values, P.params, 0..) |*v, param, i| {
                const old: f64 = if (i < saved.len and !std.math.isNan(saved[i])) saved[i] else param.default;
                v.* = std.math.clamp(old, param.min, param.max);
            }
            const bytes = framework.stateOf(P, values);
            return .{ .id = P.info.id, .name = P.info.name, .state = try gpa.dupe(u8, &bytes) };
        }
    }
    return null;
}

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
    try std.testing.expectEqual(@as(usize, 3), module.classes.items.len);
    const class = module.classes.items[2];
    try std.testing.expectEqualStrings("Toony Reverb", class.label());
    try std.testing.expect(class.kind == .effect);

    const instance = try clap.Instance.create(gpa, module, class.cid, 48000);
    defer instance.destroy(gpa);
    try std.testing.expectEqual(reverb.params.len, instance.params.len);
    var text: [64]u8 = undefined;
    try std.testing.expectEqualStrings("2.50 s", instance.display(&text, 1, instance.value(1)));
    try std.testing.expectEqualStrings("80 Hz", instance.display(&text, 7, instance.value(7)));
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

test "Toony Reverb's window draws, and its knobs turn" {
    const gpa = std.testing.allocator;
    const view = @import("reverb_view.zig");
    const gui_font = @import("gui/font.zig");
    const widgets = @import("gui/widgets.zig");
    var fonts: gui_font.Fonts = try .init(gpa);
    defer fonts.deinit(gpa);
    const pixels = try gpa.alloc(u32, view.width * view.height);
    defer gpa.free(pixels);
    var canvas: widgets.Canvas = .{ .width = view.width, .height = view.height, .pixels = pixels, .fonts = &fonts };
    var ui: widgets.Ui = .{ .canvas = &canvas, .input = .{}, .accent = view.accent };
    var values: [reverb.params.len]f64 = undefined;
    for (&values, reverb.params) |*v, p| v.* = p.default;
    view.draw(&ui, &values);
    try std.testing.expectEqual(@as(usize, 0), ui.takeEdits().len);

    // A picture of it, for looking at: .zig-cache/toony-reverb.ppm.
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    var header: [32]u8 = undefined;
    try bytes.appendSlice(gpa, try std.fmt.bufPrint(&header, "P6\n{d} {d}\n255\n", .{ view.width, view.height }));
    for (pixels) |p| try bytes.appendSlice(gpa, &.{ @truncate(p >> 16), @truncate(p >> 8), @truncate(p) });
    std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = ".zig-cache/toony-reverb.ppm", .data = bytes.items }) catch {};

    // A drag up on the Size knob, the first: a begin, changes, an end.
    const k = @import("gui/style.zig").knob;
    const usable: f32 = view.width - 2 * 12 - 2 * 8;
    const room_width = usable * 4 / 9;
    const around = (room_width - 4 * k.width) / 4;
    const kx = 12 + around / 2 + k.width / 2;
    const ky: f32 = view.height - 128 + 10 + 20 + k.size / 2;
    ui.input = .{ .x = kx, .y = ky, .down = true, .pressed = true };
    view.draw(&ui, &values);
    ui.input = .{ .x = kx, .y = ky - 40, .down = true };
    view.draw(&ui, &values);
    ui.input = .{ .x = kx, .y = ky - 40, .down = false, .released = true };
    view.draw(&ui, &values);
    _ = ui.takeEdits();
    try std.testing.expect(ui.active == null);
}

test "a knob turned in the window reaches the sound and the host, as any plugin's would" {
    const gpa = std.testing.allocator;
    const module = try clap.Module.openLinked(gpa, entry, "toonbank:own.clap");
    defer module.close(gpa);
    const instance = try clap.Instance.create(gpa, module, module.classes.items[2].cid, 48000);
    defer instance.destroy(gpa);
    try std.testing.expect(instance.hasEditor());

    // The Mix knob (index 8, id 5) dragged to 80 %.
    const plugin = framework.Plugin(reverb).of(instance.plugin);
    plugin.guiEdit(.{ .index = 8, .value = 0.8, .kind = .begin });
    plugin.guiEdit(.{ .index = 8, .value = 0.8, .kind = .end });
    var left: [256]f32 = @splat(0);
    var right: [256]f32 = @splat(0);
    instance.process(&left, &right, &.{}, .{});
    const edits = instance.takeEdits();
    try std.testing.expect(edits.len >= 1);
    try std.testing.expectEqual(@as(u32, 5), edits[edits.len - 1].id);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), edits[edits.len - 1].value, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), instance.value(5), 1e-9);
}
