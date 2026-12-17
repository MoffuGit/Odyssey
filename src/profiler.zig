const std = @import("std");
const Io = std.Io;
const heap = std.heap;
const atomic = std.atomic;
const mem = std.mem;
const SourceLocation = std.lang.SourceLocation;

pub const enabled: bool = @import("profiler_options").profile;

const constants = @import("constants.zig");
const profiler_message_size_max = constants.profiler_message_size_max;
const quit_ms = constants.profiler_client_quit_ms;
const quit_tick_ms = constants.profiler_client_quit_tick_ms;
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
    drain_c: io.Completion,
    quit_at: ?Io.Timestamp,

    commands: queue.Spsc(u8),
    session_name: ?[]const u8,
    session_name_buffer: [session_name_max]u8,

    state: State,
    key: u64,
    unclaimed: bool,
    addr: net.IpAddress,
    fd: posix.fd_t,
    backoff_ms: u64,
    link_c: io.Completion,
    recv_c: io.Completion,
    send_c: io.Completion,
    granted: common.SessionKey,

    buffers: [2][]u8,
    tick: u1,
    fixed: heap.FixedBufferAllocator,
    sending: []const u8,

    threads: atomic.Value(?*Thread),
    drain_next: ?*Thread,
    next_thread_id: atomic.Value(u64),
};

const State = union(enum) {
    idle,
    backoff,
    connecting,
    starting,
    recording,
    stopping,
    closing: Close,
    shutdown: Close,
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
        .drain_c = .noop,
        .quit_at = null,
        .commands = undefined,
        .session_name = null,
        .session_name_buffer = undefined,
        .state = .idle,
        .key = 0,
        .unclaimed = false,
        .addr = undefined,
        .fd = undefined,
        .backoff_ms = backoff_min_ms,
        .link_c = .noop,
        .recv_c = .noop,
        .send_c = .noop,
        .granted = undefined,
        .buffers = undefined,
        .tick = 0,
        .fixed = undefined,
        .sending = &.{},
        .threads = .init(null),
        .drain_next = null,
        .next_thread_id = .init(0),
    };
    errdefer profiler.arena.deinit();

    const arena = profiler.arena.allocator();
    for (&profiler.buffers) |*buffer| {
        buffer.* = try arena.alloc(u8, profiler_message_size_max);
    }
    profiler.fixed = .init(payload());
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
        .connecting, .starting, .recording, .stopping, .closing, .shutdown => posix.close(profiler.fd),
    }
}

fn __tick(_: *io.Completion, res: anyerror!void) bool {
    res catch return false;

    if (_tick()) return true;

    io.stop();
    return false;
}

fn _tick() bool {
    cmds: {
        const t_arena = global.tarena();
        defer global.treset();

        const bytes = profiler.commands.pop(t_arena, global.io) catch break :cmds;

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
                .quit => {
                    profiler.session_name = null;
                    profiler.quit_at = .now(global.io, .awake);
                    io.timer(&profiler.drain_c, __tick, quit_tick_ms);
                },
            }

            if (profiler.state == .starting) {
                profiler.state = .{ .closing = .{ .retry = false } };
            } else if (profiler.key != 0) {
                recording.store(false, .release);
            }
        }
    }

    if (profiler.quit_at) |at| {
        const elapsed = at.durationTo(.now(global.io, .awake));
        if (elapsed.nanoseconds >= quit_ms * std.time.ns_per_ms) return false;

        switch (profiler.state) {
            .backoff => return false,
            .idle, .connecting, .starting, .recording, .stopping => if (profiler.key == 0) return false,
            .closing, .shutdown => {},
        }
    }

    switch (profiler.state) {
        .idle => if (profiler.key != 0 or profiler.session_name != null) connect(),
        .backoff, .connecting => {},
        .starting => if (profiler.key != 0) {
            discard();

            var it = profiler.threads.load(.acquire);
            while (it) |t| : (it = t.next) {
                const len = t.name_len.load(.acquire);
                if (len > 0) _ = appendEvent(t.id, .{ .thread_name = t.name[0..len] });
            }

            profiler.state = .recording;
            recording.store(true, .release);
        },
        .recording => if (recording.load(.monotonic)) {
            _ = drain();
        } else if (drain() and appendEvent(std.math.maxInt(u64), .session_end)) {
            profiler.state = .stopping;
        },
        .stopping => if (profiler.fixed.end_index == 0 and profiler.sending.len == 0) {
            profiler.state = .{ .closing = .{ .retry = false } };
        },
        .closing => |close| {
            if (!close.retry or profiler.unclaimed) {
                recording.store(false, .release);
                profiler.key = 0;
                profiler.unclaimed = false;
                profiler.fixed.reset();
                profiler.sending = &.{};
            }

            io.shutdown(&profiler.link_c, __shutdown, profiler.fd);
            profiler.state = .{ .shutdown = close };
        },
        .shutdown => |close| if (profiler.link_c.state == .idle and
            profiler.recv_c.state == .idle and
            profiler.send_c.state == .idle)
        {
            posix.close(profiler.fd);

            if (close.retry) startBackoff() else profiler.state = .idle;
        },
    }

    flush();

    return true;
}

