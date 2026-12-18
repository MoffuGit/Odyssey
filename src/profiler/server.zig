const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const assert = std.debug.assert;

const ChunkAllocator = @import("../chunk_allocator.zig");
const constants = @import("../constants.zig");
const profiler_message_size_max = constants.profiler_message_size_max;
const datastruct = @import("../datastruct.zig");
const DoublyLinkedList = datastruct.DoublyLinkedList;
const HashTable = datastruct.HashTable;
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

    addr: ?net.IpAddress,

    fd: posix.fd_t,
    accept_c: io.Completion,
    cancel_c: io.Completion,
    waker: io.Waker,
    wake_c: io.Completion,

    state: State,
    connections: DoublyLinkedList(Connection),

    sessions: HashTable(u64, Session, Session.Context),
    next_session: u64,
};

const State = enum {
    stopped,
    active,
    stopping,
};

pub fn init() !void {
    server = .{
        .chunks = .init(global.gpa),
        .addr = null,
        .state = .stopped,
        .fd = undefined,
        .accept_c = .noop,
        .cancel_c = .noop,
        .waker = .noop,
        .wake_c = .noop,
        .connections = .empty,
        .sessions = undefined,
        .next_session = 1,
    };
    errdefer server.chunks.deinit();

    try server.sessions.init(64, .{}, server.chunks.allocator());
}

pub fn deinit() void {
    var iter = server.connections.iterator();
    while (iter.next()) |connection| {
        connection.deinit();
    }

    if (server.state != .stopped) posix.close(server.fd);
    server.waker.deinit();

    server.chunks.deinit();
    server = undefined;
}

pub fn start(addr: net.IpAddress) void {
    assert(server.state != .active);

    server.addr = addr;

    if (server.state != .stopped) return;

    server.waker = io.await(&server.wake_c, __wake) catch |err| {
        log.err("Waker err={}", .{err});
        server.addr = null;
        return;
    };

    listen() catch {
        io.cancel(&server.cancel_c, __cancel, &server.wake_c);
    };
}

pub fn stop() void {
    server.addr = null;

    if (server.state != .active) return;

    server.state = .stopping;
    io.cancel(&server.cancel_c, __cancel, &server.accept_c);

    var iter = server.connections.iterator();
    while (iter.next()) |connection| {
        if (connection.state == .open) shutdown(connection);
    }

    wake();
}

fn wake() void {
    server.waker.wake() catch |err| log.err("Wake err={}", .{err});
}

fn __wake(c: *io.Completion, res: anyerror!void) void {
    if (res) {
        var iter = server.connections.iterator();
        while (iter.next()) |connection| {
            if (connection.state == .terminating and
                connection.recv_c.state == .idle and
                connection.send_c.state == .idle)
            {
                server.connections.remove(connection);
                connection.deinit();
                server.chunks.allocator().destroy(connection);
            }
        }

        if (server.state == .stopping and
            server.accept_c.state == .idle and
            server.cancel_c.state == .idle and
            server.connections.is_empty())
        {
            posix.close(server.fd);
            server.state = .stopped;

            var sessions = server.sessions.iterator();
            while (sessions.next()) |session| session.finished = true;
        }

        if (server.state == .stopped and server.addr != null) {
            listen() catch |err| log.err("Listen err={}", .{err});
        }
    } else |_| {}

    if (server.state == .stopped) {
        server.waker.deinit();
        server.waker = .noop;
    } else {
        io.submit(c);
    }
}

fn listen() !void {
    assert(server.state == .stopped);
    assert(server.addr != null);

    const addr = server.addr orelse unreachable;

    const fd = try io.tcp(addr);
    errdefer posix.close(fd);

    try io.listen(fd, addr);

    server.fd = fd;
    server.state = .active;

    io.accept(&server.accept_c, __accept, server.fd);
}

fn shutdown(connection: *Connection) void {
    assert(connection.state == .open);

    if (server.sessions.get(connection.session)) |session| {
        if (session.connection == connection) session.connection = null;
    }
    connection.session = 0;

    posix.shutdown(connection.fd, posix.SHUT.RDWR) catch |err| {
        if (err != error.SocketUnconnected) log.err("Shutdown err={}", .{err});
    };

    connection.state = .terminating;
}

fn accept(fd: posix.fd_t) !*Connection {
    const chunks = server.chunks.allocator();

    const connection = try chunks.create(Connection);
    errdefer chunks.destroy(connection);

    try common.setSocketOptions(fd);

    connection.* = .{
        .fd = fd,
        .state = .open,
        .recv_c = .noop,
        .send_c = .noop,
        .recv_buffer = try global.gpa.alloc(u8, profiler_message_size_max),
        .recv_size = 0,
        .session_key = undefined,
        .send_buffer = &.{},
        .session = 0,
    };

    server.connections.append(connection);

    return connection;
}

