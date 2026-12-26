const std = @import("std");
const Io = std.Io;
const File = Io.File;
const atomic = std.atomic;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const heap = std.heap;
const Timestamp = Io.Timestamp;
const builtin = @import("builtin");

const ChunkAllocator = @import("chunk_allocator.zig");
const constants = @import("constants.zig");
const max_path_len = constants.max_path_len;
const simd_chunk_bytes = constants.simd_chunk_bytes;
const scanner_update_interval = constants.scanner_update_interval;
const control = @import("core/control.zig");
const shared = @import("core/shared.zig");
const datastruct = @import("datastruct.zig");
const HashTable = datastruct.HashTable;
const btree = datastruct.btree;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const global = @import("global.zig");
const io = @import("io.zig");
const Walker = @import("scanner/darwin.zig");
const gitignore = @import("scanner/gitignore.zig");
const GitIgnore = gitignore.GitIgnore;
const scheduler = @import("scheduler.zig");

const log = std.log.scoped(.scanner);

pub var scanner: *Scanner = undefined;

const Scanner = struct {
    arena: heap.ArenaAllocator,
    chunks: ChunkAllocator,

    mutex: Io.Mutex,
    worktrees: HashTable(u64, Worktree, shared.Context),

    waker: io.Waker,
    waker_c: io.Completion,

    last_update: atomic.Value(i64),
    stopped: atomic.Value(bool),
};

pub fn init() !void {
    {
        var arena: heap.ArenaAllocator = .init(global.gpa);
        errdefer arena.deinit();

        scanner = try arena.allocator().create(Scanner);
        scanner.* = .{
            .mutex = .init,
            .last_update = .init(Timestamp.now(global.io, .real).toMilliseconds()),
            .stopped = .init(false),
            .chunks = .initThreadSafe(global.gpa, global.io),
            .arena = arena,
            .worktrees = undefined,
            .waker = undefined,
            .waker_c = .noop,
        };
    }

    errdefer scanner.arena.deinit();
    errdefer scanner.chunks.deinit();

    const arena = scanner.arena.allocator();

    try scanner.worktrees.init(64, .{}, arena);

    scanner.waker = try io.await(&scanner.waker_c, __wakeup);
}

pub fn deinit() void {
    var iter = scanner.worktrees.iterator();
    while (iter.next()) |worktree| {
        worktree.deinit();
    }

    scanner.waker.deinit();
    scanner.chunks.deinit();
    scanner.arena.deinit();
    scanner = undefined;
}

pub fn stop() void {
    scanner.stopped.store(true, .release);
    scanner.waker.wake() catch {};
}

pub fn open(abs_path: []const u8) !void {
    var id: u64 = undefined;
    {
        scanner.mutex.lockUncancelable(global.io);
        defer scanner.mutex.unlock(global.io);

        while (true) {
            global.io.random(std.mem.asBytes(&id));
            if (scanner.worktrees.get(id) == null) break;
        }
    }

    const chunks = scanner.chunks.threadSafeAllocator();

    const worktree = try chunks.create(Worktree);
    errdefer chunks.destroy(worktree);

    try worktree.init(id, abs_path);
    errdefer worktree.deinit();

    const stat = try Io.Dir.statFile(
        .cwd(),
        global.io,
        worktree.abs_root,
        .{},
    );

    const is_dir = stat.kind == .directory;

    try worktree.insert(
        worktree.root_name,
        stat,
        false,
        false,
        if (is_dir) .pending else .loaded,
    );

    const task: ?*Task = if (is_dir) try Task.create(worktree, worktree.root_name, null) else null;

    {
        scanner.mutex.lockUncancelable(global.io);
        defer scanner.mutex.unlock(global.io);

        scanner.worktrees.insert(id, worktree);
    }

    if (task) |t| pushTask(t);

    scanner.waker.wake() catch {};
}

pub fn close(id: u64) void {
    scanner.mutex.lockUncancelable(global.io);
    defer scanner.mutex.unlock(global.io);

    const worktree = scanner.worktrees.get(id) orelse return;
    worktree.stopped.store(true, .monotonic);

    scanner.waker.wake() catch {};
}

