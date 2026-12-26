const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;
const mem = std.mem;

const ChunkAllocator = @import("chunk_allocator.zig");
const datastruct = @import("datastruct.zig");
const DoublyLinkedList = datastruct.DoublyLinkedList;
const SinglyLinkedList = datastruct.SinglyLinkedList;
const HashTable = datastruct.HashTable;
const global = @import("global.zig");

const DELIMITER: u8 = '.';

var config: *Configuration = undefined;

pub const Configuration = struct {
    chunks: ChunkAllocator,
    cache: HashTable(u64, Cached, Property.Context),
    root: *Property,
    generation: u64,
};

const Cached = struct {
    next: ?*Cached = null,
    prev: ?*Cached = null,
};

pub fn init() !void {
    {
        var chunks: ChunkAllocator = .init(global.gpa);
        errdefer chunks.deinit();

        config = try chunks.allocator().create(Configuration);
        config.* = .{
            .cache = undefined,
            .generation = 0,
            .chunks = chunks,
            .root = undefined,
        };
    }

    errdefer config.chunks.deinit();

    try config.cache.init(1024, .{}, global.gpa);
    errdefer config.cache.deinit(global.gpa);

    config.root = try create("root");
}

pub fn deinit() void {
    config.cache.deinit(global.gpa);
    config.chunks.deinit();
    config = undefined;
}

pub fn root() *Property {
    return config.root;
}

pub fn create(str: []const u8) !*Property {
    const chunks = config.chunks.allocator();
    const property = try chunks.create(Property);

    property.* = .{
        .str = try chunks.dupe(u8, str),
        .id = config.generation,
    };

    config.generation += 1;
    config.cache.insert(property.id, &property.cached);

    return property;
}

pub fn insert(parent: *Property, str: []const u8) !*Property {
    const property = try create(str);

    parent.childrens.append(property);
    property.parent = parent;

    return property;
}

pub fn get(id: u64) ?*Property {
    const cached: *Property = @fieldParentPtr("cached", config.cache.get(id) orelse return null);
    return cached;
}

pub fn list(parent: *Property, key: []const u8, arena: Allocator) !SinglyLinkedList(PropertyNode) {
    var childs: SinglyLinkedList(PropertyNode) = .empty;

    var iter = parent.childrens.iterator();
    while (iter.next()) |child| {
        if (mem.eql(u8, child.str, key)) {
            const node = try arena.create(PropertyNode);
            node.* = .{ .property = child };
            childs.append(node);
        }
    }

    return childs;
}

pub fn prune(property: *Property) void {
    var iter = property.childrens.iterator();
    while (iter.next()) |p| {
        config.remove(p);
    }
}

pub fn replace(proterty: *Property, str: []const u8) !void {
    const chunks = config.chunks.allocator();
    const dupe = try chunks.dupe(u8, str);
    chunks.free(proterty.str);

    proterty.str = dupe;
}

pub fn remove(property: *Property) void {
    const chunks = config.chunks.allocator();

    if (property.parent) |p| {
        p.childrens.remove(property);
    }

    var iter = property.childrens.iterator();
    while (iter.next()) |p| {
        remove(p);
    }

    _ = config.cache.remove(property.id) orelse unreachable;
    chunks.free(property.str);
    chunks.destroy(property);
}

fn parseKeys(comptime str: []const u8) [countKeys(str)][]const u8 {
    var result: [countKeys(str)][]const u8 = undefined;
    var iter = std.mem.splitScalar(u8, str, DELIMITER);

    var i: usize = 0;
    while (iter.next()) |key| : (i += 1) {
        result[i] = key;
    }

    return result;
}

fn countKeys(comptime str: []const u8) usize {
    var iter = std.mem.splitScalar(u8, str, DELIMITER);
    var count: usize = 0;

    while (iter.next()) |_| {
        count += 1;
    }

    return count;
}

pub fn find(comptime str: []const u8) ?*Property {
    const keys = parseKeys(str);
    var current: *Property = config.root;

    inline for (keys) |key| {
        var found: ?*Property = null;

        var iter = current.childrens.iterator();
        while (iter.next()) |child| {
            if (mem.eql(u8, child.str, key)) {
                found = child;
                break;
            }
        }

        current = found orelse return null;
    }

    return current;
}

pub const PropertyNode = struct {
    property: *Property,
    next: ?*PropertyNode = null,
};

pub const Property = struct {
    next: ?*Property = null,
    prev: ?*Property = null,
    parent: ?*Property = null,
    cached: Cached = .{},
    childrens: DoublyLinkedList(Property) = .empty,

    str: []u8,
    id: u64,

    pub fn first(self: *Property) ?*Property {
        return self.childrens.first;
    }

    pub fn get(self: *Property, str: []const u8) ?*Property {
        var iter = self.childrens.iterator();
        while (iter.next()) |p| {
            if (std.mem.eql(u8, p.str, str)) {
                return p;
            }
        }
        return null;
    }

    pub fn into(self: *@This(), comptime T: type) ?T {
        return switch (@typeInfo(T)) {
            .int => std.fmt.parseInt(T, self.str, 10) catch null,
            else => null,
        };
    }

    pub fn nextPre(self: *Property) ?*Property {
        if (self.childrens.first) |child| return child;

        var ancestor = self;
        while (true) {
            if (ancestor.next) |sibling| return sibling;
            ancestor = ancestor.parent orelse return null;
        }
    }

    pub const Context = struct {
        pub fn hash(_: @This(), k: u64) u64 {
            return k;
        }
        pub fn eql(_: @This(), k: u64, cached: *Cached) bool {
            const property: *Property = @fieldParentPtr("cached", cached);
            return k == property.id;
        }
    };
};

test "Config tree" {
    try init();
    defer deinit();

    const first = try insert(config.root, "first");
    _ = try insert(first, "100");

    const second = try insert(config.root, "second");
    const third = try insert(second, "third");

    try testing.expectEqual(2, config.root.childrens.len());

    try testing.expectEqual(first, config.root.get("first"));
    try testing.expectEqual(second, config.root.get("second"));
    try testing.expectEqual(third, find("second.third"));

    try testing.expectEqual(100, first.first().?.into(u8));
}
