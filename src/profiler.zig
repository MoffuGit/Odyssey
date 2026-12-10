const std = @import("std");

const Profiler = struct {};

const Zone = struct {
    timestamp: i16,
    line: u64,
    column: u64,
    file_name: []const u8,
    scope: @EnumLiteral(),
};
