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
pub const version: u16 = 3;

pub const reply_size = serde.encodedSize(Reply);
pub const header_size = serde.encodedSize(Header);
pub const initial_size_max = 512;
pub const session_name_max = 256;

pub const Header = struct {
    magic: [4]u8,
    version: u16,
    kind: Kind,
    end: bool,
    session: ?u64,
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
    session: ?u64,
    payload_size: usize,
};

pub fn putHeader(buffer: []u8, opts: Options) usize {
    var header: [header_size]u8 = undefined;
    const size = serde.serializeBuffer(&header, Header, .{
        .magic = magic,
        .version = version,
        .kind = opts.kind,
        .end = opts.end,
        .session = opts.session,
        .payload_size = @intCast(opts.payload_size),
    }) catch unreachable;

    const start = header_size - size;
    @memcpy(buffer[start..header_size], header[0..size]);

    return start;
}

pub const Parsed = struct {
    header: Header,
    size: usize,
};

pub fn getHeader(buffer: []u8) !?Parsed {
    var reader: std.Io.Reader = .fixed(buffer);

    var header: Header = undefined;
    serde.deserialize(&reader, Header, &header, .failing) catch |err| switch (err) {
        error.EndOfStream => return null,
        else => return err,
    };

    if (!std.mem.eql(u8, &header.magic, &magic)) return error.BadMagic;
    if (header.version != version) return error.VersionMismatch;
    if (header.payload_size > message_size_max - header_size) {
        return error.PayloadTooLarge;
    }

    return .{ .header = header, .size = reader.seek };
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
