//I want to add access to the cpu counters
//for mac i can use this ones as a guide:
//https://github.com/verte-zerg/lauka
//https://codeberg.org/tensorush/scoop.git
//https://github.com/D-Berg/crap
//https://github.com/andrewrk/poop

const std = @import("std");
const Io = std.Io;
const Timestamp = Io.Timestamp;
const heap = std.heap;
const atomic = std.atomic;
const datastruct = @import("datastruct.zig");
const queue = datastruct.queue;

pub const enabled: bool = @import("profiler_options").profile;

const async = @import("async.zig");
const global = @import("global.zig");

const log = std.log.scoped(.profiler);

pub var profiler: Profiler = undefined;

const Profiler = if (enabled) struct {
    arena: heap.ArenaAllocator,
    future: Io.Future(void),

    timer_c: async.Completion,

    stop: async.Waker,
    stop_c: async.Completion,

    context: atomic.Value(?*Context) = .init(null),
} else struct {};

pub fn init() !void {
    if (!enabled) return;

    profiler = .{
        .arena = .init(global.gpa),
        .stop = .noop,
        .stop_c = .noop,
        .timer_c = .noop,
        .future = undefined,
    };

    errdefer profiler.arena.deinit();

    var started: Io.Event = .unset;
    var result: anyerror!void = {};

    var future = try global.io.concurrent(run, .{ &started, &result });
    started.waitUncancelable(global.io);

    result catch |err| {
        future.await(global.io);
        return err;
    };

    profiler.future = future;
}

pub fn deinit() void {
    if (!enabled) return;

    profiler.stop.wake() catch {};
    profiler.future.await(global.io);
    profiler.stop.deinit();
    profiler.arena.deinit();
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

    profiler.stop = try async.await(&profiler.stop_c, stopCallback);

    async.timer(&profiler.timer_c, tickCallback, 16);

    started.set(global.io);

    async.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };
}

fn stopCallback(_: *async.Completion, _: *async.Loop, res: anyerror!void) bool {
    res catch unreachable;

    async.stop();

    return false;
}

fn tickCallback(_: *async.Completion, _: *async.Loop, _: anyerror!void) bool {
    return true;
}

pub fn __enter(
    source: std.lang.SourceLocation,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const timestamp: Timestamp = .now(global.io, .awake);
    log.debug("{t} {}", .{ scope, timestamp });
    // _ = timestamp;
    // _ = scope;
    _ = source;
    _ = format;
    _ = args;
}

pub fn __leave(comptime scope: @EnumLiteral()) void {
    const timestamp: Timestamp = .now(global.io, .awake);
    log.debug("{t} {}", .{ scope, timestamp });
}

pub fn scoped(comptime scope: @EnumLiteral()) type {
    return struct {
        pub fn enter(
            source: std.lang.SourceLocation,
            comptime format: []const u8,
            args: anytype,
        ) void {
            __enter(source, scope, format, args);
        }

        pub fn leave() void {
            __leave(scope);
        }
    };
}

pub const default_profile_scope = .default;
pub const default = scoped(.default_profile_scope);

pub const enter = default.enter;
pub const leave = default.leave;
//
// pub fn msg() void {}
//
// pub fn setThreadName(str: "") void {
//     setThreadNamef("{s}", .{str});
// }
// pub fn setThreadNamef(comptime format: []const u8, args: anytype) void {
//     _ = format;
//     _ = args;
// }
// const Zone = struct {
//     timestamp: i16,
//     leaving: bool,
//     args: []const u8,
//     line: u64,
//     column: u64,
//     file_name: []const u8,
//     scope: @EnumLiteral(),
// };
//
// pub const Metadata = union(enum) {
//     end: i16,
//     start: struct {
//         timestamp: i16,
//         args: []const u8,
//         line: u64,
//         column: u64,
//         file_name: []const u8,
//         scope: @EnumLiteral(),
//     },
// };
pub fn context() *Context {
    if (Context.local) |ctx| return ctx.arena.allocator();

    const arena = profiler.arena.allocator();

    const ctx = arena.create(Context) catch @panic("OOM");

    ctx.* = .{
        .queue = .init(1024, arena) catch @panic("OOM"),
    };

    var head = profiler.arenas.load(.monotonic);

    while (true) {
        ctx.next = head;
        head = profiler.arenas.cmpxchgWeak(
            head,
            ctx,
            .release,
            .monotonic,
        ) orelse break;
    }

    Context.local = ctx;

    return ctx;
}

const Context = struct {
    next: ?*Context = null,
    thread_name: ?[]const u8 = null,
    queue: queue.Spsc(u8),

    threadlocal var local: ?*Context = null;
};
