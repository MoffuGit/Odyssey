//This event loop use as refence libxev and tigerbeetle implementations
//Sources:
// - TigerBeetle: https://github.com/tigerbeetle/tigerbeetle/tree/main [TIGERBEETLE]
// - Libxev: https://github.com/mitchellh/libxev [LIBXEV]

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const Io = std.Io;
const meta = std.meta;
const panic = std.debug.panic;
const Kevent = std.c.kevent64_s;
const atomic = std.atomic;
const builtin = @import("builtin");

const datastruct = @import("../datastruct.zig");
const heap = datastruct.heap;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const Mpsc = datastruct.Mpsc;
const global = @import("../global.zig");
const scheduler = @import("../scheduler.zig");
const Task = scheduler.Task;
const net = @import("net.zig");
const posix = @import("posix.zig");
const system = posix.system;
pub const mach = posix.mach;

const log = std.log.scoped(.kqueue);

pub const Loop = struct {
    kq: posix.fd_t,
    wakeup: Wakeup,
    time: Time,
    tasks: Mpsc(Completion),
    canceling: SinglyLinkedList(Completion),
    submissions: SinglyLinkedList(Completion),
    completions: SinglyLinkedList(Completion),
    cancellations: SinglyLinkedList(Completion),
    preparing: SinglyLinkedList(Completion),
    timers: heap.Intrusive(Timer, void, Timer.less),
    inflight: usize,
    stopped: bool,

    pub fn done(self: *Loop) bool {
        return self.stopped or (self.submissions.is_empty() and
            self.completions.is_empty() and
            self.preparing.is_empty() and
            self.inflight == 0);
    }

    pub const RunMode = enum {
        no_wait,
        once,
        until_done,
    };

    pub fn init(self: *Loop) !void {
        self.* = .{
            .tasks = undefined,
            .wakeup = undefined,
            .kq = try posix.kqueue(),
            .inflight = 0,
            .stopped = false,
            .timers = .{ .context = {} },
            .preparing = .empty,
            .canceling = .empty,
            .submissions = .empty,
            .completions = .empty,
            .cancellations = .empty,
            .time = undefined,
        };

        self.wakeup = try .init();
        errdefer self.wakeup.deinit();

        self.tasks.init();

        try self.wakeup.register(self);
    }

    pub fn deinit(self: *Loop) void {
        assert(self.kq > -1);

        posix.close(self.kq);
        self.kq = -1;
    }

    pub fn run(self: *Loop, mode: Loop.RunMode) !void {
        switch (mode) {
            .no_wait => try self.tick(false),
            .once => try self.tick(true),
            .until_done => while (!self.done()) try self.tick(true),
        }
    }

    pub fn stop(self: *Loop) void {
        self.stopped = true;
    }

    pub fn tick(self: *Loop, wait: bool) !void {
        var should_wait: bool = wait;

        while (self.preparing.pop()) |completion| {
            switch (completion.operation) {
                .connect => |*data| {
                    if (posix.connect(data.socket, &data.addr, data.addr_len)) {
                        completion.state = .completed;
                        self.completions.append(completion);
                    } else |err| {
                        switch (err) {
                            error.WouldBlock => self.submissions.append(completion),

                            else => completion.result = .{ .connect = err },
                        }
                    }
                },
                .shutdown => |*data| {
                    completion.result = .{
                        .shutdown = posix.shutdown(data.socket, switch (data.how) {
                            .recv => posix.SHUT.RD,
                            .send => posix.SHUT.WR,
                            .both => posix.SHUT.RDWR,
                        }),
                    };
                    completion.state = .completed;
                    self.completions.append(completion);
                },
                .close => |data| {
                    posix.close(data);
                    completion.result = .{ .close = {} };

                    completion.state = .completed;
                    self.completions.append(completion);
                },
                else => unreachable,
            }
        }

        while (self.cancellations.pop()) |completion| {
            const target: *Completion = completion.operation.cancel;
            switch (target.state) {
                .canceled, .idle => {},
                .completed, .submitted => target.canceled(),
                .active => switch (target.operation) {
                    .timer => |*timer_op| {
                        self.timers.remove(timer_op);
                        target.canceled();
                        self.inflight -= 1;
                        self.completions.append(target);
                    },
                    .read => {
                        target.stopped.store(true, .release);
                    },
                    else => {
                        target.state = .canceled;
                        self.canceling.append(target);
                    },
                },
            }
            completion.result = .cancel;
            _ = completion.callback(completion);
        }

        var kevents: [256]Kevent = undefined;

        while (!self.canceling.is_empty() or
            !self.submissions.is_empty())
        {
            var submitted: usize = 0;

            while (submitted < kevents.len) {
                const event = &kevents[submitted];
                const completion = self.canceling.pop() orelse break;
                submitted += 1;

                assert(completion.state == .canceled);
                self.inflight -= 1;

                completion.kevent(event);
                event.flags = std.c.EV.DELETE;
                completion.canceled();
                self.completions.append(completion);
            }

            var active: usize = 0;

            while (submitted < kevents.len) {
                const completion = self.submissions.pop() orelse break;

                if (completion.state == .completed) {
                    self.completions.append(completion);
                    continue;
                }

                assert(completion.state == .submitted);

                const event = &kevents[active];
                completion.kevent(event);
                completion.state = .active;
                active += 1;
                submitted += 1;
            }

            var timeout = std.mem.zeroes(posix.timespec);

            const completed = try posix.kevent(
                self.kq,
                kevents[0..submitted],
                kevents[0..kevents.len],
                &timeout,
            );

            self.inflight += active;

            for (kevents[0..completed]) |ev| {
                if (ev.udata == 0) continue;

                if (ev.flags & std.c.EV.DELETE != 0) continue;

                self.inflight -= 1;

                const c: *Completion = @ptrFromInt(@as(usize, @intCast(ev.udata)));

                if (ev.flags & std.c.EV.ERROR != 0) {
                    @panic("something go wrong with the kqueue submisssion");
                } else {
                    c.perform();
                }

                assert(c.result != null);
                c.state = .completed;
                self.completions.append(c);
            }
        }

        self.time.update();

        const now_timer: Timer = .{ .next = self.time.now, .ms = 0, .completion = undefined };
        while (self.timers.peek()) |t| {
            should_wait = false;

            if (!Timer.less({}, t, &now_timer)) break;

            assert(self.timers.deleteMin().? == t);

            const completion = t.completion;
            assert(completion.state == .active);

            completion.perform();
            completion.state = .idle;

            self.inflight -= 1;

            if (completion.callback(completion)) {
                t.next = self.time.next_tick(t.ms);
                self.timers.insert(t);
                completion.state = .active;
                completion.result = null;
                self.inflight += 1;
            }
        }

        while (self.tasks.pop()) |c| {
            if (c.stopped.raw) c.canceled();
            c.state = .completed;
            self.inflight -= 1;
            self.completions.append(c);
        }

        while (self.completions.pop()) |completion| {
            should_wait = false;

            assert(completion.state == .completed);
            assert(completion.result != null);

            completion.state = .idle;

            if (completion.callback(completion)) {
                completion.result = null;
                self.submit(completion);
            }
        }

        const timeout: ?posix.timespec = timeout: {
            if (!should_wait) break :timeout std.mem.zeroes(posix.timespec);
            const t = self.timers.peek() orelse break :timeout null;

            // Determine the time in milliseconds.
            const ms_now = @as(u64, @intCast(self.time.now.sec)) * std.time.ms_per_s +
                @as(u64, @intCast(self.time.now.nsec)) / std.time.ns_per_ms;
            const ms_next = @as(u64, @intCast(t.next.sec)) * std.time.ms_per_s +
                @as(u64, @intCast(t.next.nsec)) / std.time.ns_per_ms;
            const ms = ms_next -| ms_now;

            // Convert to s/ns for the timespec
            const sec = ms / std.time.ms_per_s;
            const nsec = (ms % std.time.ms_per_s) * std.time.ns_per_ms;
            break :timeout .{ .sec = @intCast(sec), .nsec = @intCast(nsec) };
        };

        const completed = try posix.kevent(
            self.kq,
            kevents[0..0],
            kevents[0..kevents.len],
            if (timeout) |*t| t else null,
        );

        for (kevents[0..completed]) |ev| {
            if (ev.udata == 0) continue;

            if (ev.flags & std.c.EV.DELETE != 0) continue;

            self.inflight -= 1;

            const c: *Completion = @ptrFromInt(@as(usize, @intCast(ev.udata)));

            if (ev.flags & std.c.EV.ERROR != 0) {
                @panic("something go wrong with the kqueue submisssion");
            } else {
                c.perform();
            }

            assert(c.result != null);
            c.state = .idle;

            if (c.callback(c)) {
                c.result = null;
                self.submit(c);
            }
        }
    }

    pub fn submit(self: *Loop, completion: *Completion) void {
        assert(completion.state == .idle);

        switch (completion.operation) {
            .read => {
                completion.loop = self;
                completion.task = .{
                    .callback = Completion.taskCallback,
                };
                completion.state = .active;
                self.inflight += 1;
                //TODO: handle the push error
                scheduler.push(&completion.task) catch unreachable;
            },
            .cancel => {
                completion.state = .submitted;
                self.cancellations.append(completion);
            },
            .machport, .accept, .send, .recv => {
                completion.state = .submitted;
                self.submissions.append(completion);
            },
            .connect, .shutdown, .close => {
                completion.state = .submitted;
                self.preparing.append(completion);
            },
            .timer => {
                const c_timer = completion.operation.timer;
                completion.operation.timer.next = self.time.next_tick(c_timer.ms);
                completion.state = .active;
                self.inflight += 1;

                self.timers.insert(&completion.operation.timer);
            },
            .noop => unreachable,
        }
    }
};

