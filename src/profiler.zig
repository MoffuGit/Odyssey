const std = @import("std");
const mem = std.mem;
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const assert = std.debug.assert;

const control = @import("core/control.zig");
const datastruct = @import("datastruct.zig");
const DoublyLinkedList = datastruct.DoublyLinkedList;
const HashTable = datastruct.HashTable;
const global = @import("global.zig");
const io = @import("io.zig");
const net = io.net;
const posix = io.posix;
const PoolAllocator = @import("pool_allocator.zig").PoolAllocator;
const shared = @import("profiler/shared.zig");
const profiler_message_size_max = shared.message_size_max;
pub const session_name_max = shared.session_name_max;
const serde = @import("serde.zig");

const log = std.log.scoped(.profiler);

pub var profiler: Profiler = undefined;

const Profiler = struct {
    arena: ArenaAllocator,
    pool: PoolAllocator(&.{ Connection, Session, RequestNode }),

    addr: ?net.IpAddress,

    fd: ?posix.fd_t,
    accept_c: io.Completion,
    accepting: bool,
    waker: io.Waker,
    wake_c: io.Completion,

    state: enum {
        stopped,
        active,
        stopping,
    },
    connections: DoublyLinkedList(Connection),

    sessions: HashTable(u64, Session, Session.Context),
};

pub fn init() !void {
    profiler = .{
        .arena = .init(global.gpa),
        .pool = undefined,
        .addr = null,
        .state = .stopped,
        .fd = null,
        .accept_c = .noop,
        .accepting = false,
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

    if (profiler.fd) |fd| posix.close(fd);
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

        listen() catch |err| {
            log.err("Listen err={}", .{err});
            profiler.addr = null;
        };
        wake();
    } else |err| {
        log.err("Waker err={}", .{err});
        profiler.addr = null;
    }
}

pub fn stop() void {
    profiler.addr = null;

    if (profiler.state != .active) return;

    profiler.state = .stopping;

    var iter = profiler.connections.iterator();
    while (iter.next()) |connection| {
        if (connection.state != .terminating) connection.state = .shutdown;
    }

    wake();
}

pub fn running() bool {
    return profiler.state != .stopped;
}

fn wake() void {
    profiler.waker.wake() catch |err| log.err("Wake err={}", .{err});
}

