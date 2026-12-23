const std = @import("std");
const mem = std.mem;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const assert = std.debug.assert;

const common = @import("prof").common;
const profiler_message_size_max = common.message_size_max;

const constants = @import("constants.zig");
const datastruct = @import("datastruct.zig");
const DoublyLinkedList = datastruct.DoublyLinkedList;
const HashTable = datastruct.HashTable;
const global = @import("global.zig");
const io = @import("io.zig");
const net = io.net;
const posix = io.posix;
const PoolAllocator = @import("pool_allocator.zig").PoolAllocator;
const serde = @import("serde.zig");

const log = std.log.scoped(.profiler);

pub var profiler: Profiler = undefined;

const Profiler = struct {
    arena: ArenaAllocator,
    pool: PoolAllocator(&.{ Connection, Session, RequestNode }),

    addr: ?net.IpAddress,

    fd: posix.fd_t,
    accept_c: io.Completion,
    cancel_c: io.Completion,
    deadline_c: io.Completion,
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
    profiler = .{
        .arena = .init(global.gpa),
        .pool = undefined,
        .addr = null,
        .state = .stopped,
        .fd = undefined,
        .accept_c = .noop,
        .cancel_c = .noop,
        .deadline_c = .noop,
        .waker = .noop,
        .wake_c = .noop,
        .connections = .empty,
        .sessions = undefined,
    };
    errdefer profiler.arena.deinit();

    const arena = profiler.arena.allocator();
    profiler.pool = .init(arena);

    try profiler.sessions.init(64, .{}, arena);
}

pub fn deinit() void {
    {
        var iter = profiler.connections.iterator();
        while (iter.next()) |connection| connection.deinit();
    }

    {
        var iter = profiler.sessions.iterator();
        while (iter.next()) |session| session.deinit();
    }

    if (profiler.state != .stopped) posix.close(profiler.fd);
    profiler.waker.deinit();
    profiler.arena.deinit();

    profiler = undefined;
}

pub fn start(addr: net.IpAddress) void {
    assert(profiler.state != .active);

    profiler.addr = addr;

    if (profiler.state != .stopped) return;

    if (io.await(&profiler.wake_c, __wake)) |waker| {
        profiler.waker = waker;

        listen() catch {
            io.cancel(&profiler.cancel_c, __cancel, &profiler.wake_c);
        };
    } else |err| {
        log.err("Waker err={}", .{err});
        profiler.addr = null;
    }
}

pub fn stop() void {
    profiler.addr = null;

    if (profiler.state != .active) return;

    profiler.state = .stopping;
    io.cancel(&profiler.cancel_c, __cancel, &profiler.accept_c);

    var iter = profiler.connections.iterator();
    while (iter.next()) |connection| {
        if (connection.state != .terminating) connection.state = .shutdown;
    }

    wake();
}

fn wake() void {
    profiler.waker.wake() catch |err| log.err("Wake err={}", .{err});
}