pub const Time = struct {
    now: posix.timespec,

    pub fn update(self: *Time) void {
        posix.getTime(posix.CLOCK.MONOTONIC, &self.now);
    }

    pub fn next_tick(self: *Time, next_ms: u64) posix.timespec {
        const max: posix.timespec = .{
            .sec = std.math.maxInt(isize),
            .nsec = std.math.maxInt(isize),
        };

        const next_s = std.math.cast(isize, next_ms / std.time.ms_per_s) orelse
            return max;
        const next_ns = std.math.cast(
            isize,
            (next_ms % std.time.ms_per_s) * std.time.ns_per_ms,
        ) orelse return max;

        self.update();

        return .{
            .sec = std.math.add(isize, self.now.sec, next_s) catch
                return max,
            .nsec = self.now.nsec + next_ns,
        };
    }
};

pub const ReadBuffer = union(enum) {
    slice: []u8,
    array: [32]u8,
};

pub const WriteBuffer = union(enum) {
    slice: []const u8,

    array: [32]u8,
};

pub const MachPort = struct {
    port: posix.system.mach_port_name_t,
    buffer: ReadBuffer,
};

pub const Read = struct {
    buffer: ReadBuffer,
    fd: posix.fd_t,
};

pub const Accept = struct {
    socket: posix.socket_t,
    addr: posix.sockaddr,
    addr_size: posix.socklen_t,
    flags: u32,
};

