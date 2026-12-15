const std = @import("std");
const heap = std.heap;

const core = @import("../core.zig");
const global = @import("../global.zig");
const io = @import("../io.zig");
const net = io.net;
const posix = io.posix;
const datastruct = @import("../datastruct.zig");
const SinglyLinkedList = datastruct.SinglyLinkedList;

const log = std.log.scoped(.profiler);

pub var server: Server = undefined;

const Server = struct {
    arena: heap.ArenaAllocator,

    accept_fd: posix.fd_t,
    accept_c: io.Completion,
    connections: SinglyLinkedList(Connection),
};

pub fn init() !void {
    server = .{
        .arena = .init(global.gpa),
        .accept_c = .noop,
        .accept_fd = undefined,
        .connections = .empty,
    };

    errdefer server.arena.deinit();

    const addr = try net.IpAddress.parseIp4("127.0.0.1", 3131);
    const fd = try io.tcp(addr);
    errdefer posix.close(fd);

    try io.listen(fd, addr);

    server.accept_fd = fd;
    log.debug("server is accepting", .{});
    io.accept(&server.accept_c, __acept, server.accept_fd);
}

pub fn deinit() void {
    posix.close(server.accept_fd);
    server.arena.deinit();
    server = undefined;
}

fn __acept(_: *io.Completion, res: anyerror!i32) bool {
    accept(res catch unreachable) catch |err| log.err("{}", .{err});
    return true;
}

fn accept(fd: i32) !void {
    const arena = server.arena.allocator();
    const connection = try arena.create(Connection);
    connection.* = .{
        .recv_c = .noop,
        .send_c = .noop,
        .fd = fd,
        .recv_buffer = undefined,
    };
    server.connections.append(connection);

    log.debug("server accepts", .{});

    io.recv(&connection.recv_c, __recv, fd, &connection.recv_buffer);
}

pub fn __recv(c: *io.Completion, res: io.RecvError!usize) bool {
    const connection: *Connection = @fieldParentPtr("recv_c", c);

    const n = res catch |err| switch (err) {
        error.WouldBlock => return true,
        else => {
            log.err("server recv err={}", .{err});
            return false;
        },
    };

    if (n == 0) return false;

    log.debug("server recv {d} bytes: {x}", .{ n, connection.recv_buffer[0..n] });
    return true;
}

const Connection = struct {
    next: ?*Connection = null,
    fd: posix.fd_t,
    recv_c: io.Completion,
    recv_buffer: [1024]u8,
    send_c: io.Completion,
};
