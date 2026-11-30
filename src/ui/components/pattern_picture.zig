//! A pattern in miniature: its one-shots (steps) on their channel's line, other notes by their
//! key, across the pattern's length. For the dock's tile and the pattern list.

const rl = @import("raylib");
const core = @import("core");
const theme = @import("../theme.zig");
const paint = @import("../paint.zig");

const Project = core.project.Project;

pub fn draw(project: *const Project, index: usize, area: rl.Rectangle, color: rl.Color) void {
    const pattern = &project.patterns.items[index];
    const length: f32 = @floatFromInt(pattern.length());
    const weight = theme.picture.note_weight;

    var low: u8 = core.graph.max_key;
    var high: u8 = 0;
    for (project.channels.items) |channel| {
        for (pattern.notes[channel.slot].items) |note| {
            if (note.one_shot) continue;
            low = @min(low, note.key);
            high = @max(high, note.key);
        }
    }
    const span: f32 = @floatFromInt(@max(11, high -| low));
    const rows: f32 = @floatFromInt(@max(1, project.channels.items.len));
    const usable = area.height - weight;
    for (project.channels.items, 0..) |channel, row| {
        const step_y = area.y + @as(f32, @floatFromInt(row)) / rows * usable;
        for (pattern.notes[channel.slot].items) |note| {
            if (note.muted) continue;
            const x = area.x + @as(f32, @floatFromInt(note.tick)) / length * area.width;
            const y = if (note.one_shot) step_y else area.y + (1 - @as(f32, @floatFromInt(note.key -| low)) / span) * usable;
            const w = if (note.one_shot) weight else @max(weight, @as(f32, @floatFromInt(note.length)) / length * area.width - 1);
            paint.fill(.{ .x = @round(x), .y = @round(y), .width = @min(w, area.x + area.width - x), .height = weight }, color);
        }
    }
}
