const std = @import("std");
const heap = std.heap;
const Io = std.Io;

const constants = @import("../constants.zig");
const entities_capacity = constants.entities_capacity;
const core = @import("../core.zig");
const datastruct = @import("../datastruct.zig");
const queue = datastruct.queue;
const Slotmap = datastruct.slotmap.SlotMap;
const Key = datastruct.slotmap.Key;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const global = @import("../global.zig");
const io = @import("../io.zig");
const profiler = @import("../profiler.zig");
const scanner = @import("../scanner.zig");
const serde = @import("../serde.zig");
const shared = @import("shared.zig");
const Entity = shared.Entity;
const Event = shared.Event;
const Message = shared.Message;

const log = std.log.scoped(.control);

var control: *Control = undefined;

const Control = struct {
    arena: heap.ArenaAllocator,

    future: Io.Future(void),
    wakeup: io.Waker,
    wakeup_c: io.Completion,
    stop: io.Waker,
    stop_c: io.Completion,
    messages: queue.Spsc(u8),
    frame_arena: heap.ArenaAllocator,
    events: SinglyLinkedList(EventNode),

    entities: Slotmap(Entity),
    root: *Entity,
};

const EventNode = struct {
    next: ?*EventNode = null,
    event: Event,
};

pub fn init() !void {
    {
        var arena: heap.ArenaAllocator = .init(global.gpa);
        errdefer arena.deinit();

        control = try arena.allocator().create(Control);
        control.* = .{
            .arena = arena,
            .future = undefined,
            .wakeup = .noop,
            .wakeup_c = .noop,
            .stop = .noop,
            .stop_c = .noop,
            .messages = undefined,
            .frame_arena = .init(global.gpa),
            .events = .empty,
            .entities = undefined,
            .root = undefined,
        };
    }

    errdefer control.arena.deinit();
    errdefer control.frame_arena.deinit();

    const arena = control.arena.allocator();

    control.messages = try .init(1024, arena);
    control.entities = try .init(arena, entities_capacity);

    const root_key = try control.entities.reserve();
    control.entities.insert(root_key, .{ .key = root_key, .kind = .root, .id = null });
    control.root = control.entities.get(root_key) orelse unreachable;

    const profiler_key = try control.entities.reserve();
    control.entities.insert(profiler_key, .{ .key = profiler_key, .kind = .profiler, .id = null });
    control.root.link(control.entities.get(profiler_key) orelse unreachable);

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
    control.stop.wake() catch {};
    control.future.await(global.io);
    control.wakeup.deinit();
    control.stop.deinit();
    control.frame_arena.deinit();
    control.arena.deinit();
    control = undefined;
}

pub fn root() *Entity {
    return control.root;
}

pub fn wake() !void {
    try control.wakeup.wake();
}
pub fn pushMsg(msg: Message) !void {
    var buffer: [1024]u8 = undefined;

    const size = serde.serializeBuffer(&buffer, Message, msg) catch return;

    control.messages.push(buffer[0..size], global.io) catch {};
}
pub fn pushEvt(evt: Event) void {
    const arena = control.frame_arena.allocator();

    const event: Event = switch (evt) {
        .session_updated => |data| .{ .session_updated = .{
            .session = data.session,
            .name = arena.dupe(u8, data.name) catch return log.err("Event dropped", .{}),
            .status = data.status,
        } },
        else => evt,
    };

    const node = arena.create(EventNode) catch return log.err("Event dropped", .{});
    node.* = .{ .event = event };
    control.events.append(node);

    control.wakeup.wake() catch |err| log.err("Wake err={}", .{err});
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

    while (!io.stopped() or profiler.running()) {
        io.run(.once) catch |err| {
            log.err("Loop err={}", .{err});
            break;
        };
    }
}

fn __stop(_: *io.Completion, res: anyerror!void) void {
    res catch return;

    scanner.stop();
    profiler.stop();
    io.stop();
    control.messages.close(global.io);
    control.wakeup.wake() catch {};
}

fn __wakeup(c: *io.Completion, res: anyerror!void) void {
    res catch return;

    processMessages() catch |err| log.err("Err={}", .{err});
    processPending();

    if (!io.stopped()) io.submit(c);
}

fn processPending() void {
    defer _ = control.frame_arena.reset(.retain_capacity);

    while (control.events.pop()) |node| {
        switch (node.event) {
            .session_added => |*data| data.key = insert(control.root.childFromKind(.profiler).?, .session, data.id) catch |err| key: {
                log.err("Insert session entity err={}", .{err});
                break :key null;
            },
            .worktree_added => |*data| data.key = insert(control.root, .worktree, data.id) catch |err| key: {
                log.err("Insert worktree entity err={}", .{err});
                break :key null;
            },
            .session_removed => |id| if (control.root.childFromKind(.profiler).?.childFromId(.session, id)) |entity| entity.remove(&control.entities),
            .worktree_removed => |id| if (control.root.childFromId(.worktree, id)) |entity| entity.remove(&control.entities),
            .echo, .session_updated, .worktree_updated => {},
        }

        core.pushEvt(node.event);
    }
}

fn processMessages() !void {
    const t_arena = global.tarena();
    defer global.treset();

    const buffer = control.messages.popAlloc(t_arena, global.io) catch return;

    var reader: Io.Reader = .fixed(buffer);
    while (reader.bufferedLen() > 0) {
        var msg: Message = undefined;
        try serde.deserialize(&reader, Message, &msg, t_arena);

        switch (msg) {
            .echo => |id| pushEvt(.{ .echo = id }),
            .open_worktree => |path| scanner.open(path) catch |err| {
                log.err("Open worktree path=\"{s}\" err={}", .{ path, err });
            },
            .close_worktree => |id| scanner.close(id),
            .start_profiler => |addr| profiler.start(addr),
            .stop_profiler => profiler.stop(),
        }
    }
}

fn insert(parent: *Entity, kind: shared.EntityKind, id: u64) !Key {
    if (parent.childFromId(kind, id)) |child| return child.key;

    const key = try control.entities.reserve();
    control.entities.insert(key, .{ .key = key, .kind = kind, .id = id });
    parent.link(control.entities.get(key) orelse unreachable);

    return key;
}
