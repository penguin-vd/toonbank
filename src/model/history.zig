//! Undo and redo: copies of the project between edits. The UI says when an edit is complete (a
//! drag let go, a stroke finished); the history keeps what the project was before it.

const std = @import("std");
const Project = @import("project.zig").Project;
const Shared = @import("../io/sample.zig").Shared;

pub const max_steps = 200;

const State = struct {
    project: Project,
    /// Names this state, so a return to the saved one is noticed.
    id: u64,
};

pub const History = struct {
    gpa: std.mem.Allocator,
    /// The project as it was after the last complete edit.
    present: State,
    /// Older states, oldest first.
    past: std.ArrayList(State) = .empty,
    /// Undone states, the next to redo last.
    future: std.ArrayList(State) = .empty,
    /// The id of the state last saved, opened or started with.
    saved: u64 = 0,
    ids: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, project: *const Project) !History {
        return .{ .gpa = gpa, .present = .{ .project = try project.clone(gpa), .id = 0 } };
    }

    pub fn deinit(self: *History) void {
        self.present.project.deinit();
        for (self.past.items) |*state| state.project.deinit();
        for (self.future.items) |*state| state.project.deinit();
        self.past.deinit(self.gpa);
        self.future.deinit(self.gpa);
        self.* = undefined;
    }

    /// Starts over from `project`, as saved.
    pub fn reset(self: *History, project: *const Project) !void {
        const fresh = try History.init(self.gpa, project);
        self.deinit();
        self.* = fresh;
    }

    /// Records the edit that led from the present state to `project`, if it changed anything.
    pub fn commit(self: *History, project: *const Project) !void {
        if (self.present.project.sameContent(project)) return;
        try self.past.ensureUnusedCapacity(self.gpa, 1);
        const copy = try project.clone(self.gpa);
        self.past.appendAssumeCapacity(self.present);
        self.ids += 1;
        self.present = .{ .project = copy, .id = self.ids };
        for (self.future.items) |*state| state.project.deinit();
        self.future.clearRetainingCapacity();
        if (self.past.items.len > max_steps) {
            var oldest = self.past.orderedRemove(0);
            oldest.project.deinit();
        }
    }

    /// Takes `project` back an edit. False if there is nothing to undo.
    pub fn undo(self: *History, project: *Project) !bool {
        try self.commit(project);
        return self.move(&self.past, &self.future, project);
    }

    /// Makes the last undone edit again. False if there is none, or an edit came after it.
    pub fn redo(self: *History, project: *Project) !bool {
        try self.commit(project);
        return self.move(&self.future, &self.past, project);
    }

    fn move(self: *History, from: *std.ArrayList(State), to: *std.ArrayList(State), project: *Project) !bool {
        if (from.items.len == 0) return false;
        try to.ensureUnusedCapacity(self.gpa, 1);
        const copy = try from.items[from.items.len - 1].project.clone(self.gpa);
        to.appendAssumeCapacity(self.present);
        self.present = from.pop().?;
        project.adopt(copy);
        return true;
    }

    /// Whether `project` differs from what was last saved.
    pub fn unsaved(self: *const History, project: *const Project) bool {
        return self.present.id != self.saved or !self.present.project.sameContent(project);
    }

    pub fn markSaved(self: *History) void {
        self.saved = self.present.id;
    }

    /// A sample that has loaded belongs in every state that was waiting for it.
    pub fn fillSample(self: *History, path: []const u8, sample: *Shared) void {
        _ = self.present.project.fillSample(path, sample);
        for (self.past.items) |*state| _ = state.project.fillSample(path, sample);
        for (self.future.items) |*state| _ = state.project.fillSample(path, sample);
    }
};

const testing = std.testing;

test "undo and redo walk the edits, and know when the saved state is back" {
    const gpa = testing.allocator;
    var project: Project = try .init(gpa);
    defer project.deinit();
    var history: History = try .init(gpa, &project);
    defer history.deinit();
    try testing.expect(!history.unsaved(&project));

    const c = try project.addChannel("c", "/c.wav", null);
    try history.commit(&project);
    _ = try project.addNote(c, .{ .tick = 0, .length = 240, .key = 60 });
    try testing.expect(history.unsaved(&project)); // even before the edit is recorded
    try history.commit(&project);
    try history.commit(&project); // nothing changed: no step
    try testing.expectEqual(2, history.past.items.len);

    try testing.expect(try history.undo(&project));
    try testing.expectEqual(0, project.notes(c).len);
    try testing.expect(try history.undo(&project));
    try testing.expectEqual(0, project.channels.items.len);
    try testing.expect(!history.unsaved(&project));
    try testing.expect(!try history.undo(&project));

    try testing.expect(try history.redo(&project));
    try testing.expect(try history.redo(&project));
    try testing.expectEqual(1, project.notes(c).len);
    history.markSaved();
    try testing.expect(!history.unsaved(&project));

    // A new edit after an undo drops what could have been redone.
    try testing.expect(try history.undo(&project));
    project.bpm = 90;
    try testing.expect(!try history.redo(&project));
    try testing.expectEqual(90, project.bpm);
    try testing.expect(history.unsaved(&project));
}

test "undo keeps the view, and a sample that loads late reaches every state" {
    const gpa = testing.allocator;
    var project: Project = try .init(gpa);
    defer project.deinit();
    _ = try project.addChannel("c", "/c.wav", null);
    var history: History = try .init(gpa, &project);
    defer history.deinit();
    _ = project.setStep(0, 1, true);
    try history.commit(&project);
    try project.addPattern();
    project.mode = .song;

    const data = try gpa.dupe(f32, &.{0});
    const sample = try Shared.create(gpa, .{ .sample_rate = 48000, .channels = 1, .left = data, .right = data });
    defer sample.release(gpa);
    _ = project.fillSample("/c.wav", sample);
    history.fillSample("/c.wav", sample);

    try testing.expect(try history.undo(&project)); // the new pattern
    try testing.expectEqual(0, project.current);
    try testing.expectEqual(.song, project.mode);
    try testing.expect(try history.undo(&project)); // the step
    try testing.expectEqual(sample, project.channels.items[0].sample.?);
    try testing.expect(!project.step(0, 1));
}

test "keeps a limited number of steps" {
    const gpa = testing.allocator;
    var project: Project = try .init(gpa);
    defer project.deinit();
    var history: History = try .init(gpa, &project);
    defer history.deinit();
    for (0..max_steps + 5) |i| {
        project.bpm = 100 + @as(f64, @floatFromInt(i));
        try history.commit(&project);
    }
    try testing.expectEqual(max_steps, history.past.items.len);
}
