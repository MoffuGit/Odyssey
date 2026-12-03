const std = @import("std");
const ArenaAllocator = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Io = std.Io;
const debug = std.debug;
const builtin = @import("builtin");

pub var cpu_count: usize = 2;
pub var gpa: Allocator = if (builtin.is_test) testing.allocator else undefined;
pub var io: Io = if (builtin.is_test) testing.io else undefined;

threadlocal var temp_arena: ?ArenaAllocator = null;

pub fn init(__gpa: Allocator, __io: Io) !void {
    gpa = __gpa;
    io = __io;
    cpu_count = try std.Thread.getCpuCount();
}

pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var buffer: [64]u8 = undefined;
    const stderr = debug.lockStderr(&buffer);
    defer debug.unlockStderr();

    var terminal = stderr.terminal();
    terminal.mode = .escape_codes;

    return logFileTerminal(level, scope, format, args, terminal) catch {};
}

pub fn temp() Allocator {
    if (temp_arena) |arena| return arena.allocator();

    temp_arena = .init(gpa);

    return temp_arena orelse unreachable;
}

pub fn resetTemp() void {
    if (temp_arena) |*arena| {
        _ = arena.reset(.retain_capacity);
    }
}

pub fn logFileTerminal(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
    t: std.Io.Terminal,
) std.Io.Writer.Error!void {
    t.setColor(.dim) catch {};
    if (scope != .default) try t.writer.print("@{t} ", .{scope});
    t.setColor(.reset) catch {};

    t.setColor(switch (level) {
        .err => .red,
        .warn => .yellow,
        .info => .green,
        .debug => .magenta,
    }) catch {};

    try t.writer.writeAll("◍ ");

    t.setColor(.reset) catch {};

    try t.writer.writeAll(".──. ");

    try t.writer.print(format ++ "\n", args);
}
