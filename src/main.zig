const std = @import("std");

const app = @import("app.zig");
const async = @import("async.zig");
const Bench = @import("bench.zig");
const Buffer = @import("buffer.zig");
const ChunkAllocator = @import("chunk_allocator.zig");
const config = @import("config.zig");
const core = @import("core.zig");
const datastruct = @import("datastruct.zig");
const font = @import("font.zig");
const global = @import("global.zig");
const log = @import("log.zig");
const patch = @import("patch.zig");
const prof = @import("profiler.zig");
const renderer = @import("renderer.zig");
const scheduler = @import("scheduler.zig");
const serde = @import("serde.zig");
const view = @import("view.zig");
const win = @import("window.zig");

pub const std_options: std.Options = .{
    .logFn = log.logFn,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    try global.init(gpa, io);
    defer global.deinit();

    try prof.init();
    defer prof.deinit();

    try async.init();
    defer async.deinit();

    try core.init();
    defer core.deinit();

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
    _ = async;
    _ = config;
}
