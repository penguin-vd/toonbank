//! Threads that help the audio thread through a block: it hands them a job of tasks (a plugin
//! each, or an insert each), takes tasks itself too, and spins until all are done. The order in
//! which results are added up stays the caller's, so the output is the same with any number of
//! workers, or none.
//!
//! Between jobs a worker spins for a moment, as the next stage of the block follows soon, then
//! sleeps on a futex until the next job. Starting a job wakes sleepers (a system call that never
//! blocks); waiting for the last task is the one wait the audio thread has, and only on its own
//! workers. Nothing here allocates once started.

const std = @import("std");

pub const max_threads = 15;
/// Checks of the job word before a worker sleeps: some tens of microseconds.
const spin_checks = 20_000;

pub const Workers = struct {
    /// The job, in one word so a claim is checked against one job only: the generation in the
    /// high half, then its number of tasks, then the next task to claim (16 bits each). A worker
    /// late from the last job can't take a task of the next one by its count.
    state: std.atomic.Value(u64) = .init(0),
    /// The generation alone, for sleeping on.
    generation: std.atomic.Value(u32) = .init(0),
    /// Tasks of the current job finished.
    done: std.atomic.Value(u32) = .init(0),
    sleepers: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    /// The current job; read by a worker only after it claimed one of its tasks.
    context: *anyopaque = undefined,
    task: *const fn (*anyopaque, u32) void = undefined,
    /// Threads running `loop`.
    count: usize = 0,
    /// Those started by `startPlain`.
    plain: [max_threads]std.Thread = undefined,
    plain_count: usize = 0,

    /// How many workers suit this machine: one less than its cores (not counting a core's
    /// second thread), at most `max_threads`.
    pub fn suggested() usize {
        const cpus = std.Thread.getCpuCount() catch 1;
        const cores = @max(1, cpus / 2);
        return @min(max_threads, cores - 1);
    }

    /// Starts `n` ordinary threads (not real-time): for rendering to a file.
    pub fn startPlain(self: *Workers, n: usize) !void {
        for (0..@min(n, max_threads)) |_| {
            self.plain[self.plain_count] = try std.Thread.spawn(.{}, loop, .{self});
            self.plain_count += 1;
        }
    }

    /// Ends every worker's `loop` and waits for those `startPlain` started; a backend joins its
    /// own.
    pub fn stop(self: *Workers) void {
        self.stopping.store(true, .release);
        _ = self.generation.fetchAdd(1, .release);
        futexWake(&self.generation);
        for (self.plain[0..self.plain_count]) |thread| thread.join();
        self.plain_count = 0;
    }

    /// A worker's life: call it from a thread of the backend's (real-time, for JACK).
    pub fn loop(self: *Workers) void {
        _ = @atomicRmw(usize, &self.count, .Add, 1, .acq_rel);
        defer _ = @atomicRmw(usize, &self.count, .Sub, 1, .acq_rel);
        var seen = self.generation.load(.acquire);
        while (true) {
            var checks: usize = 0;
            while (self.generation.load(.acquire) == seen and checks < spin_checks) : (checks += 1) std.atomic.spinLoopHint();
            if (self.generation.load(.acquire) == seen) {
                // Sequentially consistent with `run`'s publish and look: either it sees this
                // sleeper, or the wait sees its new generation.
                _ = self.sleepers.fetchAdd(1, .seq_cst);
                // A job published after the load above changes the word, so this returns.
                futexWait(&self.generation, seen);
                _ = self.sleepers.fetchSub(1, .seq_cst);
            }
            if (self.stopping.load(.acquire)) return;
            seen = self.generation.load(.acquire);
            self.work(seen);
        }
    }

    /// Takes tasks of job `generation` until there are none left.
    fn work(self: *Workers, generation: u32) void {
        while (true) {
            var state = self.state.load(.acquire);
            const index: u32 = while (true) {
                if (@as(u32, @truncate(state >> 32)) != generation) return;
                const total: u32 = @as(u16, @truncate(state >> 16));
                const next: u32 = @as(u16, @truncate(state));
                if (next >= total) return;
                state = self.state.cmpxchgWeak(state, state + 1, .acq_rel, .acquire) orelse break next;
            };
            self.task(self.context, index);
            _ = self.done.fetchAdd(1, .release);
        }
    }

    /// Runs `task(context, i)` for every `i` below `tasks`, spread over the workers and this
    /// thread; returns when all are done. With no workers, or one task, they run here in order.
    pub fn run(maybe: ?*Workers, tasks: u32, context: anytype, comptime task: fn (@TypeOf(context), u32) void) void {
        const Context = @TypeOf(context);
        const self = maybe orelse return serial(tasks, context, task);
        if (tasks < 2 or @atomicLoad(usize, &self.count, .acquire) == 0) return serial(tasks, context, task);
        std.debug.assert(tasks <= std.math.maxInt(u16));
        const generation = self.generation.load(.monotonic) +% 1;
        self.context = @ptrCast(@constCast(context));
        self.task = struct {
            fn call(raw: *anyopaque, i: u32) void {
                task(@ptrCast(@alignCast(raw)), i);
            }
        }.call;
        self.done.store(0, .monotonic);
        self.state.store(@as(u64, generation) << 32 | @as(u64, tasks) << 16, .release);
        self.generation.store(generation, .seq_cst);
        if (self.sleepers.load(.seq_cst) > 0) futexWake(&self.generation);
        self.work(generation);
        while (self.done.load(.acquire) < tasks) std.atomic.spinLoopHint();
        _ = Context;
    }

    fn serial(tasks: u32, context: anytype, comptime task: fn (@TypeOf(context), u32) void) void {
        for (0..tasks) |i| task(context, @intCast(i));
    }
};

