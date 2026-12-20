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

    sessions: HashTable(common.SessionKey, Session, Session.Context),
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

    if (io.await(&server.wake_c, __wake)) |waker| {
        server.waker = waker;

        listen() catch {
            io.cancel(&server.cancel_c, __cancel, &server.wake_c);
        };
    } else |err| {
        log.err("Waker err={}", .{err});
        server.addr = null;
    }
}

pub fn stop() void {
    server.addr = null;

    if (server.state != .active) return;

    server.state = .stopping;
    io.cancel(&server.cancel_c, __cancel, &server.accept_c);

    var iter = server.connections.iterator();
    while (iter.next()) |connection| {
        if (connection.state != .terminating) shutdown(connection);
    }

    wake();
}

fn wake() void {
    server.waker.wake() catch |err| log.err("Wake err={}", .{err});
}

fn __wake(c: *io.Completion, res: anyerror!void) void {
    res catch return;

    var iter = server.connections.iterator();
    while (iter.next()) |connection| {
        if (connection.state == .terminating and
            connection.recv_c.state == .idle and
            connection.send_c.state == .idle and
            connection.deadline_c.state == .idle and
            connection.disarm_c.state == .idle)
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

    if (server.state == .stopped) {
        server.waker.deinit();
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
    assert(connection.state != .terminating);

    if (connection.session) |session| {
        if (session.connection == connection) session.connection = null;
    }
    connection.session = null;

    if (connection.deadline_c.state != .idle and connection.disarm_c.state == .idle) {
        io.cancel(&connection.disarm_c, __cancel, &connection.deadline_c);
    }

    posix.shutdown(connection.fd, posix.SHUT.RDWR) catch |err| {
        if (err != error.SocketUnconnected) log.err("Shutdown err={}", .{err});
    };

    connection.state = .terminating;
}

fn processPayload(connection: *Connection) !enum { more, end } {
    var offset: usize = 0;

    while (true) {
        const buffer = connection.recv_buffer[offset..connection.recv_size];
        if (buffer.len < common.header_size) break;

        const header = try common.getHeader(buffer);

        const packet_size = common.header_size + header.payload_size;
        if (buffer.len < packet_size) break;

        const payload = buffer[common.header_size..packet_size];

        switch (header.kind) {
            .reply => unreachable,
            .initial => try processInitial(connection, payload),
            .events => {
                try processData(connection, header, payload);

                if (header.end) {
                    return .end;
                }
            },
        }

        offset += packet_size;
    }

    const rest = connection.recv_buffer[offset..connection.recv_size];
    @memmove(connection.recv_buffer[0..rest.len], rest);
    connection.recv_size = rest.len;

    return .more;
}

pub fn processInitial(connection: *Connection, payload: []u8) !void {
    if (connection.session != null) return error.UnexpectedFrame;

    const t_arena = global.tarena();
    defer global.treset();

    if (payload.len > common.initial_size_max) return error.Malformed;

    var msg: common.Initial = undefined;
    _ = try serde.deserializeBuffer(payload, common.Initial, &msg, t_arena);

    const session = try server.chunks.allocator().create(Session);
    session.* = .{ .key = undefined, .connection = null, .finished = false };

    while (true) {
        global.io.random(&session.key);
        if (!mem.eql(u8, &session.key, &common.no_session) and
            server.sessions.get(session.key) == null) break;
    }
    server.sessions.insert(session.key, session);

    log.debug("session start key={x} name={s}", .{ &session.key, msg.name });

    attach(connection, session);

    common.putHeader(connection.send_buffer, .{
        .kind = .reply,
        .session = session.key,
        .payload_size = common.reply_size,
    });

    const size = serde.serializeBuffer(
        connection.send_buffer[common.header_size..],
        common.Reply,
        .{ .status = .ok },
    ) catch unreachable;

    connection.send_size = common.header_size + size;
}

pub fn processData(connection: *Connection, header: common.Header, payload: []u8) !void {
    const session = connection.session orelse attach: {
        const session = server.sessions.get(header.session) orelse return error.UnknownSession;
        if (session.finished) return error.SessionFinished;
        attach(connection, session);
        break :attach session;
    };

    if (!mem.eql(u8, &header.session, &session.key)) return error.SessionMismatch;

    var reader: Io.Reader = .fixed(payload);
    while (reader.bufferedLen() > 0) {
        const t_arena = global.tarena();
        defer global.treset();

        var msg: common.Message = undefined;
        try serde.deserialize(&reader, common.Message, &msg, t_arena);

        switch (msg.event) {
            .enter_zone => |zone| log.debug(
                "msg id={d} thread={d} ts={d} enter_zone source={x} str={s}",
                .{
                    msg.id,
                    msg.thread_id,
                    msg.timestamp.nanoseconds,
                    zone.source,
                    zone.buffer,
                },
            ),
            .leave_zone => log.debug(
                "msg id={d} thread={d} ts={d} leave_zone",
                .{ msg.id, msg.thread_id, msg.timestamp.nanoseconds },
            ),
            .mark_frame => log.debug("frame mark", .{}),
            .thread_name => |str| log.debug("thread name: {s}", .{str}),
        }
    }

    if (header.end) {
        session.finished = true;
        log.debug("session end key={x}", .{&session.key});
    }
}

fn attach(connection: *Connection, session: *Session) void {
    if (session.connection) |previous| shutdown(previous);

    session.connection = connection;
    connection.session = session;

    if (connection.deadline_c.state != .idle and connection.disarm_c.state == .idle) {
        io.cancel(&connection.disarm_c, __cancel, &connection.deadline_c);
    }
}

fn __cancel(_: *io.Completion, _: void) void {
    wake();
}

fn __accept(c: *io.Completion, res: anyerror!posix.fd_t) void {
    if (res) |fd| {
        if (accept(fd)) |connection| {
            io.timer(&connection.deadline_c, __deadline, constants.profiler_handshake_timeout_ms);
            io.recv(&connection.recv_c, __recv, connection.fd, connection.recv_buffer);
        } else |err| {
            log.err("Accept err={}", .{err});
            posix.close(fd);
        }
    } else |err| log.err("Accept err={}", .{err});

    if (server.state == .active) io.submit(c);

    wake();
}

fn accept(fd: posix.fd_t) !*Connection {
    if (server.state != .active) return error.InactiveServer;

    const chunks = server.chunks.allocator();

    const connection = try chunks.create(Connection);
    errdefer chunks.destroy(connection);

    try common.setSocketOptions(fd);

    const recv_buffer = try global.gpa.alloc(u8, profiler_message_size_max);
    errdefer global.gpa.free(recv_buffer);

    const send_buffer = try global.gpa.alloc(u8, constants.profiler_server_send_size);
    errdefer global.gpa.free(send_buffer);

    connection.* = .{
        .fd = fd,
        .state = .open,
        .recv_c = .noop,
        .send_c = .noop,
        .deadline_c = .noop,
        .disarm_c = .noop,
        .recv_buffer = recv_buffer,
        .recv_size = 0,
        .send_buffer = send_buffer,
        .send_size = 0,
        .session = null,
    };

    server.connections.append(connection);

    return connection;
}

fn __deadline(c: *io.Completion, res: anyerror!void) void {
    const connection: *Connection = @fieldParentPtr("deadline_c", c);

    defer wake();
    res catch return;

    if (connection.state == .open and connection.session == null) {
        log.warn("Handshake timed out", .{});
        shutdown(connection);
    }
}

fn __recv(c: *io.Completion, res: io.RecvError!usize) void {
    const connection: *Connection = @fieldParentPtr("recv_c", c);

    var should_shutdown = connection.state == .open;

    if (connection.state == .open) {
        const n = res catch 0;

        if (n > 0) {
            connection.recv_size += n;

            if (processPayload(connection)) |progress| {
                if (progress != .end) {
                    io.recv(&connection.recv_c, __recv, connection.fd, connection.recv_buffer[connection.recv_size..]);

                    if (connection.send_c.state == .idle and connection.send_size > 0) {
                        io.send(&connection.send_c, __send, connection.fd, connection.send_buffer[0..connection.send_size]);
                    }

                    should_shutdown = false;
                }
            } else |err| {
                log.err("Process err={}", .{err});
                if (err != error.BadMagic and connection.session == null) {
                    const status: common.Reply.Status = switch (err) {
                        error.VersionMismatch => .version_mismatch,
                        error.UnknownSession => .unknown_session,
                        error.SessionFinished => .session_finished,
                        else => .malformed,
                    };
                    log.warn("Reject status={s}", .{@tagName(status)});

                    common.putHeader(connection.send_buffer, .{
                        .kind = .reply,
                        .session = common.no_session,
                        .payload_size = common.reply_size,
                    });

                    const size = serde.serializeBuffer(
                        connection.send_buffer[common.header_size..],
                        common.Reply,
                        .{ .status = status },
                    ) catch unreachable;
                    connection.send_size = common.header_size + size;
                    connection.state = .closing;

                    io.send(&connection.send_c, __send, connection.fd, connection.send_buffer[0..connection.send_size]);

                    should_shutdown = false;
                }
            }
        }
    }

    if (should_shutdown) shutdown(connection);

    wake();
}

fn __send(c: *io.Completion, res: io.SendError!usize) void {
    const connection: *Connection = @fieldParentPtr("send_c", c);

    if (connection.state != .terminating) {
        if (res) |n| {
            const rest = c.operation.send.buffer.slice[n..];

            if (rest.len > 0) {
                io.send(c, __send, connection.fd, rest);
            } else {
                connection.send_size = 0;
                if (connection.state == .closing) shutdown(connection);
            }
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
    state: enum { open, closing, terminating },
    recv_c: io.Completion,
    send_c: io.Completion,
    deadline_c: io.Completion,
    disarm_c: io.Completion,
    recv_buffer: []u8,
    recv_size: usize,
    send_buffer: []u8,
    send_size: usize,
    session: ?*Session,

    pub fn deinit(self: *Connection) void {
        posix.close(self.fd);
        global.gpa.free(self.recv_buffer);
        global.gpa.free(self.send_buffer);
    }
};

const Session = struct {
    next: ?*Session = null,
    prev: ?*Session = null,
    key: common.SessionKey,
    connection: ?*Connection,
    finished: bool,

    const Context = struct {
        pub fn hash(_: Context, key: common.SessionKey) u64 {
            return mem.readInt(u64, key[0..8], .little);
        }

        pub fn eql(_: Context, key: common.SessionKey, session: *const Session) bool {
            return mem.eql(u8, &key, &session.key);
        }
    };
};