pub const Receive = struct {
    socket: posix.socket_t,
    buffer: ReadBuffer,
};

pub const Connect = struct {
    socket: posix.socket_t,
    addr: posix.sockaddr,
    addr_len: posix.socklen_t,
};

const Send = struct {
    fd: posix.fd_t,
    buffer: WriteBuffer,
};

const Shutdown = struct {
    socket: posix.socket_t,
    how: enum { recv, send, both } = .both,
};

pub const Operation = union(OperationType) {
    noop,
    cancel: *Completion,
    machport: MachPort,
    timer: Timer,
    read: Read,
    accept: Accept,
    connect: Connect,
    send: Send,
    recv: Receive,
    shutdown: Shutdown,
    close: posix.socket_t,
};

const OperationType = enum {
    noop,
    cancel,
    machport,
    timer,
    read,
    accept,
    connect,
    send,
    recv,
    shutdown,
    close,
};

pub const Canceled = error{Canceled};

const ReadError = error{
    AccessDenied,
    InputOutput,
    IsDir,
    NotOpenForReading,
    ProcessNotFound,
    SocketNotConnected,
    SystemResources,
    WouldBlock,
    ConnectionResetByPeer,
    ConnectionTimedOut,
} ||
    posix.UnexpectedError ||
    Canceled;

const AcceptError = error{
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    SystemResources,
    SocketNotListening,
    NetworkDown,
    WouldBlock,
    ConnectionAborted,
    BlockedByFirewall,
    ProtocolFailure,
} ||
    posix.UnexpectedError ||
    Canceled;

const ConnectError = error{
    AccessDenied,
    AddressFamilyNotSupported,
    AddressInUse,
    AddressNotAvailable,
    ConnectionPending,
    ConnectionRefused,
    ConnectionResetByPeer,
    ConnectionTimedOut,
    FileNotFound,
    NetworkUnreachable,
    PermissionDenied,
    SystemResources,
    WouldBlock,
} || posix.UnexpectedError || Canceled;

pub const SendError = error{
    AccessDenied,
    AddressFamilyNotSupported,
    AddressNotAvailable,
    BrokenPipe,
    ConnectionRefused,
    ConnectionResetByPeer,
    FileNotFound,
    MessageTooBig,
    NameTooLong,
    NetworkSubsystemFailed,
    NetworkUnreachable,
    NotDir,
    SocketNotConnected,
    SymLinkLoop,
    SystemResources,
    UnreachableAddress,
    WouldBlock,
} || posix.UnexpectedError || Canceled;

pub const WriteError = error{
    AccessDenied,
    BrokenPipe,
    DeviceBusy,
    DiskQuota,
    FileTooBig,
    InputOutput,
    InvalidArgument,
    MessageTooBig,
    NoSpaceLeft,
    NotOpenForWriting,
    PermissionDenied,
    ProcessNotFound,
    SystemResources,
    WouldBlock,
    ConnectionResetByPeer,
} || posix.UnexpectedError || Canceled;

pub const RecvError = error{
    ConnectionRefused,
    ConnectionResetByPeer,
    ConnectionTimedOut,
    MessageTooBig,
    NetworkSubsystemFailed,
    SocketNotBound,
    SocketNotConnected,
    SystemResources,
    WouldBlock,
} || posix.UnexpectedError || Canceled;

pub const ShutdownError = error{
    ConnectionAborted,
    ConnectionResetByPeer,
    NetworkDown,
    SocketUnconnected,
    SystemResources,
} || posix.UnexpectedError || Canceled;

pub const Result = union(OperationType) {
    noop,
    cancel,
    machport: Canceled!void,
    timer: Canceled!void,
    read: ReadError!usize,
    accept: AcceptError!posix.socket_t,
    connect: ConnectError!void,
    send: SendError!usize,
    recv: RecvError!usize,
    shutdown: ShutdownError!void,
    close: Canceled!void,
};

