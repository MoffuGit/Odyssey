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

pub const session_name_max = profiler.session_name_max;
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
    profiler,
    session,
};

pub const Entity = struct {
    key: Key,
    kind: EntityKind,
    id: ?u64,
    next: ?*Entity = null,
    prev: ?*Entity = null,
    parent: ?*Entity = null,
    childrens: DoublyLinkedList(Entity) = .empty,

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

    pub fn link(self: *Entity, child: *Entity) void {
        child.parent = self;
        self.childrens.append(child);
    }

    pub fn unlink(self: *Entity) void {
        if (self.parent) |p| p.childrens.remove(self);
        self.parent = null;
    }

    pub fn remove(self: *Entity, entities: anytype) void {
        while (self.childrens.first) |child| child.remove(entities);

        self.unlink();
        _ = entities.remove(self.key);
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
