const std = @import("std");
const Io = std.Io;
const atomic = std.atomic;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const heap = std.heap;
const Timestamp = Io.Timestamp;
const builtin = @import("builtin");

const GitIgnore = @import("zlob").GitIgnore;

const async = @import("../async.zig");
const ChunkAllocator = @import("../chunk_allocator.zig");
const ChunkedPath = @import("../chunked_path.zig");
const constants = @import("../constants.zig");
const MAX_PATH_LEN = constants.MAX_PATH_LEN;
const core = @import("../core.zig");
const datastruct = @import("../datastruct.zig");
const HashTable = datastruct.HashTable;
const btree = datastruct.btree;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const queue = datastruct.queue;
const Key = datastruct.slotmap.Key;
const global = @import("../global.zig");
const scheduler = @import("../scheduler.zig");
const thread = @import("thread.zig");
const Walker = @import("darwin.zig");

const UPDATE_INTERVAL_IN_MS = if (builtin.mode == .debug) 2000 else 100;

const log = std.log.scoped(.scanner);

pub var scanner: Scanner = undefined;

var epoch: u64 = 0;

threadlocal var local: struct {
    epoch: u64 = 0,
    producer: ?Messages.Producer = null,
} = .{};

const MESSAGE_QUEUE_SIZE = 4096;
const MESSAGES_PER_WAKEUP = 64 * 1024;

const Messages = queue.Mpsc(Message);

const Scanner = struct {
    arena: heap.ArenaAllocator,
    chunks: ChunkAllocator,

    worktrees: HashTable(Key, Worktree, Key.Context),
    messages: Messages,
    deferred: std.ArrayList(Message),

    waker: async.Waker,
    waker_c: async.Completion,

    last_update: atomic.Value(i64),
    stopped: atomic.Value(bool),
};

pub fn init() !void {
    scanner = .{
        .last_update = .init(Timestamp.now(global.io, .real).toMilliseconds()),
        .stopped = .init(false),
        .chunks = .init(global.gpa),
        .arena = .init(global.gpa),
        .worktrees = undefined,
        .messages = undefined,
        .deferred = .empty,
        .waker = undefined,
        .waker_c = .noop,
    };
    errdefer scanner.arena.deinit();
    errdefer scanner.chunks.deinit();

    const arena = scanner.arena.allocator();

    try scanner.worktrees.init(64, .{}, arena);
    scanner.messages = try .init(global.cpu_count, MESSAGE_QUEUE_SIZE, arena);

    epoch += 1;

    scanner.waker = try async.await(&scanner.waker_c, wakeupCallback);
}

pub fn deinit() void {
    var iter = scanner.worktrees.iterator();
    while (iter.next()) |worktree| {
        worktree.deinit();
    }

    scanner.deferred.deinit(global.gpa);
    scanner.waker.deinit();
    scanner.chunks.deinit();
    scanner.arena.deinit();
}

pub fn stop() void {
    scanner.stopped.store(true, .release);
}

fn wakeupCallback(_: *async.Completion, _: *async.Loop, res: anyerror!void) bool {
    res catch unreachable;

    const chunks = scanner.chunks.allocator();

    // Tasks send their entries before they finish, so reading the task counts
    // first and draining after leaves no message behind for an idle scan.
    var iter = scanner.worktrees.iterator();
    while (iter.next()) |worktree| {
        if (worktree.scan) |scan| scan.seen_task_count = scan.task_count.load(.acquire);
    }

    const drained = drainMessages();
    if (!drained) scanner.waker.wake() catch {};

    iter = scanner.worktrees.iterator();
    while (iter.next()) |worktree| {
        if (worktree.scan) |scan| {
            if (drained and scan.seen_task_count == 0) {
                scan.deinit();
                worktree.scan = null;
            }
        }

        const idle = worktree.scan == null;

        if (worktree.stopped) {
            if (idle) {
                iter.remove();
                worktree.deinit();
                chunks.destroy(worktree);
            }
            continue;
        }

        const status: Status = if (idle) .idle else .scanning;
        if (worktree.generation == worktree.last_generation and status == worktree.last_status) continue;

        worktree.last_generation = worktree.generation;
        worktree.last_status = status;

        core.pushEvent(.{ .worktree = .{
            .key = worktree.key,
            .generation = worktree.generation,
            .status = status,
        } });
    }

    return true;
}

