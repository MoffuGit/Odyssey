const std = @import("std");
const Io = std.Io;
const heap = std.heap;
const atomic = std.atomic;
const mem = std.mem;
const assert = std.debug.assert;
const SourceLocation = std.lang.SourceLocation;

pub const enabled: bool = @import("profiler_options").profile;
const odyssey = @import("odyssey");
const queue = odyssey.datastruct.queue;
const io = odyssey.io;
const net = io.net;
const posix = io.posix;
const serde = odyssey.serde;

pub const shared = @import("shared.zig");
const profiler_message_size_max = shared.message_size_max;
const session_name_max = shared.session_name_max;

const quit_ms = 1000;
const event_queue_size = 32768;
const cmd_queue_size = 1024;
const backoff_min_ms = 200;
const backoff_max_ms = 5000;
const thread_name_max = 64;

const log = std.log.scoped(.profiler);

pub var profiler: if (enabled) Profiler else struct {} = undefined;

var running: bool = false;

var recording: atomic.Value(bool) = .init(false);

const Profiler = struct {
    std_io: Io,
    arena: heap.ArenaAllocator,
    future: Io.Future(void),
    waker: io.Waker,
    wake_c: io.Completion,
    quitting: bool,
    quit_c: io.Completion,

    commands: queue.Spsc(u8),
    session_name: ?[]const u8,
    session_name_buffer: [session_name_max]u8,

    state: State,
    ending: bool,
    session: ?u64,
    addr: net.IpAddress,
    fd: posix.fd_t,
    backoff_ms: u64,
    recv_c: io.Completion,
    send_c: io.Completion,
    recv_buffer: []u8,
    recv_size: usize,

    send_buffer: []u8,
    send_start: usize,
    send_size: usize,
    write: usize,

    threads: atomic.Value(?*Thread),
    drain_next: ?*Thread,
    next_thread_id: atomic.Value(u64),
};

const State = enum {
    idle,
    backoff,
    connecting,
    starting,
    recording,
    disconnecting,
    terminating,
};

const Cmd = union(enum) {
    start: struct {
        name: []const u8,
        addr: net.IpAddress,
    },
    end,
    quit,
};

pub fn init(gpa: mem.Allocator, std_io: Io) !void {
    if (!enabled or running) return;

    profiler = .{
        .std_io = std_io,
        .arena = .init(gpa),
        .future = undefined,
        .waker = .noop,
        .wake_c = .noop,
        .quitting = false,
        .quit_c = .noop,
        .commands = undefined,
        .session_name = null,
        .session_name_buffer = undefined,
        .state = .idle,
        .ending = false,
        .session = null,
        .addr = undefined,
        .fd = undefined,
        .backoff_ms = backoff_min_ms,
        .recv_c = .noop,
        .send_c = .noop,
        .recv_buffer = undefined,
        .recv_size = 0,
        .send_buffer = undefined,
        .write = 0,
        .send_start = 0,
        .send_size = 0,
        .threads = .init(null),
        .drain_next = null,
        .next_thread_id = .init(0),
    };
    errdefer profiler.arena.deinit();

    const arena = profiler.arena.allocator();
    profiler.send_buffer = try arena.alloc(u8, profiler_message_size_max);
    profiler.recv_buffer = try arena.alloc(u8, profiler_message_size_max);
    profiler.commands = try .init(cmd_queue_size, arena);

    var started: Io.Event = .unset;
    var result: anyerror!void = {};

    var future = try profiler.std_io.concurrent(run, .{ &started, &result });
    started.waitUncancelable(profiler.std_io);

    result catch |err| {
        future.await(profiler.std_io);
        return err;
    };

    profiler.future = future;
    running = true;
}

pub fn deinit() void {
    if (!enabled or !running) return;

    pushCmd(.quit);
    profiler.future.await(profiler.std_io);
    profiler.waker.deinit();

    profiler.arena.deinit();
    profiler = undefined;
    running = false;
}

