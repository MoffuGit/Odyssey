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
const mem = std.mem;
const meta = std.meta;
const SourceLocation = std.lang.SourceLocation;

pub const enabled: bool = @import("profiler_options").profile;

const async = @import("async.zig");
const datastruct = @import("datastruct.zig");
const queue = datastruct.queue;
const global = @import("global.zig");
const serde = @import("serde.zig");

const log = std.log.scoped(.profiler);

pub var profiler: Profiler = undefined;

const Profiler = struct {
    arena: heap.ArenaAllocator,
    future: Io.Future(void),
    file: Io.File,
    writer: Io.File.Writer,
    buffer: [1024]u8,

    timer_c: async.Completion,

    stop: async.Waker,
    stop_c: async.Completion,

    context: atomic.Value(?*Context) = .init(null),
};

pub fn init() !void {
    if (!enabled) return;

    profiler = .{
        .writer = undefined,
        .buffer = undefined,
        .arena = .init(global.gpa),
        .stop = .noop,
        .stop_c = .noop,
        .timer_c = .noop,
        .future = undefined,
        .file = undefined,
    };

    errdefer profiler.arena.deinit();

    profiler.file = try Io.Dir.createFile(.cwd(), global.io, "test/profile", .{});
    errdefer profiler.file.close(global.io);

    profiler.writer = profiler.file.writer(global.io, &profiler.buffer);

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
    profiler.file.close(global.io);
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
    __tick() catch |err| log.err("Err={}", .{err});

    return true;
}

fn __tick() !void {
    const t_arena = global.tarena();
    defer global.treset();

    var curr = profiler.context.load(.monotonic);

    while (curr) |ctx| : (curr = ctx.next) {
        const buffer = ctx.queue.pop(t_arena, global.io) catch continue;

        try profiler.writer.interface.writeAll(buffer);
    }
}

fn pushZone(zone: Zone) void {
    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    serde.serialize(&writer, Zone, zone) catch return;

    context().queue.push(buffer[0..writer.end], global.io) catch {};
}

fn context() *Context {
    if (Context.local) |ctx| return ctx;

    const arena = profiler.arena.allocator();

    const ctx = arena.create(Context) catch @panic("OOM");
    ctx.* = .{
        .queue = queue.Spsc(u8).init(1024, arena) catch @panic("OOM"),
    };

    var head = profiler.context.load(.monotonic);

    while (true) {
        ctx.next = head;
        head = profiler.context.cmpxchgWeak(
            head,
            ctx,
            .release,
            .monotonic,
        ) orelse break;
    }

    Context.local = ctx;

    return ctx;
}

pub fn scoped(comptime scope: @EnumLiteral()) type {
    return struct {
        pub fn enter(
            source: SourceLocation,
            comptime format: []const u8,
            args: anytype,
        ) void {
            if (!enabled) return;

            const t_arena = global.tarena();
            defer global.treset();

            const required = std.fmt.count(format, args);
            const buffer = t_arena.alloc(u8, required) catch @panic("OOM");
            const str = mem.print(buffer, format, args) catch unreachable;

            pushZone(.{
                .timestamp = .now(global.io, .awake),
                .metadata = .{
                    .start = .{
                        .str = str,
                        .module = source.module[0..source.module.len],
                        .file = source.file[0..source.file.len],
                        .fn_name = source.fn_name[0..source.fn_name.len],
                        .scope = @tagName(scope),
                    },
                },
            });
        }

        pub fn leave() void {
            if (!enabled) return;

            pushZone(.{
                .timestamp = .now(global.io, .awake),
                .metadata = .{ .end = @tagName(scope) },
            });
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

const Zone = struct {
    timestamp: Timestamp,
    metadata: Metadata,
};

pub const Metadata = union(enum) {
    end: []const u8,
    start: struct {
        str: []const u8,
        module: []const u8,
        file: []const u8,
        fn_name: []const u8,
        scope: []const u8,
    },
};

const Context = struct {
    next: ?*Context = null,
    thread_name: ?[]const u8 = null,
    queue: queue.Spsc(u8),

    threadlocal var local: ?*Context = null;
};