fn drainMessages() bool {
    var buffer: [256]Message = undefined;
    var popped: usize = 0;

    while (popped < MESSAGES_PER_WAKEUP) {
        const count = scanner.messages.pop(&buffer);
        if (count == 0) {
            // A parent sends its entries before it pushes its children, so a
            // message still waiting here lost its directory to a failed insert.
            scanner.deferred.clearRetainingCapacity();
            return true;
        }
        popped += count;

        var cache: Cache = .{};
        for (buffer[0..count]) |msg| {
            if (!insertMessage(&msg, &cache)) {
                scanner.deferred.append(global.gpa, msg) catch |err| {
                    log.err("Scanner defer err={}", .{err});
                };
            }
        }

        var progress = true;
        while (progress and scanner.deferred.items.len > 0) {
            progress = false;
            cache = .{};

            var kept: usize = 0;
            for (scanner.deferred.items) |msg| {
                if (insertMessage(&msg, &cache)) {
                    progress = true;
                } else {
                    scanner.deferred.items[kept] = msg;
                    kept += 1;
                }
            }
            scanner.deferred.shrinkRetainingCapacity(kept);
        }
    }

    return false;
}

const Cache = struct {
    dir: ?*const ChunkedPath = null,
    parent: ChunkedPath = undefined,
    missing: ?*const ChunkedPath = null,
};

/// Returns false while the message's directory has no entry yet, which
/// happens when a child's entries arrive through another producer before
/// its parent's.
fn insertMessage(msg: *const Message, cache: *Cache) bool {
    const worktree = scanner.worktrees.get(msg.worktree) orelse return true;
    if (worktree.stopped) return true;

    if (cache.dir != msg.dir or msg.suffix == null) {
        if (cache.missing == msg.dir) return false;

        const dir = worktree.entries.get_mut(msg.dir.*) orelse {
            cache.missing = msg.dir;
            return false;
        };

        if (msg.suffix == null) dir.meta.state = .loaded;
        cache.* = .{ .dir = msg.dir, .parent = dir.path };
    }

    worktree.generation += 1;

    const suffix = msg.suffix orelse return true;

    const path = cache.parent.extend(suffix, 1, worktree.chunks.allocator()) catch |err| {
        log.err("Scanner insert err={}", .{err});
        return true;
    };
    worktree.insert(path, msg.meta) catch |err| {
        log.err("Scanner insert err={}", .{err});
    };

    return true;
}

pub fn open(key: Key, abs_path: []const u8) !void {
    const chunks = scanner.chunks.allocator();

    const worktree = try chunks.create(Worktree);
    errdefer chunks.destroy(worktree);

    try worktree.init(key, abs_path);
    errdefer worktree.deinit();

    const stat = try Io.Dir.statFile(
        .cwd(),
        global.io,
        worktree.abs_root,
        .{},
    );

    const root = try ChunkedPath.new(worktree.root_name, 0, worktree.chunks.allocator());

    try worktree.insert(root, .{
        .inode = stat.inode,
        .size = stat.size,
        .mtime = stat.mtime,
        .kind = stat.kind,
        .hidden = false,
        .ignored = false,
        .state = .pending,
    });

    var task: ?*Task = null;

    if (stat.kind == .directory) {
        const scan = try Scan.create(key, worktree.abs_root);
        errdefer scan.deinit();

        const arena = scan.arena.allocator();

        const t = try arena.create(Task);
        t.* = .{
            .scan = scan,
            .kind = .{ .scan_dir = .{
                .path = try root.clone(arena),
                .shared_fd = null,
                .ignore = null,
            } },
            .s_task = .{ .callback = taskCallback },
        };

        task = t;
        worktree.scan = scan;
    }

    scanner.worktrees.insert(key, worktree);

    if (task) |t| pushTask(t);

    scanner.waker.wake() catch {};
}

