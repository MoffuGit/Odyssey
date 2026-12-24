const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const math = std.math;
const testing = std.testing;

const global = @import("global.zig");

const log = std.log.scoped(.serde);

pub fn encodedSize(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool => 1,
        .float => switch (T) {
            f32 => 4,
            f64 => 8,
            else => unreachable,
        },
        .int => if (T == usize) 8 else @divExact(@bitSizeOf(math.ByteAlignedInt(T)), 8),
        .array => |array| array.len * encodedSize(array.child),
        .@"struct" => |@"struct"| size: {
            var size: usize = 0;
            for (@"struct".field_types) |F| size += encodedSize(F);
            break :size size;
        },
        .@"enum" => |@"enum"| encodedSize(if (@"enum".tag_type == usize) u64 else @"enum".tag_type),
        .optional => |optional| 1 + encodedSize(optional.child),
        else => @compileError(@typeName(T) ++ " has no fixed encoded size"),
    };
}

pub const SerializeError = Io.Writer.Error;

pub const DeserializeError = Io.Reader.Error || Allocator.Error || error{UnexpectedData};

pub fn serializeBuffer(buffer: []u8, comptime T: type, value: T) SerializeError!usize {
    var writer: Io.Writer = .fixed(buffer);
    try serialize(&writer, T, value);
    return writer.end;
}

pub fn serialize(writer: *Io.Writer, comptime T: type, value: T) SerializeError!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try writer.writeByte(@intFromBool(value)),
        .float => {
            switch (T) {
                f32 => try writer.writeInt(u32, @bitCast(value), .little),
                f64 => try writer.writeInt(u64, @bitCast(value), .little),
                else => unreachable,
            }
        },
        .int => {
            if (T == usize) {
                try writer.writeInt(u64, value, .little);
            } else {
                try writer.writeInt(math.ByteAlignedInt(T), value, .little);
            }
        },
        .pointer => |ptr| {
            if (ptr.sentinel() != null) @compileError("Sentinels are not supported");

            switch (ptr.size) {
                .one => try serialize(writer, ptr.child, value.*),
                .slice => {
                    try writer.writeInt(u64, value.len, .little);
                    if (ptr.child == u8) {
                        try writer.writeAll(value);
                    } else {
                        for (value) |item| {
                            try serialize(writer, ptr.child, item);
                        }
                    }
                },
                else => unreachable,
            }
        },
        .array => |array| {
            if (array.sentinel() != null) @compileError("Sentinels are not supported");

            if (array.child == u8) {
                try writer.writeAll(&value);
            } else {
                for (value) |item| {
                    try serialize(writer, array.child, item);
                }
            }
        },
        .@"struct" => |@"struct"| {
            inline for (@"struct".field_names, @"struct".field_types) |name, F| {
                try serialize(writer, F, @field(value, name));
            }
        },
        .@"enum" => |@"enum"| {
            const Tag = if (@"enum".tag_type == usize) u64 else @"enum".tag_type;
            try writer.writeInt(math.ByteAlignedInt(Tag), @backingInt(value), .little);
        },
        .optional => |optional| {
            if (value) |v| {
                try writer.writeByte(1);
                try serialize(writer, optional.child, v);
            } else {
                try writer.writeByte(0);
            }
        },
        .@"union" => |@"union"| {
            const Tag = @"union".tag_type orelse unreachable;

            const active_tag = std.meta.activeTag(value);

            try serialize(writer, Tag, active_tag);

            inline for (@"union".field_names, @"union".field_types) |name, F| {
                if (@field(Tag, name) == active_tag) {
                    try serialize(writer, F, @field(value, name));
                }
            }
        },
        else => unreachable,
    }
}

pub fn deserializeBuffer(buffer: []u8, comptime T: type, target: *T, allocator: Allocator) DeserializeError!usize {
    var reader: Io.Reader = .fixed(buffer);
    try deserialize(&reader, T, target, allocator);
    return reader.end;
}

