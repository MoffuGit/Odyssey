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
const SourceLocation = std.lang.SourceLocation;

pub const enabled: bool = @import("profiler_options").profile;

const datastruct = @import("datastruct.zig");
const queue = datastruct.queue;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const global = @import("global.zig");
const io = @import("io.zig");
const net = io.net;
const posix = io.posix;
const common = @import("profiler/common.zig");
const serde = @import("serde.zig");

const log = std.log.scoped(.profiler);

const send_buffer_size = 64 * 1024;
const buffer_count = 2;

pub var profiler: Profiler = undefined;

const Profiler = struct {
    arena: heap.ArenaAllocator,
    future: Io.Future(void),

    stop: io.Waker,
    stop_c: io.Completion,
    timer_c: io.Completion,
    client_c: io.Completion,

    fd: posix.fd_t,
    connected: bool,

    buffers: [buffer_count][]u8,
    tick: u64,

    load: heap.FixedBufferAllocator,

    target: ?*Thread,
    threads: atomic.Value(?*Thread),

    next_id: atomic.Value(u64),
    next_msg_id: atomic.Value(u64),
};

pub fn init() !void {
    if (!enabled) return;

    profiler = .{
        .buffers = undefined,
        .tick = 0,
        .target = null,
        .load = undefined,
        .client_c = .noop,
        .arena = .init(global.gpa),
        .stop = .noop,
        .stop_c = .noop,
        .timer_c = .noop,
        .future = undefined,
        .next_id = .init(0),
        .threads = .init(null),
        .fd = undefined,
        .connected = false,
        .next_msg_id = .init(0),
    };

    const arena = profiler.arena.allocator();
    errdefer profiler.arena.deinit();

    for (0..2) |idx| {
        profiler.buffers[idx] = try arena.alloc(u8, send_buffer_size);
    }

    profiler.load = .init(profiler.buffers[profiler.tick][common.header_size..]);

    const addr = try net.IpAddress.parseIp4("127.0.0.1", 3131);

    profiler.fd = try posix.socket(
        posix.posixAddressFamily(&addr),
        posix.SOCK.NONBLOCK | posix.SOCK.STREAM | posix.SOCK.CLOEXEC,
        posix.IPPROTO.TCP,
    );

    errdefer posix.close(profiler.fd);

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
    posix.close(profiler.fd);
    profiler = undefined;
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
    var loop: io.Loop = undefined;

    try loop.init();
    defer loop.deinit();

    io.select(&loop);

    const addr = try net.IpAddress.parseIp4("127.0.0.1", 3131);
    io.connect(&profiler.client_c, __connect, profiler.fd, addr);

    profiler.stop = try io.await(&profiler.stop_c, __stop);

    io.timer(&profiler.timer_c, __tick, 16);

    started.set(global.io);

    io.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };
}

fn __connect(_: *io.Completion, res: io.ConnectError!void) bool {
    res catch {
        posix.close(profiler.fd);

        const addr = net.IpAddress.parseIp4("127.0.0.1", 3131) catch unreachable;

        profiler.fd = posix.socket(
            posix.posixAddressFamily(&addr),
            posix.SOCK.NONBLOCK | posix.SOCK.STREAM | posix.SOCK.CLOEXEC,
            posix.IPPROTO.TCP,
        ) catch unreachable;

        io.connect(&profiler.client_c, __connect, profiler.fd, addr);

        return false;
    };

    profiler.connected = true;
    return false;
}

fn __stop(_: *io.Completion, res: anyerror!void) bool {
    res catch unreachable;

    io.stop();

    return false;
}

fn __tick(_: *io.Completion, _: anyerror!void) bool {
    tick() catch |err| log.err("Tick err={}", .{err});

    return true;
}

fn tick() !void {
    const head = profiler.threads.load(.acquire) orelse return;
    const start = profiler.target orelse head;

    var curr = start;

    while (true) {
        _ = curr.queue.pop(profiler.load.allocator(), global.io) catch |err| {
            if (err == error.OutOfMemory) break;
        };

        if (curr.next) |n| {
            curr = n;
        } else {
            curr = head;
        }

        if (curr == start) break;
    }

    profiler.target = curr;

    if (profiler.connected and
        profiler.client_c.state == .idle and
        profiler.load.end_index > 0)
    {
        const loaded = profiler.load.buffer[0..profiler.load.end_index];
        profiler.tick +%= 1;
        profiler.load = .init(profiler.buffers[profiler.tick % buffer_count][common.header_size..]);

        io.send(&profiler.client_c, __send, profiler.fd, loaded);
    }
}

fn __send(c: *io.Completion, r: io.SendError!usize) bool {
    const n = r catch |err| {
        log.err("client send err={}", .{err});
        return false;
    };

    const missing = c.operation.send.buffer.slice[n..];

    if (missing.len > 0) {
        c.operation.send.buffer.slice = missing;
        return true;
    }

    return false;
}

fn pushMsg(evt: common.Event) void {
    const t = thread();

    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    serde.serialize(&writer, common.Message, .{
        .id = profiler.next_msg_id.fetchAdd(1, .monotonic),
        .thread_id = t.id,
        .timestamp = .now(global.io, .awake),
        .event = evt,
    }) catch unreachable;

    if (!t.queue.tryPush(buffer[0..writer.end])) {
        log.warn("consider ticking faster or making the queue bigger", .{});
    }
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

            pushMsg(.{ .enter_zone = .{
                .scope = @tagName(scope),
                .module = source.module[0..source.module.len],
                .file = source.file[0..source.file.len],
                .fn_name = source.fn_name[0..source.fn_name.len],
                .str = str,
            } });
        }
    };
}

pub const default_profile_scope = .default;
pub const default = scoped(.default_profile_scope);

pub const enter = default.enter;

pub fn leave() void {
    if (!enabled) return;

    pushMsg(.leave_zone);
}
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

const Thread = struct {
    id: u64,
    next: ?*Thread = null,
    thread_name: ?[]const u8 = null,
    queue: queue.Spsc(u8),

    threadlocal var local: ?*Thread = null;
};