pub fn close(key: Key) void {
    const worktree = scanner.worktrees.get(key) orelse return;

    worktree.stopped = true;
    if (worktree.scan) |scan| scan.stopped.store(true, .monotonic);

    scanner.waker.wake() catch {};
}

fn pushTask(task: *Task) void {
    if (!scanner.stopped.load(.acquire)) {
        if (scheduler.push(&task.s_task)) return else |_| {}
    }

    if (task.kind.scan_dir.shared_fd) |fd| fd.release();
    finish(task.scan);
}

fn taskCallback(s_task: *scheduler.Task) void {
    const task: *Task = @fieldParentPtr("s_task", s_task);
    const scan = task.scan;
    defer finish(scan);

    const dir = &task.kind.scan_dir;
    defer if (dir.shared_fd) |fd| fd.release();

    if (scanner.stopped.load(.acquire) or scan.stopped.load(.monotonic)) return;

    scanDir(scan, &dir.path, dir.shared_fd, dir.ignore) catch |err| {
        log.err("Scanner err={}", .{err});
    };
}

fn finish(scan: *Scan) void {
    const idle = scan.task_count.fetchSub(1, .release) == 1;

    notify(idle);
}

fn notify(idle: bool) void {
    if (!idle) {
        const now = Timestamp.now(global.io, .real).toMilliseconds();
        const last = scanner.last_update.load(.acquire);

        if (now - last < UPDATE_INTERVAL_IN_MS) return;
        if (scanner.last_update.cmpxchgStrong(last, now, .acq_rel, .monotonic) != null) return;
    }

    scanner.waker.wake() catch {};
}

fn send(messages: []const Message) !void {
    if (local.epoch != epoch or local.producer == null) {
        local = .{
            .epoch = epoch,
            .producer = scanner.messages.register() orelse return error.TooManyProducers,
        };
    }

    const producer = &local.producer.?;

    const sent = producer.tryPushMany(messages);
    if (sent < messages.len) {
        scanner.waker.wake() catch {};
        producer.pushMany(messages[sent..]);
    }
}

