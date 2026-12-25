const std = @import("std");
const atomic = std.atomic;
const ArenaAllocator = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Io = std.Io;
const builtin = @import("builtin");

pub const profiler = @import("profiler/client.zig");

pub var cpu_count: usize = 2;
pub var gpa: Allocator = if (builtin.is_test) testing.allocator else undefined;
pub var io: Io = if (builtin.is_test) testing.io else undefined;

pub var temp_storage: TemporalStorage = if (builtin.is_test) .@"test" else undefined;

pub fn init(__gpa: Allocator, __io: Io) !void {
    gpa = __gpa;
    io = __io;
    cpu_count = try std.Thread.getCpuCount();
    temp_storage = .{ .arena = .init(__gpa) };
}

pub fn deinit() void {
    var curr = temp_storage.arenas.load(.monotonic);

    while (curr) |temp| : (curr = temp.next) {
        temp.arena.deinit();
    }

    temp_storage.arena.deinit();

    gpa = if (builtin.is_test) testing.allocator else undefined;
    io = if (builtin.is_test) testing.io else undefined;
    temp_storage = if (builtin.is_test) .@"test" else undefined;
    cpu_count = 2;
}

pub fn tarena() Allocator {
    if (TemporalArena.local) |temp| return temp.arena.allocator();

    const arena = temp_storage.arena.allocator();

    const temp = arena.create(TemporalArena) catch @panic("OOM");

    temp.* = .{ .arena = .init(temp_storage.arena.child_allocator) };

    var head = temp_storage.arenas.load(.monotonic);

    while (true) {
        temp.next = head;
        head = temp_storage.arenas.cmpxchgWeak(
            head,
            temp,
            .release,
            .monotonic,
        ) orelse break;
    }

    TemporalArena.local = temp;
    return temp.arena.allocator();
}

pub fn treset() void {
    const temp = TemporalArena.local orelse unreachable;
    _ = temp.arena.reset(.retain_capacity);
}

const TemporalStorage = struct {
    pub const @"test": TemporalStorage = .{
        .arena = .init(std.heap.page_allocator),
    };

    arena: ArenaAllocator,
    arenas: atomic.Value(?*TemporalArena) = .init(null),
};

const TemporalArena = struct {
    next: ?*TemporalArena = null,

    arena: ArenaAllocator,

    threadlocal var local: ?*TemporalArena = null;
};
