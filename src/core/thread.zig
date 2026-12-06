const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const heap = std.heap;

const async = @import("../async.zig");
const ChunkAllocator = @import("../chunk_allocator.zig");
const core = @import("../core.zig");
const datastruct = @import("../datastruct.zig");
const queue = datastruct.queue;
const slotmap = datastruct.slotmap;
const Slotmap = slotmap.SlotMap;
const Key = slotmap.Key;
const global = @import("../global.zig");
const scanner = @import("scanner.zig");

const log = std.log.scoped(.core_thread);

var thread: Thread = undefined;

const Thread = struct {
    thread_safe_chunks: ChunkAllocator,
    arena: heap.ArenaAllocator,
    future: Io.Future(void),

    wakeup: async.Waker,
    wakeup_c: async.Completion,

    messages: queue.Spsc(Message),
};

pub fn init() !void {
    thread = .{
        .thread_safe_chunks = .initThreadSafe(global.gpa, global.io),
        .arena = .init(global.gpa),
        .messages = undefined,
        .wakeup = .noop,
        .wakeup_c = .noop,
        .future = undefined,
    };

    const arena = thread.arena.allocator();
    errdefer thread.arena.deinit();

    thread.messages = try .init(128, arena);

    var started: Io.Event = .unset;
    var result: anyerror!void = {};

    var future = try global.io.concurrent(run, .{ &started, &result });
    started.waitUncancelable(global.io);

    result catch |err| {
        future.await(global.io);
        return err;
    };

    thread.future = future;
}

pub fn deinit() void {
    pushMessage(.stop) catch unreachable;

    thread.wakeup.wake() catch {};

    thread.future.await(global.io);

    thread.wakeup.deinit();

    thread.arena.deinit();
    thread.thread_safe_chunks.deinit();
}

fn run(started: *Io.Event, result: *anyerror!void) void {
    async.init() catch |err| {
        result.* = err;
        started.set(global.io);
        return;
    };
    defer async.deinit();

    scanner.init() catch |err| {
        result.* = err;
        started.set(global.io);
        return;
    };
    defer scanner.deinit();

    thread.wakeup = async.await(&thread.wakeup_c, wakeupCallback) catch |err| {
        result.* = err;
        started.set(global.io);
        return;
    };

    started.set(global.io);

    async.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };
}

fn wakeupCallback(_: *async.Completion, _: *async.Loop, res: anyerror!void) bool {
    res catch unreachable;

    var buffer: [128]Message = undefined;
    const chunks = thread.thread_safe_chunks.threadSafeAllocator();

    const read = thread.messages.pop(&buffer);

    for (buffer[0..read]) |msg| {
        switch (msg) {
            .echo => |id| core.pushEvent(.{ .echo = id }),
            .open_worktree => |data| scanner.open(data.key, data.abs_path) catch |err| {
                log.err("Open worktree path=\"{s}\" err={}", .{ data.abs_path, err });
            },
            .close_worktree => |key| scanner.close(key),
            .stop => {
                scanner.stop();
                async.stop();
            },
        }

        switch (msg) {
            .echo, .close_worktree, .stop => {},
            .open_worktree => |data| chunks.free(data.abs_path),
        }
    }

    return true;
}

pub fn wakeup() !void {
    try thread.wakeup.wake();
}

pub fn pushMessage(msg: Message) !void {
    const chunks = thread.thread_safe_chunks.threadSafeAllocator();

    const dupe: Message = switch (msg) {
        .open_worktree => |data| .{
            .open_worktree = .{
                .abs_path = try chunks.dupe(u8, data.abs_path),
                .key = data.key,
            },
        },
        else => msg,
    };

    thread.messages.push(dupe);
}

pub const Message = union(enum) {
    echo: u64,
    open_worktree: struct {
        key: Key,
        abs_path: []const u8,
    },
    close_worktree: Key,
    stop,
};
