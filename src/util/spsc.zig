//! Lock-free single-producer single-consumer ring buffer, the only way the UI and audio
//! threads talk to each other.

const std = @import("std");

/// Exactly one thread may call `push`, and exactly one (other) thread `peek`/`pop`.
/// Neither ever blocks, allocates or spins.
pub fn SpscQueue(comptime T: type, comptime capacity: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity));

    return struct {
        const Self = @This();
        const mask = capacity - 1;
        pub const len = capacity;

        // Free-running counters; each on its own cache line so the two threads don't contend.
        head: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0), // consumer
        tail: std.atomic.Value(usize) align(std.atomic.cache_line) = .init(0), // producer
        items: [capacity]T align(std.atomic.cache_line) = undefined,

        /// Producer side. Returns false, dropping nothing already queued, when full.
        pub fn push(self: *Self, item: T) bool {
            const tail = self.tail.load(.monotonic);
            const head = self.head.load(.acquire);
            if (tail -% head == capacity) return false;
            self.items[tail & mask] = item;
            self.tail.store(tail +% 1, .release);
            return true;
        }

        /// Consumer side: the oldest item, left in the queue.
        pub fn peek(self: *Self) ?T {
            const head = self.head.load(.monotonic);
            const tail = self.tail.load(.acquire);
            if (head == tail) return null;
            return self.items[head & mask];
        }

        /// Consumer side.
        pub fn pop(self: *Self) ?T {
            const item = self.peek() orelse return null;
            self.head.store(self.head.load(.monotonic) +% 1, .release);
            return item;
        }
    };
}

test "keeps order, reports full and empty, wraps around" {
    var q: SpscQueue(u32, 4) = .{};
    try std.testing.expectEqual(null, q.pop());
    var round: u32 = 0;
    while (round < 3) : (round += 1) {
        for (0..4) |i| try std.testing.expect(q.push(@intCast(i)));
        try std.testing.expect(!q.push(99));
        try std.testing.expectEqual(0, q.peek());
        for (0..4) |i| try std.testing.expectEqual(@as(u32, @intCast(i)), q.pop());
        try std.testing.expectEqual(null, q.pop());
    }
}

test "passes everything across two threads" {
    const Queue = SpscQueue(u64, 64);
    const count = 200_000;
    var q: Queue = .{};
    const producer = try std.Thread.spawn(.{}, struct {
        fn run(queue: *Queue) void {
            var i: u64 = 0;
            while (i < count) {
                if (queue.push(i)) i += 1 else std.atomic.spinLoopHint();
            }
        }
    }.run, .{&q});
    defer producer.join();

    var expected: u64 = 0;
    var ordered = true;
    while (expected < count) {
        if (q.pop()) |value| {
            ordered = ordered and value == expected;
            expected += 1;
        } else std.atomic.spinLoopHint();
    }
    try std.testing.expect(ordered);
}