pub const Completion = struct {
    pub const noop: Completion = .{
        .operation = .noop,
        .callback = noopCallback,
        .state = .idle,
    };

    operation: Operation,
    result: ?Result = null,

    callback: *const fn (completion: *Completion) bool,

    next: ?*Completion = null,
    task: Task = .noop,
    loop: *Loop = undefined,
    stopped: atomic.Value(bool) = .init(false),

    state: State,

    pub fn noopCallback(_: *Completion) bool {
        return false;
    }

    pub fn kevent(self: *Completion, event: *Kevent) void {
        switch (self.operation) {
            .cancel,
            .noop,
            .timer,
            .read,
            .shutdown,
            .close,
            => panic(
                "{s} operation reached the submissions queueu",
                .{@tagName(self.operation)},
            ),
            .machport => |m| {
                const buffer: []u8 = switch (m.buffer) {
                    .slice => |slice| slice,
                    .array => |array| @constCast(&array),
                };
                event.* = .{
                    .ident = @intCast(m.port),
                    .filter = std.c.EVFILT.MACHPORT,
                    .flags = posix.system.EV.ADD | posix.system.EV.ENABLE | posix.system.EV.ONESHOT,
                    .fflags = @bitCast(std.c.MACH.RCV{ .MSG = true }),
                    .data = 0,
                    .udata = @intFromPtr(self),
                    .ext = .{ @intFromPtr(buffer.ptr), buffer.len },
                };
            },
            .accept => |v| event.* = .{
                .ident = @as(u64, @intCast(v.socket)),
                .filter = std.c.EVFILT.READ,
                .flags = std.c.EV.ADD | std.c.EV.ENABLE | posix.system.EV.ONESHOT,
                .fflags = 0,
                .data = 0,
                .udata = @intFromPtr(self),
                .ext = .{ 0, 0 },
            },
            .send => |v| event.* = .{
                .ident = @intCast(v.fd),
                .filter = std.c.EVFILT.WRITE,
                .flags = std.c.EV.ADD | std.c.EV.ENABLE | posix.system.EV.ONESHOT,
                .fflags = 0,
                .data = 0,
                .udata = @intFromPtr(self),
                .ext = .{ 0, 0 },
            },
            .connect => |v| event.* = .{
                .ident = @as(u64, @intCast(v.socket)),
                .filter = std.c.EVFILT.WRITE,
                .flags = std.c.EV.ADD | std.c.EV.ENABLE | posix.system.EV.ONESHOT,
                .fflags = 0,
                .data = 0,
                .udata = @intFromPtr(self),
                .ext = .{ 0, 0 },
            },
            .recv => |v| event.* = .{
                .ident = @intCast(v.socket),
                .filter = std.c.EVFILT.WRITE,
                .flags = std.c.EV.ADD | std.c.EV.ENABLE | posix.system.EV.ONESHOT,
                .fflags = 0,
                .data = 0,
                .udata = @intFromPtr(self),
                .ext = .{ 0, 0 },
            },
        }
    }

    pub fn perform(self: *Completion) void {
        switch (self.operation) {
            .noop, .cancel, .shutdown, .close => panic(
                "{s} operation try to resolve",
                .{@tagName(self.operation)},
            ),
            .machport => self.result = .{ .machport = {} },
            .timer => self.result = .{ .timer = {} },
            .read => |*data| {
                const buffer = switch (data.buffer) {
                    .slice => |slice| slice,
                    .array => |*array| array[0..array.len],
                };

                self.result = .{ .read = posix.read(data.fd, buffer) };
            },
            .accept => |*data| {
                self.result = .{ .accept = posix.accept(data.socket, &data.addr, &data.addr_size, data.flags) };
            },
            .connect => |*data| {
                self.result = .{ .connect = {} };

                var err_code: c_int = 0;
                var err_len: posix.socklen_t = @sizeOf(c_int);
                const rc = std.c.getsockopt(data.socket, posix.SOL.SOCKET, posix.SO.ERROR, &err_code, &err_len);
                switch (posix.errno(rc)) {
                    .SUCCESS => {
                        if (err_code != 0) {
                            const err: ConnectError = switch (@as(posix.E, @fromBackingInt(@intCast(@as(u16, @intCast(err_code)))))) {
                                .ACCES => error.AccessDenied,
                                .PERM => error.PermissionDenied,
                                .ADDRINUSE => error.AddressInUse,
                                .ADDRNOTAVAIL => error.AddressNotAvailable,
                                .AFNOSUPPORT => error.AddressFamilyNotSupported,
                                .AGAIN, .INPROGRESS => error.WouldBlock,
                                .ALREADY => error.ConnectionPending,
                                .CONNREFUSED => error.ConnectionRefused,
                                .CONNRESET => error.ConnectionResetByPeer,
                                .HOSTUNREACH, .NETUNREACH => error.NetworkUnreachable,
                                .TIMEDOUT => error.ConnectionTimedOut,
                                .NOENT => error.FileNotFound,
                                .BADF, .FAULT, .ISCONN, .NOTSOCK, .PROTOTYPE, .CONNABORTED => unreachable,
                                else => |err| posix.unexpectedErrno(err),
                            };
                            self.result = .{ .connect = err };
                        }
                    },
                    else => |err| {
                        self.result = .{ .connect = posix.unexpectedErrno(err) };
                    },
                }
            },
            .send => |*data| {
                const buffer = switch (data.buffer) {
                    .slice => |slice| slice,
                    .array => |*array| array[0..array.len],
                };

                self.result = .{ .send = posix.send(data.fd, buffer) };
            },
            .recv => |*data| {
                const buffer = switch (data.buffer) {
                    .slice => |slice| slice,
                    .array => |*array| array[0..array.len],
                };

                self.result = .{ .recv = posix.recv(data.socket, buffer) };
            },
        }
    }

    pub fn taskCallback(task: *Task) void {
        const self: *Completion = @fieldParentPtr("task", task);
        if (!self.stopped.load(.acquire)) self.perform();
        self.loop.tasks.push(self);
        self.loop.wakeup.wake() catch unreachable;
    }

    pub fn canceled(self: *Completion) void {
        self.state = .completed;
        switch (self.operation) {
            .noop, .cancel => {},
            inline else => |_, tag| {
                self.result = @unionInit(Result, @tagName(tag), error.Canceled);
            },
        }
    }

    pub fn set(
        self: *Completion,
        callback: anytype,
        comptime op_tag: meta.Tag(Operation),
        op_data: @FieldType(Operation, @tagName(op_tag)),
    ) void {
        const TypeErased = struct {
            fn complete(c: *Completion) bool {
                const res = @field(c.result.?, @tagName(op_tag));

                return @call(.always_inline, callback, .{ c, res });
            }
        };

        self.* = .{
            .state = .idle,
            .operation = @unionInit(Operation, @tagName(op_tag), op_data),
            .callback = TypeErased.complete,
        };
    }

    const State = enum(u3) {
        idle,
        submitted,
        canceled,
        active,
        completed,
    };
};

