const std = @import("std");
const Allocator = std.mem.Allocator;
const heap = std.heap;
const Io = std.Io;
const testing = std.testing;
const assert = std.debug.assert;

const Bench = @import("bench.zig");
const ChunkAllocator = @import("chunk_allocator.zig");
const datastruct = @import("datastruct.zig");
const queue = datastruct.queue;
const slotmap = datastruct.slotmap;
const Slotmap = slotmap.SlotMap;
const Key = slotmap.Key;
const DoublyLinkedList = datastruct.DoublyLinkedList;
const HashTable = datastruct.HashTable;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const global = @import("global.zig");
const io = @import("io.zig");
const net = io.net;
const profiler = @import("profiler//server.zig");
const scanner = @import("scanner.zig");
const scheduler = @import("scheduler.zig");
const serde = @import("serde.zig");

const log = std.log.scoped(.core);

pub var core: Core = undefined;

pub const Core = struct {
    chunks: ChunkAllocator,
    arena: heap.ArenaAllocator,

    messages: queue.Spsc(u8),
    events: queue.Spsc(u8),
    commands: SinglyLinkedList(Command),

    frame_arena: heap.ArenaAllocator,
    entities: Slotmap(Entity),
    root: *Entity,
    frame: u64,

    future: Io.Future(void),
    wakeup: io.Waker,
    wakeup_c: io.Completion,
    stop: io.Waker,
    stop_c: io.Completion,

    worktree_cache: HashTable(Key, Worktree, Worktree.Context),
};

pub fn init() !void {
    core = .{
        .events = undefined,
        .chunks = .init(global.gpa),
        .arena = .init(global.gpa),
        .worktree_cache = undefined,
        .frame = 0,
        .entities = undefined,
        .root = undefined,
        .commands = .empty,
        .frame_arena = .init(global.gpa),
        .stop = .noop,
        .stop_c = .noop,
        .messages = undefined,
        .wakeup = .noop,
        .wakeup_c = .noop,
        .future = undefined,
    };

    const arena = core.arena.allocator();
    errdefer core.arena.deinit();

    core.messages = try .init(1024, arena);
    core.events = try .init(1024, arena);
    core.entities = try .init(arena, 128);
    try core.worktree_cache.init(64, .{}, arena);

    const key = try core.entities.reserve();
    core.entities.insert(key, .{
        .key = key,
        .kind = .root,
    });

    core.root = core.entities.get(key) orelse unreachable;

    var started: Io.Event = .unset;
    var result: anyerror!void = {};

    var future = try global.io.concurrent(__run, .{ &started, &result });
    started.waitUncancelable(global.io);

    result catch |err| {
        future.await(global.io);
        return err;
    };

    core.future = future;
}

pub fn deinit() void {
    core.events.close(global.io);
    core.stop.wake() catch {};
    core.future.await(global.io);
    core.wakeup.deinit();
    core.stop.deinit();
    core.frame_arena.deinit();
    core.arena.deinit();
    core.chunks.deinit();
    core = undefined;
}

fn __run(started: *Io.Event, result: *anyerror!void) void {
    run(started) catch |err| {
        result.* = err;
        started.set(global.io);
        return;
    };
}

fn run(
    started: *Io.Event,
) !void {
    var loop: io.Loop = undefined;
    try loop.init();
    defer loop.deinit();

    io.select(&loop);

    profiler.init();
    defer profiler.deinit();

    try scanner.init();
    defer scanner.deinit();

    core.wakeup = try io.await(&core.wakeup_c, __wakeup);
    core.stop = try io.await(&core.stop_c, __stop);

    started.set(global.io);

    io.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };
}

fn __stop(_: *io.Completion, res: anyerror!void) bool {
    res catch unreachable;

    scanner.stop();
    io.stop();
    core.messages.close(global.io);

    return false;
}

fn __wakeup(_: *io.Completion, res: anyerror!void) bool {
    res catch unreachable;

    processMessages() catch |err| log.err("Err={}", .{err});

    return true;
}

fn processMessages() !void {
    const t_arena = global.tarena();
    defer global.treset();

    const buffer = core.messages.pop(t_arena, global.io) catch return;

    var reader: Io.Reader = .fixed(buffer);
    while (reader.bufferedLen() > 0) {
        var msg: Message = undefined;
        try serde.deserialize(&reader, Message, &msg, t_arena);

        switch (msg) {
            .echo => |id| pushEvt(.{ .echo = id }),
            .open_worktree => |data| scanner.open(data.key, data.abs_path) catch |err| {
                log.err("Open worktree path=\"{s}\" err={}", .{ data.abs_path, err });
            },
            .close_worktree => |key| scanner.close(key),
            .start_profiler_server => |addr| profiler.start(addr) catch |err| {
                log.err("Start profiler server err={}", .{err});
            },
            .stop_profiler_server => profiler.stop(),
        }
    }
}

pub fn pushMsg(msg: Message) !void {
    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    serde.serialize(&writer, Message, msg) catch return;

    core.messages.push(buffer[0..writer.end], global.io) catch {};
}

pub fn pushEvt(evt: Event) void {
    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    serde.serialize(&writer, Event, evt) catch return;

    core.events.push(buffer[0..writer.end], global.io) catch {};
}

