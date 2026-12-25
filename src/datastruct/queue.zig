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
        event: Io.Event,
        cache_consumer: u16,

        consumer: atomic.Value(u16) align(atomic.cache_line),
        cache_producer: u16,

        closed: atomic.Value(bool),

        pub fn init(cap: u16, allocator: Allocator) !@This() {
            assert(@sizeOf(T) > 0);

            const _capacity = try math.ceilPowerOfTwo(u16, cap);
            const mask: u16 = @intCast(_capacity - 1);

            const slots = try allocator.alloc(T, _capacity + 2 * Padding);

            return .{
                .closed = .init(false),
                .event = .unset,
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

        pub fn close(self: *@This(), io: Io) void {
            self.closed.store(true, .monotonic);
            self.event.set(io);
        }

        pub fn capacity(self: *const @This()) u16 {
            return self.len;
        }

        pub fn tryPush(self: *@This(), values: []const T) bool {
            assert(values.len <= self.len);

            if (self.closed.load(.monotonic)) return false;

            const write = self.producer.load(.monotonic);

            var free = self.len - (write -% self.cache_consumer);
            if (free < values.len) {
                self.cache_consumer = self.consumer.load(.acquire);
                free = self.len - (write -% self.cache_consumer);
            }

            if (free < values.len) return false;
            const index = write & self.mask;
            const first = @min(values.len, self.len - index);

            @memcpy(self.slots[Padding + index ..][0..first], values[0..first]);
            if (first < values.len) {
                @memcpy(self.slots[Padding..][0 .. values.len - first], values[first..values.len]);
            }

            self.producer.store(write +% @as(u16, @intCast(values.len)), .release);

            return true;
        }

        pub fn push(self: *@This(), buffer: []const T, io: Io) !void {
            while (true) {
                if (self.closed.load(.monotonic)) return error.Closed;

                if (self.tryPush(buffer)) break;
                self.event.waitUncancelable(io);
                self.event.reset();
            }
        }

        pub fn popAlloc(self: *@This(), allocator: Allocator, io: Io) ![]T {
            if (self.closed.load(.monotonic)) return error.Closed;

            const read = self.consumer.load(.monotonic);

            if (read == self.cache_producer) {
                self.cache_producer = self.producer.load(.acquire);
                if (read == self.cache_producer) return error.Empty;
            }

            const available = self.cache_producer -% read;
            const buffer = try allocator.alloc(T, available);

            const index = read & self.mask;
            const first = @min(available, self.len - index);

            @memcpy(
                buffer[0..first],
                self.slots[Padding + index ..][0..first],
            );

            if (first < available) {
                @memcpy(
                    buffer[first..available],
                    self.slots[Padding..][0 .. available - first],
                );
            }

            self.consumer.store(read +% @as(u16, @intCast(available)), .release);

            self.event.set(io);

            return buffer;
        }

        pub fn pop(self: *@This(), buffer: []T, io: Io) ![]T {
            var fixed: std.heap.FixedBufferAllocator = .init(std.mem.sliceAsBytes(buffer));
            return self.popAlloc(fixed.allocator(), io);
        }
    };
}

test "Basic spsc" {
    const io = testing.io;
    const gpa = testing.allocator;

    var queue = try Spsc(u32).init(4, gpa);
    defer queue.deinit(gpa);

    try queue.push(&.{ 1, 2, 3 }, io);

    {
        const readed = try queue.popAlloc(gpa, io);
        defer gpa.free(readed);

        try testing.expectEqual(3, readed.len);
    }

    try queue.push(&.{ 4, 5, 6, 7 }, io);

    const readed = try queue.popAlloc(gpa, io);
    defer gpa.free(readed);

    try testing.expectEqual(4, readed.len);
    try testing.expectEqualSlices(u32, &.{ 4, 5, 6, 7 }, readed);
}

