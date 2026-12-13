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
const SinglyLinkedList = datastruct.SinglyLinkedList;
const global = @import("global.zig");
const io = @import("io.zig");
const net = io.net;
const posix = io.posix;
const serde = @import("serde.zig");

const log = std.log.scoped(.profiler);

pub var profiler: Profiler = undefined;

const Profiler = struct {
    arena: heap.ArenaAllocator,
    future: Io.Future(void),

    accept_fd: posix.fd_t,
    accept_c: io.Completion,
    timer_c: io.Completion,

    connections: SinglyLinkedList(Connection),

    client_fd: posix.fd_t,
    connected: bool,
    connect_c: io.Completion,
    client_send_c: io.Completion,
    send_buffer: [1024]u8,

    stop: io.Waker,
    stop_c: io.Completion,

    next_id: atomic.Value(u64),
    threads: atomic.Value(?*Thread),
};

pub fn init() !void {
    if (!enabled) return;

    profiler = .{
        .client_send_c = .noop,
        .send_buffer = undefined,
        .connect_c = .noop,
        .accept_c = .noop,
        .arena = .init(global.gpa),
        .stop = .noop,
        .stop_c = .noop,
        .timer_c = .noop,
        .future = undefined,
        .next_id = .init(0),
        .threads = .init(null),
        .accept_fd = undefined,
        .connections = .empty,
        .client_fd = undefined,
        .connected = false,
    };

    errdefer profiler.arena.deinit();

    const addr = try net.IpAddress.parseIp4("127.0.0.1", 3131);
    const fd = try io.tcp(addr);
    errdefer posix.close(fd);

    try io.listen(fd, addr);

    profiler.accept_fd = fd;

    profiler.client_fd = try posix.socket(
        posix.posixAddressFamily(&addr),
        posix.SOCK.NONBLOCK | posix.SOCK.STREAM | posix.SOCK.CLOEXEC,
        posix.IPPROTO.TCP,
    );

    errdefer posix.close(profiler.client_fd);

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
    posix.close(profiler.client_fd);
    posix.close(profiler.accept_fd);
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

    io.accept(&profiler.accept_c, acceptCallback, profiler.accept_fd);

    const addr = try net.IpAddress.parseIp4("127.0.0.1", 3131);
    io.connect(&profiler.connect_c, connectCallback, profiler.client_fd, addr);

    profiler.stop = try io.await(&profiler.stop_c, stopCallback);

    io.timer(&profiler.timer_c, tickCallback, 16);

    started.set(global.io);

    io.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };
}

fn acceptCallback(_: *io.Completion, res: anyerror!i32) bool {
    accept(res catch unreachable) catch |err| log.err("{}", .{err});
    return false;
}

fn connectCallback(_: *io.Completion, res: anyerror!void) bool {
    res catch unreachable;
    profiler.connected = true;
    log.debug("client connected", .{});
    return false;
}

fn accept(fd: i32) !void {
    const arena = profiler.arena.allocator();
    const connection = try arena.create(Connection);
    connection.* = .{
        .recv_c = .noop,
        .send_c = .noop,
        .fd = fd,
        .recv_buffer = undefined,
    };
    profiler.connections.append(connection);

    log.debug("server accepts", .{});

    io.recv(&connection.recv_c, recvCallback, fd, &connection.recv_buffer);
}

pub fn recvCallback(c: *io.Completion, res: io.RecvError!usize) bool {
    const connection: *Connection = @fieldParentPtr("recv_c", c);

    const n = res catch |err| switch (err) {
        error.WouldBlock => return true,
        else => {
            log.err("server recv err={}", .{err});
            return false;
        },
    };

    // The peer closed the connection.
    if (n == 0) return false;

    // TCP is a byte stream: several sends can arrive in one recv.
    log.debug("server recv: {any}", .{connection.recv_buffer[0..n]});
    return true;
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

var acc: u8 = 0;
fn __tick() !void {
    const t_arena = global.tarena();
    defer global.treset();

    var curr = profiler.threads.load(.monotonic);

    if (profiler.connected and profiler.client_send_c.state == .idle) {
        profiler.send_buffer[0] = acc;
        io.send(&profiler.client_send_c, sendCallback, profiler.client_fd, profiler.send_buffer[0..1]);
        log.debug("sended: {}", .{acc});
        acc +%= 1;
    }

    while (curr) |t| : (curr = t.next) {
        const buffer = t.queue.pop(t_arena, global.io) catch continue;
        _ = buffer;

        // try profiler.writer.interface.writeAll(buffer);
    }
}

fn sendCallback(c: *io.Completion, r: anyerror!usize) bool {
    _ = r catch unreachable;
    _ = c;
    return false;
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

const Connection = struct {
    next: ?*Connection = null,
    fd: posix.fd_t,
    recv_c: io.Completion,
    recv_buffer: [1024]u8,
    send_c: io.Completion,
};
