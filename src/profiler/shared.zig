const std = @import("std");
const Io = std.Io;
const assert = std.debug.assert;
const Timestamp = Io.Timestamp;

const constants = @import("../constants.zig");
pub const message_size_max = constants.MiB;
const posix = @import("../io.zig").posix;
const serde = @import("../serde.zig");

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

pub const reply_size = serde.encodedSize(Reply);
pub const header_size = serde.encodedSize(Header);
pub const initial_size_max = 512;
pub const session_name_max = 256;
pub const null_session: u64 = 0;

pub const Header = struct {
    magic: [4]u8,
    version: u16,
    kind: Kind,
    end: bool,
    session: u64,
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

pub const Recv = struct {
    buffer: [message_size_max]u8 = undefined,
    size: usize = 0,
    offset: usize = 0,

    pub fn reset(self: *Recv) void {
        self.size = 0;
        self.offset = 0;
    }

    pub fn free(self: *Recv) []u8 {
        return self.buffer[self.size..];
    }

    pub fn fill(self: *Recv, n: usize) void {
        assert(self.size + n <= self.buffer.len);
        self.size += n;
    }

    pub fn header(self: *const Recv) !?Header {
        var reader: std.Io.Reader = .fixed(self.buffer[self.offset..self.size]);

        var result: Header = undefined;
        serde.deserialize(&reader, Header, &result, .failing) catch |err| switch (err) {
            error.EndOfStream => return null,
            else => return err,
        };

        if (!std.mem.eql(u8, &result.magic, &magic)) return error.BadMagic;
        if (result.version != version) return error.VersionMismatch;
        if (result.payload_size > self.buffer.len - header_size) return error.PayloadTooLarge;

        return result;
    }

    pub fn payload(self: *Recv, head: Header) ?[]u8 {
        const start = self.offset + header_size;
        const end = start + head.payload_size;
        if (end > self.size) return null;
        return self.buffer[start..end];
    }

    pub fn consume(self: *Recv, head: Header) void {
        assert(self.payload(head) != null);
        self.offset += header_size + head.payload_size;
    }

    pub fn compact(self: *Recv) void {
        const rest = self.buffer[self.offset..self.size];
        @memmove(self.buffer[0..rest.len], rest);
        self.size = rest.len;
        self.offset = 0;
    }
};

pub const Send = struct {
    buffer: [message_size_max]u8 = undefined,
    write: usize = 0,
    size: usize = 0,

    pub fn reset(self: *Send) void {
        self.write = 0;
        self.size = 0;
    }

    pub fn discard(self: *Send) void {
        self.write = if (self.size == 0) 0 else self.size - header_size;
    }

    pub fn pending(self: *const Send) bool {
        return self.size > 0;
    }

    pub fn append(self: *Send, comptime T: type, value: T) serde.SerializeError!void {
        self.write += try serde.serializeBuffer(self.buffer[header_size + self.write ..], T, value);
    }

    pub fn allocator(self: *Send) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = std.mem.Allocator.noFree,
        } };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *Send = @ptrCast(@alignCast(ptr));
        if (alignment != .@"1") return null;

        const start = header_size + self.write;
        if (len > self.buffer.len - start) return null;

        self.write += len;
        return self.buffer[start..].ptr;
    }

    pub fn prepare(self: *Send, opts: struct {
        kind: Kind,
        session: u64,
        end: bool = false,
    }) void {
        assert(!self.pending());

        _ = serde.serializeBuffer(self.buffer[0..header_size], Header, .{
            .magic = magic,
            .version = version,
            .kind = opts.kind,
            .end = opts.end,
            .session = opts.session,
            .payload_size = @intCast(self.write),
        }) catch unreachable;

        self.size = header_size + self.write;
    }

    pub fn frame(self: *Send) []u8 {
        assert(self.pending());
        return self.buffer[0..self.size];
    }

    pub fn complete(self: *Send) Header {
        assert(self.pending());

        var head: Header = undefined;
        _ = serde.deserializeBuffer(self.buffer[0..header_size], Header, &head, .failing) catch unreachable;

        const sent = self.size - header_size;
        const payloads = self.buffer[header_size..];
        @memmove(payloads[0 .. self.write - sent], payloads[sent..self.write]);
        self.write -= sent;
        self.size = 0;

        return head;
    }
};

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
