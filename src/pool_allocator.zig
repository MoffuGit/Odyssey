const std = @import("std");
const mem = std.mem;
const heap = std.heap;
const Allocator = mem.Allocator;
const Alignment = mem.Alignment;
const testing = std.testing;

pub fn PoolAllocator(comptime types: []const type) type {
    return struct {
        const Self = @This();

        pub const buckets: []const Bucket = resolveBuckets(types);

        child_arena: Allocator,
        free_lists: [buckets.len]?*Free,

        pub fn init(child_arena: Allocator) Self {
            return .{
                .child_arena = child_arena,
                .free_lists = @splat(null),
            };
        }

        pub fn allocator(self: *Self) Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = alloc,
                    .resize = resize,
                    .remap = remap,
                    .free = free,
                },
            };
        }

        pub fn bucketIndex(len: usize, alignment: Alignment) usize {
            inline for (buckets, 0..) |bucket, index| {
                if (len <= bucket.size and alignment.compare(.lte, bucket.alignment)) return index;
            }
            std.debug.panic("PoolAllocator: no bucket fits {d} bytes aligned to {d}", .{ len, alignment.toByteUnits() });
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const index = bucketIndex(len, alignment);

            if (self.free_lists[index]) |node| {
                self.free_lists[index] = node.next;
                return @ptrCast(node);
            }

            const bucket = buckets[index];
            return self.child_arena.rawAlloc(bucket.size, bucket.alignment, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const index = bucketIndex(memory.len, alignment);

            const node: *Free = @ptrCast(@alignCast(memory.ptr));
            node.* = .{ .next = self.free_lists[index] };
            self.free_lists[index] = node;
        }

        fn resize(_: *anyopaque, _: []u8, _: Alignment, _: usize, _: usize) bool {
            unreachable;
        }

        fn remap(_: *anyopaque, _: []u8, _: Alignment, _: usize, _: usize) ?[*]u8 {
            unreachable;
        }
    };
}

pub const Bucket = struct {
    size: usize,
    alignment: Alignment,
};

const Free = struct { next: ?*Free };

fn resolveBuckets(comptime types: []const type) []const Bucket {
    comptime {
        var buf: [types.len]Bucket = undefined;
        var len: usize = 0;

        outer: for (types) |T| {
            const alignment: Alignment = .max(.of(T), .of(Free));
            const size = alignment.forward(@max(@sizeOf(T), @sizeOf(Free)));

            for (buf[0..len]) |*bucket| {
                if (bucket.size == size) {
                    bucket.alignment = .max(bucket.alignment, alignment);
                    continue :outer;
                }
            }

            var i = len;
            while (i > 0 and buf[i - 1].size > size) : (i -= 1) buf[i] = buf[i - 1];
            buf[i] = .{ .size = size, .alignment = alignment };
            len += 1;
        }

        const resolved = buf[0..len].*;
        return &resolved;
    }
}

test "types with the same size share one bucket" {
    const A = struct { a: u64, b: u64 };
    const B = extern struct { bytes: [16]u8 };
    const C = struct { a: u32, b: u32, c: u32 };
    const Big = struct { a: [5]u64 };
    const Small = u8;

    const Pool = PoolAllocator(&.{ Big, A, Small, B, C, u16 });
    const expected = [_]Bucket{
        .{ .size = @sizeOf(Free), .alignment = .of(Free) },
        .{ .size = 16, .alignment = .of(u64) },
        .{ .size = 40, .alignment = .of(u64) },
    };
    try testing.expectEqualSlices(Bucket, &expected, Pool.buckets);
}

test "a shared bucket keeps the largest alignment" {
    const Wide = struct { a: u128 };
    const Pool = PoolAllocator(&.{ [2]u64, Wide });
    try testing.expectEqual(@as(usize, 1), Pool.buckets.len);
    try testing.expectEqual(Alignment.of(u128), Pool.buckets[0].alignment);

    var arena: heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pool: Pool = .init(arena.allocator());
    const a = pool.allocator();

    const pair = try a.create([2]u64);
    a.destroy(pair);
    const wide = try a.create(Wide);
    try testing.expectEqual(@intFromPtr(pair), @intFromPtr(wide));
    try testing.expect(@intFromPtr(wide) % @alignOf(u128) == 0);
}

test "freed blocks are reused by any type of the same size" {
    const A = struct { a: u64, b: u64 };
    const B = struct { a: u32, b: u32, c: u32 };
    const Pool = PoolAllocator(&.{ A, B });

    var arena: heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pool: Pool = .init(arena.allocator());
    const a = pool.allocator();

    const x = try a.create(A);
    const y = try a.create(A);
    a.destroy(x);
    a.destroy(y);

    try testing.expectEqual(@intFromPtr(y), @intFromPtr(try a.create(B)));
    try testing.expectEqual(@intFromPtr(x), @intFromPtr(try a.create(A)));
    try testing.expect(@intFromPtr(try a.create(A)) != @intFromPtr(x));
}

test "buckets keep separate free lists" {
    const Pool = PoolAllocator(&.{ [2]u64, [8]u64 });

    var arena: heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pool: Pool = .init(arena.allocator());
    const a = pool.allocator();

    const small = try a.create([2]u64);
    a.destroy(small);

    const big = try a.create([8]u64);
    try testing.expect(@intFromPtr(big) != @intFromPtr(small));
    try testing.expectEqual(@intFromPtr(small), @intFromPtr(try a.create([2]u64)));
}

test "slices go to the smallest bucket that fits them" {
    const Pool = PoolAllocator(&.{ [2]u64, [8]u64 });

    var arena: heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pool: Pool = .init(arena.allocator());
    const a = pool.allocator();

    try testing.expectEqual(@as(usize, 1), Pool.bucketIndex(17, .@"8"));
    const bytes = try a.alloc(u8, 17);
    a.free(bytes);
    try testing.expectEqual(@intFromPtr(bytes.ptr), @intFromPtr(try a.create([8]u64)));
}
