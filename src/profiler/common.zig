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
pub const reply_size = serde.encodedSize(Reply);
pub const header_size = serde.encodedSize(Header);
pub const initial_size_max = 512;

pub const Header = struct {
    magic: [4]u8,
    version: u16,
    payload_kind: PayloadKind,
    session: SessionKey,
    payload_size: u32,
};

pub const PayloadKind = enum(u8) {
    initial,
    data,
    end,
    reply,
};

pub const Initial = struct {
    name: []const u8,
};

pub const Reply = struct {
    status: Status,

    pub const Status = enum(u8) {
        ok,
        version_mismatch,
        unknown_session,
        session_finished,
        malformed,
    };
};

pub fn putHeader(buffer: []u8, payload_kind: PayloadKind, session: SessionKey, payload_size: usize) void {
    var writer: Io.Writer = .fixed(buffer[0..header_size]);
    serde.serialize(&writer, Header, .{
        .magic = magic,
        .version = version,
        .payload_kind = payload_kind,
        .session = session,
        .payload_size = @intCast(payload_size),
    }) catch unreachable;
}

pub fn getHeader(buffer: []const u8) !Header {
    std.debug.assert(buffer.len >= header_size);

    var reader: Io.Reader = .fixed(buffer[0..header_size]);
    var header: Header = undefined;
    try serde.deserialize(&reader, Header, &header, .failing);

    if (!std.mem.eql(u8, &header.magic, &magic)) return error.BadMagic;
    if (header.version != version) return error.VersionMismatch;
    if (header.payload_size > constants.profiler_message_size_max - header_size) {
        return error.PayloadTooLarge;
    }

    return header;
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
