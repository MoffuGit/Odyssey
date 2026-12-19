const std = @import("std");
const Io = std.Io;
const heap = std.heap;
const atomic = std.atomic;
const mem = std.mem;
const assert = std.debug.assert;
const SourceLocation = std.lang.SourceLocation;

pub const enabled: bool = @import("profiler_options").profile;

const constants = @import("constants.zig");
const profiler_message_size_max = constants.profiler_message_size_max;
const quit_ms = constants.profiler_client_quit_ms;
const queue_size = constants.profiler_thread_queue_size;
const cmd_queue_size = constants.profiler_cmd_queue_size;
const backoff_min_ms = constants.profiler_connect_backoff_min_ms;
const backoff_max_ms = constants.profiler_connect_backoff_max_ms;
const session_name_max = constants.profiler_session_name_max;
const thread_name_max = constants.profiler_thread_name_max;
const datastruct = @import("datastruct.zig");
const queue = datastruct.queue;
const global = @import("global.zig");
const io = @import("io.zig");
const net = io.net;
const posix = io.posix;
const common = @import("profiler/common.zig");
const serde = @import("serde.zig");

const log = std.log.scoped(.profiler);

pub var profiler: if (enabled) Profiler else struct {} = undefined;

var running: bool = false;

var recording: atomic.Value(bool) = .init(false);

const Profiler = struct {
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
    key: ?common.SessionKey,
    addr: net.IpAddress,
    fd: posix.fd_t,
    backoff_ms: u64,
    link_c: io.Completion,
    recv_c: io.Completion,
    send_c: io.Completion,
    recv_buffer: [common.reply_size]u8,
    recv_size: usize,

    send_buffer: []u8,
    filled: usize,
    send_size: usize,

    threads: atomic.Value(?*Thread),
    drain_next: ?*Thread,
    next_thread_id: atomic.Value(u64),
};

const State = union(enum) {
    idle,
    backoff,
    connecting,
    starting: Start,
    recording,
    stopping,
    terminating: Close,
};

const Start = struct {
    cancelled: bool,
};

const Close = struct {
    retry: bool,
};

const Cmd = union(enum) {
    start: struct {
        name: []const u8,
        addr: net.IpAddress,
    },
    end,
    quit,
};

pub fn init() !void {
    if (!enabled or running) return;

    profiler = .{
        .arena = .init(global.gpa),
        .future = undefined,
        .waker = .noop,
        .wake_c = .noop,
        .quitting = false,
        .quit_c = .noop,
        .commands = undefined,
        .session_name = null,
        .session_name_buffer = undefined,
        .state = .idle,
        .key = null,
        .addr = undefined,
        .fd = undefined,
        .backoff_ms = backoff_min_ms,
        .link_c = .noop,
        .recv_c = .noop,
        .send_c = .noop,
        .recv_buffer = undefined,
        .recv_size = 0,
        .send_buffer = undefined,
        .filled = 0,
        .send_size = 0,
        .threads = .init(null),
        .drain_next = null,
        .next_thread_id = .init(0),
    };
    errdefer profiler.arena.deinit();

    const arena = profiler.arena.allocator();
    profiler.send_buffer = try arena.alloc(u8, profiler_message_size_max);
    profiler.commands = try .init(cmd_queue_size, arena);

    var started: Io.Event = .unset;
    var result: anyerror!void = {};

    var future = try global.io.concurrent(run, .{ &started, &result });
    started.waitUncancelable(global.io);

    result catch |err| {
        future.await(global.io);
        return err;
    };

    profiler.future = future;
    running = true;
}

pub fn deinit() void {
    if (!enabled or !running) return;

    pushCmd(.quit);
    profiler.future.await(global.io);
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
    var writer: Io.Writer = .fixed(&buffer);

    serde.serialize(&writer, Cmd, cmd) catch unreachable;

    profiler.commands.push(buffer[0..writer.end], global.io) catch unreachable;
    profiler.waker.wake() catch |err| log.err("Wake err={}", .{err});
}

