const std = @import("std");
const Allocator = std.mem.Allocator;
const heap = std.heap;
const Io = std.Io;
const testing = std.testing;
const assert = std.debug.assert;

const common = @import("prof").common;

const Bench = @import("bench.zig");
const constants = @import("constants.zig");
const entities_capacity = constants.entities_capacity;
const datastruct = @import("datastruct.zig");
const queue = datastruct.queue;
const slotmap = datastruct.slotmap;
const Slotmap = slotmap.SlotMap;
const SecondaryMap = slotmap.SecondaryMap;
const Key = slotmap.Key;
const DoublyLinkedList = datastruct.DoublyLinkedList;
const HashTable = datastruct.HashTable;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const global = @import("global.zig");
const io = @import("io.zig");
const net = io.net;
const PoolAllocator = @import("pool_allocator.zig").PoolAllocator;
const profiler = @import("profiler.zig");
const scanner = @import("scanner.zig");
const scheduler = @import("scheduler.zig");
const serde = @import("serde.zig");

const log = std.log.scoped(.core);

var core: Core = undefined;
pub var control: Control = undefined;

pub const Core = struct {
    pool: PoolAllocator(&.{ Worktree, ProfilerSession }),
    arena: heap.ArenaAllocator,

    commands: SinglyLinkedList(Command),

    frame_arena: heap.ArenaAllocator,
    entities: SecondaryMap(Entity),
    root: *Entity,
    frame: u64,

    worktree_cache: HashTable(Key, Worktree, Worktree.Context),
    session_cache: HashTable(Key, ProfilerSession, ProfilerSession.Context),
};

const Control = struct {
    future: Io.Future(void),
    wakeup: io.Waker,
    wakeup_c: io.Completion,
    stop: io.Waker,
    stop_c: io.Completion,
    cancel_c: io.Completion,

    messages: queue.Spsc(u8),
    events: queue.Spsc(u8),

    entities: Slotmap(Entity),
    root: *Entity,
};

pub fn init() !void {
    core = .{
        .pool = undefined,
        .arena = .init(global.gpa),
        .worktree_cache = undefined,
        .session_cache = undefined,
        .frame = 0,
        .entities = undefined,
        .root = undefined,
        .commands = .empty,
        .frame_arena = .init(global.gpa),
    };

    control = .{
        .future = undefined,
        .wakeup = .noop,
        .wakeup_c = .noop,
        .stop = .noop,
        .stop_c = .noop,
        .cancel_c = .noop,
        .messages = undefined,
        .events = undefined,
        .entities = undefined,
        .root = undefined,
    };

    const arena = core.arena.allocator();
    errdefer core.arena.deinit();

    core.pool = .init(arena);

    control.messages = try .init(1024, arena);
    control.events = try .init(1024, arena);
    control.entities = try .init(arena, entities_capacity);
    core.entities = try .init(arena, entities_capacity);
    try core.worktree_cache.init(64, .{}, arena);
    try core.session_cache.init(64, .{}, arena);

    const root = try control.entities.reserve();
    control.entities.insert(root, .{ .key = root, .kind = .root });
    control.root = control.entities.get(root) orelse unreachable;

    _ = core.entities.put(root, .{ .key = root, .kind = .root });
    core.root = core.entities.getMut(root) orelse unreachable;

    var started: Io.Event = .unset;
    var result: anyerror!void = {};

    var future = try global.io.concurrent(__run, .{ &started, &result });
    started.waitUncancelable(global.io);

    result catch |err| {
        future.await(global.io);
        return err;
    };

    control.future = future;
}

pub fn deinit() void {
    control.events.close(global.io);
    control.stop.wake() catch {};
    control.future.await(global.io);
    control.wakeup.deinit();
    control.stop.deinit();
    core.frame_arena.deinit();
    core.arena.deinit();
    core = undefined;
    control = undefined;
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

    try profiler.init();
    defer profiler.deinit();

    try scanner.init();
    defer scanner.deinit();

    control.wakeup = try io.await(&control.wakeup_c, __wakeup);
    control.stop = try io.await(&control.stop_c, __stop);

    started.set(global.io);

    io.run(.until_done) catch |err| {
        log.err("Loop err={}", .{err});
    };
}

fn __stop(_: *io.Completion, res: anyerror!void) void {
    res catch return;

    scanner.stop();
    profiler.stop();
    io.cancel(&control.cancel_c, __cancel, &control.wakeup_c);
    control.messages.close(global.io);
}

fn __cancel(_: *io.Completion, _: void) void {}

fn __wakeup(c: *io.Completion, res: anyerror!void) void {
    res catch return;

    processMessages() catch |err| log.err("Err={}", .{err});

    io.submit(c);
}

fn processMessages() !void {
    const t_arena = global.tarena();
    defer global.treset();

    const buffer = control.messages.pop(t_arena, global.io) catch return;

    var reader: Io.Reader = .fixed(buffer);
    while (reader.bufferedLen() > 0) {
        var msg: Message = undefined;
        try serde.deserialize(&reader, Message, &msg, t_arena);

        switch (msg) {
            .echo => |id| pushEvt(.{ .echo = id }),
            .open_worktree => |path| {
                const key = try insert(control.root, .worktree);

                scanner.open(key, path) catch |err| {
                    log.err("Open worktree path=\"{s}\" err={}", .{ path, err });
                };
            },
            .close_worktree => |key| {
                const entity = control.entities.get(key) orelse continue;

                scanner.close(key);
                remove(entity);
            },
            .start_profiler => |addr| profiler.start(addr),
            .stop_profiler => profiler.stop(),
        }
    }
}

