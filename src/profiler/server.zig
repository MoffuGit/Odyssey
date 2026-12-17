const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const assert = std.debug.assert;

const ChunkAllocator = @import("../chunk_allocator.zig");
const constants = @import("../constants.zig");
const profiler_message_size_max = constants.profiler_message_size_max;
const tick_ms = constants.profiler_server_tick_ms;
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
    tick_c: io.Completion,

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
        .connections = .empty,
        .sessions = undefined,
        .next_session = 1,
        .tick_c = .noop,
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

    server.chunks.deinit();
    server = undefined;
}

pub fn start(addr: net.IpAddress) void {
    assert(server.state != .active);

    server.addr = addr;

    tick();
}

pub fn stop() void {
    assert(server.state == .active);

    server.addr = null;

    server.state = .stopping;
    io.cancel(
        &server.cancel_c,
        struct {
            fn __cancel(_: *io.Completion, _: void) bool {
                return false;
            }
        }.__cancel,
        &server.accept_c,
    );

    var iter = server.connections.iterator();
    while (iter.next()) |connection| {
        if (connection.state == .open) {
            connection.state = .closing;
        }
    }
}

fn tick() void {
    if (server.state == .stopping and
        server.accept_c.state == .idle and
        server.cancel_c.state == .idle)
    {
        posix.close(server.fd);
        server.state = .stopped;

        var sessions = server.sessions.iterator();
        while (sessions.next()) |session| session.finished = true;
    }

    if (server.state == .stopped) {
        if (server.addr) |addr| {
            if (listen(addr)) {
                io.accept(&server.accept_c, __accept, server.fd);
            } else |err| {
                log.err("Listen err={}", .{err});
                server.addr = null;
            }
        }
    }

    var iter = server.connections.iterator();
    while (iter.next()) |connection| {
        switch (connection.state) {
            .open => {},
            .closing => {
                if (server.sessions.get(connection.session)) |session| {
                    session.connection = null;
                    connection.session = 0;
                }

                connection.state = .shutdown;
                io.shutdown(&connection.shutdown_c, __shutdown, connection.fd);
            },
            .shutdown => {
                if (connection.recv_c.state == .idle and
                    connection.send_c.state == .idle and
                    connection.shutdown_c.state == .idle)
                {
                    server.connections.remove(connection);
                    connection.deinit();
                    server.chunks.allocator().destroy(connection);
                }
            },
        }
    }

    if (server.state != .stopped or !server.connections.is_empty()) {
        if (server.tick_c.state == .idle) {
            io.timer(&server.tick_c, __tick, tick_ms);
        }
    }
}

fn listen(addr: net.IpAddress) !void {
    const fd = try io.tcp(addr);
    errdefer posix.close(fd);

    try io.listen(fd, addr);

    server.fd = fd;
    server.state = .active;
}

fn accept(fd: posix.fd_t) !*Connection {
    const chunks = server.chunks.allocator();

    const connection = try chunks.create(Connection);
    errdefer chunks.destroy(connection);

    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, &std.mem.toBytes(@as(c_int, 1)));

    connection.* = .{
        .fd = fd,
        .state = .open,
        .recv_c = .noop,
        .send_c = .noop,
        .shutdown_c = .noop,
        .recv_buffer = try global.gpa.alloc(u8, profiler_message_size_max),
        .recv_size = 0,
        .session_key = undefined,
        .send_buffer = &.{},
        .session = 0,
    };

    server.connections.append(connection);

    return connection;
}

