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

const datastruct = @import("datastruct.zig");
const queue = datastruct.queue;
const global = @import("global.zig");
const io = @import("io.zig");
const serde = @import("serde.zig");

const log = std.log.scoped(.profiler);

pub var profiler: Profiler = undefined;

const Profiler = struct {
    arena: heap.ArenaAllocator,
    future: Io.Future(void),
    file: Io.File,
    writer: Io.File.Writer,
    buffer: [1024]u8,

    loop: io.Loop,
    timer_c: io.Completion,

    stop: io.Waker,
    stop_c: io.Completion,

    next_id: atomic.Value(u64),
    threads: atomic.Value(?*Thread),
};

pub fn init() !void {
    if (!enabled) return;

    profiler = .{
        .loop = undefined,
        .writer = undefined,
        .buffer = undefined,
        .arena = .init(global.gpa),
        .stop = .noop,
        .stop_c = .noop,
        .timer_c = .noop,
        .future = undefined,
        .file = undefined,
        .next_id = .init(0),
        .threads = .init(null),
    };

    try profiler.loop.init();
    defer profiler.loop.deinit();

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
    io.select(&profiler.loop);

    profiler.stop = try io.await(&profiler.stop_c, stopCallback);

    io.timer(&profiler.timer_c, tickCallback, 16);

    started.set(global.io);

    io.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };
}

fn stopCallback(_: *io.Completion, res: anyerror!void) bool {
    res catch unreachable;

    io.stop();

    return false;
}

fn tickCallback(_: *io.Completion, _: anyerror!void) bool {
    __tick() catch |err| log.err("Err={}", .{err});

    return true;
}

fn __tick() !void {
    const t_arena = global.tarena();
    defer global.treset();

    var curr = profiler.threads.load(.monotonic);

    while (curr) |t| : (curr = t.next) {
        const buffer = t.queue.pop(t_arena, global.io) catch continue;

        try profiler.writer.interface.writeAll(buffer);
    }
}

fn pushZone(event: Event, scope: []const u8) void {
    const t = thread();

    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    serde.serialize(&writer, Zone, .{
        .thread_id = t.id,
        .timestamp = .now(global.io, .awake),
        .event = event,
        .scope = scope,
    }) catch return;

    t.queue.push(buffer[0..writer.end], global.io) catch {};
}

fn thread() *Thread {
    if (Thread.local) |t| return t;

    const arena = profiler.arena.allocator();

    const t = arena.create(Thread) catch @panic("OOM");
    const id = profiler.next_id.fetchAdd(1, .monotonic);
    t.* = .{
        .id = id,
        .queue = queue.Spsc(u8).init(1024, arena) catch @panic("OOM"),
    };

    var head = profiler.threads.load(.monotonic);

    while (true) {
        t.next = head;
        head = profiler.threads.cmpxchgWeak(
            head,
            t,
            .release,
            .monotonic,
        ) orelse break;
    }

    Thread.local = t;

    return t;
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

            pushZone(
                .{ .start = .{
                    .module = source.module[0..source.module.len],
                    .file = source.file[0..source.file.len],
                    .fn_name = source.fn_name[0..source.fn_name.len],
                    .str = str,
                } },
                @tagName(scope),
            );
        }

        pub fn leave() void {
            if (!enabled) return;

            pushZone(.end, @tagName(scope));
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
    thread_id: u64,
    timestamp: Timestamp,
    event: Event,
    scope: []const u8,
};

pub const Event = union(enum) {
    start: struct {
        module: []const u8,
        file: []const u8,
        fn_name: []const u8,
        str: []const u8,
    },
    end,
};

const Thread = struct {
    id: u64,
    next: ?*Thread = null,
    thread_name: ?[]const u8 = null,
    queue: queue.Spsc(u8),

    threadlocal var local: ?*Thread = null;
};