pub fn processEvents() !void {
    const chunks = core.chunks.allocator();

    const t_arena = global.tarena();
    defer global.treset();

    const buffer: []const u8 = core.events.pop(t_arena, global.io) catch &.{};

    var reader: Io.Reader = .fixed(buffer);
    while (reader.bufferedLen() > 0) {
        var evt: Event = undefined;
        try serde.deserialize(&reader, Event, &evt, t_arena);

        switch (evt) {
            .echo => |id| log.debug("echo: {}", .{id}),
            .worktree => |data| {
                const entry = core.worktree_cache.get(data.key) orelse blk: {
                    const entry = try chunks.create(Worktree);
                    entry.* = .{
                        .key = data.key,
                        .generation = undefined,
                        .status = undefined,
                    };
                    core.worktree_cache.insert(data.key, entry);
                    break :blk entry;
                };

                entry.generation = data.generation;
                entry.status = data.status;
            },
        }
    }

    while (core.commands.pop()) |cmd| {
        switch (cmd.params) {
            .open_worktree => |path| {
                const key = insert(core.root, .worktree);
                try pushMsg(.{ .open_worktree = .{ .key = key, .abs_path = path } });
            },
            .close_worktree => |key| {
                const entity = core.entities.get(key) orelse continue;

                if (core.worktree_cache.remove(key)) |cached| chunks.destroy(cached);

                remove(entity);

                try pushMsg(.{ .close_worktree = key });
            },
            .start_profiler_server => |addr| try pushMsg(.{ .start_profiler_server = addr }),
            .stop_profiler_server => try pushMsg(.stop_profiler_server),
        }
    }

    core.frame += 1;
    _ = core.frame_arena.reset(.retain_capacity);

    try core.wakeup.wake();
}

pub fn worktree(key: Key) ?*const Worktree {
    return core.worktree_cache.get(key);
}

pub fn pushCmd(params: Params) !void {
    const arena = core.frame_arena.allocator();
    const cmd = try arena.create(Command);

    const dupe: Params = switch (params) {
        .open_worktree => |path| .{ .open_worktree = try arena.dupe(u8, path) },
        else => params,
    };

    cmd.* = .{ .params = dupe };
    core.commands.append(cmd);
}

fn insert(parent: ?*Entity, kind: EntityKind) Key {
    const key = core.entities.reserve() catch unreachable;

    core.entities.insert(key, .{
        .key = key,
        .kind = kind,
        .parent = parent,
    });

    if (parent) |p| {
        p.childrens.append(core.entities.get(key) orelse unreachable);
    }

    return key;
}

fn remove(entity: *Entity) void {
    if (entity.parent) |p| {
        p.childrens.remove(entity);
    }

    var iter = entity.childrens.iterator();
    while (iter.next()) |child| remove(child);

    core.entities.remove(entity.key);
}

fn prune(entity: *Entity) void {
    var iter = entity.childrens.iterator();
    while (iter.next()) |child| remove(child.key);
}

fn childFromKind(parent: *Entity, kind: EntityKind) ?*Entity {
    var iter = parent.childrens.iterator();
    while (iter.next()) |child| {
        if (child.kind == kind) return child;
    }

    return null;
}

fn childsFromKind(parent: *Entity, kind: EntityKind, arena: Allocator) !SinglyLinkedList(EntityNode) {
    var childs: SinglyLinkedList(EntityNode) = .empty;

    var iter = parent.childrens.iterator();
    while (iter.next()) |child| {
        if (child.kind == kind) {
            const node = try arena.create(EntityNode);
            node.* = .{ .entity = child };
            childs.append(node);
        }
    }

    return childs;
}

pub const Message = union(enum) {
    echo: u64,
    open_worktree: struct {
        key: Key,
        abs_path: []const u8,
    },
    close_worktree: Key,
    start_profiler_server: net.IpAddress,
    stop_profiler_server,
};

const EntityNode = struct {
    next: ?*EntityNode = null,
    entity: *Entity,
};

pub const Event = union(enum) {
    echo: u64,
    worktree: struct {
        key: Key,
        generation: u64,
        status: scanner.Status,
    },
};

pub const Params = union(enum) {
    open_worktree: []const u8,
    close_worktree: Key,
    start_profiler_server: net.IpAddress,
    stop_profiler_server,
};

pub const Command = struct {
    next: ?*Command = null,
    params: Params,
};

pub const EntityKind = enum {
    root,
    worktree,
};

pub const Entity = struct {
    key: Key,
    kind: EntityKind,
    next: ?*Entity = null,
    prev: ?*Entity = null,
    parent: ?*Entity = null,
    childrens: DoublyLinkedList(Entity) = .empty,
};

pub const Worktree = struct {
    next: ?*Worktree = null,
    prev: ?*Worktree = null,

    key: Key,

    generation: u64,
    status: scanner.Status,

    pub const Context = Key.Context;
};

test "benchmark: Worktree initial scan" {
    const chromium_path = @import("test_options").chromium_path;

    if (Bench.mode == .smoke) return;

    const gpa = std.heap.c_allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();

    try global.init(gpa, threaded.io());
    defer global.deinit();

    try init();
    defer deinit();

    try scheduler.init();
    defer scheduler.deinit();

    var bench: Bench = .init();
    defer bench.deinit();

    Bench.report("path={s}", .{chromium_path});

    var durations: [8]Io.Duration = undefined;

    for (0..durations.len) |idx| {
        bench.start();

        try pushCmd(.{ .open_worktree = chromium_path });
        try processEvents();

        const key = childFromKind(core.root, .worktree).?.key;

        while (true) {
            try processEvents();
            if (worktree(key)) |w| if (w.status == .idle) break;

            try global.io.sleep(.fromMilliseconds(16), .awake);
        }

        durations[idx] = bench.stop();

        try pushCmd(.{ .close_worktree = key });
        try processEvents();
    }

    const mean = Bench.mean(&durations);
    const min = Bench.min(&durations);
    const max = Bench.max(&durations);
    Bench.report(
        "scan(min={}ms mean={}ms max={}ms)",
        .{
            min.toMilliseconds(),
            mean.toMilliseconds(),
            max.toMilliseconds(),
        },
    );
}
