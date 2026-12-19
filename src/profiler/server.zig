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
        if (connection.state != .terminating) shutdown(connection);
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
        .deadline_c = .noop,
        .disarm_c = .noop,
        .recv_buffer = try global.gpa.alloc(u8, profiler_message_size_max),
        .recv_size = 0,
        .reply = undefined,
        .send_buffer = &.{},
        .session = null,
    };

    server.connections.append(connection);

    return connection;
}

fn processPayload(connection: *Connection) !enum { more, end } {
    var offset: usize = 0;

    while (true) {
        const available = connection.recv_buffer[offset..connection.recv_size];
        if (available.len < common.header_size) break;

        var reader: Io.Reader = .fixed(available[0..common.header_size]);
        var header: common.Header = undefined;
        try serde.deserialize(&reader, common.Header, &header, .failing);
        if (header.payload_size > profiler_message_size_max - common.header_size) {
            return error.PayloadTooLarge;
        }

        const packet_size = common.header_size + header.payload_size;
        if (available.len < packet_size) break;

        const body = available[common.header_size..packet_size];

        switch (header.payload_kind) {
            .initial => {
                if (connection.session != null) return error.UnexpectedFrame;

                const t_arena = global.tarena();
                defer global.treset();

                if (body.len < 6 or !mem.eql(u8, body[0..4], &common.magic)) return error.BadMagic;
                if (mem.readInt(u16, body[4..6], .little) != common.version) return error.VersionMismatch;

                if (body.len > common.initial_size_max) return error.Malformed;

                reader = .fixed(body);
                var msg: common.Initial = undefined;
                try serde.deserialize(&reader, common.Initial, &msg, t_arena);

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

                var writer: Io.Writer = .fixed(&connection.reply);
                serde.serialize(&writer, common.Reply, .{ .status = .welcome, .session = session.key }) catch unreachable;
                connection.send_buffer = &connection.reply;
            },
            .data, .end => {
                const session = connection.session orelse attach: {
                    const session = server.sessions.get(header.session) orelse return error.UnknownSession;
                    if (session.finished) return error.SessionFinished;
                    attach(connection, session);
                    break :attach session;
                };
                if (!mem.eql(u8, &header.session, &session.key)) return error.SessionMismatch;

                reader = .fixed(body);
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

                if (header.payload_kind == .end) {
                    session.finished = true;
                    log.debug("session end key={x}", .{&session.key});
                    return .end;
                }
            },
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
        if (server.state == .active) {
            if (accept(fd)) |connection| {
                io.timer(&connection.deadline_c, __deadline, constants.profiler_handshake_timeout_ms);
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

fn __deadline(c: *io.Completion, res: anyerror!void) void {
    const connection: *Connection = @fieldParentPtr("deadline_c", c);

    if (res) {
        if (connection.state == .open and connection.session == null) {
            log.warn("Handshake timed out", .{});
            shutdown(connection);
        }
    } else |_| {}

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

                    if (err == error.BadMagic or connection.session != null) {
                        should_shutdown = true;
                    } else {
                        const status: common.Reply.Status = switch (err) {
                            error.VersionMismatch => .version_mismatch,
                            error.UnknownSession => .unknown_session,
                            error.SessionFinished => .session_finished,
                            else => .malformed,
                        };
                        log.warn("Reject status={s}", .{@tagName(status)});

                        var writer: Io.Writer = .fixed(&connection.reply);
                        serde.serialize(&writer, common.Reply, .{ .status = status, .session = common.no_session }) catch unreachable;
                        connection.send_buffer = &connection.reply;
                        connection.state = .closing;

                        io.send(&connection.send_c, __send, connection.fd, connection.send_buffer);
                    }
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

    if (connection.state != .terminating) {
        if (res) |n| {
            connection.send_buffer = connection.send_buffer[n..];

            if (connection.send_buffer.len > 0) {
                io.send(&connection.send_c, __send, connection.fd, connection.send_buffer);
            } else if (connection.state == .closing) {
                shutdown(connection);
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
    recv_size: u32,
    reply: [common.reply_size]u8,
    send_buffer: []const u8,
    session: ?*Session,

    pub fn deinit(self: *Connection) void {
        posix.close(self.fd);
        global.gpa.free(self.recv_buffer);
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