fn scanDir(
    scan: *Scan,
    dir_path: *const ChunkedPath,
    shared_fd: ?*SharedFd,
    ignore: ?*const IgnoreNode,
) !void {
    const arena = scan.arena.allocator();

    const temp = global.tarena();
    defer global.treset();

    var buffer: [64 * 1024]u8 align(8) = undefined;
    var tasks: SinglyLinkedList(scheduler.Task) = .empty;
    var count: u32 = 0;

    const dir = blk: {
        if (shared_fd) |fd| {
            const len = dir_path.basename(&buffer);
            break :blk try fd.dir.openDir(
                global.io,
                buffer[0..len],
                .{ .follow_symlinks = false, .iterate = true },
            );
        }

        break :blk try Io.Dir.cwd().openDir(
            global.io,
            scan.abs_root,
            .{ .follow_symlinks = false, .iterate = true },
        );
    };
    errdefer dir.close(global.io);

    var effective_ignore: ?*const IgnoreNode = ignore;
    if (dir.readFile(global.io, ".gitignore", &buffer) catch null) |src| {
        const node = try arena.create(IgnoreNode);
        node.* = .{
            .parent = ignore,
            .gi = try GitIgnore.parse(arena, src),
            .relative_offset = dir_path.len + 1,
        };
        effective_ignore = node;
    }

    var walker = Walker.init(dir.handle, &buffer, .{
        .size = true,
        .mtime = true,
        .inode = true,
    });

    var path_buf: [MAX_PATH_LEN]u8 = undefined;
    const dir_len = dir_path.read(&path_buf);

    var messages: std.ArrayList(Message) = .empty;
    try messages.append(temp, .{
        .worktree = scan.worktree,
        .dir = dir_path,
        .suffix = null,
        .meta = undefined,
    });

    while (try walker.next()) |entry| {
        const name = entry.name;
        const len = dir_len + 1 + name.len;
        path_buf[dir_len] = '/';
        @memcpy(path_buf[dir_len + 1 .. len], name);
        const is_dir = entry.kind == .directory;
        const is_hidden = name.len > 0 and name[0] == '.';

        const ignored = isIgnored(effective_ignore, path_buf[0..len], name, is_dir);

        const suffix = try arena.dupe(u8, path_buf[dir_len..len]);

        try messages.append(temp, .{
            .worktree = scan.worktree,
            .dir = dir_path,
            .suffix = suffix,
            .meta = .{
                .state = blk: {
                    if (is_dir) {
                        break :blk if (is_hidden or ignored) .unloaded else .pending;
                    } else break :blk .loaded;
                },
                .inode = entry.meta.inode,
                .mtime = .fromNanoseconds(@intCast(entry.meta.mtime_ns)),
                .size = entry.meta.size,
                .kind = entry.kind,
                .hidden = is_hidden,
                .ignored = ignored,
            },
        });

        if (is_dir and !(is_hidden or ignored)) {
            const task = try arena.create(Task);
            task.* = .{
                .scan = scan,
                .s_task = .{ .callback = taskCallback },
                .kind = .{ .scan_dir = .{
                    .shared_fd = null,
                    .path = try dir_path.extend(suffix, 1, arena),
                    .ignore = effective_ignore,
                } },
            };

            tasks.append(&task.s_task);
            count += 1;
        }
    }

    const shared: ?*SharedFd = if (count > 0) try arena.create(SharedFd) else null;

    try send(messages.items);

    if (shared) |fd| {
        fd.* = .{ .dir = dir, .refs = .init(count) };

        _ = scan.task_count.fetchAdd(count, .monotonic);

        while (tasks.pop()) |t| {
            const task: *Task = @fieldParentPtr("s_task", t);
            task.kind.scan_dir.shared_fd = fd;
            pushTask(task);
        }
    } else {
        dir.close(global.io);
    }
}

const Message = struct {
    worktree: Key,
    dir: *const ChunkedPath,
    suffix: ?[]const u8,
    meta: Meta,
};

const Scan = struct {
    arena: heap.ArenaAllocator,
    worktree: Key,
    abs_root: []const u8,
    task_count: atomic.Value(u64),
    seen_task_count: u64,
    stopped: atomic.Value(bool),

    fn create(worktree: Key, abs_root: []const u8) !*Scan {
        var arena: heap.ArenaAllocator = .init(global.gpa);
        errdefer arena.deinit();

        const scan = try arena.allocator().create(Scan);
        scan.* = .{
            .arena = undefined,
            .worktree = worktree,
            .abs_root = try arena.allocator().dupe(u8, abs_root),
            .task_count = .init(1),
            .seen_task_count = 1,
            .stopped = .init(false),
        };
        scan.arena = arena;

        return scan;
    }

    fn deinit(self: *Scan) void {
        var arena = self.arena;
        arena.deinit();
    }
};

pub const Status = enum {
    scanning,
    idle,
};

const Entries = btree.BPlusTree(ChunkedPath, Entry, cmpPath);

fn cmpPath(a: ChunkedPath, b: ChunkedPath) std.math.Order {
    return a.cmp(&b);
}

pub const Entry = struct {
    id: u64,
    path: ChunkedPath,
    meta: Meta,
};

pub const Meta = struct {
    mtime: Io.Timestamp,
    size: u64,
    inode: u64,
    kind: Io.File.Kind,
    hidden: bool,
    ignored: bool,
    state: enum {
        loaded,
        pending,
        unloaded,
    },
};

