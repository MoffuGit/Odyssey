const std = @import("std");
const Io = std.Io;
const Timestamp = Io.Timestamp;

const constants = @import("../constants.zig");
const posix = @import("../io.zig").posix;
const serde = @import("../serde.zig");

pub fn setSocketOptions(fd: posix.fd_t) !void {
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, 1);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.KEEPALIVE, 1);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.KEEPALIVE, constants.profiler_tcp_keepidle_s);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.KEEPINTVL, constants.profiler_tcp_keepintvl_s);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.KEEPCNT, constants.profiler_tcp_keepcnt);
}

pub const magic = "ODYP".*;
pub const version: u16 = 1;

pub const SessionKey = [16]u8;
pub const no_session: SessionKey = @splat(0);
pub const Header = struct {
    payload_kind: PayloadKind,
    session: SessionKey,
    payload_size: u32,
};

pub const header_size = 1 + @sizeOf(SessionKey) + 4;

pub const PayloadKind = enum(u8) {
    initial,
    data,
    end,
};

pub const Initial = struct {
    magic: [4]u8,
    version: u16,
    name: []const u8,
};

pub const Reply = struct {
    status: Status,
    session: SessionKey,

    pub const Status = enum(u8) {
        welcome,
        version_mismatch,
        unknown_session,
        session_finished,
        malformed,
    };
};

pub const reply_size = 1 + @sizeOf(SessionKey);
pub const initial_size_max = 512;

comptime {
    std.debug.assert(@sizeOf(Initial) + 8 + constants.profiler_session_name_max <= initial_size_max);
}

pub const Message = struct {
    id: u64,
    thread_id: u64,
    timestamp: Timestamp,
    event: Event,
};

pub const Event = union(enum) {
    mark_frame,
    thread_name: []const u8,
    enter_zone: struct {
        module: []const u8,
        file: []const u8,
        fn_name: []const u8,
        str: []const u8,
        scope: []const u8,
    },
    leave_zone,
};
