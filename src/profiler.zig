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

const constants = @import("constants.zig");
const profiler_message_size_max = constants.profiler_message_size_max;
const backoff_min_ms = constants.profiler_connect_backoff_min_ms;
const backoff_max_ms = constants.profiler_connect_backoff_max_ms;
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

const buffer_count = 2;

pub var profiler: if (enabled) Profiler else struct {} = undefined;

const Profiler = struct {
    arena: heap.ArenaAllocator,
    future: Io.Future(void),

    stop: io.Waker,
    stop_c: io.Completion,
    timer_c: io.Completion,
    client_c: io.Completion,

    addr: net.IpAddress,
    fd: posix.fd_t,
    connected: bool,
    backoff_ms: u64,
    inflight: []const u8,

    buffers: [buffer_count][]u8,
    tick: u64,

    load: heap.FixedBufferAllocator,

    target: ?*Thread,
    threads: atomic.Value(?*Thread),

    next_id: atomic.Value(u64),
};

pub fn init(addr: net.IpAddress) !void {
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
        .addr = addr,
        .fd = undefined,
        .connected = false,
        .backoff_ms = backoff_min_ms,
        .inflight = &.{},
    };

    const arena = profiler.arena.allocator();
    errdefer profiler.arena.deinit();

    for (0..2) |idx| {
        profiler.buffers[idx] = try arena.alloc(u8, profiler_message_size_max);
    }

    profiler.load = .init(loadBuffer()[common.header_size..]);

    profiler.fd = try clientSocket();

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

    io.connect(&profiler.client_c, __connect, profiler.fd, profiler.addr);

    profiler.stop = try io.await(&profiler.stop_c, __stop);

    io.timer(&profiler.timer_c, __tick, 16);

    started.set(global.io);

    io.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };
}

fn __connect(_: *io.Completion, res: io.ConnectError!void) bool {
    res catch {
        reconnect();
        return false;
    };

    profiler.connected = true;

    if (profiler.inflight.len > 0) {
        io.send(&profiler.client_c, __send, profiler.fd, profiler.inflight);
    }

    return false;
}

fn reconnect() void {
    profiler.connected = false;

    posix.close(profiler.fd);
    profiler.fd = clientSocket() catch unreachable;

    io.timer(&profiler.client_c, __retryConnect, profiler.backoff_ms);
    profiler.backoff_ms = @min(profiler.backoff_ms * 2, backoff_max_ms);
}

fn clientSocket() !posix.fd_t {
    const fd = try posix.socket(
        posix.posixAddressFamily(&profiler.addr),
        posix.SOCK.NONBLOCK | posix.SOCK.STREAM | posix.SOCK.CLOEXEC,
        posix.IPPROTO.TCP,
    );
    errdefer posix.close(fd);

    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, &std.mem.toBytes(@as(c_int, 1)));

    return fd;
}

fn __retryConnect(_: *io.Completion, res: anyerror!void) bool {
    res catch return false;

    io.connect(&profiler.client_c, __connect, profiler.fd, profiler.addr);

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
        const buffer = loadBuffer();
        const header: *common.Header = @ptrCast(@alignCast(buffer[0..common.header_size]));
        header.payload_size = profiler.load.end_index;

        profiler.inflight = buffer[0 .. header.payload_size + common.header_size];
        io.send(&profiler.client_c, __send, profiler.fd, profiler.inflight);

        profiler.tick +%= 1;
        profiler.load = .init(loadBuffer()[common.header_size..]);
    }
}

fn loadBuffer() []u8 {
    return profiler.buffers[profiler.tick % buffer_count];
}

fn __send(c: *io.Completion, r: io.SendError!usize) bool {
    const n = r catch |err| {
        if (err == error.WouldBlock) return true;

        log.err("client send err={}", .{err});
        reconnect();
        return false;
    };

    const missing = c.operation.send.buffer.slice[n..];

    if (missing.len > 0) {
        c.operation.send.buffer.slice = missing;
        return true;
    }

    profiler.inflight = &.{};
    profiler.backoff_ms = backoff_min_ms;
    return false;
}

fn pushMsg(evt: common.Event) void {
    const t = thread();

    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    serde.serialize(&writer, common.Message, .{
        .id = t.next_msg_id,
        .thread_id = t.id,
        .timestamp = .now(global.io, .awake),
        .event = evt,
    }) catch unreachable;

    t.next_msg_id += 1;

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
        .next_msg_id = 0,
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
    return if (enabled) struct {
        pub fn enter(
            source: SourceLocation,
            comptime format: []const u8,
            args: anytype,
        ) void {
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

        pub fn leave() void {
            pushMsg(.leave_zone);
        }

        pub fn markFrame() void {
            pushMsg(.mark_frame);
        }

        pub fn setThreadName(comptime format: []const u8, args: anytype) void {
            const t_arena = global.tarena();
            defer global.treset();

            const required = std.fmt.count(format, args);
            const buffer = t_arena.alloc(u8, required) catch @panic("OOM");
            const str = mem.print(buffer, format, args) catch unreachable;

            pushMsg(.{ .thread_name = str });
        }
    } else struct {
        pub fn enter(
            source: SourceLocation,
            comptime format: []const u8,
            args: anytype,
        ) void {
            _ = source;
            _ = format;
            _ = args;
        }

        pub fn leave() void {}

        pub fn markFrame() void {}

        pub fn setThreadName(comptime format: []const u8, args: anytype) void {
            _ = format;
            _ = args;
        }
    };
}

pub const default_profile_scope = .default;
pub const default = scoped(.default_profile_scope);

pub const enter = default.enter;
pub const leave = default.leave;
pub const markFrame = default.markFrame;
pub const setThreadName = default.setThreadName;

//
// pub fn msg() void {}
//

const Thread = struct {
    id: u64,
    next: ?*Thread = null,
    thread_name: ?[]const u8 = null,
    queue: queue.Spsc(u8),
    next_msg_id: u64,

    threadlocal var local: ?*Thread = null;
};