const Timer = struct {
    next: posix.timespec,
    completion: *Completion,

    heap: heap.IntrusiveField(Timer) = .{},
    ms: u64,

    fn less(_: void, a: *const Timer, b: *const Timer) bool {
        return a.ns() < b.ns();
    }

    fn ns(self: *const Timer) u64 {
        return ns_from_timespec(self.next);
    }

    fn ns_from_timespec(ts: posix.timespec) u64 {
        assert(ts.sec >= 0);
        assert(ts.nsec >= 0);

        const max = std.math.maxInt(u64);
        const s_ns = std.math.mul(
            u64,
            @as(u64, @intCast(ts.sec)),
            std.time.ns_per_s,
        ) catch return max;
        return std.math.add(u64, s_ns, @as(u64, @intCast(ts.nsec))) catch
            return max;
    }
};

const Wakeup = struct {
    waker: Waker,
    buffer: [32]u8,

    pub fn init() !Wakeup {
        const waker: Waker = try .init();

        return .{ .waker = waker, .buffer = undefined };
    }

    pub fn deinit(self: *Wakeup) void {
        self.waker.deinit();
    }

    pub fn wake(self: *Wakeup) !void {
        try self.waker.wake();
    }

    pub fn register(self: *Wakeup, loop: *Loop) !void {
        const events = [_]Kevent{.{
            .ident = @as(usize, @intCast(self.waker.port)),
            .filter = std.c.EVFILT.MACHPORT,
            .flags = std.c.EV.ADD | std.c.EV.ENABLE,
            .fflags = @bitCast(std.c.MACH.RCV{ .MSG = true }),
            .data = 0,
            .udata = 0,
            .ext = .{
                @intFromPtr(&self.buffer),
                self.buffer.len,
            },
        }};
        const n = try posix.kevent(
            loop.kq,
            &events,
            events[0..0],
            null,
        );
        assert(n == 0);
    }
};

pub const Waker = struct {
    pub const noop: Waker = .{ .port = system.MACH.PORT.NULL };

    port: system.mach_port_name_t,

    pub fn init() !Waker {
        const mach_self = system.mach_task_self();
        var mach_port: system.mach_port_name_t = undefined;
        if (system.mach_port_allocate(
            mach_self,
            system.MACH.PORT.RIGHT.RECEIVE,
            &mach_port,
        ) != 0) {
            return error.MachPortAllocFailed;
        }
        errdefer _ = mach.mach_port_destroy(mach_self, mach_port);

        if (system.mach_port_insert_right(
            mach_self,
            mach_port,
            mach_port,
            system.MACH.MSG.TYPE.MAKE_SEND,
        ) != 0) {
            return error.MachPortAllocFailed;
        }

        const mach_port_limits = extern struct { mpl_qlimit: system.natural_t };
        const MACH_PORT_LIMITS_INFO = 1;

        var limits: mach_port_limits = .{ .mpl_qlimit = 1 };
        if (mach.mach_port_set_attributes(
            mach_self,
            mach_port,
            MACH_PORT_LIMITS_INFO,
            &limits,
            @sizeOf(@TypeOf(limits)),
        ) != 0) return error.MachPortAllocFailed;

        return .{
            .port = mach_port,
        };
    }

    pub fn wake(self: *const Waker) !void {
        if (self.port == system.MACH.PORT.NULL) return;

        var msg: posix.system.mach_msg_header_t = .{
            .msgh_bits = @backingInt(system.MACH.MSG.TYPE.COPY_SEND),
            .msgh_size = @sizeOf(posix.system.mach_msg_header_t),
            .msgh_remote_port = self.port,
            .msgh_local_port = system.MACH.PORT.NULL,
            .msgh_voucher_port = undefined,
            .msgh_id = undefined,
        };

        switch (system.mach_msg(
            &msg,
            .{ .SEND = .{ .TIMEOUT = true, .MSG = true } },
            msg.msgh_size,
            0,
            system.MACH.PORT.NULL,
            @fromBackingInt(@intCast(0)),
            system.MACH.PORT.NULL,
        )) {
            .SUCCESS => {},
            .SEND_NO_BUFFER => {},
            .SEND_TIMED_OUT => {},
            .SEND_INVALID_DEST => |e| {
                log.debug("mach msg err={}", .{e});
            },
            else => |e| {
                log.warn("mach msg err={}", .{e});
                return error.MachMsgFailed;
            },
        }
    }

    pub fn deinit(self: *const Waker) void {
        if (self.port == system.MACH.PORT.NULL) return;

        _ = mach.mach_port_destroy(
            posix.system.mach_task_self(),
            self.port,
        );
    }
};

