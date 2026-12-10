const std = @import("std");
const Allocator = std.mem.Allocator;
const heap = std.heap;
const Io = std.Io;
const testing = std.testing;
const assert = std.debug.assert;

const Bench = @import("bench.zig");
const ChunkAllocator = @import("chunk_allocator.zig");
const scanner = @import("core/scanner.zig");
const thread = @import("core/thread.zig");
const datastruct = @import("datastruct.zig");
const queue = datastruct.queue;
const slotmap = datastruct.slotmap;
const Slotmap = slotmap.SlotMap;
const Key = slotmap.Key;
const DoublyLinkedList = datastruct.DoublyLinkedList;
const HashTable = datastruct.HashTable;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const global = @import("global.zig");
const scheduler = @import("scheduler.zig");
const serde = @import("serde.zig");

const log = std.log.scoped(.core);

pub var core: Core = undefined;

pub const Core = struct {
    chunks: ChunkAllocator,
    arena: heap.ArenaAllocator,
    frame_arena: heap.ArenaAllocator,
    commands: SinglyLinkedList(Command),
    entities: Slotmap(Entity),
    events: queue.Spsc(u8),
    root: *Entity,
    frame: u64,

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
    };

    const arena = core.arena.allocator();
    errdefer core.arena.deinit();

    core.events = try .init(1024, arena);
    core.entities = try .init(arena, 128);
    try core.worktree_cache.init(64, .{}, arena);

    const key = try core.entities.reserve();
    core.entities.insert(key, .{
        .key = key,
        .kind = .root,
    });

    core.root = core.entities.get(key) orelse unreachable;

    try thread.init();
}

pub fn deinit() void {
    // Nothing pops events after this point, so unblock the core thread if it
    // is waiting for space; otherwise it never reads the stop message.
    core.events.close(global.io);
    thread.deinit();

    core.frame_arena.deinit();
    core.arena.deinit();
    core.chunks.deinit();
}

pub fn pushEvt(evt: Event) void {
    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);

    serde.serialize(&writer, Event, evt) catch return;

    core.events.push(buffer[0..writer.end], global.io) catch {};
}

pub fn flush() !void {
    const chunks = core.chunks.allocator();

    const t_arena = global.tarena();
    defer global.treset();

    const buffer: []const u8 = core.events.pop(t_arena, global.io) catch |err| switch (err) {
        error.Empty, error.Closed => &.{},
        else => return err,
    };

    // Each push writes one Event with no length prefix, so the popped bytes
    // hold every pending event back to back.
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
                try thread.pushMsg(.{ .open_worktree = .{ .key = key, .abs_path = path } });
            },
            .close_worktree => |key| {
                const entity = core.entities.get(key) orelse continue;

                if (core.worktree_cache.remove(key)) |cached| chunks.destroy(cached);

                remove(entity);

                try thread.pushMsg(.{ .close_worktree = key });
            },
        }
    }

    core.frame += 1;
    _ = core.frame_arena.reset(.retain_capacity);

    try thread.wakeup();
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
    const io = threaded.io();

    try global.init(gpa, io);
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
        bench.start(io);

        try pushCmd(.{ .open_worktree = chromium_path });
        try flush();

        const key = childFromKind(core.root, .worktree).?.key;

        while (true) {
            try flush();
            if (worktree(key)) |w| if (w.status == .idle) break;

            try io.sleep(.fromMilliseconds(16), .awake);
        }

        durations[idx] = bench.stop(io);

        try pushCmd(.{ .close_worktree = key });
        try flush();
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