fn __wake(c: *io.Completion, res: anyerror!void) void {
    res catch return;

    const pool = profiler.pool.allocator();
    const now: Io.Timestamp = .now(global.io, .awake);
    var deadline_next: ?Io.Timestamp = null;

    var iter = profiler.connections.iterator();
    while (iter.next()) |connection| {
        if (connection.state == .open and connection.session == null) {
            if (now.compare(.gte, connection.deadline)) {
                log.warn("Handshake timed out", .{});
                connection.state = .shutdown;
            } else if (deadline_next == null) {
                deadline_next = connection.deadline;
            }
        }

        if (connection.state == .shutdown) connection.shutdown();

        if (connection.state == .terminating and
            connection.recv_c.state == .idle and
            connection.send_c.state == .idle)
        {
            profiler.connections.remove(connection);
            connection.deinit();
            profiler.pool.allocator().destroy(connection);
            continue;
        }

        if (connection.state != .terminating and connection.send_c.state == .idle) {
            const key = if (connection.session) |session| session.key else common.no_session;

            if (connection.reply == null) {
                if (connection.session) |session| {
                    while (session.requests.first) |node| {
                        const size = serde.serializeBuffer(
                            connection.send_buffer[common.header_size + connection.write ..],
                            common.Request,
                            node.request,
                        ) catch break;

                        connection.write += size;

                        session.requests.remove(node);

                        pool.destroy(node);
                    }
                }
            }

            if (connection.send_size == 0) {
                if (connection.reply) |status| {
                    const size = serde.serializeBuffer(
                        connection.send_buffer[common.header_size..],
                        common.Reply,
                        .{ .status = status },
                    ) catch unreachable;

                    common.putHeader(&connection.send_buffer, .{
                        .kind = .reply,
                        .session = key,
                        .payload_size = size,
                    });

                    connection.send_size = common.header_size + size;
                } else if (connection.write > 0) {
                    common.putHeader(&connection.send_buffer, .{
                        .kind = .request,
                        .session = key,
                        .payload_size = connection.write,
                    });

                    connection.send_size = common.header_size + connection.write;
                }
            }

            if (connection.send_size > 0) io.send(&connection.send_c, __send, connection.fd, connection.send_buffer[0..connection.send_size]);
        }
    }

    if (profiler.deadline_c.state == .idle) {
        if (profiler.state == .active) {
            if (deadline_next) |deadline| {
                const ns = now.durationTo(deadline).nanoseconds;
                const ms: u64 = @intCast(@divFloor(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms));
                io.timer(&profiler.deadline_c, __deadline, ms);
            }
        }
    } else if (profiler.state == .stopping and profiler.cancel_c.state == .idle) {
        io.cancel(&profiler.cancel_c, __cancel, &profiler.deadline_c);
    }

    if (profiler.state == .stopping and
        profiler.accept_c.state == .idle and
        profiler.cancel_c.state == .idle and
        profiler.deadline_c.state == .idle and
        profiler.connections.is_empty())
    {
        posix.close(profiler.fd);
        profiler.state = .stopped;

        var sessions = profiler.sessions.iterator();
        while (sessions.next()) |session| session.ended = true;
    }

    if (profiler.state == .stopped and profiler.addr != null) {
        listen() catch |err| log.err("Listen err={}", .{err});
    }

    if (profiler.state == .stopped) {
        profiler.waker.deinit();
    } else {
        io.submit(c);
    }
}

fn listen() !void {
    assert(profiler.state == .stopped);
    assert(profiler.addr != null);

    const addr = profiler.addr orelse unreachable;

    const fd = try io.tcp(addr);
    errdefer posix.close(fd);

    try io.listen(fd, addr);

    profiler.fd = fd;
    profiler.state = .active;

    io.accept(&profiler.accept_c, __accept, profiler.fd);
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
            .reply, .request => unreachable,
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

    const session = try profiler.pool.allocator().create(Session);
    try session.init();

    while (true) {
        global.io.random(&session.key);
        if (!mem.eql(u8, &session.key, &common.no_session) and
            profiler.sessions.get(session.key) == null) break;
    }
    profiler.sessions.insert(session.key, session);

    log.debug("session start key={x} name={s}", .{ &session.key, msg.name });

    attach(connection, session);

    connection.reply = .ok;
}

pub fn processData(connection: *Connection, header: common.Header, payload: []u8) !void {
    const session = connection.session orelse attach: {
        const session = profiler.sessions.get(header.session) orelse return error.UnknownSession;
        if (session.ended) return error.SessionFinished;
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

        const pool = profiler.pool.allocator();
        const arena = session.arena.allocator();

        const thread = session.threads.get(msg.thread_id) orelse thread: {
            const node = try arena.create(ThreadNode);
            node.* = .{ .key = msg.thread_id };
            session.threads.insert(msg.thread_id, node);

            if (msg.event != .thread_name) {
                const request = try pool.create(RequestNode);
                request.* = .{ .request = .{ .thread_name = msg.thread_id } };
                session.requests.append(request);
            }

            break :thread node;
        };

        switch (msg.event) {
            .enter_zone => |zone| {
                if (session.sources.get(zone.source) == null) {
                    const node = try arena.create(SourceNode);
                    node.* = .{ .key = zone.source };
                    session.sources.insert(zone.source, node);

                    const request = try pool.create(RequestNode);
                    request.* = .{ .request = .{ .source = zone.source } };
                    session.requests.append(request);
                }

                const node = try arena.create(Node);
                node.* = .{
                    .parent = thread.current,
                    .start = zone.timestamp,
                    .kind = .{ .zone = .{
                        .id = msg.id,
                        .source = zone.source,
                        .buffer = try arena.dupe(u8, zone.buffer),
                    } },
                };

                if (thread.current) |parent| parent.childrens.append(node) else thread.root.append(node);
                thread.current = node;
                thread.last = zone.timestamp;
            },
            .leave_zone => |timestamp| {
                if (thread.current) |zone| {
                    zone.end = timestamp;
                    thread.current = zone.parent;
                }
                thread.last = timestamp;
            },
            .thread_name => |str| thread.name = try arena.dupe(u8, str),
            .mark_frame => |timestamp| {
                const node = try arena.create(FrameNode);
                node.* = .{ .timestamp = timestamp };
                thread.frames.append(node);
                thread.last = timestamp;
            },
            .source_location => {
                const source = msg.event.source_location;
                const node = session.sources.get(source.key) orelse return error.UnknownSource;

                node.source = .{
                    .scope = try arena.dupe(u8, source.location.scope),
                    .module = try arena.dupe(u8, source.location.module),
                    .file = try arena.dupe(u8, source.location.file),
                    .fn_name = try arena.dupe(u8, source.location.fn_name),
                    .line = source.location.line,
                    .column = source.location.column,
                };

                log.debug("source={x} {s}:{d}:{d} {s}", .{ node.key, node.source.?.file, node.source.?.line, node.source.?.column, node.source.?.fn_name });
            },
        }
    }

    if (header.end) {
        session.ended = true;
        log.debug("session end key={x}", .{&session.key});
    }
}