pub fn startSession(name: []const u8, addr: net.IpAddress) void {
    if (!enabled or !running) return;

    pushCmd(.{ .start = .{
        .name = name[0..@min(name.len, session_name_max)],
        .addr = addr,
    } });
}

pub fn endSession() void {
    if (!enabled or !running) return;

    pushCmd(.end);
}

fn pushCmd(cmd: Cmd) void {
    var buffer: [session_name_max + 64]u8 = undefined;
    const size = serde.serializeBuffer(&buffer, Cmd, cmd) catch unreachable;

    profiler.commands.push(buffer[0..size], profiler.std_io) catch unreachable;
    profiler.waker.wake() catch |err| log.err("Wake err={}", .{err});
}

fn run(started: *Io.Event, result: *anyerror!void) void {
    __run(started) catch |err| {
        result.* = err;
        started.set(profiler.std_io);
        return;
    };
}

fn __run(started: *Io.Event) !void {
    var loop: io.Loop = undefined;

    try loop.init();
    defer loop.deinit();

    io.select(&loop);

    profiler.waker = try io.await(&profiler.wake_c, __wake);

    started.set(profiler.std_io);

    io.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };

    recording.store(false, .release);

    switch (profiler.state) {
        .idle, .backoff => {},
        else => posix.close(profiler.fd),
    }
}

pub fn processCommands() !void {
    var buffer: [cmd_queue_size * 2]u8 = undefined;
    var fixed: heap.FixedBufferAllocator = .init(&buffer);
    const allocator = fixed.allocator();

    const bytes = try profiler.commands.pop(allocator, profiler.std_io);

    var reader: Io.Reader = .fixed(bytes);
    while (reader.bufferedLen() > 0) {
        var cmd: Cmd = undefined;
        serde.deserialize(&reader, Cmd, &cmd, allocator) catch unreachable;

        switch (cmd) {
            .start => |session| {
                @memcpy(profiler.session_name_buffer[0..session.name.len], session.name);
                profiler.session_name = profiler.session_name_buffer[0..session.name.len];
                profiler.addr = session.addr;
                profiler.backoff_ms = backoff_min_ms;
            },
            .end => profiler.session_name = null,
            .quit => if (!profiler.quitting) {
                profiler.session_name = null;
                profiler.quitting = true;
                io.timer(&profiler.quit_c, __quit, quit_ms);
            },
        }

        profiler.ending = true;
    }
}

fn __wake(c: *io.Completion, res: anyerror!void) void {
    res catch return;
    processCommands() catch {};

    if (profiler.state == .disconnecting) {
        posix.shutdown(profiler.fd, posix.SHUT.RDWR) catch {};
        profiler.state = .terminating;
    }

    if (profiler.state == .terminating and
        profiler.recv_c.state == .idle and
        profiler.send_c.state == .idle)
    {
        posix.close(profiler.fd);

        if (profiler.session == null) {
            profiler.write = 0;
            profiler.send_size = 0;
        }

        backoff();
    }

    var should_end = false;

    switch (profiler.state) {
        .idle => {
            if (profiler.session != null or profiler.session_name != null) {
                if (socket()) |fd| {
                    if (profiler.session) |session| {
                        if (profiler.send_size == 0) {
                            profiler.send_start = shared.putHeader(profiler.send_buffer, .{
                                .kind = .events,
                                .session = session,
                                .payload_size = profiler.write,
                            });
                            profiler.send_size = shared.header_size + profiler.write;
                        }
                    } else {
                        const size = serde.serializeBuffer(
                            profiler.send_buffer[shared.header_size..],
                            shared.Initial,
                            .{
                                .name = profiler.session_name.?,
                            },
                        ) catch unreachable;

                        profiler.send_start = shared.putHeader(profiler.send_buffer, .{
                            .kind = .initial,
                            .session = null,
                            .payload_size = size,
                        });

                        profiler.write = 0;
                        profiler.send_size = shared.header_size + size;
                        profiler.ending = false;
                    }

                    profiler.fd = fd;
                    profiler.recv_size = 0;
                    profiler.state = .connecting;

                    io.connect(&profiler.recv_c, __connect, profiler.fd, profiler.addr);
                } else |err| {
                    log.err("Socket err={}", .{err});
                    backoff();
                }
            }
        },
        .recording => should_end = drain() and profiler.ending,
        else => {},
    }

    if (connected() and profiler.send_c.state == .idle) {
        if (profiler.send_size == 0 and (profiler.write > 0 or should_end)) {
            profiler.send_start = shared.putHeader(profiler.send_buffer, .{
                .kind = .events,
                .end = should_end,
                .session = profiler.session.?,
                .payload_size = profiler.write,
            });

            profiler.send_size = shared.header_size + profiler.write;
        }

        if (profiler.send_size > 0) {
            io.send(
                &profiler.send_c,
                __send,
                profiler.fd,
                profiler.send_buffer[profiler.send_start..profiler.send_size],
            );
        }
    }

    recording.store(profiler.session != null and !profiler.ending, .release);

    if (profiler.quitting) {
        if (profiler.state == .idle or (profiler.state == .backoff and profiler.session == null)) {
            io.stop();
        }
    }

    io.submit(c);
}

