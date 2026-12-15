const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const meta = std.meta;

pub const io = @import("io/kqueue.zig");
pub const Loop = io.Loop;
pub const Completion = io.Completion;
pub const Waker = io.Waker;
pub const RecvError = io.RecvError;
pub const ConnectError = io.ConnectError;
pub const SendError = io.SendError;
pub const ShutdownError = io.ShutdownError;
pub const net = @import("io/net.zig");
pub const posix = @import("io/posix.zig");

const log = std.log.scoped(.io);

threadlocal var local: *Loop = undefined;

pub fn select(loop: *Loop) void {
    local = loop;
}

pub fn run(mode: Loop.RunMode) !void {
    switch (mode) {
        .no_wait => try local.tick(false),
        .once => try local.tick(true),
        .until_done => while (!local.done()) try local.tick(true),
    }
}

pub fn stop() void {
    local.stopped = true;
}

pub fn await(
    completion: *Completion,
    function: anytype,
) !Waker {
    const waker: Waker = try .init();

    const TypeErased =
        struct {
            fn complete(c: *Completion, res: io.Canceled!void) bool {
                posix.mach.drain(c.operation.machport.port) catch |err| log.err("Drain err={}", .{err});

                return @call(.always_inline, function, .{ c, res });
            }
        };

    completion.set(
        TypeErased.complete,
        .machport,
        .{ .port = waker.port, .buffer = .{ .array = undefined } },
    );

    local.submit(completion);

    return waker;
}

pub fn timer(completion: *Completion, function: anytype, ms: u64) void {
    completion.set(
        function,
        .timer,
        .{
            .next = undefined,
            .completion = completion,
            .ms = ms,
        },
    );
    local.submit(completion);
}

pub fn cancel(completion: *Completion, function: anytype, target: *Completion) void {
    completion.set(function, .cancel, target);
    local.submit(completion);
}

pub fn shutdown(completion: *Completion, function: anytype, fd: posix.fd_t) void {
    completion.set(function, .shutdown, .{ .socket = fd, .how = .both });
    local.submit(completion);
}

pub fn accept(completion: *Completion, function: anytype, fd: posix.fd_t) void {
    completion.set(
        function,
        .accept,
        .{
            .socket = fd,
            .addr = undefined,
            .addr_size = @sizeOf(posix.sockaddr),
            .flags = posix.SOCK.CLOEXEC,
        },
    );
    local.submit(completion);
}

pub fn connect(completion: *Completion, function: anytype, fd: posix.fd_t, addr: net.IpAddress) void {
    var storage: posix.PosixAddress = undefined;
    const addr_len = posix.addressToPosix(&addr, &storage);

    completion.set(function, .connect, .{
        .socket = fd,
        .addr = storage.any,
        .addr_len = addr_len,
    });

    local.submit(completion);
}

pub fn recv(completion: *Completion, function: anytype, fd: posix.fd_t, buffer: []u8) void {
    completion.set(function, .recv, .{
        .socket = fd,
        .buffer = .{ .slice = buffer },
    });
    local.submit(completion);
}

pub fn send(completion: *Completion, function: anytype, fd: posix.fd_t, buffer: []const u8) void {
    completion.set(function, .send, .{
        .socket = fd,
        .buffer = .{ .slice = buffer },
    });

    local.submit(completion);
}

pub fn tcp(addr: net.IpAddress) !posix.fd_t {
    return try posix.socket(
        posix.posixAddressFamily(&addr),
        posix.SOCK.STREAM | posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC,
        posix.IPPROTO.TCP,
    );
}

pub fn listen(fd: posix.fd_t, addr: net.IpAddress) !void {
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
    var storage: posix.PosixAddress = undefined;
    const addr_len = posix.addressToPosix(&addr, &storage);
    try posix.bind(fd, &storage.any, addr_len);
    try posix.listen(fd, 1);
}

test {
    _ = Loop;
}