fn run(started: *Io.Event, result: *anyerror!void) void {
    __run(started) catch |err| {
        result.* = err;
        started.set(global.io);
        return;
    };
}

fn __run(started: *Io.Event) !void {
    var loop: io.Loop = undefined;

    try loop.init();
    defer loop.deinit();

    io.select(&loop);

    profiler.waker = try io.await(&profiler.wake_c, __tick);

    started.set(global.io);

    io.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };

    recording.store(false, .release);

    switch (profiler.state) {
        .idle, .backoff => {},
        else => posix.close(profiler.fd),
    }
}

fn __tick(c: *io.Completion, res: anyerror!void) void {
    res catch return;

    {
        const t_arena = global.tarena();
        defer global.treset();

        if (profiler.commands.pop(t_arena, global.io)) |bytes| {
            var reader: Io.Reader = .fixed(bytes);
            while (reader.bufferedLen() > 0) {
                var cmd: Cmd = undefined;
                serde.deserialize(&reader, Cmd, &cmd, t_arena) catch unreachable;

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

                switch (profiler.state) {
                    .starting => |*start| start.cancelled = true,
                    else => if (profiler.key != null) recording.store(false, .release),
                }
            }
        } else |_| {}
    }

    switch (profiler.state) {
        .terminating => |close| {
            if (profiler.link_c.state == .idle and
                profiler.recv_c.state == .idle and
                profiler.send_c.state == .idle)
            {
                posix.close(profiler.fd);

                if (close.retry) {
                    backoff();
                } else {
                    recording.store(false, .release);
                    profiler.key = null;
                    profiler.filled = 0;
                    profiler.send_size = 0;
                    profiler.state = .idle;
                }
            }
        },
        else => {},
    }

    switch (profiler.state) {
        .idle => if (profiler.key != null or profiler.session_name != null) connect(),
        .backoff, .connecting, .starting, .stopping, .terminating => {},
        .recording => if (recording.load(.monotonic)) {
            _ = drain();
        } else if (drain()) {
            profiler.state = .stopping;
        },
    }

    if (connected() and profiler.send_c.state == .idle) {
        const end = profiler.state == .stopping;

        if (profiler.send_size == 0 and (profiler.filled > 0 or end)) {
            var writer: Io.Writer = .fixed(profiler.send_buffer[0..common.header_size]);
            serde.serialize(&writer, common.Header, .{
                .payload_kind = if (end) .end else .data,
                .session = profiler.key.?,
                .payload_size = @intCast(profiler.filled),
            }) catch unreachable;

            profiler.send_size = common.header_size + profiler.filled;
        }

        if (profiler.send_size > 0) io.send(&profiler.send_c, __send, profiler.fd, profiler.send_buffer[0..profiler.send_size]);
    }

    var stop = false;

    if (profiler.quitting) {
        if (profiler.state == .idle) stop = true;
        if (profiler.state == .backoff and profiler.key == null) stop = true;
    }

    if (stop) io.stop();

    io.submit(c);
}

fn __quit(_: *io.Completion, _: anyerror!void) void {
    log.warn("Quit before the session's end packet was sent", .{});
    io.stop();
}

fn wake() void {
    profiler.waker.wake() catch |err| log.err("Wake err={}", .{err});
}

fn terminate(close: Close) void {
    assert(connected());

    posix.shutdown(profiler.fd, posix.SHUT.RDWR) catch |err| {
        if (err != error.SocketUnconnected) log.err("Shutdown err={}", .{err});
    };

    profiler.state = .{ .terminating = close };
}

fn connect() void {
    profiler.fd = socket() catch |err| {
        log.err("Socket err={}", .{err});
        backoff();
        return;
    };

    profiler.recv_size = 0;
    profiler.state = .connecting;
    io.connect(&profiler.link_c, __connect, profiler.fd, profiler.addr);
}

fn connected() bool {
    return switch (profiler.state) {
        .starting, .recording, .stopping => true,
        .idle, .backoff, .connecting, .terminating => false,
    };
}