fn finishTask(task: *Task) void {
    const worktree = task.worktree;
    task.destroy();

    const idle = worktree.task_count.fetchSub(1, .release) == 1;
    if (!idle) {
        const now = Timestamp.now(global.io, .real).toMilliseconds();
        const last = scanner.last_update.load(.acquire);

        if (now - last < scanner_update_interval) return;
        if (scanner.last_update.cmpxchgStrong(last, now, .acq_rel, .monotonic) != null) return;
    }

    scanner.waker.wake() catch {};
}

fn pushTask(task: *Task) void {
    _ = task.worktree.task_count.fetchAdd(1, .monotonic);

    if (!scanner.stopped.load(.acquire)) {
        if (scheduler.push(&task.s_task)) {
            return;
        } else |_| {}
    }

    finishTask(task);
}

fn taskCallback(s_task: *scheduler.Task) void {
    const task: *Task = @alignCast(@fieldParentPtr("s_task", s_task));
    defer finishTask(task);

    const worktree = task.worktree;

    if (scanner.stopped.load(.acquire) or worktree.stopped.load(.monotonic)) return;

    switch (task.kind) {
        .scan_dir => |*dir| scanDir(worktree, dir) catch |err| {
            log.err("Scanner err={}", .{err});
        },
    }
}

fn __wakeup(c: *io.Completion, res: anyerror!void) void {
    res catch return;

    const chunks = scanner.chunks.threadSafeAllocator();

    scanner.mutex.lockUncancelable(global.io);
    defer scanner.mutex.unlock(global.io);

    var iter = scanner.worktrees.iterator();
    while (iter.next()) |worktree| {
        const idle = worktree.task_count.load(.acquire) == 0;

        if (worktree.stopped.load(.monotonic)) {
            if (idle) {
                if (worktree.last_status != null) control.pushEvt(.{ .worktree_removed = worktree.id });
                iter.remove();
                worktree.deinit();
                chunks.destroy(worktree);
            }
            continue;
        }

        if (worktree.last_status == null) control.pushEvt(.{ .worktree_added = .{ .id = worktree.id } });

        const status: Status = if (idle) .idle else .scanning;
        if (worktree.generation == worktree.last_generation and status == worktree.last_status) continue;

        worktree.last_generation = worktree.generation;
        worktree.last_status = status;

        control.pushEvt(.{ .worktree_updated = .{
            .id = worktree.id,
            .generation = worktree.generation,
            .status = status,
        } });
    }

    if (!scanner.stopped.load(.acquire)) io.submit(c);
}