fn __quit(_: *io.Completion, _: anyerror!void) void {
    log.warn("Quit before the session's end packet was sent", .{});
    io.stop();
}

fn wake() void {
    profiler.waker.wake() catch |err| log.err("Wake err={}", .{err});
}

fn disconnect(keep_session: bool) void {
    if (!keep_session) {
        profiler.session = null;
    }

    profiler.state = .disconnecting;
}

fn connected() bool {
    return switch (profiler.state) {
        .starting, .recording => true,
        .idle, .backoff, .connecting, .disconnecting, .terminating => false,
    };
}

fn backoff() void {
    profiler.state = .backoff;
    io.timer(&profiler.recv_c, __backoff, profiler.backoff_ms);
    profiler.backoff_ms = @min(profiler.backoff_ms * 2, backoff_max_ms);
}

fn __backoff(_: *io.Completion, _: anyerror!void) void {
    assert(profiler.state == .backoff);
    profiler.state = .idle;

    wake();
}

fn __connect(_: *io.Completion, res: io.ConnectError!void) void {
    assert(profiler.state == .connecting);

    if (res) {
        if (profiler.session == null and profiler.ending) {
            disconnect(true);
        } else {
            profiler.state = if (profiler.session != null) .recording else .starting;
            io.recv(&profiler.recv_c, __recv, profiler.fd, profiler.recv_buffer);
        }
    } else |_| {
        disconnect(true);
    }

    wake();
}

fn processPayload() !void {
    var offset: usize = 0;

    while (profiler.state != .disconnecting) {
        const buffer = profiler.recv_buffer[offset..profiler.recv_size];
        const parsed = try shared.getHeader(buffer) orelse break;
        const header = parsed.header;

        const packet_size = parsed.size + header.payload_size;
        if (buffer.len < packet_size) break;

        switch (header.kind) {
            .reply => try processReply(header, buffer[parsed.size..packet_size]),
            .request => try processRequest(buffer[parsed.size..packet_size]),
            else => unreachable,
        }

        offset += packet_size;
    }

    const rest = profiler.recv_buffer[offset..profiler.recv_size];
    @memmove(profiler.recv_buffer[0..rest.len], rest);
    profiler.recv_size = rest.len;
}

fn processRequest(payload: []u8) !void {
    var reader: Io.Reader = .fixed(payload);
    while (reader.bufferedLen() > 0) {
        var request: shared.Request = undefined;
        try serde.deserialize(&reader, shared.Request, &request, .failing);

        switch (request) {
            .source => |source| {
                const location: *const shared.SourceLocation = @ptrFromInt(@as(usize, @intCast(source)));

                appendEvent(0, .{ .source_location = .{
                    .key = source,
                    .location = location.*,
                } }) catch |err| log.err("Append source location err={}", .{err});
            },
            .thread_name => |id| {
                var iter = profiler.threads.load(.acquire);
                while (iter) |t| : (iter = t.next) {
                    if (t.id == id) {
                        const len = t.name_len.load(.acquire);
                        if (len > 0) {
                            appendEvent(id, .{
                                .thread_name = t.name[0..len],
                            }) catch |err| log.err("Append thread name err={}", .{err});
                        }
                        break;
                    }
                } else return error.WrongThreadId;
            },
        }
    }
}

