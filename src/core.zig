const std = @import("std");
const heap = std.heap;
const Io = std.Io;
const testing = std.testing;
const assert = std.debug.assert;

const Bench = @import("bench.zig");
const constants = @import("constants.zig");
const entities_capacity = constants.entities_capacity;
const control = @import("core/control.zig");
const shared = @import("core/shared.zig");
const Entity = shared.Entity;
const Event = shared.Event;
const null_id = shared.null_id;
const Context = shared.Context;
const datastruct = @import("datastruct.zig");
const queue = datastruct.queue;
const slotmap = datastruct.slotmap;
const SecondaryMap = slotmap.SecondaryMap;
const HashTable = datastruct.HashTable;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const global = @import("global.zig");
const io = @import("io.zig");
const net = io.net;
const PoolAllocator = @import("pool_allocator.zig").PoolAllocator;
const scheduler = @import("scheduler.zig");
const serde = @import("serde.zig");

const log = std.log.scoped(.core);

var core: Core = undefined;

pub const Core = struct {
    pool: PoolAllocator(&.{ Worktree, ProfilerSession }),
    arena: heap.ArenaAllocator,

    commands: SinglyLinkedList(Command),

    frame_arena: heap.ArenaAllocator,
    events: queue.Spsc(u8),
    entities: SecondaryMap(Entity),
    root: *Entity,
    frame: u64,

    worktree_cache: HashTable(shared.WorktreeKey, Worktree, Context),
    session_cache: HashTable(shared.SessionKey, ProfilerSession, Context),
};

pub fn init() !void {
    core = .{
        .pool = undefined,
        .arena = .init(global.gpa),
        .worktree_cache = undefined,
        .session_cache = undefined,
        .frame = 0,
        .events = undefined,
        .entities = undefined,
        .root = undefined,
        .commands = .empty,
        .frame_arena = .init(global.gpa),
    };

    const arena = core.arena.allocator();
    errdefer core.arena.deinit();

    core.pool = .init(arena);

    core.events = try .init(1024, arena);
    core.entities = try .init(arena, entities_capacity);
    try core.worktree_cache.init(64, .{}, arena);
    try core.session_cache.init(64, .{}, arena);

    try control.init();
    errdefer control.deinit();

    const root = control.rootKey();
    _ = core.entities.put(root, .{ .key = root, .kind = .root, .id = null_id });
    core.root = core.entities.getMut(root) orelse unreachable;
}

pub fn deinit() void {
    core.events.close(global.io);
    control.deinit();
    core.frame_arena.deinit();
    core.arena.deinit();
    core = undefined;
}

pub fn pushEvt(evt: Event) void {
    var buffer: [1024]u8 = undefined;

    const size = serde.serializeBuffer(&buffer, Event, evt) catch return;

    core.events.push(buffer[0..size], global.io) catch {};
}

pub fn processEvents() !void {
    const pool = core.pool.allocator();

    const t_arena = global.tarena();
    defer global.treset();

    const buffer: []const u8 = core.events.pop(t_arena, global.io) catch &.{};

    var reader: Io.Reader = .fixed(buffer);
    while (reader.bufferedLen() > 0) {
        var evt: Event = undefined;
        try serde.deserialize(&reader, Event, &evt, t_arena);

        switch (evt) {
            .echo => |id| log.debug("echo: {}", .{id}),
            .session_added => |data| if (data.key.generation != .invalid) put(core.root, data.key, .profiler_session, data.id),
            .session_removed => |id| {
                if (core.session_cache.remove(id)) |cached| pool.destroy(cached);
                remove(core.root.childFromId(.profiler_session, id) orelse continue);
            },
            .worktree_added => |data| if (data.key.generation != .invalid) put(core.root, data.key, .worktree, data.id),
            .worktree_removed => |id| {
                if (core.worktree_cache.remove(id)) |cached| pool.destroy(cached);
                remove(core.root.childFromId(.worktree, id) orelse continue);
            },
            .worktree_updated => |data| {
                const entry = core.worktree_cache.get(data.id) orelse blk: {
                    const entry = try pool.create(Worktree);
                    entry.* = .{
                        .id = data.id,
                        .generation = undefined,
                        .status = undefined,
                    };
                    core.worktree_cache.insert(data.id, entry);
                    break :blk entry;
                };

                entry.generation = data.generation;
                entry.status = data.status;
            },
            .session_updated => |data| {
                const entry = core.session_cache.get(data.session) orelse blk: {
                    const entry = try pool.create(ProfilerSession);
                    entry.* = .{
                        .id = data.session,
                        .name_buffer = undefined,
                        .name_len = 0,
                        .status = undefined,
                    };
                    core.session_cache.insert(data.session, entry);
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
            .open_worktree => |path| try control.pushMsg(.{ .open_worktree = path }),
            .close_worktree => |id| try control.pushMsg(.{ .close_worktree = id }),
            .start_profiler => |addr| try control.pushMsg(.{ .start_profiler = addr }),
            .stop_profiler => try control.pushMsg(.stop_profiler),
        }
    }

    core.frame += 1;
    _ = core.frame_arena.reset(.retain_capacity);

    try control.wake();
}

fn put(parent: *Entity, key: slotmap.Key, kind: shared.EntityKind, id: shared.Id) void {
    _ = core.entities.put(key, .{ .key = key, .kind = kind, .id = id });
    parent.link(core.entities.getMut(key) orelse unreachable);
}

fn remove(entity: *Entity) void {
    while (entity.childrens.first) |child| remove(child);

    entity.unlink();
    _ = core.entities.remove(entity.key);
}

pub fn worktree(id: shared.WorktreeKey) ?*const Worktree {
    return core.worktree_cache.get(id);
}

pub fn profilerSession(id: shared.SessionKey) ?*const ProfilerSession {
    return core.session_cache.get(id);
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

pub const Params = union(enum) {
    open_worktree: []const u8,
    close_worktree: shared.WorktreeKey,
    start_profiler: net.IpAddress,
    stop_profiler,
};

pub const Command = struct {
    next: ?*Command = null,
    params: Params,
};

pub const Worktree = struct {
    next: ?*Worktree = null,
    prev: ?*Worktree = null,

    id: shared.WorktreeKey,

    generation: u64,
    status: shared.WorktreeStatus,
};

pub const ProfilerSession = struct {
    next: ?*ProfilerSession = null,
    prev: ?*ProfilerSession = null,

    id: shared.SessionKey,

    name_buffer: [shared.session_name_max]u8,
    name_len: u16,
    status: shared.SessionStatus,

    pub fn name(self: *const ProfilerSession) []const u8 {
        return self.name_buffer[0..self.name_len];
    }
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

        const entity = while (true) {
            try processEvents();
            if (core.root.childFromKind(.worktree)) |w| break w;

            try global.io.sleep(.fromMilliseconds(16), .awake);
        };

        while (true) {
            try processEvents();
            if (worktree(entity.worktree())) |w| if (w.status == .idle) break;

            try global.io.sleep(.fromMilliseconds(16), .awake);
        }

        durations[idx] = bench.stop();

        const key = entity.key;
        try pushCmd(.{ .close_worktree = entity.worktree() });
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
