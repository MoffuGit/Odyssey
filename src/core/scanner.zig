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
const Key = datastruct.slotmap.Key;
const global = @import("../global.zig");
const scheduler = @import("../scheduler.zig");
const thread = @import("thread.zig");
const Walker = @import("darwin.zig");

const UPDATE_INTERVAL_IN_MS = if (builtin.mode == .debug) 2000 else 100;

const log = std.log.scoped(.scanner);

pub var scanner: Scanner = undefined;

const Scanner = struct {
    arena: heap.ArenaAllocator,
    chunks: ChunkAllocator,

    mutex: Io.Mutex,
    worktrees: HashTable(Key, Worktree, Key.Context),

    waker: async.Waker,
    waker_c: async.Completion,

    last_update: atomic.Value(i64),
    stopped: atomic.Value(bool),
};

pub fn init() !void {
    scanner = .{
        .mutex = .init,
        .last_update = .init(Timestamp.now(global.io, .real).toMilliseconds()),
        .stopped = .init(false),
        .chunks = .initThreadSafe(global.gpa, global.io),
        .arena = .init(global.gpa),
        .worktrees = undefined,
        .waker = undefined,
        .waker_c = .noop,
    };
    errdefer scanner.arena.deinit();
    errdefer scanner.chunks.deinit();

    const arena = scanner.arena.allocator();

    try scanner.worktrees.init(64, .{}, arena);

    scanner.waker = try async.await(&scanner.waker_c, wakeupCallback);
}

pub fn deinit() void {
    var iter = scanner.worktrees.iterator();
    while (iter.next()) |worktree| {
        worktree.deinit();
    }

    scanner.waker.deinit();
    scanner.chunks.deinit();
    scanner.arena.deinit();
}

pub fn stop() void {
    scanner.stopped.store(true, .release);
}

fn wakeupCallback(_: *async.Completion, _: *async.Loop, res: anyerror!void) bool {
    res catch unreachable;

    const chunks = scanner.chunks.threadSafeAllocator();

    var iter = scanner.worktrees.iterator();
    while (iter.next()) |worktree| {
        const task_count, const generation = blk: {
            scanner.mutex.lockUncancelable(global.io);
            defer scanner.mutex.unlock(global.io);

            break :blk .{ worktree.task_count, worktree.generation };
        };

        if (worktree.stopped.load(.monotonic)) {
            if (task_count == 0) {
                iter.remove();
                worktree.deinit();
                chunks.destroy(worktree);
            }
            continue;
        }

        if (generation == worktree.last_generation) continue;

        worktree.last_generation = generation;

        core.pushEvent(.{ .worktree = .{
            .key = worktree.key,
            .generation = generation,
            .status = if (task_count == 0) .idle else .scanning,
        } });
    }

    return true;
}

pub fn open(key: Key, abs_path: []const u8) !void {
    const chunks = scanner.chunks.threadSafeAllocator();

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
        var path = try root.clone(chunks);
        errdefer path.free(chunks);

        const t = try chunks.create(Task);
        t.* = .{
            .worktree = worktree,
            .kind = .{ .scan_dir = .{
                .path = path,
                .shared_fd = null,
                .ignore = null,
            } },
            .s_task = .{ .callback = taskCallback },
        };

        task = t;
        worktree.task_count = 1;
    }

    scanner.worktrees.insert(key, worktree);

    if (task) |t| pushTask(t);

    scanner.waker.wake() catch {};
}

pub fn close(key: Key) void {
    const worktree = scanner.worktrees.get(key) orelse return;

    worktree.stopped.store(true, .monotonic);

    scanner.waker.wake() catch {};
}

fn pushTask(task: *Task) void {
    if (!scanner.stopped.load(.acquire)) {
        if (scheduler.push(&task.s_task)) return else |_| {}
    }

    const chunks = scanner.chunks.threadSafeAllocator();
    if (task.kind.scan_dir.shared_fd) |fd| fd.release(chunks);

    const worktree = task.worktree;
    task.destroy(chunks);
    finish(worktree);
}

fn taskCallback(s_task: *scheduler.Task) void {
    const task: *Task = @fieldParentPtr("s_task", s_task);
    const chunks = scanner.chunks.threadSafeAllocator();
    defer task.destroy(chunks);

    const dir = task.kind.scan_dir;
    defer if (dir.shared_fd) |fd| fd.release(chunks);

    const worktree = task.worktree;

    if (scanner.stopped.load(.acquire) or worktree.stopped.load(.monotonic)) {
        return finish(worktree);
    }

    scanDir(worktree, &dir.path, dir.shared_fd, dir.ignore) catch |err| {
        log.err("Scanner err={}", .{err});
        finish(worktree);
    };
}

