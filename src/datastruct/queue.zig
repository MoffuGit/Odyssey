const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const atomic = std.atomic;
const math = std.math;
const Io = std.Io;

pub fn Spsc(T: type) type {
    return struct {
        const Padding = (atomic.cache_line - 1) / @sizeOf(T) + 1;

        mask: u16,
        len: u16,
        slots: []T,
        producer: atomic.Value(u16) align(atomic.cache_line),
        cache_consumer: u16,

        consumer: atomic.Value(u16) align(atomic.cache_line),
        cache_producer: u16,

        pub fn init(cap: u16, allocator: Allocator) !@This() {
            assert(@sizeOf(T) > 0);

            const _capacity = try math.ceilPowerOfTwo(u16, cap);
            const mask: u16 = @intCast(_capacity - 1);

            const slots = try allocator.alloc(T, _capacity + 2 * Padding);

            return .{
                .len = _capacity,
                .mask = mask,
                .slots = slots,
                .consumer = .init(0),
                .cache_consumer = 0,
                .producer = .init(0),
                .cache_producer = 0,
            };
        }

        pub fn deinit(self: *@This(), allocator: Allocator) void {
            allocator.free(self.slots);
        }

        pub fn capacity(self: *const @This()) u16 {
            return self.len;
        }

        pub fn push(self: *@This(), value: T) void {
            const write = self.producer.load(.monotonic);
            while (write -% self.cache_consumer == self.len) {
                self.cache_consumer = self.consumer.load(.acquire);
                atomic.spinLoopHint();
            }
            self.slot(write).* = value;
            self.producer.store(write +% 1, .release);
        }

        pub fn tryPush(self: *@This(), value: T) bool {
            const write = self.producer.load(.monotonic);
            if (write -% self.cache_consumer == self.len) {
                self.cache_consumer = self.consumer.load(.acquire);
                if (write -% self.cache_consumer == self.len) return false;
            }
            self.slot(write).* = value;
            self.producer.store(write +% 1, .release);
            return true;
        }

        pub fn tryPushMany(self: *@This(), values: []const T) usize {
            const write = self.producer.load(.monotonic);

            var free = self.len - (write -% self.cache_consumer);
            if (free < values.len) {
                self.cache_consumer = self.consumer.load(.acquire);
                free = self.len - (write -% self.cache_consumer);
            }

            const count = @min(free, values.len);
            if (count == 0) return 0;

            const index = write & self.mask;
            const first = @min(count, self.len - index);

            @memcpy(self.slots[Padding + index ..][0..first], values[0..first]);
            if (first < count) {
                @memcpy(self.slots[Padding..][0 .. count - first], values[first..count]);
            }

            self.producer.store(write +% @as(u16, @intCast(count)), .release);
            return count;
        }

        pub fn pushMany(self: *@This(), values: []const T) void {
            var pushed: usize = 0;
            while (pushed < values.len) {
                const count = self.tryPushMany(values[pushed..]);
                if (count == 0) atomic.spinLoopHint();
                pushed += count;
            }
        }

        pub fn front(self: *@This()) ?*T {
            const read = self.consumer.load(.monotonic);

            if (read == self.cache_producer) {
                self.cache_producer = self.producer.load(.acquire);
                if (read == self.cache_producer) return null;
            }

            return self.slot(read);
        }

        pub fn popOne(self: *@This()) void {
            const read = self.consumer.load(.monotonic);
            if (self.producer.load(.acquire) == read) unreachable;
            self.consumer.store(read +% 1, .release);
        }

        pub fn pop(self: *@This(), buffer: []T) usize {
            if (buffer.len == 0) return 0;

            const read = self.consumer.load(.monotonic);

            if (read == self.cache_producer) {
                self.cache_producer = self.producer.load(.acquire);
                if (read == self.cache_producer) return 0;
            }

            const available = self.cache_producer -% read;
            const count = @min(buffer.len, available);

            const index = read & self.mask;
            const first = @min(count, self.len - index);

            @memcpy(
                buffer[0..first],
                self.slots[Padding + index ..][0..first],
            );

            if (first < count) {
                @memcpy(
                    buffer[first..count],
                    self.slots[Padding..][0 .. count - first],
                );
            }

            self.consumer.store(read +% @as(u16, @intCast(count)), .release);
            return count;
        }

        fn slot(self: *@This(), index: u16) *T {
            return &self.slots[(index & self.mask) + Padding];
        }
    };
}

