//! Decodes samples on a worker thread, one at a time, so the window never waits for a disk.
//! The UI thread asks with `request` and collects with `poll`.

const std = @import("std");
const sample_zig = @import("sample.zig");
const Sample = sample_zig.Sample;
const Shared = sample_zig.Shared;

pub const Purpose = union(enum) {
    /// Audition it.
    preview,
    /// Make a new channel of it.
    add,
    /// Put it on the channel in this slot.
    replace: u8,
    /// Fill in the channels of an opened project that wait for this file.
    restore,
    /// Place it on the playlist as an audio clip.
    clip: struct { track: u8, start: u32 },
};

pub const Result = struct {
    /// Owned by the receiver.
    path: []const u8,
    purpose: Purpose,
    /// The receiver owns the reference.
    sample: anyerror!*Shared,
};

pub const Loader = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    queue: std.ArrayList(Request) = .empty,
    /// The one being decoded.
    job: ?*Job = null,
    /// Raised by `forget`: results of earlier requests are dropped.
    epoch: u32 = 0,

    const Request = struct { path: []const u8, purpose: Purpose, epoch: u32 };

    const Job = struct {
        thread: std.Thread,
        request: Request,
        done: std.atomic.Value(bool) = .init(false),
        /// Written by the worker before `done`.
        result: anyerror!Sample = undefined,

        fn run(job: *Job, gpa: std.mem.Allocator, io: std.Io) void {
            job.result = sample_zig.loadWav(gpa, io, job.request.path);
            job.done.store(true, .release);
        }
    };

    /// Waits for a decode in progress.
    pub fn deinit(self: *Loader) void {
        if (self.job) |job| {
            job.thread.join();
            if (job.result) |loaded| {
                var owned = loaded;
                owned.deinit(self.gpa);
            } else |_| {}
            self.gpa.free(job.request.path);
            self.gpa.destroy(job);
        }
        for (self.queue.items) |queued| self.gpa.free(queued.path);
        self.queue.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn request(self: *Loader, path: []const u8, purpose: Purpose) !void {
        // Only the latest audition matters.
        if (purpose == .preview) {
            var i: usize = 0;
            while (i < self.queue.items.len) {
                if (self.queue.items[i].purpose == .preview) {
                    self.gpa.free(self.queue.orderedRemove(i).path);
                } else i += 1;
            }
        }
        const owned = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(owned);
        try self.queue.append(self.gpa, .{ .path = owned, .purpose = purpose, .epoch = self.epoch });
    }

    /// Drops every request made so far, including the one being decoded.
    pub fn forget(self: *Loader) void {
        self.epoch += 1;
        for (self.queue.items) |queued| self.gpa.free(queued.path);
        self.queue.clearRetainingCapacity();
    }

    pub fn busy(self: *const Loader) bool {
        return self.job != null or self.queue.items.len > 0;
    }

    /// Hands over a finished decode, if there is one, and starts the next. Never blocks on it.
    pub fn poll(self: *Loader) ?Result {
        var result: ?Result = null;
        if (self.job) |job| {
            if (!job.done.load(.acquire)) return null;
            job.thread.join();
            if (job.request.epoch == self.epoch) {
                result = .{
                    .path = job.request.path,
                    .purpose = job.request.purpose,
                    .sample = if (job.result) |loaded| Shared.create(self.gpa, loaded) else |err| err,
                };
            } else {
                if (job.result) |loaded| {
                    var unwanted = loaded;
                    unwanted.deinit(self.gpa);
                } else |_| {}
                self.gpa.free(job.request.path);
            }
            self.gpa.destroy(job);
            self.job = null;
        }
        self.startNext() catch |err| {
            // It stays queued, and the next poll tries again.
            std.log.err("can't start a decode: {s}", .{@errorName(err)});
        };
        return result;
    }

    fn startNext(self: *Loader) !void {
        if (self.job != null or self.queue.items.len == 0) return;
        const job = try self.gpa.create(Job);
        errdefer self.gpa.destroy(job);
        job.* = .{ .thread = undefined, .request = self.queue.items[0] };
        job.thread = try .spawn(.{}, Job.run, .{ job, self.gpa, self.io });
        _ = self.queue.orderedRemove(0);
        self.job = job;
    }
};

test "decodes in the background and reports failures" {
    const gpa = std.testing.allocator;
    var loader: Loader = .{ .gpa = gpa, .io = std.testing.io };
    defer loader.deinit();
    try loader.request("/nonexistent/old.wav", .preview);
    try loader.request("/nonexistent/new.wav", .preview);
    try std.testing.expectEqual(1, loader.queue.items.len);
    // Bounded, so a loader that loses its job fails here instead of hanging.
    var waited: u32 = 0;
    const result = while (waited < 5000) : (waited += 1) {
        if (loader.poll()) |r| break r;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.NeverFinished;
    defer gpa.free(result.path);
    try std.testing.expectEqualStrings("/nonexistent/new.wav", result.path);
    try std.testing.expectError(error.FileNotFound, result.sample);
    try std.testing.expect(!loader.busy());
}

test "forgetting drops what was asked for, even mid-decode" {
    const gpa = std.testing.allocator;
    var loader: Loader = .{ .gpa = gpa, .io = std.testing.io };
    defer loader.deinit();
    try loader.request("/nonexistent/a.wav", .restore);
    try loader.request("/nonexistent/b.wav", .restore);
    try std.testing.expectEqual(null, loader.poll()); // starts the first
    loader.forget();
    var waited: u32 = 0;
    while (loader.busy()) : (waited += 1) {
        if (waited == 5000) return error.NeverFinished;
        try std.testing.expectEqual(null, loader.poll());
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}
