const std = @import("std");
const Io = std.Io;
const Timestamp = Io.Timestamp;

const odyssey = @import("odyssey");
const posix = odyssey.io.posix;
const serde = odyssey.serde;

pub const message_size_max = 1 << 20;
pub const tcp_keepidle_s = 5;
pub const tcp_keepintvl_s = 2;
pub const tcp_keepcnt = 3;

pub fn setSocketOptions(fd: posix.fd_t) !void {
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, 1);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.KEEPALIVE, 1);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.KEEPALIVE, tcp_keepidle_s);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.KEEPINTVL, tcp_keepintvl_s);
    try posix.setsockopt(fd, posix.IPPROTO.TCP, posix.TCP.KEEPCNT, tcp_keepcnt);
}

pub const magic = "ODYP".*;
pub const version: u16 = 1;

pub const SessionKey = [16]u8;
pub const null_session: SessionKey = @splat(0);
pub const reply_size = serde.encodedSize(Reply);
pub const header_size = serde.encodedSize(Header);
pub const initial_size_max = 512;
pub const session_name_max = 256;

pub const Header = struct {
    magic: [4]u8,
    version: u16,
    kind: Kind,
    end: bool,
    session: SessionKey,
    payload_size: u32,
};

pub const Kind = enum(u8) {
    initial,
    events,
    reply,
    request,
};

pub const Initial = struct {
    name: []const u8,
};

pub const Request = union(enum) {
    source: u64,
    thread_name: u64,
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

const Options = struct {
    kind: Kind,
    end: bool = false,
    session: SessionKey,
    payload_size: usize,
};

pub fn putHeader(buffer: []u8, opts: Options) void {
    _ = serde.serializeBuffer(buffer, Header, .{
        .magic = magic,
        .version = version,
        .kind = opts.kind,
        .end = opts.end,
        .session = opts.session,
        .payload_size = @intCast(opts.payload_size),
    }) catch unreachable;
}

pub fn getHeader(buffer: []u8) !Header {
    std.debug.assert(buffer.len >= header_size);

    var header: Header = undefined;
    _ = try serde.deserializeBuffer(buffer[0..header_size], Header, &header, .failing);

    if (!std.mem.eql(u8, &header.magic, &magic)) return error.BadMagic;
    if (header.version != version) return error.VersionMismatch;
    if (header.payload_size > message_size_max - header_size) {
        return error.PayloadTooLarge;
    }

    return header;
}

pub const Message = struct {
    id: u64,
    thread_id: u64,
    event: Event,
};

pub const Event = union(enum) {
    mark_frame: Timestamp,
    thread_name: []const u8,
    enter_zone: struct {
        timestamp: Timestamp,
        source: u64,
        buffer: []const u8,
    },
    leave_zone: Timestamp,
    source_location: struct {
        key: u64,
        location: SourceLocation,
    },
};

pub const SourceLocation = struct {
    scope: []const u8,
    module: []const u8,
    file: []const u8,
    fn_name: []const u8,
    line: u32,
    column: u32,
};
