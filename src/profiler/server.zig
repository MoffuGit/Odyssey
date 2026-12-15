const std = @import("std");
const mem = std.mem;
const Io = std.Io;

const ChunkAllocator = @import("../chunk_allocator.zig");
const constants = @import("../constants.zig");
const profiler_message_size_max = constants.profiler_message_size_max;
const core = @import("../core.zig");
const datastruct = @import("../datastruct.zig");
const DoublyLinkedList = datastruct.DoublyLinkedList;
const global = @import("../global.zig");
const io = @import("../io.zig");
const net = io.net;
const posix = io.posix;
const serde = @import("../serde.zig");
const common = @import("common.zig");

const log = std.log.scoped(.profiler);

pub var server: Server = undefined;

const Server = struct {
    chunks: ChunkAllocator,
    state: State,

    accept_fd: posix.fd_t,
    accept_c: io.Completion,
    cancel_c: io.Completion,

    connections: DoublyLinkedList(Connection),

    restart: ?net.IpAddress,
};

const State = enum {
    stopped,
    listening,
    stopping,
};

pub fn init() void {
    server = .{
        .chunks = .init(global.gpa),
        .state = .stopped,
        .accept_fd = undefined,
        .accept_c = .noop,
        .cancel_c = .noop,
        .connections = .empty,
        .restart = null,
    };
}

pub fn deinit() void {
    if (server.accept_c.state != .idle) posix.close(server.accept_fd);

    while (server.connections.first) |connection| destroy(connection);

    server.chunks.deinit();
    server = undefined;
}

pub fn start(addr: net.IpAddress) !void {
    switch (server.state) {
        .stopped => {},
        .listening, .stopping => {
            stop();
            server.restart = addr;
            return;
        },
    }

    const fd = try io.tcp(addr);
    errdefer posix.close(fd);

    try io.listen(fd, addr);

    server.accept_fd = fd;
    server.state = .listening;
    io.accept(&server.accept_c, __accept, server.accept_fd);
}

pub fn stop() void {
    server.restart = null;

    if (server.state != .listening) return;

    server.state = .stopping;

    io.cancel(&server.cancel_c, __cancel, &server.accept_c);

    var it = server.connections.first;
    while (it) |connection| : (it = connection.next) {
        io.shutdown(&connection.shutdown_c, __shutdown, connection.fd);
    }
}

fn settle() void {
    if (server.state != .stopping or
        server.accept_c.state != .idle or
        server.cancel_c.state != .idle or
        server.connections.first != null) return;

    server.state = .stopped;

    if (server.restart) |addr| {
        server.restart = null;
        start(addr) catch |err| log.err("Restart err={}", .{err});
    }
}

fn __cancel(_: *io.Completion, _: void) bool {
    settle();
    return false;
}

fn __accept(_: *io.Completion, res: anyerror!posix.fd_t) bool {
    if (server.state != .listening) {
        if (res) |fd| posix.close(fd) else |_| {}

        posix.close(server.accept_fd);
        settle();
        return false;
    }

    const fd = res catch |err| {
        log.err("Accept err={}", .{err});
        return true;
    };

    accept(fd) catch |err| {
        log.err("Accept err={}", .{err});
        posix.close(fd);
    };

    return true;
}

fn accept(fd: posix.fd_t) !void {
    const chunks = server.chunks.allocator();

    const connection = try chunks.create(Connection);
    errdefer chunks.destroy(connection);

    connection.* = .{
        .recv_size = 0,
        .recv_c = .noop,
        .shutdown_c = .noop,
        .fd = fd,
        .recv_buffer = try global.gpa.alloc(u8, profiler_message_size_max),
    };

    server.connections.append(connection);

    io.recv(&connection.recv_c, __recv, fd, connection.recv_buffer);
}

fn close(connection: *Connection) void {
    if (connection.recv_c.state != .idle or
        connection.shutdown_c.state != .idle) return;

    destroy(connection);
    settle();
}

fn __shutdown(c: *io.Completion, res: io.ShutdownError!void) bool {
    const connection: *Connection = @fieldParentPtr("shutdown_c", c);

    res catch |err| log.err("Shutdown err={}", .{err});
    close(connection);

    return false;
}

fn destroy(connection: *Connection) void {
    server.connections.remove(connection);
    posix.close(connection.fd);
    global.gpa.free(connection.recv_buffer);
    server.chunks.allocator().destroy(connection);
}

pub fn __recv(c: *io.Completion, res: io.RecvError!usize) bool {
    const connection: *Connection = @fieldParentPtr("recv_c", c);

    const recv = res catch |err| switch (err) {
        error.WouldBlock => return true,
        else => {
            log.err("Recv err={}", .{err});
            close(connection);
            return false;
        },
    };

    if (recv == 0) {
        close(connection);
        return false;
    }

    connection.recv_size += @intCast(recv);

    process(connection) catch |err| {
        log.err("Process err={}", .{err});
        close(connection);
        return false;
    };

    io.recv(&connection.recv_c, __recv, connection.fd, connection.recv_buffer[connection.recv_size..]);

    return false;
}

fn process(connection: *Connection) !void {
    var offset: usize = 0;

    while (true) {
        const available = connection.recv_buffer[offset..connection.recv_size];
        if (available.len < common.header_size) break;

        const header = mem.bytesToValue(common.Header, available[0..common.header_size]);
        if (header.payload_size > profiler_message_size_max - common.header_size) {
            return error.PayloadTooLarge;
        }

        const packet_size = common.header_size + header.payload_size;
        if (available.len < packet_size) break;

        try processPayload(available[common.header_size..packet_size]);

        offset += packet_size;
    }

    const rest = connection.recv_buffer[offset..connection.recv_size];
    @memmove(connection.recv_buffer[0..rest.len], rest);
    connection.recv_size = @intCast(rest.len);
}

fn processPayload(payload: []const u8) !void {
    var reader: Io.Reader = .fixed(payload);

    while (reader.bufferedLen() > 0) {
        const t_arena = global.tarena();
        defer global.treset();

        var msg: common.Message = undefined;
        try serde.deserialize(&reader, common.Message, &msg, t_arena);

        switch (msg.event) {
            .enter_zone => |zone| log.debug(
                "msg id={d} thread={d} ts={d} enter_zone scope={s} module={s} file={s} fn={s} str={s}",
                .{ msg.id, msg.thread_id, msg.timestamp.nanoseconds, zone.scope, zone.module, zone.file, zone.fn_name, zone.str },
            ),
            .leave_zone => log.debug(
                "msg id={d} thread={d} ts={d} leave_zone",
                .{ msg.id, msg.thread_id, msg.timestamp.nanoseconds },
            ),
            .mark_frame => log.debug("frame mark", .{}),
            .thread_name => |str| log.debug("thread name: {s}", .{str}),
        }
    }
}

const Connection = struct {
    next: ?*Connection = null,
    prev: ?*Connection = null,
    fd: posix.fd_t,
    recv_c: io.Completion,
    shutdown_c: io.Completion,
    recv_buffer: []u8,
    recv_size: u32,
};