test "mach port" {
    var loop: Loop = undefined;
    try loop.init();
    defer loop.deinit();

    const mach_self = posix.system.mach_task_self();
    var mach_port: posix.system.mach_port_name_t = undefined;
    try testing.expectEqual(posix.system.mach_msg_return_t.SUCCESS, @as(
        posix.system.mach_msg_return_t,
        @fromBackingInt(@intCast(
            posix.system.mach_port_allocate(
                mach_self,
                posix.system.MACH.PORT.RIGHT.RECEIVE,
                &mach_port,
            ),
        )),
    ));
    defer _ = posix.system.mach_port_deallocate(mach_self, mach_port);

    const MachTest = struct {
        called: bool = false,
        completion: Completion = .noop,

        fn machport(c: *Completion, res: Canceled!void) bool {
            const parent: *@This() = @fieldParentPtr("completion", c);
            if (res != error.Canceled) {
                parent.called = true;
            }
            return false;
        }
    };

    var mach_test: MachTest = .{};
    var buffer: [@sizeOf(posix.system.mach_msg_header_t)]u8 = undefined;

    mach_test.completion.set(
        MachTest.machport,
        .machport,
        .{
            .port = mach_port,
            .buffer = .{ .slice = &buffer },
        },
    );
    loop.submit(&mach_test.completion);

    try loop.run(.no_wait);
    try testing.expect(!mach_test.called);

    var msg: posix.system.mach_msg_header_t = .{
        .msgh_bits = @backingInt(posix.system.MACH.MSG.TYPE.MAKE_SEND_ONCE),
        .msgh_size = @sizeOf(posix.system.mach_msg_header_t),
        .msgh_remote_port = mach_port,
        .msgh_local_port = posix.system.MACH.PORT.NULL,
        .msgh_voucher_port = undefined,
        .msgh_id = undefined,
    };

    try testing.expectEqual(
        posix.system.mach_msg_return_t.SUCCESS,
        posix.system.mach_msg(
            &msg,
            .{ .SEND = .{} },
            msg.msgh_size,
            0,
            posix.system.MACH.PORT.NULL,
            posix.system.MACH.MSG.TIMEOUT_NONE,
            posix.system.MACH.PORT.NULL,
        ),
    );

    try loop.run(.until_done);
    try testing.expect(mach_test.called);

    mach_test.called = false;
    mach_test.completion.set(
        MachTest.machport,
        .machport,
        .{
            .port = mach_port,
            .buffer = .{ .slice = &buffer },
        },
    );
    loop.submit(&mach_test.completion);

    try loop.run(.no_wait);
    try loop.run(.no_wait);
    try testing.expect(!mach_test.called);
}

test "cancel mach port" {
    var loop: Loop = undefined;
    try loop.init();
    defer loop.deinit();

    const mach_self = posix.system.mach_task_self();
    var mach_port: posix.system.mach_port_name_t = undefined;
    try testing.expectEqual(posix.system.mach_msg_return_t.SUCCESS, @as(
        posix.system.mach_msg_return_t,
        @fromBackingInt(@intCast(
            posix.system.mach_port_allocate(
                mach_self,
                posix.system.MACH.PORT.RIGHT.RECEIVE,
                &mach_port,
            ),
        )),
    ));
    defer _ = posix.system.mach_port_deallocate(mach_self, mach_port);

    const MachTest = struct {
        called: bool = false,
        completion: Completion = .noop,

        fn machport(c: *Completion, res: Canceled!void) bool {
            const parent: *@This() = @fieldParentPtr("completion", c);
            if (res != error.Canceled) {
                parent.called = true;
            }
            return false;
        }
    };

    var mach_test: MachTest = .{};
    var buffer: [@sizeOf(posix.system.mach_msg_header_t)]u8 = undefined;

    mach_test.completion.set(
        MachTest.machport,
        .machport,
        .{
            .port = mach_port,
            .buffer = .{ .slice = &buffer },
        },
    );
    loop.submit(&mach_test.completion);

    for (0..10) |_| try loop.run(.no_wait);
    try testing.expect(!mach_test.called);

    const Cancelation = struct {
        completion: Completion = .noop,
        called: bool = false,

        pub fn callback(c: *Completion, _: void) bool {
            const parent: *@This() = @fieldParentPtr("completion", c);
            parent.called = true;
            return false;
        }
    };
    var cancellation: Cancelation = .{};
    cancellation.completion.set(
        Cancelation.callback,
        .cancel,
        &mach_test.completion,
    );
    loop.submit(&cancellation.completion);

    for (0..10) |_| try loop.run(.no_wait);

    try testing.expect(!mach_test.called);
    try testing.expect(cancellation.called);

    // Send a message to the port
    var msg: posix.system.mach_msg_header_t = .{
        .msgh_bits = @backingInt(posix.system.MACH.MSG.TYPE.MAKE_SEND_ONCE),
        .msgh_size = @sizeOf(posix.system.mach_msg_header_t),
        .msgh_remote_port = mach_port,
        .msgh_local_port = posix.system.MACH.PORT.NULL,
        .msgh_voucher_port = undefined,
        .msgh_id = undefined,
    };

    try testing.expectEqual(
        posix.system.mach_msg_return_t.SUCCESS,
        posix.system.mach_msg(
            &msg,
            .{ .SEND = .{} },
            msg.msgh_size,
            0,
            posix.system.MACH.PORT.NULL,
            posix.system.MACH.MSG.TIMEOUT_NONE,
            posix.system.MACH.PORT.NULL,
        ),
    );

    for (0..10) |_| try loop.run(.no_wait);
    try testing.expect(!mach_test.called);
}