pub fn Mpsc(comptime T: type) type {
    return struct {
        const Self = @This();

        const Slot = struct {
            spsc: Spsc(T),
            claimed: std.atomic.Value(bool),
        };

        pub const Producer = struct {
            slot: ?*Slot,

            pub fn push(self: *const Producer, value: T) void {
                const slot = self.slot orelse @panic("Producer Unregistered");
                return slot.spsc.push(value);
            }

            pub fn tryPush(self: *const Producer, value: T) bool {
                const slot = self.slot orelse @panic("Producer Unregistered");
                return slot.spsc.tryPush(value);
            }

            pub fn tryPushMany(self: *const Producer, values: []const T) usize {
                const slot = self.slot orelse @panic("Producer Unregistered");
                return slot.spsc.tryPushMany(values);
            }

            pub fn pushMany(self: *const Producer, values: []const T) void {
                const slot = self.slot orelse @panic("Producer Unregistered");
                return slot.spsc.pushMany(values);
            }

            pub fn unregister(self: *Producer) void {
                const slot = self.slot orelse @panic("Producer Unregistered");
                self.slot = null;
                if (!slot.claimed.swap(false, .release)) unreachable;
            }
        };

        slots: []Slot,
        next_channel: usize = 0,

        pub fn init(
            producers: usize,
            buffer_size: u16,
            allocator: Allocator,
        ) !Self {
            const slots = try allocator.alloc(Slot, producers);
            errdefer allocator.free(slots);

            var initialized: usize = 0;
            errdefer for (slots[0..initialized]) |*slot| {
                slot.spsc.deinit(allocator);
            };

            for (slots) |*slot| {
                slot.* = .{
                    .spsc = try .init(buffer_size, allocator),
                    .claimed = .init(false),
                };
                initialized += 1;
            }

            return .{ .slots = slots };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            for (self.slots) |*slot| {
                slot.spsc.deinit(allocator);
            }
            allocator.free(self.slots);
            self.* = undefined;
        }

        pub fn register(self: *Self) ?Producer {
            for (self.slots) |*slot| {
                if (slot.claimed.cmpxchgStrong(
                    false,
                    true,
                    .acquire,
                    .monotonic,
                ) == null) return .{ .slot = slot };
            }
            return null;
        }

        pub fn popOne(self: *Self) ?T {
            if (self.slots.len == 0) return null;

            for (0..self.slots.len) |offset| {
                const index = (self.next_channel + offset) % self.slots.len;
                const slot = &self.slots[index];
                if (slot.spsc.front()) |value| {
                    defer slot.spsc.popOne();
                    self.next_channel = (index + 1) % self.slots.len;
                    return value.*;
                }
            }
            return null;
        }

        pub fn pop(self: *Self, buffer: []T) usize {
            var count: usize = 0;

            for (0..self.slots.len) |offset| {
                if (count == buffer.len) break;

                const index = (self.next_channel + offset) % self.slots.len;
                const read = self.slots[index].spsc.pop(buffer[count..]);
                if (read > 0) self.next_channel = (index + 1) % self.slots.len;
                count += read;
            }

            return count;
        }
    };
}