fn finish(worktree: *Worktree) void {
    const idle = blk: {
        scanner.mutex.lockUncancelable(global.io);
        defer scanner.mutex.unlock(global.io);

        worktree.task_count -= 1;
        worktree.generation += 1;

        break :blk worktree.task_count == 0;
    };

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

fn scanDir(
    worktree: *Worktree,
    dir_path: *const ChunkedPath,
    shared_fd: ?*SharedFd,
    ignore: ?*const IgnoreNode,
) !void {
    const chunks = scanner.chunks.threadSafeAllocator();

    const temp = global.tarena();
    defer global.treset();

    var buffer: [64 * 1024]u8 align(8) = undefined;
    var tasks: SinglyLinkedList(scheduler.Task) = .empty;
    var count: u32 = 0;

    errdefer while (tasks.pop()) |t| @as(*Task, @fieldParentPtr("s_task", t)).destroy(chunks);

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
            worktree.abs_root,
            .{ .follow_symlinks = false, .iterate = true },
        );
    };
    errdefer dir.close(global.io);

    var effective_ignore: ?*const IgnoreNode = ignore;
    if (dir.readFile(global.io, ".gitignore", &buffer) catch null) |src| {
        const arena = worktree.arena.allocator();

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

    var entries: SinglyLinkedList(EntryData) = .empty;

    while (try walker.next()) |entry| {
        const name = entry.name;
        const len = dir_len + 1 + name.len;
        path_buf[dir_len] = '/';
        @memcpy(path_buf[dir_len + 1 .. len], name);
        const suffix = path_buf[dir_len..len];
        const is_dir = entry.kind == .directory;
        const is_hidden = name.len > 0 and name[0] == '.';

        const ignored = isIgnored(effective_ignore, path_buf[0..len], name, is_dir);

        const data = try temp.create(EntryData);
        data.* = .{
            .suffix = try temp.dupe(u8, suffix),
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
        };
        entries.append(data);

        if (is_dir and !(is_hidden or ignored)) {
            const extended = try dir_path.extend(suffix, 1, temp);
            var path = try extended.clone(chunks);
            errdefer path.free(chunks);

            const task = try chunks.create(Task);
            task.* = .{
                .worktree = worktree,
                .s_task = .{ .callback = taskCallback },
                .kind = .{ .scan_dir = .{
                    .shared_fd = null,
                    .path = path,
                    .ignore = effective_ignore,
                } },
            };

            tasks.append(&task.s_task);
            count += 1;
        }
    }

    const shared: ?*SharedFd = if (count > 0) try chunks.create(SharedFd) else null;

    var inserted = true;
    const idle = blk: {
        scanner.mutex.lockUncancelable(global.io);
        defer scanner.mutex.unlock(global.io);

        worktree.task_count -= 1;
        worktree.generation += 1;

        if (!worktree.stopped.load(.monotonic)) {
            worktree.insertChildren(dir_path, &entries) catch |err| {
                log.err("Scanner insert path=\"{s}\" err={}", .{ path_buf[0..dir_len], err });
                inserted = false;
            };
        } else inserted = false;

        if (inserted) worktree.task_count += count;

        break :blk worktree.task_count == 0;
    };

    if (shared) |fd| {
        if (inserted) {
            fd.* = .{ .dir = dir, .refs = .init(count) };

            while (tasks.pop()) |t| {
                const task: *Task = @fieldParentPtr("s_task", t);
                task.kind.scan_dir.shared_fd = fd;
                pushTask(task);
            }
        } else {
            chunks.destroy(fd);
            dir.close(global.io);
            while (tasks.pop()) |t| @as(*Task, @fieldParentPtr("s_task", t)).destroy(chunks);
        }
    } else {
        dir.close(global.io);
    }

    notify(idle);
}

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

    arena: heap.ArenaAllocator,
    chunks: ChunkAllocator,
    entries: Entries,
    abs_root: []u8,
    root_name: []u8,
    generation: u64,
    last_generation: u64,
    next_entry_id: u64,
    task_count: u64,
    stopped: atomic.Value(bool),

    fn init(self: *Worktree, key: Key, abs_path: []const u8) !void {
        self.* = .{
            .key = key,
            .arena = .init(global.gpa),
            .chunks = .init(global.gpa),
            .entries = undefined,
            .abs_root = undefined,
            .root_name = undefined,
            .generation = 1,
            .last_generation = 0,
            .next_entry_id = 0,
            .task_count = 0,
            .stopped = .init(false),
        };
        errdefer self.arena.deinit();
        errdefer self.chunks.deinit();

        const chunks = self.chunks.allocator();

        self.abs_root = try chunks.dupe(u8, abs_path);
        self.root_name = try chunks.dupe(u8, std.fs.path.basename(self.abs_root));

        try self.entries.init(chunks);
    }

    fn deinit(self: *Worktree) void {
        self.chunks.deinit();
        self.arena.deinit();
    }

    fn insert(self: *Worktree, path: ChunkedPath, meta: Meta) !void {
        _ = try self.entries.insert(self.chunks.allocator(), path, .{
            .id = self.next_entry_id,
            .path = path,
            .meta = meta,
        });
        self.next_entry_id += 1;
    }

    fn insertChildren(self: *Worktree, dir_path: *const ChunkedPath, entries: *SinglyLinkedList(EntryData)) !void {
        const parent = (self.entries.get(dir_path.*) orelse unreachable).path;
        const paths = self.chunks.allocator();

        while (entries.pop()) |data| {
            try self.insert(try parent.extend(data.suffix, 1, paths), data.meta);
        }

        const dir_entry = self.entries.get_mut(dir_path.*) orelse unreachable;
        dir_entry.meta.state = .loaded;
    }
};

const Task = struct {
    worktree: *Worktree,
    kind: union(enum) {
        scan_dir: struct {
            path: ChunkedPath,
            shared_fd: ?*SharedFd,
            ignore: ?*const IgnoreNode,
        },
    },
    s_task: scheduler.Task,

    fn destroy(self: *Task, chunks: Allocator) void {
        if (self.kind == .scan_dir) self.kind.scan_dir.path.free(chunks);
        chunks.destroy(self);
    }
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

const EntryData = struct {
    suffix: []const u8,
    meta: Meta,
    next: ?*EntryData = null,
};

const SharedFd = struct {
    dir: Io.Dir,
    refs: atomic.Value(u32),

    fn release(self: *SharedFd, alloc: Allocator) void {
        const prev = self.refs.fetchSub(1, .acq_rel);

        assert(prev != 0);
        if (prev == 1) {
            self.dir.close(global.io);
            alloc.destroy(self);
        }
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
