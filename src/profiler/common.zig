const std = @import("std");
const Io = std.Io;
const Timestamp = Io.Timestamp;

pub const header_size = @sizeOf(Header);

pub const Message = struct {
    id: u64,
    thread_id: u64,
    timestamp: Timestamp,
    event: Event,
};

pub const Event = union(enum) {
    enter_zone: struct {
        module: []const u8,
        file: []const u8,
        fn_name: []const u8,
        str: []const u8,
        scope: []const u8,
    },
    leave_zone,
};

pub const Header = struct {
    payload_size: u32,
};