// pub fn Mpsc(comptime T: type) type {
//     return struct {
//         const Self = @This();
//
//         const Slot = struct {
//             spsc: Spsc(T),
//             claimed: std.atomic.Value(bool),
//         };
//
//         pub const Producer = struct {
//             slot: ?*Slot,
//
//             pub fn push(self: *const Producer, value: T) void {
//                 const slot = self.slot orelse @panic("Producer Unregistered");
//                 return slot.spsc.push(value);
//             }
//
//             pub fn tryPush(self: *const Producer, value: T) bool {
//                 const slot = self.slot orelse @panic("Producer Unregistered");
//                 return slot.spsc.tryPush(value);
//             }
//
//             pub fn tryPushMany(self: *const Producer, values: []const T) usize {
//                 const slot = self.slot orelse @panic("Producer Unregistered");
//                 return slot.spsc.tryPushMany(values);
//             }
//
//             pub fn pushMany(self: *const Producer, values: []const T) void {
//                 const slot = self.slot orelse @panic("Producer Unregistered");
//                 return slot.spsc.pushMany(values);
//             }
//
//             pub fn unregister(self: *Producer) void {
//                 const slot = self.slot orelse @panic("Producer Unregistered");
//                 self.slot = null;
//                 if (!slot.claimed.swap(false, .release)) unreachable;
//             }
//         };
//
//         slots: []Slot,
//         next_channel: usize = 0,
//
//         pub fn init(
//             producers: usize,
//             buffer_size: u16,
//             allocator: Allocator,
//         ) !Self {
//             const slots = try allocator.alloc(Slot, producers);
//             errdefer allocator.free(slots);
//
//             var initialized: usize = 0;
//             errdefer for (slots[0..initialized]) |*slot| {
//                 slot.spsc.deinit(allocator);
//             };
//
//             for (slots) |*slot| {
//                 slot.* = .{
//                     .spsc = try .init(buffer_size, allocator),
//                     .claimed = .init(false),
//                 };
//                 initialized += 1;
//             }
//
//             return .{ .slots = slots };
//         }
//
//         pub fn deinit(self: *Self, allocator: Allocator) void {
//             for (self.slots) |*slot| {
//                 slot.spsc.deinit(allocator);
//             }
//             allocator.free(self.slots);
//             self.* = undefined;
//         }
//
//         pub fn register(self: *Self) ?Producer {
//             for (self.slots) |*slot| {
//                 if (slot.claimed.cmpxchgStrong(
//                     false,
//                     true,
//                     .acquire,
//                     .monotonic,
//                 ) == null) return .{ .slot = slot };
//             }
//             return null;
//         }
//
//         pub fn popOne(self: *Self) ?T {
//             if (self.slots.len == 0) return null;
//
//             for (0..self.slots.len) |offset| {
//                 const index = (self.next_channel + offset) % self.slots.len;
//                 const slot = &self.slots[index];
//                 if (slot.spsc.front()) |value| {
//                     defer slot.spsc.popOne();
//                     self.next_channel = (index + 1) % self.slots.len;
//                     return value.*;
//                 }
//             }
//             return null;
//         }
//
//         pub fn pop(self: *Self, buffer: []T) usize {
//             var count: usize = 0;
//
//             for (0..self.slots.len) |offset| {
//                 if (count == buffer.len) break;
//
//                 const index = (self.next_channel + offset) % self.slots.len;
//                 const read = self.slots[index].spsc.pop(buffer[count..]);
//                 if (read > 0) self.next_channel = (index + 1) % self.slots.len;
//                 count += read;
//             }
//
//             return count;
//         }
//     };
// }
// test "MPSC basic" {
//     const Channel = Mpsc(u32);
//     const values_per_producer = 100;
//     const producer_count = 2;
//     const total_values = values_per_producer * producer_count;
//
//     const ProducerContext = struct {
//         channel: *Channel,
//         first_value: u32,
//
//         fn run(context: *@This()) void {
//             var producer = context.channel.register().?;
//             defer producer.unregister();
//
//             for (0..values_per_producer) |offset| {
//                 const value = context.first_value + @as(u32, @intCast(offset));
//                 while (!producer.tryPush(value)) std.Thread.yield() catch {};
//             }
//         }
//     };
//
//     var channel = try Channel.init(producer_count, 7, testing.allocator);
//     defer channel.deinit(testing.allocator);
//
//     var contexts: [producer_count]ProducerContext = .{
//         .{ .channel = &channel, .first_value = 0 },
//         .{ .channel = &channel, .first_value = values_per_producer },
//     };
//     var threads: [producer_count]std.Thread = undefined;
//     for (&threads, &contexts) |*thread, *context| {
//         thread.* = try std.Thread.spawn(.{}, ProducerContext.run, .{context});
//     }
//
//     var seen: [total_values]bool = @splat(false);
//     var received: usize = 0;
//     while (received < total_values) {
//         if (channel.popOne()) |value| {
//             try testing.expect(!seen[value]);
//             seen[value] = true;
//             received += 1;
//         } else {
//             std.Thread.yield() catch {};
//         }
//     }
//
//     for (threads) |thread| thread.join();
//     for (seen) |was_seen| try testing.expect(was_seen);
// }
//
// test "MPSC batch pop drains every producer" {
//     const Channel = Mpsc(u32);
//
//     var channel = try Channel.init(3, 4, testing.allocator);
//     defer channel.deinit(testing.allocator);
//
//     var producers: [3]Channel.Producer = undefined;
//     for (&producers, 0..) |*producer, i| {
//         producer.* = channel.register().?;
//         const base: u32 = @intCast(i * 10);
//         producer.pushMany(&.{ base, base + 1, base + 2 });
//     }
//     try testing.expect(channel.register() == null);
//
//     var buffer: [4]u32 = undefined;
//     var seen: [30]bool = @splat(false);
//     var received: usize = 0;
//     while (true) {
//         const count = channel.pop(&buffer);
//         if (count == 0) break;
//         for (buffer[0..count]) |value| {
//             try testing.expect(!seen[value]);
//             seen[value] = true;
//         }
//         received += count;
//     }
//
//     try testing.expectEqual(9, received);
//     for (0..3) |i| for (0..3) |n| try testing.expect(seen[i * 10 + n]);
// }