fn processPayload(connection: *Connection) !enum { more, end } {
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

        const body = available[common.header_size..packet_size];

        if (header.session == 0) {
            if (header.session_end) return error.UnexpectedEnd;
            if (connection.session != 0) return error.SessionAlreadyStarted;

            const session = try server.chunks.allocator().create(Session);
            session.* = .{ .key = server.next_session, .connection = null, .finished = false };
            server.sessions.insert(session.key, session);
            server.next_session += 1;

            const key = session.key;

            log.debug("session start key={d} name={s}", .{ key, body });

            attach(connection, session);
        } else {
            const session = server.sessions.get(header.session) orelse return error.UnknownSession;
            if (session.finished) return error.SessionFinished;
            if (connection.session == 0) attach(connection, session);
            if (connection.session != header.session) return error.SessionMismatch;

            var reader: Io.Reader = .fixed(body);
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

            if (header.session_end) {
                session.finished = true;
                log.debug("session end key={d}", .{session.key});
                return .end;
            }
        }

        offset += packet_size;
    }

    const rest = connection.recv_buffer[offset..connection.recv_size];
    @memmove(connection.recv_buffer[0..rest.len], rest);
    connection.recv_size = @intCast(rest.len);

    return .more;
}

fn attach(connection: *Connection, session: *Session) void {
    if (session.connection) |previous| shutdown(previous);

    session.connection = connection;
    connection.session = session.key;

    connection.session_key = mem.toBytes(common.SessionKey{ .key = session.key });
    connection.send_buffer = &connection.session_key;
}

fn __cancel(_: *io.Completion, _: void) void {
    wake();
}

fn __accept(c: *io.Completion, res: anyerror!posix.fd_t) void {
    if (res) |fd| {
        if (server.state == .active) {
            if (accept(fd)) |connection| {
                io.recv(
                    &connection.recv_c,
                    __recv,
                    connection.fd,
                    connection.recv_buffer,
                );
            } else |err| {
                log.err("Accept err={}", .{err});
                posix.close(fd);
            }
        } else {
            posix.close(fd);
        }
    } else |err| {
        if (err != error.Canceled) log.err("Accept err={}", .{err});
    }

    if (server.state == .active) io.submit(c);
    wake();
}

fn __recv(c: *io.Completion, res: io.RecvError!usize) void {
    const connection: *Connection = @fieldParentPtr("recv_c", c);

    var should_shutdown = false;

    if (connection.state == .open) {
        if (res) |n| {
            should_shutdown = n == 0;

            if (!should_shutdown) {
                connection.recv_size += @intCast(n);

                if (processPayload(connection)) |progress| {
                    should_shutdown = progress == .end;

                    if (!should_shutdown) {
                        io.recv(&connection.recv_c, __recv, connection.fd, connection.recv_buffer[connection.recv_size..]);

                        if (connection.send_c.state == .idle and connection.send_buffer.len > 0) {
                            io.send(&connection.send_c, __send, connection.fd, connection.send_buffer);
                        }
                    }
                } else |err| {
                    log.err("Process err={}", .{err});
                    should_shutdown = true;
                }
            }
        } else |err| {
            log.err("Recv err={}", .{err});
            should_shutdown = true;
        }
    }

    if (should_shutdown) shutdown(connection);

    wake();
}

fn __send(c: *io.Completion, res: io.SendError!usize) void {
    const connection: *Connection = @fieldParentPtr("send_c", c);

    if (connection.state == .open) {
        if (res) |n| {
            connection.send_buffer = connection.send_buffer[n..];

            if (connection.send_buffer.len > 0) io.send(
                &connection.send_c,
                __send,
                connection.fd,
                connection.send_buffer,
            );
        } else |err| {
            log.err("Send err={}", .{err});
            shutdown(connection);
        }
    }

    wake();
}

const Connection = struct {
    next: ?*Connection = null,
    prev: ?*Connection = null,
    fd: posix.fd_t,
    state: enum { open, terminating },
    recv_c: io.Completion,
    send_c: io.Completion,
    recv_buffer: []u8,
    recv_size: u32,
    session_key: [@sizeOf(common.SessionKey)]u8,
    send_buffer: []const u8,
    session: u64,

    pub fn deinit(self: *Connection) void {
        posix.close(self.fd);
        global.gpa.free(self.recv_buffer);
    }
};

const Session = struct {
    next: ?*Session = null,
    prev: ?*Session = null,
    key: u64,
    connection: ?*Connection,
    finished: bool,

    const Context = struct {
        pub fn hash(_: Context, key: u64) u64 {
            return key;
        }

        pub fn eql(_: Context, key: u64, session: *const Session) bool {
            return key == session.key;
        }
    };
};