pub const Worktree = struct {
    next: ?*Worktree = null,
    prev: ?*Worktree = null,

    key: Key,

    chunks: ChunkAllocator,
    entries: Entries,
    abs_root: []u8,
    root_name: []u8,
    generation: u64,
    last_generation: u64,
    last_status: ?Status,
    next_entry_id: u64,
    scan: ?*Scan,
    stopped: bool,

    fn init(self: *Worktree, key: Key, abs_path: []const u8) !void {
        self.* = .{
            .key = key,
            .chunks = .init(global.gpa),
            .entries = undefined,
            .abs_root = undefined,
            .root_name = undefined,
            .generation = 1,
            .last_generation = 0,
            .last_status = null,
            .next_entry_id = 0,
            .scan = null,
            .stopped = false,
        };
        errdefer self.chunks.deinit();

        const chunks = self.chunks.allocator();

        self.abs_root = try chunks.dupe(u8, abs_path);
        self.root_name = try chunks.dupe(u8, std.fs.path.basename(self.abs_root));

        try self.entries.init(chunks);
    }

    fn deinit(self: *Worktree) void {
        if (self.scan) |scan| scan.deinit();
        self.chunks.deinit();
    }

    fn insert(self: *Worktree, path: ChunkedPath, meta: Meta) !void {
        _ = try self.entries.insert(self.chunks.allocator(), path, .{
            .id = self.next_entry_id,
            .path = path,
            .meta = meta,
        });
        self.next_entry_id += 1;
    }
};

const Task = struct {
    scan: *Scan,
    kind: union(enum) {
        scan_dir: struct {
            path: ChunkedPath,
            shared_fd: ?*SharedFd,
            ignore: ?*const IgnoreNode,
        },
    },
    s_task: scheduler.Task,
};

const IgnoreNode = struct {
    gi: GitIgnore,
    relative_offset: u32,

    parent: ?*const IgnoreNode,
};

fn isIgnored(
    start: ?*const IgnoreNode,
    path: []const u8,
    basename: []const u8,
    is_dir: bool,
) bool {
    var node = start;
    while (node) |n| : (node = n.parent) {
        if (n.gi.is_empty) continue;

        if (n.gi.checkWithBasename(
            path[n.relative_offset..],
            basename,
            is_dir,
        )) |verdict| {
            return verdict;
        }
    }
    return false;
}

const SharedFd = struct {
    dir: Io.Dir,
    refs: atomic.Value(u32),

    fn release(self: *SharedFd) void {
        const prev = self.refs.fetchSub(1, .acq_rel);

        assert(prev != 0);
        if (prev == 1) self.dir.close(global.io);
    }
};

pub const Mask = packed struct(u32) {
    size: bool = false,
    mtime: bool = false,
    atime: bool = false,
    ctime: bool = false,
    /// Creation (birth) time. Not available on all filesystems.
    btime: bool = false,
    inode: bool = false,
    nlink: bool = false,
    /// Permission bits (mode & 0o7777). File type comes from `Entry.kind`.
    mode: bool = false,
    uid: bool = false,
    gid: bool = false,
    _reserved: u22 = 0,

    pub const none: Mask = .{};
    pub const all: Mask = .{
        .size = true,
        .mtime = true,
        .atime = true,
        .ctime = true,
        .btime = true,
        .inode = true,
        .nlink = true,
        .mode = true,
        .uid = true,
        .gid = true,
    };
};

pub const Metadata = struct {
    size: u64 = 0,
    mtime_ns: i64 = 0,
    atime_ns: i64 = 0,
    ctime_ns: i64 = 0,
    btime_ns: i64 = 0,
    inode: u64 = 0,
    nlink: u32 = 0,
    mode: u32 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    valid: Mask = .{},
};

pub const RawEntry = struct {
    name: []const u8,
    kind: Io.File.Kind,
    meta: Metadata,
};