fn backoff() void {
    profiler.state = .backoff;
    io.timer(&profiler.link_c, __backoff, profiler.backoff_ms);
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
        if (profiler.key) |key| {
            if (profiler.send_size == 0) {
                var writer: Io.Writer = .fixed(profiler.send_buffer[0..common.header_size]);
                serde.serialize(&writer, common.Header, .{
                    .payload_kind = .data,
                    .session = key,
                    .payload_size = @intCast(profiler.filled),
                }) catch unreachable;

                profiler.send_size = common.header_size + profiler.filled;
            }
            profiler.state = .recording;
        } else if (profiler.session_name) |name| {
            var body: Io.Writer = .fixed(profiler.send_buffer[common.header_size..]);
            serde.serialize(&body, common.Initial, .{
                .magic = common.magic,
                .version = common.version,
                .name = name,
            }) catch unreachable;

            var header: Io.Writer = .fixed(profiler.send_buffer[0..common.header_size]);
            serde.serialize(&header, common.Header, .{
                .payload_kind = .initial,
                .session = common.no_session,
                .payload_size = @intCast(body.end),
            }) catch unreachable;

            profiler.filled = 0;
            profiler.send_size = common.header_size + body.end;
            profiler.state = .{ .starting = .{ .cancelled = false } };
        } else {
            profiler.state = .{ .terminating = .{ .retry = false } };
        }
    } else |_| {
        profiler.state = .{ .terminating = .{ .retry = true } };
    }

    if (profiler.state != .terminating) {
        io.recv(&profiler.recv_c, __recv, profiler.fd, &profiler.recv_buffer);
    }

    wake();
}

fn __recv(_: *io.Completion, res: io.RecvError!usize) void {
    if (profiler.state != .terminating) {
        if (res) |n| {
            if (n == 0) {
                terminate(.{ .retry = profiler.state == .starting });
            } else {
                profiler.recv_size += n;

                if (profiler.recv_size == common.reply_size) handled: {
                    profiler.recv_size = 0;

                    var reader: Io.Reader = .fixed(&profiler.recv_buffer);
                    var reply: common.Reply = undefined;
                    serde.deserialize(&reader, common.Reply, &reply, .failing) catch |err| {
                        log.err("Reply err={}", .{err});
                        terminate(.{ .retry = false });
                        break :handled;
                    };

                    switch (reply.status) {
                        .welcome => {
                            const start = switch (profiler.state) {
                                .starting => |start| start,
                                else => {
                                    log.err("Unexpected welcome", .{});
                                    terminate(.{ .retry = false });
                                    break :handled;
                                },
                            };

                            profiler.backoff_ms = backoff_min_ms;
                            profiler.key = reply.session;
                            discard();

                            if (start.cancelled) {
                                profiler.state = .stopping;
                                break :handled;
                            }

                            var it = profiler.threads.load(.acquire);
                            while (it) |t| : (it = t.next) {
                                const len = t.name_len.load(.acquire);
                                if (len > 0) _ = appendEvent(t.id, .{ .thread_name = t.name[0..len] });
                            }

                            profiler.state = .recording;
                            recording.store(true, .release);
                        },
                        .unknown_session, .session_finished => {
                            log.warn("Session rejected status={s}", .{@tagName(reply.status)});
                            recording.store(false, .release);
                            profiler.key = null;
                            profiler.send_size = 0;
                            discard();
                            terminate(.{ .retry = true });
                        },
                        .version_mismatch, .malformed => {
                            log.err("Server rejected the profiler status={s} version={d}", .{ @tagName(reply.status), common.version });
                            profiler.session_name = null;
                            terminate(.{ .retry = false });
                        },
                    }
                }

                if (profiler.state != .terminating) {
                    io.recv(&profiler.recv_c, __recv, profiler.fd, profiler.recv_buffer[profiler.recv_size..]);
                }
            }
        } else |err| {
            log.err("Recv err={}", .{err});
            terminate(.{ .retry = true });
        }
    }

    wake();
}

