const std = @import("std");
const Io = std.Io;
const Timestamp = Io.Timestamp;

const constants = @import("../constants.zig");
const posix = @import("../io.zig").posix;

pub const header_size = @sizeOf(Header);

pub fn setSocketOptions(fd: posix.fd_t) !void {
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, 1);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.KEEPALIVE, 1);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.KEEPALIVE, constants.profiler_tcp_keepidle_s);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.KEEPINTVL, constants.profiler_tcp_keepintvl_s);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.KEEPCNT, constants.profiler_tcp_keepcnt);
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

pub const SessionKey = struct {
    key: u64,
};

pub const Header = struct {
    payload_size: usize,
    session: u64,
    session_end: bool,
};