fn appendEvent(thread_id: u64, evt: shared.Event) serde.SerializeError!void {
    const size = try serde.serializeBuffer(
        profiler.send_buffer[shared.header_size + profiler.write ..],
        shared.Message,
        .{
            .id = 0,
            .thread_id = thread_id,
            .event = evt,
        },
    );
    profiler.write += size;
}

fn processReply(header: shared.Header, payload: []u8) !void {
    var reply: shared.Reply = undefined;
    _ = try serde.deserializeBuffer(payload, shared.Reply, &reply, .failing);

    switch (reply.status) {
        .ok => {
            if (profiler.state != .starting) return error.UnexpectedReply;

            profiler.backoff_ms = backoff_min_ms;
            profiler.session = header.session orelse return error.UnexpectedReply;
            discard();

            profiler.state = .recording;
        },
        .unknown_session, .session_finished => {
            log.warn("Session rejected status={s}", .{@tagName(reply.status)});
            disconnect(false);
        },
        .version_mismatch, .malformed => {
            log.err("Server rejected the profiler status={s} version={d}", .{ @tagName(reply.status), shared.version });
            profiler.session_name = null;
            disconnect(false);
        },
    }
}

fn __recv(_: *io.Completion, res: io.RecvError!usize) void {
    if (connected()) {
        if (res) |n| {
            if (n == 0) {
                disconnect(false);
            } else {
                profiler.recv_size += n;

                processPayload() catch |err| {
                    log.err("Process err={}", .{err});
                    if (err == error.VersionMismatch) profiler.session_name = null;
                    disconnect(false);
                };

                if (profiler.state != .disconnecting) {
                    io.recv(&profiler.recv_c, __recv, profiler.fd, profiler.recv_buffer[profiler.recv_size..]);
                }
            }
        } else |err| {
            log.err("Recv err={}", .{err});
            disconnect(true);
        }
    }

    wake();
}

fn __send(c: *io.Completion, res: io.SendError!usize) void {
    if (connected()) {
        if (res) |n| {
            const rest = c.operation.send.buffer.slice[n..];

            if (rest.len > 0) {
                io.send(c, __send, profiler.fd, rest);
            } else {
                const header = ((shared.getHeader(profiler.send_buffer[profiler.send_start..]) catch unreachable) orelse unreachable).header;

                if (header.kind == .initial) {
                    profiler.send_size = 0;
                } else {
                    const sent = profiler.send_size - shared.header_size;
                    const events = profiler.send_buffer[shared.header_size..];
                    mem.copyForwards(u8, events[0 .. profiler.write - sent], events[sent..profiler.write]);
                    profiler.write -= sent;
                    profiler.send_size = 0;

                    if (header.end) {
                        disconnect(false);
                    }
                }
            }
        } else |err| {
            log.err("Send err={}", .{err});
            disconnect(true);
        }
    }

    wake();
}

fn socket() !posix.fd_t {
    const fd = try posix.socket(
        posix.posixAddressFamily(&profiler.addr),
        posix.SOCK.NONBLOCK | posix.SOCK.STREAM | posix.SOCK.CLOEXEC,
        posix.IPPROTO.TCP,
    );
    errdefer posix.close(fd);

    try shared.setSocketOptions(fd);

    return fd;
}