fn scanDir(worktree: *Worktree, scan: *const ScanDir) !void {
    const t_arena = global.tarena();
    defer global.treset();

    const dir_path = scan.path;

    const dir = blk: {
        if (scan.shared_fd) |fd| {
            break :blk try fd.dir.openDir(
                global.io,
                std.fs.path.basename(dir_path),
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

    var buffer: [64 * 1024]u8 align(8) = undefined;

    const own_ignore: ?*IgnoreNode = if (dir.readFile(global.io, ".gitignore", &buffer) catch null) |src|
        try IgnoreNode.create(scan.ignore, src, @intCast(dir_path.len + 1))
    else
        null;
    defer if (own_ignore) |node| node.release();

    const ignore = own_ignore orelse scan.ignore;

    var entries: SinglyLinkedList(EntryNode) = .empty;
    var tasks: SinglyLinkedList(scheduler.Task) = .empty;
    var task_count: u32 = 0;
    errdefer while (tasks.pop()) |t| {
        const task: *Task = @alignCast(@fieldParentPtr("s_task", t));
        task.destroy();
    };

    var walker = Walker.init(dir.handle, dir_path, &buffer, .{
        .size = true,
        .mtime = true,
        .inode = true,
    });

    while (try walker.next()) |raw| {
        const path = raw.path;
        const name = raw.name;
        const is_dir = raw.meta.kind == .directory;
        const is_hidden = name.len > 0 and name[0] == '.';
        const ignored = isIgnored(ignore, path, name, is_dir);
        const skipped = is_hidden or ignored;

        const node = try t_arena.create(EntryNode);
        node.* = .{
            .path = try t_arena.dupe(u8, path),
            .state = blk: {
                if (is_dir) {
                    break :blk if (skipped) .unloaded else .pending;
                } else break :blk .loaded;
            },
            .stat = raw.meta,
            .hidden = is_hidden,
            .ignored = ignored,
        };
        entries.append(node);

        if (is_dir and !skipped) {
            const task = try Task.create(worktree, path, ignore);
            tasks.append(&task.s_task);
            task_count += 1;
        }
    }

    {
        scanner.mutex.lockUncancelable(global.io);
        defer scanner.mutex.unlock(global.io);

        if (worktree.entries.get_mut(dir_path)) |entry| entry.state = .loaded;

        while (entries.pop()) |entry| {
            try worktree.insert(entry.path, entry.stat, entry.hidden, entry.ignored, entry.state);
        }

        worktree.generation += 1;
    }

    if (task_count == 0) {
        dir.close(global.io);
        return;
    }

    const fd = try scanner.chunks.threadSafeAllocator().create(SharedFd);
    fd.* = .{ .dir = dir, .refs = .init(task_count) };

    while (tasks.pop()) |t| {
        const task: *Task = @alignCast(@fieldParentPtr("s_task", t));
        task.kind.scan_dir.shared_fd = fd;
        pushTask(task);
    }
}

pub const Status = enum {
    scanning,
    idle,
};

const Entries = btree.BPlusTree([]const u8, Entry, cmpPath);

fn cmpPath(a: []const u8, b: []const u8) std.math.Order {
    const Vec = @Vector(simd_chunk_bytes, u8);
    const MaskInt = @Int(.unsigned, simd_chunk_bytes);

    const len = @min(a.len, b.len);

    var i: usize = 0;
    while (i + simd_chunk_bytes <= len) : (i += simd_chunk_bytes) {
        const a_vec: Vec = a[i..][0..simd_chunk_bytes].*;
        const b_vec: Vec = b[i..][0..simd_chunk_bytes].*;
        const mask: MaskInt = @bitCast(a_vec != b_vec);

        if (mask != 0) {
            const first_diff = i + @ctz(mask);
            return std.math.order(a[first_diff], b[first_diff]);
        }
    }

    for (a[i..len], b[i..len]) |byte_a, byte_b| {
        if (byte_a != byte_b) return std.math.order(byte_a, byte_b);
    }

    return std.math.order(a.len, b.len);
}

const State = enum {
    loaded,
    pending,
    unloaded,
};

pub const Entry = struct {
    id: u64,
    path: []const u8,
    stat: File.Stat,
    hidden: bool,
    ignored: bool,
    state: State,
};

pub const Worktree = struct {
    next: ?*Worktree = null,
    prev: ?*Worktree = null,

    id: u64,

    chunks: ChunkAllocator,
    entries: Entries,
    abs_root: []u8,
    root_name: []u8,
    generation: u64,
    last_generation: u64,
    last_status: ?Status,
    next_entry_id: u64,

    task_count: atomic.Value(u64),
    stopped: atomic.Value(bool),

    fn init(self: *Worktree, id: u64, abs_path: []const u8) !void {
        self.* = .{
            .id = id,
            .chunks = .init(global.gpa),
            .entries = undefined,
            .abs_root = undefined,
            .root_name = undefined,
            .generation = 1,
            .last_generation = 0,
            .last_status = null,
            .next_entry_id = 0,
            .task_count = .init(0),
            .stopped = .init(false),
        };
        errdefer self.chunks.deinit();

        const chunks = self.chunks.allocator();

        self.abs_root = try chunks.dupe(u8, abs_path);
        self.root_name = try chunks.dupe(u8, std.fs.path.basename(self.abs_root));

        try self.entries.init(chunks);
    }

    fn deinit(self: *Worktree) void {
        self.chunks.deinit();
    }

    fn insert(
        self: *Worktree,
        path: []const u8,
        stat: File.Stat,
        hidden: bool,
        ignored: bool,
        state: State,
    ) !void {
        if (self.entries.get_mut(path)) |entry| {
            entry.stat = stat;
            entry.hidden = hidden;
            entry.ignored = ignored;
            entry.state = state;
            return;
        }

        const chunks = self.chunks.allocator();

        const owned = try chunks.dupe(u8, path);
        errdefer chunks.free(owned);

        _ = try self.entries.insert(chunks, owned, .{
            .id = self.next_entry_id,
            .path = owned,
            .hidden = hidden,
            .ignored = ignored,
            .state = state,
            .stat = stat,
        });
        self.next_entry_id += 1;
    }
};

const EntryNode = struct {
    next: ?*EntryNode = null,
    path: []const u8,
    stat: File.Stat,
    hidden: bool,
    ignored: bool,
    state: State,
};

const ScanDir = struct {
    path: []const u8,
    shared_fd: ?*SharedFd,
    ignore: ?*IgnoreNode,
};

const Task = struct {
    worktree: *Worktree,
    kind: union(enum) {
        scan_dir: ScanDir,
    },
    s_task: scheduler.Task,

    fn create(worktree: *Worktree, path: []const u8, ignore: ?*IgnoreNode) !*Task {
        const chunks = scanner.chunks.threadSafeAllocator();

        const task = try chunks.create(Task);
        errdefer chunks.destroy(task);

        task.* = .{
            .worktree = worktree,
            .kind = .{ .scan_dir = .{
                .path = try chunks.dupe(u8, path),
                .shared_fd = null,
                .ignore = ignore,
            } },
            .s_task = .{ .callback = taskCallback },
        };

        if (ignore) |node| node.acquire();

        return task;
    }

    fn destroy(self: *Task) void {
        const chunks = scanner.chunks.threadSafeAllocator();

        switch (self.kind) {
            .scan_dir => |dir| {
                if (dir.shared_fd) |fd| fd.release();
                if (dir.ignore) |node| node.release();
                chunks.free(dir.path);
            },
        }

        chunks.destroy(self);
    }
};

const IgnoreNode = struct {
    gi: GitIgnore,
    relative_offset: u32,
    refs: atomic.Value(u32),

    parent: ?*IgnoreNode,

    fn create(parent: ?*IgnoreNode, src: []const u8, relative_offset: u32) !*IgnoreNode {
        const chunks = scanner.chunks.threadSafeAllocator();

        const node = try chunks.create(IgnoreNode);
        errdefer chunks.destroy(node);

        node.* = .{
            .gi = try GitIgnore.parse(global.gpa, src),
            .relative_offset = relative_offset,
            .refs = .init(1),
            .parent = parent,
        };

        if (parent) |p| p.acquire();

        return node;
    }

    fn acquire(self: *IgnoreNode) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }

    fn release(self: *IgnoreNode) void {
        const chunks = scanner.chunks.threadSafeAllocator();

        var node: ?*IgnoreNode = self;
        while (node) |n| {
            const prev = n.refs.fetchSub(1, .acq_rel);
            assert(prev != 0);
            if (prev != 1) return;

            node = n.parent;
            n.gi.deinit();
            chunks.destroy(n);
        }
    }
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
        if (prev == 1) {
            self.dir.close(global.io);
            scanner.chunks.threadSafeAllocator().destroy(self);
        }
    }
};

pub const Mask = struct {
    size: bool = false,
    mtime: bool = false,
    atime: bool = false,
    ctime: bool = false,
    inode: bool = false,
    nlink: bool = false,
    /// Permission bits (mode & 0o7777).
    mode: bool = false,
};

pub const RawEntry = struct {
    path: []const u8,
    name: []const u8,
    meta: File.Stat,
};