fn attach(connection: *Connection, session: *Session) void {
    if (session.connection) |previous| {
        previous.detach();
        previous.state = .shutdown;
    }

    session.connection = connection;
    connection.session = session;
}

fn __cancel(_: *io.Completion, _: void) void {
    wake();
}

fn __accept(c: *io.Completion, res: anyerror!posix.fd_t) void {
    if (res) |fd| {
        if (accept(fd)) |connection| {
            io.recv(&connection.recv_c, __recv, connection.fd, &connection.recv_buffer);
        } else |err| {
            log.err("Accept err={}", .{err});
            posix.close(fd);
        }
    } else |err| log.err("Accept err={}", .{err});

    if (profiler.state == .active) io.submit(c);

    wake();
}

fn accept(fd: posix.fd_t) !*Connection {
    if (profiler.state != .active) return error.InactiveServer;

    const pool = profiler.pool.allocator();

    const connection = try pool.create(Connection);
    errdefer pool.destroy(connection);

    try common.setSocketOptions(fd);

    connection.init(fd);

    profiler.connections.append(connection);

    return connection;
}

fn __deadline(_: *io.Completion, _: anyerror!void) void {
    wake();
}

fn __recv(c: *io.Completion, res: io.RecvError!usize) void {
    const connection: *Connection = @alignCast(@fieldParentPtr("recv_c", c));

    var should_shutdown = connection.state == .open;

    if (connection.state == .open) {
        const n = res catch 0;

        if (n > 0) {
            connection.recv_size += n;

            if (processPayload(connection)) |progress| {
                if (progress != .end) {
                    io.recv(&connection.recv_c, __recv, connection.fd, connection.recv_buffer[connection.recv_size..]);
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

                    connection.reply = status;
                    should_shutdown = false;
                }
            }
        }
    }

    if (should_shutdown) connection.state = .shutdown;

    wake();
}

fn __send(c: *io.Completion, res: io.SendError!usize) void {
    const connection: *Connection = @alignCast(@fieldParentPtr("send_c", c));

    if (connection.state == .open) {
        if (res) |n| {
            const rest = c.operation.send.buffer.slice[n..];

            if (rest.len > 0) {
                io.send(c, __send, connection.fd, rest);
            } else {
                const header = common.getHeader(&connection.send_buffer) catch unreachable;

                if (header.kind == .reply) {
                    if (connection.reply.? != .ok) connection.state = .shutdown;
                    connection.reply = null;
                } else {
                    const sent = connection.send_size - common.header_size;
                    const requests = connection.send_buffer[common.header_size..];
                    mem.copyForwards(u8, requests[0 .. connection.write - sent], requests[sent..connection.write]);
                    connection.write -= sent;
                }

                connection.send_size = 0;
            }
        } else |err| {
            log.err("Send err={}", .{err});
            connection.state = .shutdown;
        }
    }

    wake();
}