fn __wake(c: *io.Completion, res: anyerror!void) void {
    res catch return;

    const pool = profiler.pool.allocator();

    var iter = profiler.connections.iterator();
    while (iter.next()) |connection| {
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
            const key: ?u64 = if (connection.session) |session| session.key else null;

            if (connection.reply == null) {
                if (connection.session) |session| {
                    while (session.requests.first) |node| {
                        const size = serde.serializeBuffer(
                            connection.send_buffer[shared.header_size + connection.write ..],
                            shared.Request,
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
                        connection.send_buffer[shared.header_size..],
                        shared.Reply,
                        .{ .status = status },
                    ) catch unreachable;

                    connection.send_start = shared.putHeader(&connection.send_buffer, .{
                        .kind = .reply,
                        .session = key,
                        .payload_size = size,
                    });

                    connection.send_size = shared.header_size + size;
                } else if (connection.write > 0) {
                    connection.send_start = shared.putHeader(&connection.send_buffer, .{
                        .kind = .request,
                        .session = key,
                        .payload_size = connection.write,
                    });

                    connection.send_size = shared.header_size + connection.write;
                }
            }

            if (connection.send_size > 0) io.send(&connection.send_c, __send, connection.fd, connection.send_buffer[connection.send_start..connection.send_size]);
        }
    }

    if (profiler.state == .stopping and profiler.connections.is_empty()) {
        profiler.state = .stopped;

        var sessions = profiler.sessions.iterator();
        while (sessions.next()) |session| session.ended = true;
    }

    var sessions = profiler.sessions.iterator();
    while (sessions.next()) |session| {
        if (session.last_status == null) control.pushEvt(.{ .session_added = .{ .id = session.key } });

        const status = session.status();
        if (status == session.last_status) continue;
        session.last_status = status;

        control.pushEvt(.{ .session_updated = .{
            .session = session.key,
            .name = session.name,
            .status = status,
        } });
    }

    if (profiler.state == .stopped and profiler.addr != null) {
        listen() catch |err| {
            log.err("Listen err={}", .{err});
            profiler.addr = null;
        };
    }

    if (profiler.state == .active and !profiler.accepting) {
        profiler.accepting = true;
        io.accept(&profiler.accept_c, __accept, profiler.fd.?);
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

    if (profiler.fd == null) {
        const fd = try io.tcp(addr);
        errdefer posix.close(fd);

        try io.listen(fd, addr);

        profiler.fd = fd;
    }

    profiler.state = .active;
}

fn processPayload(connection: *Connection) !enum { more, end } {
    var offset: usize = 0;

    while (true) {
        const buffer = connection.recv_buffer[offset..connection.recv_size];
        const parsed = try shared.getHeader(buffer) orelse break;
        const header = parsed.header;

        const packet_size = parsed.size + header.payload_size;
        if (buffer.len < packet_size) break;

        const payload = buffer[parsed.size..packet_size];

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

    if (payload.len > shared.initial_size_max) return error.Malformed;

    var msg: shared.Initial = undefined;
    _ = try serde.deserializeBuffer(payload, shared.Initial, &msg, t_arena);

    if (msg.name.len > shared.session_name_max) return error.Malformed;

    const pool = profiler.pool.allocator();

    const session = try pool.create(Session);
    errdefer pool.destroy(session);

    try session.init(msg.name);
    errdefer session.deinit();

    while (true) {
        global.io.random(mem.asBytes(&session.key));
        if (profiler.sessions.get(session.key) == null) break;
    }
    profiler.sessions.insert(session.key, session);

    log.debug("session start key={x} name={s}", .{ session.key, msg.name });

    attach(connection, session);

    connection.reply = .ok;
}

pub fn processData(connection: *Connection, header: shared.Header, payload: []u8) !void {
    const key = header.session orelse return error.UnknownSession;

    const session = connection.session orelse attach: {
        const session = profiler.sessions.get(key) orelse return error.UnknownSession;
        if (session.ended) return error.SessionFinished;
        attach(connection, session);
        break :attach session;
    };

    if (key != session.key) return error.SessionMismatch;

    var reader: Io.Reader = .fixed(payload);
    while (reader.bufferedLen() > 0) {
        const t_arena = global.tarena();
        defer global.treset();

        var msg: shared.Message = undefined;
        try serde.deserialize(&reader, shared.Message, &msg, t_arena);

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
        log.debug("session end key={x}", .{session.key});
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

fn __accept(_: *io.Completion, res: anyerror!posix.fd_t) void {
    profiler.accepting = false;

    if (res) |fd| {
        if (accept(fd)) |connection| {
            io.recv(&connection.recv_c, __recv, connection.fd, &connection.recv_buffer);
        } else |err| {
            log.err("Accept err={}", .{err});
            posix.close(fd);
        }
    } else |err| log.err("Accept err={}", .{err});

    wake();
}

fn accept(fd: posix.fd_t) !*Connection {
    if (profiler.state != .active) return error.InactiveServer;

    const pool = profiler.pool.allocator();

    const connection = try pool.create(Connection);
    errdefer pool.destroy(connection);

    try shared.setSocketOptions(fd);

    connection.init(fd);

    profiler.connections.append(connection);

    return connection;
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
                    should_shutdown = false;
                }
            } else |err| {
                log.err("Process err={}", .{err});
                if (err != error.BadMagic and connection.session == null) {
                    const status: shared.Reply.Status = switch (err) {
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
    const connection: *Connection = @fieldParentPtr("send_c", c);

    if (connection.state == .open) {
        if (res) |n| {
            const rest = c.operation.send.buffer.slice[n..];

            if (rest.len > 0) {
                io.send(c, __send, connection.fd, rest);
            } else {
                const header = ((shared.getHeader(connection.send_buffer[connection.send_start..]) catch unreachable) orelse unreachable).header;

                if (header.kind == .reply) {
                    if (connection.reply.? != .ok) connection.state = .shutdown;
                    connection.reply = null;
                } else {
                    const sent = connection.send_size - shared.header_size;
                    const requests = connection.send_buffer[shared.header_size..];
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
    recv_c: io.Completion,
    send_c: io.Completion,
    recv_buffer: [profiler_message_size_max]u8,
    recv_size: usize,
    send_buffer: [profiler_message_size_max]u8,
    send_start: usize,
    send_size: usize,
    write: usize,
    reply: ?shared.Reply.Status,
    session: ?*Session,

    pub fn init(self: *Connection, fd: posix.fd_t) void {
        self.* = .{
            .fd = fd,
            .state = .open,
            .recv_c = .noop,
            .send_c = .noop,
            .recv_buffer = undefined,
            .recv_size = 0,
            .send_buffer = undefined,
            .send_start = 0,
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

pub const Status = enum {
    connected,
    disconnected,
    ended,
};

const Session = struct {
    next: ?*Session = null,
    prev: ?*Session = null,
    arena: ArenaAllocator,
    key: u64,
    name: []const u8,
    connection: ?*Connection,
    sources: HashTable(u64, SourceNode, SourceNode.Context),
    threads: HashTable(u64, ThreadNode, ThreadNode.Context),
    requests: DoublyLinkedList(RequestNode),
    ended: bool,
    last_status: ?Status,

    pub fn init(self: *Session, name: []const u8) !void {
        self.* = .{
            .arena = .init(global.gpa),
            .key = undefined,
            .name = undefined,
            .connection = null,
            .ended = false,
            .last_status = null,
            .sources = undefined,
            .threads = undefined,
            .requests = .empty,
        };
        errdefer self.arena.deinit();

        const arena = self.arena.allocator();
        self.name = try arena.dupe(u8, name);
        try self.sources.init(1024, .{}, arena);
        try self.threads.init(64, .{}, arena);
    }

    fn status(self: *const Session) Status {
        return if (self.ended) .ended else if (self.connection != null) .connected else .disconnected;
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
        pub fn hash(_: Context, key: u64) u64 {
            return key;
        }

        pub fn eql(_: Context, key: u64, session: *const Session) bool {
            return key == session.key;
        }
    };
};

const SourceNode = struct {
    next: ?*SourceNode = null,
    prev: ?*SourceNode = null,
    source: ?shared.SourceLocation = null,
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
    request: shared.Request,
};