fn __send(c: *io.Completion, res: io.SendError!usize) void {
    if (profiler.state != .terminating) {
        if (res) |n| {
            const rest = c.operation.send.buffer.slice[n..];

            if (rest.len > 0) {
                io.send(c, __send, profiler.fd, rest);
            } else {
                const kind: common.PayloadKind = @fromBackingInt(@intCast(profiler.send_buffer[0]));

                if (kind == .initial) {
                    profiler.send_size = 0;
                    return wake();
                }

                const sent = profiler.send_size - common.header_size;
                const events = profiler.send_buffer[common.header_size..];
                mem.copyForwards(u8, events[0 .. profiler.filled - sent], events[sent..profiler.filled]);
                profiler.filled -= sent;
                profiler.send_size = 0;

                if (kind == .end) terminate(.{ .retry = false });
            }
        } else |err| {
            log.err("Send err={}", .{err});
            terminate(.{ .retry = true });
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

    try common.setSocketOptions(fd);

    return fd;
}

fn appendEvent(thread_id: u64, evt: common.Event) bool {
    var writer: Io.Writer = .fixed(profiler.send_buffer[common.header_size + profiler.filled ..]);
    serde.serialize(&writer, common.Message, .{
        .id = 0,
        .thread_id = thread_id,
        .timestamp = .now(global.io, .awake),
        .event = evt,
    }) catch return false;
    profiler.filled += writer.end;
    return true;
}

fn drain() bool {
    const head = profiler.threads.load(.acquire) orelse return true;
    const first = profiler.drain_next orelse head;

    var free: heap.FixedBufferAllocator = .init(profiler.send_buffer[common.header_size + profiler.filled ..]);
    const allocator = free.allocator();
    var emptied = true;

    var curr = first;
    while (true) {
        _ = curr.queue.pop(allocator, global.io) catch |err| {
            if (err == error.OutOfMemory) {
                emptied = false;
                break;
            }
        };

        curr = curr.next orelse head;
        if (curr == first) break;
    }

    profiler.drain_next = curr;
    profiler.filled += free.end_index;

    return emptied;
}

fn discard() void {
    var free: heap.FixedBufferAllocator = .init(profiler.send_buffer[common.header_size..]);
    var it = profiler.threads.load(.acquire);
    while (it) |t| : (it = t.next) {
        _ = t.queue.pop(free.allocator(), global.io) catch {};
    }
    profiler.filled = 0;
}

fn pushMsg(evt: common.Event) void {
    if (!recording.load(.acquire)) return;

    const t = thread() orelse return;

    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    serde.serialize(&writer, common.Message, .{
        .id = t.next_msg_id,
        .thread_id = t.id,
        .timestamp = .now(global.io, .awake),
        .event = evt,
    }) catch return log.warn("profiler message too large, dropped", .{});

    t.next_msg_id += 1;

    if (!t.queue.tryPush(buffer[0..writer.end])) {
        log.warn("consider ticking faster or making the queue bigger", .{});
    }
}

fn thread() ?*Thread {
    if (Thread.local) |t| return t;

    const arena = profiler.arena.allocator();
    const t = arena.create(Thread) catch return null;
    t.* = .{
        .id = profiler.next_thread_id.fetchAdd(1, .monotonic),
        .queue = queue.Spsc(u8).init(queue_size, arena) catch return null,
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
    return if (enabled) struct {
        pub fn enter(
            source: SourceLocation,
            comptime format: []const u8,
            args: anytype,
        ) void {
            if (!recording.load(.monotonic)) return;

            const t_arena = global.tarena();
            defer global.treset();

            const required = std.fmt.count(format, args);
            const buffer = t_arena.alloc(u8, required) catch return;
            const str = mem.print(buffer, format, args) catch unreachable;

            pushMsg(.{ .enter_zone = .{
                .scope = @tagName(scope),
                .module = source.module[0..source.module.len],
                .file = source.file[0..source.file.len],
                .fn_name = source.fn_name[0..source.fn_name.len],
                .str = str,
            } });
        }

        pub fn tick() void {
            if (!running) return;

            profiler.waker.wake() catch |err| log.err("Wake err={}", .{err});
        }

        pub fn leave() void {
            pushMsg(.leave_zone);
        }

        pub fn markFrame() void {
            pushMsg(.mark_frame);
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