const Connection = struct {
    next: ?*Connection = null,
    prev: ?*Connection = null,
    fd: posix.fd_t,
    state: enum { open, shutdown, terminating },
    deadline: Io.Timestamp,
    recv_c: io.Completion,
    send_c: io.Completion,
    recv_buffer: [profiler_message_size_max]u8,
    recv_size: usize,
    send_buffer: [profiler_message_size_max]u8,
    send_size: usize,
    write: usize,
    reply: ?common.Reply.Status,
    session: ?*Session,

    pub fn init(self: *Connection, fd: posix.fd_t) void {
        self.* = .{
            .fd = fd,
            .state = .open,
            .deadline = Io.Timestamp.now(global.io, .awake).addDuration(
                .fromMilliseconds(constants.profiler_handshake_timeout_ms),
            ),
            .recv_c = .noop,
            .send_c = .noop,
            .recv_buffer = undefined,
            .recv_size = 0,
            .send_buffer = undefined,
            .send_size = 0,
            .write = 0,
            .reply = null,
            .session = null,
        };
    }

    pub fn deinit(self: *Connection) void {
        posix.close(self.fd);
    }

    fn detach(connection: *Connection) void {
        if (connection.session) |session| {
            if (session.connection == connection) {
                session.connection = null;
                if (!session.ended) session.disconnected() catch |err| log.err("Disconnect mark err={}", .{err});
            }
        }
        connection.session = null;
    }

    fn shutdown(connection: *Connection) void {
        assert(connection.state != .terminating);

        connection.detach();

        posix.shutdown(connection.fd, posix.SHUT.RDWR) catch |err| {
            if (err != error.SocketUnconnected) log.err("Shutdown err={}", .{err});
        };

        connection.state = .terminating;
    }
};

const Session = struct {
    next: ?*Session = null,
    prev: ?*Session = null,
    arena: ArenaAllocator,
    key: common.SessionKey,
    connection: ?*Connection,
    sources: HashTable(u64, SourceNode, SourceNode.Context),
    threads: HashTable(u64, ThreadNode, ThreadNode.Context),
    requests: DoublyLinkedList(RequestNode),
    ended: bool,

    pub fn init(self: *Session) !void {
        self.* = .{
            .arena = .init(global.gpa),
            .key = undefined,
            .connection = null,
            .ended = false,
            .sources = undefined,
            .threads = undefined,
            .requests = .empty,
        };
        errdefer self.arena.deinit();

        try self.sources.init(1024, .{}, self.arena.allocator());
        try self.threads.init(64, .{}, self.arena.allocator());
    }

    pub fn disconnected(self: *Session) !void {
        var iter = self.threads.iterator();
        while (iter.next()) |thread| {
            const last = thread.last orelse continue;

            while (thread.current) |zone| : (thread.current = zone.parent) zone.end = last;

            const node = try self.arena.allocator().create(Node);
            node.* = .{ .start = last, .end = last, .kind = .disconnect };
            thread.root.append(node);
        }
    }

    pub fn deinit(self: *Session) void {
        while (self.requests.popFirst()) |node| profiler.pool.allocator().destroy(node);
        self.arena.deinit();
    }

    const Context = struct {
        pub fn hash(_: Context, key: common.SessionKey) u64 {
            return mem.readInt(u64, key[0..8], .little);
        }

        pub fn eql(_: Context, key: common.SessionKey, session: *const Session) bool {
            return mem.eql(u8, &key, &session.key);
        }
    };
};

const SourceNode = struct {
    next: ?*SourceNode = null,
    prev: ?*SourceNode = null,
    source: ?common.SourceLocation = null,
    key: u64,

    pub const Context = struct {
        pub fn hash(_: @This(), k: u64) u64 {
            return k;
        }
        pub fn eql(_: @This(), k: u64, node: *SourceNode) bool {
            return k == node.key;
        }
    };
};

const ThreadNode = struct {
    next: ?*ThreadNode = null,
    prev: ?*ThreadNode = null,
    name: ?[]const u8 = null,
    root: DoublyLinkedList(Node) = .empty,
    current: ?*Node = null,
    frames: DoublyLinkedList(FrameNode) = .empty,
    last: ?Io.Timestamp = null,
    key: u64,

    pub const Context = struct {
        pub fn hash(_: @This(), k: u64) u64 {
            return k;
        }
        pub fn eql(_: @This(), k: u64, node: *ThreadNode) bool {
            return k == node.key;
        }
    };
};

const Node = struct {
    next: ?*Node = null,
    prev: ?*Node = null,
    parent: ?*Node = null,
    childrens: DoublyLinkedList(Node) = .empty,
    start: Io.Timestamp,
    end: ?Io.Timestamp = null,
    kind: Kind,

    const Kind = union(enum) {
        zone: struct {
            id: u64,
            source: u64,
            buffer: []const u8,
        },
        disconnect,
    };
};

const FrameNode = struct {
    next: ?*FrameNode = null,
    prev: ?*FrameNode = null,
    timestamp: Io.Timestamp,
};

const RequestNode = struct {
    next: ?*RequestNode = null,
    prev: ?*RequestNode = null,
    request: common.Request,
};