test "timer completes" {
    var loop: Loop = undefined;
    try loop.init();
    defer loop.deinit();

    const TimerTest = struct {
        called: bool = false,
        completion: Completion = .noop,

        fn timer(c: *Completion, res: Canceled!void) bool {
            res catch return false;
            const parent: *@This() = @fieldParentPtr("completion", c);
            parent.called = true;
            return false;
        }
    };

    var timer_test: TimerTest = .{};

    timer_test.completion.set(TimerTest.timer, .timer, .{
        .next = undefined,
        .completion = &timer_test.completion,
        .ms = 1,
    });

    loop.submit(&timer_test.completion);

    try loop.run(.until_done);

    try testing.expect(timer_test.called);
}

test "timer rearms when callback returns true" {
    var loop: Loop = undefined;
    try loop.init();
    defer loop.deinit();

    const TimerTest = struct {
        times: u8 = 0,
        completion: Completion = .noop,

        fn timer(c: *Completion, res: Canceled!void) bool {
            res catch return false;
            const parent: *@This() = @fieldParentPtr("completion", c);
            parent.times += 1;
            return parent.times < 2;
        }
    };

    var timer_test: TimerTest = .{};

    timer_test.completion.set(TimerTest.timer, .timer, .{
        .next = undefined,
        .completion = &timer_test.completion,
        .ms = 1,
    });

    loop.submit(&timer_test.completion);

    try loop.run(.until_done);

    try testing.expectEqual(@as(u8, 2), timer_test.times);
}

test "cancel timer" {
    var loop: Loop = undefined;
    try loop.init();
    defer loop.deinit();

    const TimerTest = struct {
        called: bool = false,
        completion: Completion = .noop,

        fn timer(c: *Completion, res: Canceled!void) bool {
            res catch return false;
            const parent: *@This() = @fieldParentPtr("completion", c);
            parent.called = true;
            return false;
        }
    };

    var timer_test: TimerTest = .{};

    timer_test.completion.set(TimerTest.timer, .timer, .{
        .next = undefined,
        .completion = &timer_test.completion,
        .ms = 1,
    });

    loop.submit(&timer_test.completion);

    try loop.run(.no_wait);

    const Cancelation = struct {
        completion: Completion = .noop,
        called: bool = false,

        pub fn callback(c: *Completion, _: void) bool {
            const parent: *@This() = @fieldParentPtr("completion", c);
            parent.called = true;
            return false;
        }
    };
    var cancellation: Cancelation = .{};

    cancellation.completion.set(Cancelation.callback, .cancel, &timer_test.completion);
    loop.submit(&cancellation.completion);

    try loop.run(.until_done);

    try testing.expect(!timer_test.called);
    try testing.expect(cancellation.called);
}

test "read completion" {
    const ReadTest = struct {
        readed: usize = 0,
        completion: Completion = .noop,

        fn reader(c: *Completion, res: ReadError!usize) bool {
            const readed = res catch return false;
            const parent: *@This() = @fieldParentPtr("completion", c);
            parent.readed = readed;
            return false;
        }
    };

    try scheduler.init();
    defer scheduler.deinit();

    var loop: Loop = undefined;

    try loop.init();
    defer loop.deinit();

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();

    const file = try temp.dir.createFile(global.io, "temporal_file", .{ .read = true });
    try file.writePositionalAll(global.io, "expected text", 0);

    var buffer: [1024]u8 = undefined;
    var reader: ReadTest = .{};

    reader.completion.set(ReadTest.reader, .read, .{
        .fd = file.handle,
        .buffer = .{ .slice = &buffer },
    });
    loop.submit(&reader.completion);

    try loop.run(.until_done);

    try testing.expectEqualStrings("expected text", buffer[0..reader.readed]);
}