pub fn deserialize(reader: *Io.Reader, comptime T: type, target: *T, allocator: Allocator) DeserializeError!void {
    switch (@typeInfo(T)) {
        .void => target.* = {},
        .bool => target.* = (try reader.takeByte()) != 0,
        .float => {
            target.* = @bitCast(switch (T) {
                f32 => try reader.takeInt(u32, .little),
                f64 => try reader.takeInt(u64, .little),
                else => unreachable,
            });
        },

        .int => {
            target.* = if (T == usize)
                std.math.cast(usize, try reader.takeInt(u64, .little)) orelse return error.UnexpectedData
            else
                @truncate(try reader.takeInt(math.ByteAlignedInt(T), .little));
        },
        .pointer => |ptr| {
            if (ptr.sentinel() != null) @compileError("Sentinels are not supported");

            switch (ptr.size) {
                .one => {
                    const pointer = try allocator.create(ptr.child);
                    errdefer allocator.destroy(pointer);

                    try deserialize(reader, ptr.child, pointer, allocator);

                    target.* = pointer;
                },
                .slice => {
                    const length = std.math.cast(usize, try reader.takeInt(u64, .little)) orelse return error.UnexpectedData;

                    const slice = try allocator.alloc(ptr.child, length);
                    errdefer allocator.free(slice);

                    if (ptr.child == u8) {
                        try reader.readSliceAll(slice);
                    } else {
                        for (slice) |*item| {
                            try deserialize(reader, ptr.child, item, allocator);
                        }
                    }

                    target.* = slice;
                },
                else => unreachable,
            }
        },
        .array => |array| {
            if (array.sentinel() != null) @compileError("Sentinels are not supported");

            if (array.child == u8) {
                try reader.readSliceAll(target);
            } else {
                for (&target.*) |*item| {
                    try deserialize(reader, array.child, item, allocator);
                }
            }
        },
        .@"struct" => |@"struct"| {
            if (@"struct".layout != .auto) @compileError("Only auto struct are supported");

            inline for (@"struct".field_names, @"struct".field_types) |name, F| {
                try deserialize(reader, F, &@field(target.*, name), allocator);
            }
        },
        .@"enum" => |@"enum"| {
            const Tag = if (@"enum".tag_type == usize) u64 else @"enum".tag_type;
            const tag_value: Tag = @truncate(try reader.takeInt(math.ByteAlignedInt(Tag), .little));
            target.* = switch (@"enum".mode) {
                .exhaustive => std.enums.fromInt(T, tag_value) orelse return error.UnexpectedData,
                .nonexhaustive => @fromBackingInt(tag_value),
            };
        },
        .optional => |optional| switch (try reader.takeByte()) {
            0 => target.* = null,
            1 => {
                var v: optional.child = undefined;
                try deserialize(reader, optional.child, &v, allocator);
                target.* = v;
            },
            else => return error.UnexpectedData,
        },
        .@"union" => |@"union"| {
            const Tag = @"union".tag_type orelse @compileError("Untagged unions are not supported");

            var active_tag: Tag = undefined;

            try deserialize(reader, Tag, &active_tag, allocator);

            inline for (@"union".field_names, @"union".field_types) |name, F| {
                if (@field(Tag, name) == active_tag) {
                    var union_value: F = undefined;
                    try deserialize(reader, F, &union_value, allocator);
                    target.* = @unionInit(T, name, union_value);
                    return;
                }
            }

            return error.UnexpectedData;
        },
        else => unreachable,
    }
}

const TestStruct = struct {
    int: u64,
    str: []const u8,
};

test "basic" {
    const test_struct: TestStruct = .{
        .str = "Some String",
        .int = 89,
    };

    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try serialize(&writer, TestStruct, test_struct);

    const t_arena = global.tarena();
    defer global.treset();

    var deserialized_struct: TestStruct = undefined;
    var reader: Io.Reader = .fixed(buffer[0..writer.end]);
    try deserialize(&reader, TestStruct, &deserialized_struct, t_arena);

    try testing.expectEqual(test_struct.int, deserialized_struct.int);
    try testing.expectEqualStrings(test_struct.str, deserialized_struct.str);
}

pub const TestUnion = union(enum) {
    echo: u64,
    stop,
};

test "union with void" {
    {
        const test_echo: TestUnion = .{
            .echo = 1,
        };

        var buffer: [1024]u8 = undefined;
        var writer: Io.Writer = .fixed(&buffer);
        try serialize(&writer, TestUnion, test_echo);

        const t_arena = global.tarena();
        defer global.treset();

        var deserialized: TestUnion = undefined;
        var reader: Io.Reader = .fixed(buffer[0..writer.end]);
        try deserialize(&reader, TestUnion, &deserialized, t_arena);

        try testing.expectEqual(deserialized, test_echo);
    }

    const test_void: TestUnion = .stop;

    var buffer: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buffer);
    try serialize(&writer, TestUnion, test_void);

    const t_arena = global.tarena();
    defer global.treset();

    var deserialized: TestUnion = undefined;
    var reader: Io.Reader = .fixed(buffer[0..writer.end]);
    try deserialize(&reader, TestUnion, &deserialized, t_arena);

    try testing.expectEqual(deserialized, test_void);
}
