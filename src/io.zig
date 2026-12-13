const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const meta = std.meta;

const posix = @import("io/posix.zig");
pub const io = @import("io/kqueue.zig");
pub const Loop = io.Loop;
pub const Completion = io.Completion;
pub const Waker = io.Waker;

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

test {
    _ = Loop;
}