const linux = std.os.linux;

/// Sleeps while `word` holds `expected`; may wake for nothing.
fn futexWait(word: *const std.atomic.Value(u32), expected: u32) void {
    _ = linux.futex_4arg(&word.raw, .{ .cmd = .WAIT, .private = true }, expected, null);
}

/// Wakes every thread sleeping on `word`. Never blocks.
fn futexWake(word: *const std.atomic.Value(u32)) void {
    _ = linux.futex_3arg(&word.raw, .{ .cmd = .WAKE, .private = true }, max_threads);
}

test "every task runs once, with workers or without" {
    const Count = struct {
        hits: [1000]std.atomic.Value(u32) = @splat(.init(0)),

        fn task(self: *@This(), i: u32) void {
            _ = self.hits[i].fetchAdd(1, .monotonic);
            // Some work, so the tasks spread.
            var x: u64 = i;
            for (0..200) |_| x = x *% 6364136223846793005 +% 1;
            std.mem.doNotOptimizeAway(x);
        }
    };
    var workers: Workers = .{};
    try workers.startPlain(3);
    defer workers.stop();
    var count: Count = .{};
    for (0..200) |_| Workers.run(&workers, 1000, &count, Count.task);
    Workers.run(null, 1000, &count, Count.task);
    for (&count.hits) |*hit| try std.testing.expectEqual(201, hit.load(.monotonic));
}

test "a task never runs outside its job when the jobs change size" {
    // The mixer's pattern: one job per layer, each with its own number of tasks, back to back.
    // A worker late from one job must not claim a task against the next job's count.
    const Layers = struct {
        len: u32 = 0,
        hits: [8]std.atomic.Value(u32) = @splat(.init(0)),
        outside: std.atomic.Value(u32) = .init(0),

        fn task(self: *@This(), i: u32) void {
            if (i >= @atomicLoad(u32, &self.len, .acquire)) {
                _ = self.outside.fetchAdd(1, .monotonic);
                return;
            }
            _ = self.hits[i].fetchAdd(1, .monotonic);
        }
    };
    var workers: Workers = .{};
    try workers.startPlain(3);
    defer workers.stop();
    var layers: Layers = .{};
    const sizes = [_]u32{ 2, 5, 2, 3, 8, 2, 4 };
    for (0..30_000) |round| {
        const n = sizes[round % sizes.len];
        @atomicStore(u32, &layers.len, n, .release);
        for (&layers.hits) |*hit| hit.store(0, .monotonic);
        Workers.run(&workers, n, &layers, Layers.task);
        for (layers.hits[0..n]) |*hit| try std.testing.expectEqual(1, hit.load(.monotonic));
        for (layers.hits[n..]) |*hit| try std.testing.expectEqual(0, hit.load(.monotonic));
    }
    try std.testing.expectEqual(0, layers.outside.load(.monotonic));
}
