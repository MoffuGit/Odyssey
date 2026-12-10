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
const serde = @import("../serde.zig");

const log = std.log.scoped(.core_thread);

var thread: Thread = undefined;

const Thread = struct {
    thread_safe_chunks: ChunkAllocator,
    arena: heap.ArenaAllocator,
    future: Io.Future(void),

    wakeup: async.Waker,
    wakeup_c: async.Completion,

    messages: queue.Spsc(u8),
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

    thread.messages = try .init(1024, arena);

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
    pushMsg(.stop) catch unreachable;

    thread.wakeup.wake() catch {};

    thread.future.await(global.io);

    thread.wakeup.deinit();

    thread.arena.deinit();
    thread.thread_safe_chunks.deinit();
}

fn run(started: *Io.Event, result: *anyerror!void) void {
    __run(started) catch |err| {
        result.* = err;
        started.set(global.io);
        return;
    };
}

fn __run(
    started: *Io.Event,
) !void {
    try async.init();
    defer async.deinit();

    try scanner.init();
    defer scanner.deinit();

    thread.wakeup = try async.await(&thread.wakeup_c, wakeupCallback);

    started.set(global.io);

    async.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };
}

fn wakeupCallback(_: *async.Completion, _: *async.Loop, res: anyerror!void) bool {
    res catch unreachable;

    flush() catch |err| log.err("Err={}", .{err});

    return true;
}

fn flush() !void {
    const t_arena = global.tarena();
    defer global.treset();

    const buffer = thread.messages.pop(t_arena, global.io) catch |err| switch (err) {
        error.Empty, error.Closed => return,
        else => return err,
    };

    // Each push writes one Message with no length prefix, so the popped bytes
    // hold every pending message back to back.
    var reader: Io.Reader = .fixed(buffer);
    while (reader.bufferedLen() > 0) {
        var msg: Message = undefined;
        try serde.deserialize(&reader, Message, &msg, t_arena);

        switch (msg) {
            .echo => |id| core.pushEvt(.{ .echo = id }),
            .open_worktree => |data| scanner.open(data.key, data.abs_path) catch |err| {
                log.err("Open worktree path=\"{s}\" err={}", .{ data.abs_path, err });
            },
            .close_worktree => |key| scanner.close(key),
            .stop => {
                scanner.stop();
                async.stop();
                thread.messages.close(global.io);
            },
        }
    }
}

pub fn wakeup() !void {
    try thread.wakeup.wake();
}

pub fn pushMsg(msg: Message) !void {
    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    serde.serialize(&writer, Message, msg) catch return;

    thread.messages.push(buffer[0..writer.end], global.io) catch {};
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