test "Ring buffer pads both ends of its slots allocation" {
    const Queue = Spsc(u64);
    var queue = try Queue.init(10, testing.allocator);
    defer queue.deinit(testing.allocator);

    try testing.expectEqual(@as(u16, 16), queue.capacity());
    try testing.expectEqual(@as(usize, 16 + 2 * Queue.Padding), queue.slots.len);
    try testing.expectEqual(&queue.slots[Queue.Padding], queue.slot(0));
    try testing.expectEqual(&queue.slots[Queue.Padding + 15], queue.slot(15));

    for (0..queue.len) |b| {
        queue.push(b);
    }

    try testing.expectEqual(false, queue.tryPush(11));

    for (0..queue.len) |b| {
        const expected: u64 = @intCast(b);
        try testing.expectEqual(queue.front().?.*, expected);
        queue.popOne();
    }
}

test "SPSC pushes many values across the end of the ring" {
    var queue = try Spsc(u32).init(4, testing.allocator);
    defer queue.deinit(testing.allocator);

    queue.pushMany(&.{ 1, 2, 3 });

    var buffer: [8]u32 = undefined;
    try testing.expectEqual(2, queue.pop(buffer[0..2]));

    try testing.expectEqual(3, queue.tryPushMany(&.{ 4, 5, 6, 7, 8 }));
    try testing.expectEqual(0, queue.tryPushMany(&.{9}));

    var len: usize = 0;
    while (true) {
        const count = queue.pop(buffer[len..]);
        if (count == 0) break;
        len += count;
    }
    try testing.expectEqualSlices(u32, &.{ 3, 4, 5, 6 }, buffer[0..len]);
}

test "MPSC basic" {
    const Channel = Mpsc(u32);
    const values_per_producer = 100;
    const producer_count = 2;
    const total_values = values_per_producer * producer_count;

    const ProducerContext = struct {
        channel: *Channel,
        first_value: u32,

        fn run(context: *@This()) void {
            var producer = context.channel.register().?;
            defer producer.unregister();

            for (0..values_per_producer) |offset| {
                const value = context.first_value + @as(u32, @intCast(offset));
                while (!producer.tryPush(value)) std.Thread.yield() catch {};
            }
        }
    };

    var channel = try Channel.init(producer_count, 7, testing.allocator);
    defer channel.deinit(testing.allocator);

    var contexts: [producer_count]ProducerContext = .{
        .{ .channel = &channel, .first_value = 0 },
        .{ .channel = &channel, .first_value = values_per_producer },
    };
    var threads: [producer_count]std.Thread = undefined;
    for (&threads, &contexts) |*thread, *context| {
        thread.* = try std.Thread.spawn(.{}, ProducerContext.run, .{context});
    }

    var seen: [total_values]bool = @splat(false);
    var received: usize = 0;
    while (received < total_values) {
        if (channel.popOne()) |value| {
            try testing.expect(!seen[value]);
            seen[value] = true;
            received += 1;
        } else {
            std.Thread.yield() catch {};
        }
    }

    for (threads) |thread| thread.join();
    for (seen) |was_seen| try testing.expect(was_seen);
}

test "MPSC batch pop drains every producer" {
    const Channel = Mpsc(u32);

    var channel = try Channel.init(3, 4, testing.allocator);
    defer channel.deinit(testing.allocator);

    var producers: [3]Channel.Producer = undefined;
    for (&producers, 0..) |*producer, i| {
        producer.* = channel.register().?;
        const base: u32 = @intCast(i * 10);
        producer.pushMany(&.{ base, base + 1, base + 2 });
    }
    try testing.expect(channel.register() == null);

    var buffer: [4]u32 = undefined;
    var seen: [30]bool = @splat(false);
    var received: usize = 0;
    while (true) {
        const count = channel.pop(&buffer);
        if (count == 0) break;
        for (buffer[0..count]) |value| {
            try testing.expect(!seen[value]);
            seen[value] = true;
        }
        received += count;
    }

    try testing.expectEqual(9, received);
    for (0..3) |i| for (0..3) |n| try testing.expect(seen[i * 10 + n]);
}
