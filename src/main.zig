const std = @import("std");

const app = @import("app.zig");
const Bench = @import("bench.zig");
const Buffer = @import("buffer.zig");
const ChunkAllocator = @import("chunk_allocator.zig");
const config = @import("config.zig");
pub const constants = @import("constants.zig");
const core = @import("core.zig");
pub const datastruct = @import("datastruct.zig");
const font = @import("font.zig");
pub const global = @import("global.zig");
pub const io = @import("io.zig");
const log = @import("log.zig");
const patch = @import("patch.zig");
const prof = @import("prof");
const renderer = @import("renderer.zig");
const scheduler = @import("scheduler.zig");
pub const serde = @import("serde.zig");
const view = @import("view.zig");
const win = @import("window.zig");

pub const std_options: std.Options = .{
    .logFn = log.logFn,
};

pub fn main(init: std.process.Init) !void {
    try global.init(init.gpa, init.io);
    defer global.deinit();

    const profiler_addr = try io.net.IpAddress.parseIp4("127.0.0.1", 3131);

    try prof.init();
    defer prof.deinit();

    prof.startSession("Odyssey", profiler_addr);
    defer prof.endSession();

    prof.setThreadName("main", .{});

    var loop: io.Loop = undefined;

    try loop.init();
    defer loop.deinit();

    io.select(&loop);

    try core.init();
    defer core.deinit();

    try core.pushCmd(.{ .start_profiler = profiler_addr });

    try scheduler.init();
    defer scheduler.deinit();

    try renderer.init();
    defer renderer.deinit();

    try font.init();
    defer font.deinit();

    try win.init("Odyssey", 0);
    defer win.deinit();

    try config.init();
    defer config.deinit();

    try app.init();
    defer app.deinit();

    try app.pushCmd(.open_window);

    try app.run();
}

test {
    _ = serde;
    _ = core;
    _ = font;
    _ = view;
    _ = renderer;
    _ = scheduler;
    _ = Bench;
    _ = patch;
    _ = Buffer;
    _ = ChunkAllocator;
    _ = datastruct;
    _ = io;
    _ = config;
}
