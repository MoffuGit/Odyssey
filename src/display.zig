const std = @import("std");

const macos = @import("macos");
const objc = @import("objc");

const io = @import("io.zig");

const log = std.log.scoped(.display);

const Display = @This();

display_c: io.Completion,
display_link: *macos.video.DisplayLink,
waker: io.Waker,

pub fn init(self: *Display, comptime function: *const fn () bool) !void {
    self.* = .{
        .display_link = undefined,
        .display_c = .noop,
        .waker = .noop,
    };

    const Callback = struct {
        pub fn callback(_: *io.Completion, res: anyerror!void) bool {
            res catch unreachable;

            const pool = objc.AutoreleasePool.init();
            defer pool.deinit();

            return @call(.always_inline, function, .{});
        }
    };

    self.waker = try io.await(&self.display_c, Callback.callback);
    errdefer self.waker.deinit();

    self.display_link = try macos.video.DisplayLink.createWithActiveCGDisplays();
    errdefer self.display_link.release();

    try self.display_link.setOutputCallback(
        io.Waker,
        struct {
            fn callback(_: *macos.video.DisplayLink, ud: ?*io.Waker) void {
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
