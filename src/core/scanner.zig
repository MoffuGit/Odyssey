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
const RANGE_NODE_SIZE = ChunkedPath.RANGE_NODE_SIZE;
const CHUNK_SIZE = ChunkedPath.CHUNKS_SIZE;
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
const Task = scheduler.Task;
const thread = @import("thread.zig");
const Walker = @import("darwin.zig");

const UPDATE_INTERVAL_IN_MS = if (builtin.mode == .debug) 2000 else 100;

const log = std.log.scoped(.scanner);

pub var scanner: Scanner = undefined;

const Scanner = struct {
    arena: heap.ArenaAllocator,
    chunks: ChunkAllocator,

    worktrees: HashTable(Key, Worktree, Key.Context),
    waker: async.Waker,
    waker_c: async.Completion,
};

pub fn init() !void {
    scanner = .{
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

pub fn stop() void {
    var iter = scanner.worktrees.iterator();
    while (iter.next()) |worktree| worktree.stop();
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

fn wakeupCallback(_: *async.Completion, _: *async.Loop, res: anyerror!void) bool {
    res catch unreachable;

    const chunks = scanner.chunks.threadSafeAllocator();

    var iter = scanner.worktrees.iterator();
    while (iter.next()) |worktree| {
        if (worktree.stopped.load(.acquire)) {
            if (worktree.task_count.load(.acquire) == 0) {
                iter.remove();
                worktree.deinit();
                chunks.destroy(worktree);
            }
            continue;
        }

        worktree.mutex.lockUncancelable(global.io);
        defer worktree.mutex.unlock(global.io);

        if (worktree.generation == worktree.last_generation) continue;

        worktree.last_generation = worktree.generation;

        core.pushEvent(.{ .worktree = .{
            .key = worktree.key,
            .generation = worktree.generation,
            .status = worktree.status,
        } });
    }

    return true;
}

pub fn open(key: Key, abs_path: []const u8) !void {
    const chunks = scanner.chunks.threadSafeAllocator();

    const worktree = try chunks.create(Worktree);
    errdefer chunks.destroy(worktree);

    try worktree.init(key, abs_path);

    scanner.worktrees.insert(key, worktree);
}

pub fn close(key: Key) void {
    const worktree = scanner.worktrees.get(key) orelse return;

    worktree.stop();

    scanner.waker.wake() catch {};
}

pub const Status = enum {
    scanning,
    idle,
};

pub const Snapshot = struct {
    chunks: ChunkAllocator,

    entries: Entries,

    abs_root: []u8,
    root_name: []u8,

    next_entry_id: atomic.Value(u64),

    pub fn init(
        self: *Snapshot,
        abs_path: []const u8,
    ) !void {
        self.* = .{
            .chunks = .init(global.gpa),
            .abs_root = undefined,
            .root_name = undefined,
            .entries = undefined,
            .next_entry_id = .init(0),
        };

        const chunks = self.chunks.allocator();
        errdefer self.chunks.deinit();

        self.abs_root = try chunks.dupe(u8, abs_path);
        self.root_name = try chunks.dupe(u8, std.fs.path.basename(self.abs_root));

        try self.entries.init(chunks);
    }

    pub fn insert(self: *Snapshot, path: ChunkedPath, meta: Meta) void {
        _ = self.entries.insert(self.chunks.allocator(), path, .{
            .path = path,
            .meta = meta,
            .id = self.next_entry_id.fetchAdd(1, .monotonic),
        }) catch @panic("Snapshot Nodes Overflow");
    }

    pub fn deinit(self: *Snapshot) void {
        self.chunks.deinit();
    }

    const Entries = btree.BPlusTree(ChunkedPath, Entry, cmpPath);
    pub const NODE_SIZE = Entries.NODE_SIZE;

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
};

pub const Worktree = struct {
    key: Key,
    next: ?*Worktree = null,
    prev: ?*Worktree = null,

    arena: heap.ArenaAllocator,

    mutex: Io.Mutex,
    snapshot: Snapshot,
    status: Status,
    generation: u64,
    last_generation: u64,

    last_update: atomic.Value(i64),
    task_count: atomic.Value(u64),
    stopped: atomic.Value(bool),

    fn init(self: *Worktree, key: Key, abs_path: []const u8) !void {
        self.* = .{
            .last_generation = 0,
            .key = key,
            .arena = .init(global.gpa),
            .mutex = .init,
            .snapshot = undefined,
            .status = .scanning,
            .generation = 0,
            .last_update = .init(Timestamp.now(global.io, .real).toMilliseconds()),
            .task_count = .init(0),
            .stopped = .init(false),
        };
        errdefer self.arena.deinit();

        try self.snapshot.init(abs_path);
        errdefer self.snapshot.deinit();

        const chunks = scanner.chunks.threadSafeAllocator();

        const task = try chunks.create(ScannerTask);
        errdefer chunks.destroy(task);

        task.* = .{
            .worktree = self,
            .kind = .initial_scan,
            .task = .{ .callback = taskCallback },
        };

        try self.pushTask(task);
    }

    fn deinit(self: *Worktree) void {
        assert(self.task_count.load(.acquire) == 0);

        self.snapshot.deinit();
        self.arena.deinit();
    }

    fn stop(self: *Worktree) void {
        self.stopped.store(true, .release);
    }

    fn publish(self: *Worktree, status: Status) void {
        self.mutex.lockUncancelable(global.io);
        defer self.mutex.unlock(global.io);

        self.status = status;
        self.generation += 1;

        scanner.waker.wake() catch {};
    }

    fn pushTask(self: *Worktree, task: *ScannerTask) !void {
        if (self.stopped.load(.acquire)) return error.Closed;

        _ = self.task_count.fetchAdd(1, .monotonic);
        errdefer _ = self.task_count.fetchSub(1, .monotonic);

        try scheduler.push(&task.task);
    }

    fn taskDone(self: *Worktree, task: *ScannerTask) void {
        task.destroy(scanner.chunks.threadSafeAllocator());

        const last_task = self.task_count.load(.acquire) == 1;
        if (last_task) {
            self.publish(.idle);
        } else {
            const now = Timestamp.now(global.io, .real).toMilliseconds();
            const last = self.last_update.load(.acquire);

            if (now - last >= UPDATE_INTERVAL_IN_MS) {
                if (self.last_update.cmpxchgStrong(last, now, .acq_rel, .monotonic) == null) {
                    self.publish(.scanning);
                }
            }
        }

        _ = self.task_count.fetchSub(1, .release);
        if (last_task) scanner.waker.wake() catch {};
    }

    fn initialScan(self: *Worktree) !void {
        const io = global.io;
        const chunks = scanner.chunks.threadSafeAllocator();

        const stat = try Io.Dir.statFile(
            .cwd(),
            io,
            self.snapshot.abs_root,
            .{},
        );

        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);

            self.snapshot.insert(
                .new(self.snapshot.root_name, 0, self.snapshot.chunks.allocator()),
                .{
                    .inode = stat.inode,
                    .size = stat.size,
                    .mtime = stat.mtime,
                    .kind = stat.kind,
                    .hidden = false,
                    .ignored = false,
                    .state = .pending,
                },
            );
        }

        if (stat.kind != .directory) return;

        self.publish(.scanning);

        const task = try chunks.create(ScannerTask);
        errdefer task.destroy(chunks);

        task.* = .{
            .worktree = self,
            .kind = .{
                .scan_dir = .{
                    .path = .new(self.snapshot.root_name, 0, chunks),
                    .shared_fd = null,
                    .ignore = null,
                },
            },
            .task = .{ .callback = taskCallback },
        };

        try self.pushTask(task);
    }

    fn scanDir(self: *Worktree, dir_path: ChunkedPath, shared_fd: ?*SharedFd, ignore: ?*const IgnoreNode) !void {
        const chunks = scanner.chunks.threadSafeAllocator();

        const temp = global.tarena();
        defer global.treset();

        const arena = self.arena.allocator();
        var buffer: [64 * 1024]u8 align(8) = undefined;
        var tasks: SinglyLinkedList(Task) = .empty;
        var count: u32 = 0;

        defer if (shared_fd) |fd| fd.release(chunks);
        errdefer while (tasks.pop()) |t| @as(*ScannerTask, @fieldParentPtr("task", t)).destroy(chunks);

        const dir = bkl: {
            if (shared_fd) |fd| {
                const len = dir_path.basename(&buffer);
                break :bkl try fd.dir.openDir(
                    global.io,
                    buffer[0..len],
                    .{ .follow_symlinks = false, .iterate = true },
                );
            }

            break :bkl try Io.Dir.cwd().openDir(
                global.io,
                self.snapshot.abs_root,
                .{ .follow_symlinks = false, .iterate = true },
            );
        };
        errdefer dir.close(global.io);

        var effective_ignore: ?*const IgnoreNode = ignore;
        {
            const content = dir.readFile(global.io, ".gitignore", &buffer) catch null;

            if (content) |src| {
                const gi = try GitIgnore.parse(arena, src);
                const node = try arena.create(IgnoreNode);
                node.* = .{
                    .parent = ignore,
                    .gi = gi,
                    .relative_offset = dir_path.len + 1,
                };
                effective_ignore = node;
            }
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
            const is_dir = entry.kind == .directory;
            const is_hidden = name.len > 0 and name[0] == '.';

            const ignored = isIgnored(effective_ignore, path_buf[0..len], name, is_dir);

            const data = temp.create(EntryData) catch unreachable;
            data.* = .{
                .suffix = temp.dupe(u8, path_buf[dir_len..len]) catch unreachable,
                .meta = .{
                    .state = bkl: {
                        if (entry.kind == .directory) {
                            break :bkl if (is_hidden or ignored) .unloaded else .pending;
                        } else break :bkl .loaded;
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
                const task = chunks.create(ScannerTask) catch unreachable;
                task.* = .{
                    .worktree = self,
                    .task = .{ .callback = taskCallback },
                    .kind = .{
                        .scan_dir = .{
                            .shared_fd = null,
                            .path = dir_path.extend(path_buf[dir_len..len], 1, temp).clone(chunks),
                            .ignore = effective_ignore,
                        },
                    },
                };

                tasks.append(&task.task);
                count += 1;
            }
        }

        {
            self.mutex.lockUncancelable(global.io);
            defer self.mutex.unlock(global.io);

            const dir_entry = self.snapshot.entries.get_mut(dir_path) orelse unreachable;
            dir_entry.meta.state = .loaded;
            const parent = dir_entry.path;

            const paths = self.snapshot.chunks.allocator();
            while (entries.pop()) |data| {
                self.snapshot.insert(.extend(&parent, data.suffix, 1, paths), data.meta);
            }
        }

        if (count > 0) {
            const shared = try chunks.create(SharedFd);
            shared.* = .{
                .dir = dir,
                .refs = .init(count),
            };

            while (tasks.pop()) |t| {
                const task: *ScannerTask = @fieldParentPtr("task", t);
                task.kind.scan_dir.shared_fd = shared;

                self.pushTask(task) catch {
                    shared.release(chunks);
                    task.destroy(chunks);
                };
            }
        } else {
            dir.close(global.io);
        }
    }
};

const ScannerTask = struct {
    worktree: *Worktree,
    kind: union(enum) {
        initial_scan,
        scan_dir: struct {
            path: ChunkedPath,
            shared_fd: ?*SharedFd,
            ignore: ?*const IgnoreNode,
        },
    },
    task: Task,

    fn destroy(self: *ScannerTask, chunks: Allocator) void {
        if (self.kind == .scan_dir) self.kind.scan_dir.path.free(chunks);
        chunks.destroy(self);
    }
};

fn taskCallback(task: *Task) void {
    const t: *ScannerTask = @fieldParentPtr("task", task);

    const worktree = t.worktree;
    defer worktree.taskDone(t);

    if (worktree.stopped.load(.acquire)) {
        if (t.kind == .scan_dir) if (t.kind.scan_dir.shared_fd) |fd| {
            fd.release(scanner.chunks.threadSafeAllocator());
        };
        return;
    }

    const result = switch (t.kind) {
        .initial_scan => worktree.initialScan(),
        .scan_dir => |dir| worktree.scanDir(dir.path, dir.shared_fd, dir.ignore),
    };

    result catch |err| switch (err) {
        error.Closed => {},
        else => log.err("Scanner err={}", .{err}),
    };
}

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
    meta: Snapshot.Meta,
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