pub fn pushMsg(msg: Message) !void {
    var buffer: [1024]u8 = undefined;

    const size = serde.serializeBuffer(&buffer, Message, msg) catch return;

    control.messages.push(buffer[0..size], global.io) catch {};
}

pub fn pushEvt(evt: Event) void {
    var buffer: [1024]u8 = undefined;

    const size = serde.serializeBuffer(&buffer, Event, evt) catch return;

    control.events.push(buffer[0..size], global.io) catch {};
}

pub fn processEvents() !void {
    const pool = core.pool.allocator();

    const t_arena = global.tarena();
    defer global.treset();

    const buffer: []const u8 = control.events.pop(t_arena, global.io) catch &.{};

    var reader: Io.Reader = .fixed(buffer);
    while (reader.bufferedLen() > 0) {
        var evt: Event = undefined;
        try serde.deserialize(&reader, Event, &evt, t_arena);

        switch (evt) {
            .echo => |id| log.debug("echo: {}", .{id}),
            .insert => |data| {
                const parent = core.entities.getMut(data.parent) orelse continue;

                _ = core.entities.put(data.key, .{ .key = data.key, .kind = data.kind });
                link(parent, core.entities.getMut(data.key) orelse unreachable);
            },
            .remove => |key| {
                const entity = core.entities.getMut(key) orelse continue;

                if (core.worktree_cache.remove(key)) |cached| pool.destroy(cached);
                if (core.session_cache.remove(key)) |cached| pool.destroy(cached);

                unlink(entity);
                _ = core.entities.remove(key);
            },
            .worktree => |data| {
                const entry = core.worktree_cache.get(data.key) orelse blk: {
                    const entry = try pool.create(Worktree);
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
            .profiler_session => |data| {
                const entry = core.session_cache.get(data.key) orelse blk: {
                    const entry = try pool.create(ProfilerSession);
                    entry.* = .{
                        .key = data.key,
                        .name_buffer = undefined,
                        .name_len = 0,
                        .status = undefined,
                    };
                    core.session_cache.insert(data.key, entry);
                    break :blk entry;
                };

                assert(data.name.len <= entry.name_buffer.len);
                @memcpy(entry.name_buffer[0..data.name.len], data.name);
                entry.name_len = @intCast(data.name.len);
                entry.status = data.status;
            },
        }
    }

    while (core.commands.pop()) |cmd| {
        switch (cmd.params) {
            .open_worktree => |path| try pushMsg(.{ .open_worktree = path }),
            .close_worktree => |key| try pushMsg(.{ .close_worktree = key }),
            .start_profiler => |addr| try pushMsg(.{ .start_profiler = addr }),
            .stop_profiler => try pushMsg(.stop_profiler),
        }
    }

    core.frame += 1;
    _ = core.frame_arena.reset(.retain_capacity);

    try control.wakeup.wake();
}

pub fn worktree(key: Key) ?*const Worktree {
    return core.worktree_cache.get(key);
}

pub fn profilerSession(key: Key) ?*const ProfilerSession {
    return core.session_cache.get(key);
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

pub fn insert(parent: *Entity, kind: EntityKind) !Key {
    const key = try control.entities.reserve();
    control.entities.insert(key, .{ .key = key, .kind = kind });
    link(parent, control.entities.get(key) orelse unreachable);

    pushEvt(.{ .insert = .{ .key = key, .kind = kind, .parent = parent.key } });

    return key;
}

pub fn remove(entity: *Entity) void {
    while (entity.childrens.first) |child| remove(child);

    unlink(entity);
    control.entities.remove(entity.key);

    pushEvt(.{ .remove = entity.key });
}

fn link(parent: *Entity, entity: *Entity) void {
    entity.parent = parent;
    parent.childrens.append(entity);
}

fn unlink(entity: *Entity) void {
    if (entity.parent) |p| p.childrens.remove(entity);
    entity.parent = null;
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
    open_worktree: []const u8,
    close_worktree: Key,
    start_profiler: net.IpAddress,
    stop_profiler,
};

const EntityNode = struct {
    next: ?*EntityNode = null,
    entity: *Entity,
};

pub const Event = union(enum) {
    echo: u64,
    insert: struct {
        key: Key,
        kind: EntityKind,
        parent: Key,
    },
    remove: Key,
    worktree: struct {
        key: Key,
        generation: u64,
        status: scanner.Status,
    },
    profiler_session: struct {
        key: Key,
        name: []const u8,
        status: profiler.Status,
    },
};

pub const Params = union(enum) {
    open_worktree: []const u8,
    close_worktree: Key,
    start_profiler: net.IpAddress,
    stop_profiler,
};

pub const Command = struct {
    next: ?*Command = null,
    params: Params,
};

pub const EntityKind = enum {
    root,
    worktree,
    profiler_session,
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

pub const ProfilerSession = struct {
    next: ?*ProfilerSession = null,
    prev: ?*ProfilerSession = null,

    key: Key,

    name_buffer: [common.session_name_max]u8,
    name_len: u16,
    status: profiler.Status,

    pub fn name(self: *const ProfilerSession) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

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

        const key = while (true) {
            try processEvents();
            if (childFromKind(core.root, .worktree)) |w| break w.key;

            try global.io.sleep(.fromMilliseconds(16), .awake);
        };

        while (true) {
            try processEvents();
            if (worktree(key)) |w| if (w.status == .idle) break;

            try global.io.sleep(.fromMilliseconds(16), .awake);
        }

        durations[idx] = bench.stop();

        try pushCmd(.{ .close_worktree = key });
        while (core.entities.contains(key)) {
            try processEvents();
            try global.io.sleep(.fromMilliseconds(16), .awake);
        }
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
