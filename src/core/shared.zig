const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const datastruct = @import("../datastruct.zig");
const Key = datastruct.slotmap.Key;
const DoublyLinkedList = datastruct.DoublyLinkedList;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const net = @import("../io.zig").net;
const profiler = @import("../profiler.zig");
const scanner = @import("../scanner.zig");

const prof = @import("prof").shared;

pub const session_name_max = prof.session_name_max;
pub const SessionStatus = profiler.Status;
pub const WorktreeStatus = scanner.Status;

pub const Message = union(enum) {
    echo: u64,
    open_worktree: []const u8,
    close_worktree: u64,
    start_profiler: net.IpAddress,
    stop_profiler,
};

const EntityNode = struct {
    next: ?*EntityNode = null,
    entity: *Entity,
};

pub const Event = union(enum) {
    echo: u64,
    session_added: Added,
    session_updated: struct {
        session: u64,
        name: []const u8,
        status: SessionStatus,
    },
    session_removed: u64,
    worktree_added: Added,
    worktree_updated: struct {
        id: u64,
        generation: u64,
        status: WorktreeStatus,
    },
    worktree_removed: u64,

    pub const Added = struct {
        id: u64,
        key: ?Key = null,
    };
};

pub const EntityKind = enum {
    root,
    worktree,
    profiler_session,
};

pub const Entity = struct {
    key: Key,
    kind: EntityKind,
    id: ?u64,
    next: ?*Entity = null,
    prev: ?*Entity = null,
    parent: ?*Entity = null,
    childrens: DoublyLinkedList(Entity) = .empty,

    pub fn session(self: *const Entity) u64 {
        assert(self.kind == .profiler_session);
        return self.id.?;
    }

    pub fn worktree(self: *const Entity) u64 {
        assert(self.kind == .worktree);
        return self.id.?;
    }

    pub fn childFromId(self: *Entity, kind: EntityKind, id: u64) ?*Entity {
        var iter = self.childrens.iterator();
        while (iter.next()) |child| {
            if (child.kind != kind) continue;
            if (child.id == id) return child;
        }

        return null;
    }

    pub fn childFromKind(self: *Entity, kind: EntityKind) ?*Entity {
        var iter = self.childrens.iterator();
        while (iter.next()) |child| {
            if (child.kind == kind) return child;
        }

        return null;
    }

    pub fn childsFromKind(self: *Entity, kind: EntityKind, arena: Allocator) !SinglyLinkedList(EntityNode) {
        var childs: SinglyLinkedList(EntityNode) = .empty;

        var iter = self.childrens.iterator();
        while (iter.next()) |child| {
            if (child.kind == kind) {
                const node = try arena.create(EntityNode);
                node.* = .{ .entity = child };
                childs.append(node);
            }
        }

        return childs;
    }

    pub fn link(self: *Entity, child: *Entity) void {
        child.parent = self;
        self.childrens.append(child);
    }

    pub fn unlink(self: *Entity) void {
        if (self.parent) |p| p.childrens.remove(self);
        self.parent = null;
    }
};

pub const Context = struct {
    pub fn hash(_: Context, id: u64) u64 {
        return id;
    }

    pub fn eql(_: Context, id: u64, value: anytype) bool {
        return id == value.id;
    }
};