test "TCP accept/connect/send/recv/close" {
    const ServerConnection = struct {
        buffer: [128]u8,
        len: usize,
        completion: Completion,
        socket: posix.socket_t,
        closed: bool,

        pub fn acceptCallback(completion: *Completion, res: AcceptError!posix.socket_t) bool {
            const server_conn: *@This() = @fieldParentPtr("completion", completion);
            server_conn.socket = res catch unreachable;
            return false;
        }

        pub fn receivCallback(completion: *Completion, res: RecvError!usize) bool {
            const server_conn: *@This() = @fieldParentPtr("completion", completion);
            server_conn.len = res catch unreachable;
            return false;
        }

        pub fn closedCallback(completion: *Completion, _: Canceled!void) bool {
            const server_conn: *@This() = @fieldParentPtr("completion", completion);
            server_conn.closed = true;
            return false;
        }
    };

    const ClientConnection = struct {
        completion: Completion,
        socket: posix.socket_t,
        connected: bool,
        shutdown: bool,
        closed: bool,

        fn connectCallback(c: *Completion, r: ConnectError!void) bool {
            r catch unreachable;
            const client: *@This() = @fieldParentPtr("completion", c);
            client.connected = true;
            return false;
        }

        fn shutdownCallback(c: *Completion, r: ShutdownError!void) bool {
            r catch unreachable;
            const client: *@This() = @fieldParentPtr("completion", c);
            client.shutdown = true;
            return false;
        }

        fn sendCallback(c: *Completion, r: SendError!usize) bool {
            _ = r catch unreachable;
            _ = c;
            return false;
        }

        pub fn closedCallback(completion: *Completion, _: Canceled!void) bool {
            const server_conn: *@This() = @fieldParentPtr("completion", completion);
            server_conn.closed = true;
            return false;
        }
    };

    var loop: Loop = undefined;
    try loop.init();
    defer loop.deinit();

    const address = try net.IpAddress.parseIp4("127.0.0.1", 3131);
    const kernel_backlog = 1;
    const ln = try posix.socket(posix.posixAddressFamily(&address), posix.SOCK.STREAM | posix.SOCK.CLOEXEC, 0);
    errdefer posix.close(ln);

    try posix.setsockopt(ln, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
    var storage: posix.PosixAddress = undefined;
    const addr_len = posix.addressToPosix(&address, &storage);
    try posix.bind(ln, &storage.any, addr_len);
    try posix.listen(ln, kernel_backlog);

    var server: ServerConnection = .{
        .completion = .noop,
        .socket = 0,
        .buffer = undefined,
        .len = 0,
        .closed = false,
    };

    server.completion.set(
        ServerConnection.acceptCallback,
        .accept,
        .{
            .socket = ln,
            .addr = undefined,
            .addr_size = @sizeOf(posix.sockaddr),
            .flags = posix.SOCK.CLOEXEC,
        },
    );

    loop.submit(&server.completion);

    var client: ClientConnection = .{
        .socket = try posix.socket(
            posix.posixAddressFamily(&address),
            posix.SOCK.NONBLOCK | posix.SOCK.STREAM | posix.SOCK.CLOEXEC,
            0,
        ),
        .completion = .noop,
        .connected = false,
        .shutdown = false,
        .closed = false,
    };
    errdefer posix.close(client.socket);

    client.completion.set(
        ClientConnection.connectCallback,
        .connect,
        .{
            .socket = client.socket,
            .addr = storage.any,
            .addr_len = addr_len,
        },
    );

    loop.submit(&client.completion);

    try loop.run(.until_done);
    try testing.expect(server.socket > 0);
    try testing.expect(client.connected);

    client.completion.set(
        ClientConnection.sendCallback,
        .send,
        .{
            .fd = client.socket,
            .buffer = .{ .slice = &[_]u8{ 1, 1, 2, 3, 5, 8, 13 } },
        },
    );

    loop.submit(&client.completion);

    server.completion.set(
        ServerConnection.receivCallback,
        .recv,
        .{ .socket = server.socket, .buffer = .{ .slice = &server.buffer } },
    );
    loop.submit(&server.completion);

    try loop.run(.until_done);
    try testing.expectEqualSlices(
        u8,
        client.completion.operation.send.buffer.slice,
        server.buffer[0..server.len],
    );

    client.completion.set(ClientConnection.shutdownCallback, .shutdown, .{ .socket = client.socket });
    loop.submit(&client.completion);
    try loop.run(.until_done);
    try testing.expect(client.shutdown);

    try testing.expect(server.len == 7);
    server.completion.set(
        ServerConnection.receivCallback,
        .recv,
        .{ .socket = server.socket, .buffer = .{ .slice = &server.buffer } },
    );
    loop.submit(&server.completion);

    try loop.run(.until_done);
    try testing.expect(server.len == 0);

    client.completion.set(ClientConnection.closedCallback, .close, client.socket);
    loop.submit(&client.completion);

    server.completion.set(ServerConnection.closedCallback, .close, server.socket);
    loop.submit(&server.completion);

    try loop.run(.until_done);
    try testing.expect(server.closed);
    try testing.expect(client.closed);
}