fn processPayload(connection: *Connection) !void {
    var offset: usize = 0;

    while (connection.state == .open) {
        const available = connection.recv_buffer[offset..connection.recv_size];
        if (available.len < common.header_size) break;

        const header = mem.bytesToValue(common.Header, available[0..common.header_size]);
        if (header.payload_size > profiler_message_size_max - common.header_size) {
            return error.PayloadTooLarge;
        }

        const packet_size = common.header_size + header.payload_size;
        if (available.len < packet_size) break;

        var reader: Io.Reader = .fixed(available[common.header_size..packet_size]);

        if (header.session == 0) {
            const t_arena = global.tarena();
            defer global.treset();

            var msg: common.Message = undefined;
            try serde.deserialize(&reader, common.Message, &msg, t_arena);

            if (msg.event != .session_start) return error.MissingSession;
            if (reader.bufferedLen() > 0) return error.UnexpectedMessage;
            if (connection.session != 0) return error.SessionAlreadyStarted;

            const session = try server.chunks.allocator().create(Session);
            session.* = .{ .key = server.next_session, .connection = null, .finished = false };
            server.sessions.insert(session.key, session);
            server.next_session += 1;

            const key = session.key;

            log.debug("session start key={d} name={s}", .{ key, msg.event.session_start });

            attach(connection, session);
            connection.session_key = mem.toBytes(common.SessionKey{ .key = key });
            connection.send_buffer = &connection.session_key;
        } else {
            const session = server.sessions.get(header.session) orelse return error.UnknownSession;
            if (session.finished) return error.SessionFinished;
            if (connection.session == 0) attach(connection, session);
            if (connection.session != header.session) return error.SessionMismatch;

            while (reader.bufferedLen() > 0) {
                const t_arena = global.tarena();
                defer global.treset();

                var msg: common.Message = undefined;
                try serde.deserialize(&reader, common.Message, &msg, t_arena);

                switch (msg.event) {
                    .session_start => return error.SessionAlreadyStarted,
                    .session_end => {
                        session.finished = true;
                        connection.state = .closing;
                        log.debug("session end key={d}", .{session.key});
                        return;
                    },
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

        offset += packet_size;
    }

    const rest = connection.recv_buffer[offset..connection.recv_size];
    @memmove(connection.recv_buffer[0..rest.len], rest);
    connection.recv_size = @intCast(rest.len);
}

fn attach(connection: *Connection, session: *Session) void {
    if (session.connection) |previous| {
        previous.session = 0;
        previous.state = .closing;
    }

    session.connection = connection;
    connection.session = session.key;
}

fn __tick(_: *io.Completion, res: anyerror!void) bool {
    res catch unreachable;

    tick();

    return false;
}

fn __accept(_: *io.Completion, res: anyerror!posix.fd_t) bool {
    const fd = res catch |err| {
        if (err != error.Canceled) log.err("Accept err={}", .{err});
        return server.state == .active;
    };

    if (server.state != .active) {
        posix.close(fd);
        return false;
    }

    const connection = accept(fd) catch |err| {
        log.err("Accept err={}", .{err});
        posix.close(fd);
        return true;
    };

    io.recv(&connection.recv_c, __recv, connection.fd, connection.recv_buffer);

    return true;
}

fn __recv(c: *io.Completion, res: io.RecvError!usize) bool {
    const connection: *Connection = @fieldParentPtr("recv_c", c);

    if (connection.state != .open) return false;

    const n = res catch |err| {
        if (err == error.WouldBlock) return true;

        log.err("Recv err={}", .{err});
        connection.state = .closing;
        return false;
    };

    if (n == 0) {
        connection.state = .closing;
        return false;
    }

    connection.recv_size += @intCast(n);

    processPayload(connection) catch |err| {
        log.err("Process err={}", .{err});
        connection.state = .closing;
        return false;
    };

    if (connection.state != .open) return false;

    io.recv(&connection.recv_c, __recv, connection.fd, connection.recv_buffer[connection.recv_size..]);

    if (connection.send_c.state == .idle and connection.send_buffer.len > 0) {
        io.send(&connection.send_c, __send, connection.fd, connection.send_buffer);
    }

    return false;
}

fn __send(c: *io.Completion, res: io.SendError!usize) bool {
    const connection: *Connection = @fieldParentPtr("send_c", c);

    if (connection.state != .open) return false;

    const n = res catch |err| {
        if (err == error.WouldBlock) return true;

        log.err("Send err={}", .{err});
        connection.state = .closing;
        return false;
    };

    connection.send_buffer = connection.send_buffer[n..];

    if (connection.send_buffer.len > 0) io.send(&connection.send_c, __send, connection.fd, connection.send_buffer);

    return false;
}

fn __shutdown(_: *io.Completion, res: io.ShutdownError!void) bool {
    res catch |err| if (err != error.SocketUnconnected) log.err("Shutdown err={}", .{err});

    return false;
}

const Connection = struct {
    next: ?*Connection = null,
    prev: ?*Connection = null,
    fd: posix.fd_t,
    state: enum { open, closing, shutdown },
    recv_c: io.Completion,
    send_c: io.Completion,
    shutdown_c: io.Completion,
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