fn drain() bool {
    const head = profiler.threads.load(.acquire) orelse return true;
    const first = profiler.drain_next orelse head;

    var free: heap.FixedBufferAllocator = .init(profiler.send_buffer[shared.header_size + profiler.write ..]);
    const allocator = free.allocator();
    var emptied = true;

    var curr = first;
    while (true) {
        _ = curr.queue.pop(allocator, profiler.std_io) catch |err| {
            if (err == error.OutOfMemory) {
                emptied = false;
                break;
            }
        };

        curr = curr.next orelse head;
        if (curr == first) break;
    }

    profiler.drain_next = curr;
    profiler.write += free.end_index;

    return emptied;
}

fn discard() void {
    var free: heap.FixedBufferAllocator = .init(profiler.send_buffer[shared.header_size..]);
    var it = profiler.threads.load(.acquire);
    while (it) |t| : (it = t.next) {
        _ = t.queue.pop(free.allocator(), profiler.std_io) catch {};
    }
    profiler.write = 0;
}

fn pushMsg(evt: shared.Event) void {
    if (!recording.load(.acquire)) return;

    const t = thread() orelse return;

    var buffer: [1024]u8 = undefined;
    const size = serde.serializeBuffer(&buffer, shared.Message, .{
        .id = t.next_msg_id,
        .thread_id = t.id,
        .event = evt,
    }) catch return log.warn("profiler message too large, dropped", .{});

    t.next_msg_id += 1;

    if (!t.queue.tryPush(buffer[0..size])) {
        log.warn("consider ticking faster or making the queue bigger", .{});
    }
}

fn thread() ?*Thread {
    if (Thread.local) |t| return t;

    const arena = profiler.arena.allocator();
    const t = arena.create(Thread) catch return null;
    t.* = .{
        .id = profiler.next_thread_id.fetchAdd(1, .monotonic),
        .queue = queue.Spsc(u8).init(event_queue_size, arena) catch return null,
        .next_msg_id = 0,
    };

    var head = profiler.threads.load(.monotonic);
    while (true) {
        t.next = head;
        head = profiler.threads.cmpxchgWeak(head, t, .release, .monotonic) orelse break;
    }

    Thread.local = t;

    return t;
}

pub fn scoped(comptime scope: @EnumLiteral()) type {
    const tag = @tagName(scope);

    return if (enabled) struct {
        pub fn enter(
            comptime source: SourceLocation,
            comptime format: []const u8,
            args: anytype,
        ) void {
            if (!recording.load(.monotonic)) return;

            const location = comptime shared.SourceLocation{
                .scope = tag,
                .module = source.module,
                .file = source.file,
                .fn_name = source.fn_name,
                .line = source.line,
                .column = source.column,
            };

            var buffer: [1024]u8 = undefined;
            const str = mem.print(&buffer, format, args) catch buffer[0..];

            pushMsg(.{ .enter_zone = .{
                .timestamp = .now(profiler.std_io, .awake),
                .source = @intCast(@intFromPtr(&location)),
                .buffer = str,
            } });
        }

        pub fn tick() void {
            if (!running) return;

            profiler.waker.wake() catch |err| log.err("Wake err={}", .{err});
        }

        pub fn leave() void {
            if (!recording.load(.monotonic)) return;

            pushMsg(.{ .leave_zone = .now(profiler.std_io, .awake) });
        }

        pub fn markFrame() void {
            if (!recording.load(.monotonic)) return;

            pushMsg(.{ .mark_frame = .now(profiler.std_io, .awake) });
        }

        pub fn setThreadName(comptime format: []const u8, args: anytype) void {
            if (!running) return;

            const t = thread() orelse return;

            const str = mem.print(&t.name, format, args) catch t.name[0..];
            t.name_len.store(@intCast(str.len), .release);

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

        pub fn tick() void {}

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
pub const tick = default.tick;

const Thread = struct {
    id: u64,
    next: ?*Thread = null,
    queue: queue.Spsc(u8),
    next_msg_id: u64,
    name: [thread_name_max]u8 = undefined,
    name_len: atomic.Value(u8) = .init(0),

    threadlocal var local: ?*Thread = null;
};
