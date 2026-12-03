const std = @import("std");

const macos = @import("macos");
const objc = @import("objc");

const async = @import("async.zig");

const log = std.log.scoped(.display);

const Display = @This();

display_c: async.Completion,
display_link: *macos.video.DisplayLink,
waker: async.Waker,

pub fn init(self: *Display, comptime function: *const fn () bool) !void {
    self.* = .{
        .display_link = undefined,
        .display_c = .noop,
        .waker = .noop,
    };

    const Callback = struct {
        pub fn callback(_: *async.Completion, _: *async.Loop, res: anyerror!void) bool {
            res catch unreachable;

            const pool = objc.AutoreleasePool.init();
            defer pool.deinit();

            return @call(.always_inline, function, .{});
        }
    };

    self.waker = try async.await(&self.display_c, Callback.callback);
    errdefer self.waker.deinit();

    self.display_link = try macos.video.DisplayLink.createWithActiveCGDisplays();
    errdefer self.display_link.release();

    try self.display_link.setOutputCallback(
        async.Waker,
        struct {
            fn callback(_: *macos.video.DisplayLink, ud: ?*async.Waker) void {
                if (ud) |waker| {
                    waker.wake() catch unreachable;
                }
            }
        }.callback,
        &self.waker,
    );

    try self.display_link.start();
}

pub fn deinit(self: *Display) void {
    self.display_link.release();
    self.waker.deinit();
}