fn connect() void {
    profiler.fd = clientSocket() catch |err| {
        log.err("Socket err={}", .{err});
        startBackoff();
        return;
    };

    profiler.state = .connecting;
    io.connect(&profiler.link_c, __connect, profiler.fd, profiler.addr);
}

fn isOpen() bool {
    return switch (profiler.state) {
        .starting, .recording, .stopping => true,
        .idle, .backoff, .connecting, .closing, .shutdown => false,
    };
}

fn startBackoff() void {
    profiler.state = .backoff;
    io.timer(&profiler.link_c, __backoff, profiler.backoff_ms);
    profiler.backoff_ms = @min(profiler.backoff_ms * 2, backoff_max_ms);
}

fn __backoff(_: *io.Completion, _: anyerror!void) bool {
    profiler.state = .idle;

    return false;
}

fn __connect(_: *io.Completion, res: io.ConnectError!void) bool {
    if (profiler.state != .connecting) return false;

    res catch {
        profiler.state = .{ .closing = .{ .retry = true } };
        return false;
    };

    if (profiler.key != 0) {
        profiler.state = .recording;
    } else if (profiler.session_name) |name| {
        _ = appendEvent(std.math.maxInt(u64), .{ .session_start = name });
        profiler.state = .starting;
    } else {
        profiler.state = .{ .closing = .{ .retry = false } };
        return false;
    }

    io.recv(&profiler.recv_c, __recv, profiler.fd, mem.asBytes(&profiler.granted));

    return false;
}

fn __recv(c: *io.Completion, res: io.RecvError!usize) bool {
    if (!isOpen()) return false;

    const n = res catch |err| {
        if (err == error.WouldBlock) return true;

        log.err("Recv err={}", .{err});
        profiler.state = .{ .closing = .{ .retry = true } };
        return false;
    };

    if (n == 0) {
        profiler.state = .{ .closing = .{ .retry = profiler.state == .starting } };
        return false;
    }

    const rest = c.operation.recv.buffer.slice[n..];

    if (rest.len > 0) {
        c.operation.recv.buffer.slice = rest;
        return true;
    }

    if (profiler.state == .starting) {
        profiler.key = profiler.granted.key;
        profiler.unclaimed = true;
    }

    io.recv(&profiler.recv_c, __recv, profiler.fd, mem.asBytes(&profiler.granted));

    return false;
}

fn __send(c: *io.Completion, res: io.SendError!usize) bool {
    if (!isOpen()) return false;

    const n = res catch |err| {
        if (err == error.WouldBlock) return true;

        log.err("Send err={}", .{err});
        profiler.state = .{ .closing = .{ .retry = true } };
        return false;
    };

    const rest = c.operation.send.buffer.slice[n..];

    if (rest.len > 0) {
        c.operation.send.buffer.slice = rest;
        return true;
    }

    profiler.sending = &.{};
    profiler.unclaimed = false;
    profiler.backoff_ms = backoff_min_ms;

    return false;
}

fn __shutdown(_: *io.Completion, res: io.ShutdownError!void) bool {
    res catch |err| if (err != error.SocketUnconnected) log.err("Shutdown err={}", .{err});

    return false;
}

fn clientSocket() !posix.fd_t {
    const fd = try posix.socket(
        posix.posixAddressFamily(&profiler.addr),
        posix.SOCK.NONBLOCK | posix.SOCK.STREAM | posix.SOCK.CLOEXEC,
        posix.IPPROTO.TCP,
    );
    errdefer posix.close(fd);

    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, &std.mem.toBytes(@as(c_int, 1)));

    return fd;
}

fn flush() void {
    if (!isOpen() or profiler.send_c.state != .idle) return;

    if (profiler.sending.len == 0) {
        const filled = profiler.fixed.end_index;
        if (filled == 0 and !profiler.unclaimed) return;

        const buffer = profiler.buffers[profiler.tick];
        const header: common.Header = .{
            .payload_size = filled,
            .session = profiler.key,
        };
        @memcpy(buffer[0..common.header_size], mem.asBytes(&header));

        profiler.sending = buffer[0 .. common.header_size + filled];
        profiler.tick +%= 1;
        profiler.fixed = .init(payload());
    }

    io.send(&profiler.send_c, __send, profiler.fd, profiler.sending);
}

fn payload() []u8 {
    return profiler.buffers[profiler.tick][common.header_size..];
}

fn appendEvent(thread_id: u64, evt: common.Event) bool {
    var writer: Io.Writer = .fixed(profiler.fixed.buffer[profiler.fixed.end_index..]);
    serde.serialize(&writer, common.Message, .{
        .id = 0,
        .thread_id = thread_id,
        .timestamp = .now(global.io, .awake),
        .event = evt,
    }) catch return false;
    profiler.fixed.end_index += writer.end;
    return true;
}

fn drain() bool {
    const head = profiler.threads.load(.acquire) orelse return true;
    const first = profiler.drain_next orelse head;

    const allocator = profiler.fixed.allocator();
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

    return emptied;
}

fn discard() void {
    var it = profiler.threads.load(.acquire);
    while (it) |t| : (it = t.next) {
        _ = t.queue.pop(profiler.fixed.allocator(), global.io) catch {};
    }
    profiler.fixed.reset();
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
