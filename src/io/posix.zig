const std = @import("std");
const posix = std.posix;
pub const system = posix.system;
pub const fd_t = posix.fd_t;
pub const timespec = posix.timespec;
pub const CLOCK = std.c.CLOCK;
pub const UnexpectedError = posix.UnexpectedError;
pub const sockaddr = posix.sockaddr;
pub const socklen_t = posix.socklen_t;
pub const errno = posix.errno;
pub const IPPROTO = posix.IPPROTO;
pub const SHUT = posix.SHUT;
pub const SOL = posix.SOL;
pub const SO = posix.SO;
pub const SOCK = posix.SOCK;
pub const TCP = posix.TCP;
pub const E = posix.E;
pub const unexpectedErrno = posix.unexpectedErrno;
const MachErr = UnexpectedError;
pub const Kevent = std.c.kevent64_s;
const builtin = @import("builtin");

const net = @import("net.zig");

const ReadError = error{
    AccessDenied,
    InputOutput,
    IsDir,
    NotOpenForReading,
    ProcessNotFound,
    SocketNotConnected,
    SystemResources,
    WouldBlock,
    ConnectionResetByPeer,
    ConnectionTimedOut,
} ||
    UnexpectedError;

const AcceptError = error{
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    SystemResources,
    SocketNotListening,
    NetworkDown,
    WouldBlock,
    ConnectionAborted,
    BlockedByFirewall,
    ProtocolFailure,
} ||
    UnexpectedError;

const ConnectError = error{
    AccessDenied,
    AddressFamilyNotSupported,
    AddressInUse,
    AddressNotAvailable,
    ConnectionPending,
    ConnectionRefused,
    ConnectionResetByPeer,
    ConnectionTimedOut,
    FileNotFound,
    NetworkUnreachable,
    PermissionDenied,
    SystemResources,
    WouldBlock,
} ||
    UnexpectedError;

pub const SendError = error{
    AccessDenied,
    AddressFamilyNotSupported,
    AddressNotAvailable,
    BrokenPipe,
    ConnectionRefused,
    ConnectionResetByPeer,
    FileNotFound,
    MessageTooBig,
    NameTooLong,
    NetworkSubsystemFailed,
    NetworkUnreachable,
    NotDir,
    SocketNotConnected,
    SymLinkLoop,
    SystemResources,
    UnreachableAddress,
    WouldBlock,
} ||
    UnexpectedError;

pub const WriteError = error{
    AccessDenied,
    BrokenPipe,
    DeviceBusy,
    DiskQuota,
    FileTooBig,
    InputOutput,
    InvalidArgument,
    MessageTooBig,
    NoSpaceLeft,
    NotOpenForWriting,
    PermissionDenied,
    ProcessNotFound,
    SystemResources,
    WouldBlock,
    ConnectionResetByPeer,
} ||
    UnexpectedError;

pub const RecvError = error{
    ConnectionRefused,
    ConnectionResetByPeer,
    ConnectionTimedOut,
    MessageTooBig,
    NetworkSubsystemFailed,
    SocketNotBound,
    SocketNotConnected,
    SystemResources,
    WouldBlock,
} || UnexpectedError;

pub const ShutdownError = error{
    ConnectionAborted,
    ConnectionResetByPeer,
    NetworkDown,
    SocketUnconnected,
    SystemResources,
} || UnexpectedError;

pub fn posixAddressFamily(a: *const net.IpAddress) posix.sa_family_t {
    return switch (a.*) {
        .ip4 => posix.AF.INET,
        .ip6 => posix.AF.INET6,
    };
}

pub const PosixAddress = extern union {
    any: posix.sockaddr,
    in: posix.sockaddr.in,
    in6: posix.sockaddr.in6,
};

pub fn addressToPosix(a: *const net.IpAddress, storage: *PosixAddress) posix.socklen_t {
    return switch (a.*) {
        .ip4 => |ip4| {
            storage.in = address4ToPosix(ip4);
            return @sizeOf(posix.sockaddr.in);
        },
        .ip6 => |*ip6| {
            storage.in6 = address6ToPosix(ip6);
            return @sizeOf(posix.sockaddr.in6);
        },
    };
}

fn address4ToPosix(a: net.Ip4Address) posix.sockaddr.in {
    return .{
        .port = std.mem.nativeToBig(u16, a.port),
        .addr = @bitCast(a.bytes),
    };
}

fn address6ToPosix(a: *const net.Ip6Address) posix.sockaddr.in6 {
    return .{
        .port = std.mem.nativeToBig(u16, a.port),
        .flowinfo = a.flow,
        .addr = a.bytes,
        .scope_id = a.interface.index,
    };
}

pub fn read(fd: fd_t, buffer: []u8) ReadError!usize {
    const limit = switch (builtin.target.os.tag) {
        .linux => 0x7ffff000,
        .macos, .ios, .watchos, .tvos => std.math.maxInt(i32),
        else => std.math.maxInt(isize),
    };

    while (true) {
        const rc = system.read(fd, buffer.ptr, @min(limit, buffer.len));

        const res: ReadError!usize = switch (posix.errno(rc)) {
            .INTR => continue,
            .SUCCESS => @intCast(rc),
            .SRCH => error.ProcessNotFound,
            .AGAIN => error.WouldBlock,
            .BADF => error.NotOpenForReading,
            .IO => error.InputOutput,
            .ISDIR => error.IsDir,
            .NOBUFS, .NOMEM => error.SystemResources,
            .NOTCONN => error.SocketNotConnected,
            .CONNRESET => error.ConnectionResetByPeer,
            .TIMEDOUT => error.ConnectionTimedOut,
            .FAULT, .INVAL => unreachable,
            else => |err| posix.unexpectedErrno(err),
        };

        return res;
    }
}

pub fn connect(fd: fd_t, addr: *const posix.sockaddr, addr_len: posix.socklen_t) ConnectError!void {
    while (true) {
        const res: ConnectError!void = switch (posix.errno(system.connect(fd, addr, addr_len))) {
            .SUCCESS => {},
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            .ADDRINUSE => error.AddressInUse,
            .ADDRNOTAVAIL => error.AddressNotAvailable,
            .AFNOSUPPORT => error.AddressFamilyNotSupported,
            .AGAIN, .INPROGRESS => error.WouldBlock,
            .ALREADY => error.ConnectionPending,
            .CONNREFUSED => error.ConnectionRefused,
            .CONNRESET => error.ConnectionResetByPeer,
            .INTR => continue,
            .HOSTUNREACH, .NETUNREACH => error.NetworkUnreachable,
            .TIMEDOUT => error.ConnectionTimedOut,
            .NOENT => error.FileNotFound,
            .BADF, .FAULT, .ISCONN, .NOTSOCK, .PROTOTYPE, .CONNABORTED => unreachable,
            else => |err| posix.unexpectedErrno(err),
        };

        return res;
    }
}

pub fn shutdown(fd: fd_t, how: c_int) ShutdownError!void {
    return switch (posix.errno(posix.system.shutdown(fd, how))) {
        .SUCCESS => {},
        .NOTCONN => error.SocketUnconnected,
        else => |err| posix.unexpectedErrno(err),
    };
}

pub fn close(fd: fd_t) void {
    switch (posix.errno(system.close(fd))) {
        .SUCCESS, .INTR => {},
        .BADF => unreachable,
        else => unreachable,
    }
}

pub fn accept(fd: fd_t, noalias addr: ?*sockaddr, noalias addr_len: ?*socklen_t, flags: u64) AcceptError!fd_t {
    while (true) {
        const rc = system.accept(fd, addr, addr_len);

        const res: AcceptError!fd_t = switch (posix.errno(rc)) {
            .SUCCESS => bkl: {
                const sock: fd_t = @intCast(rc);

                if (flags & posix.SOCK.CLOEXEC != 0) {
                    setCloexec(sock) catch |err| break :bkl err;
                }
                break :bkl sock;
            },
            .INTR => {
                continue;
            },
            .AGAIN => error.WouldBlock,
            .BADF => |err| errnoBug(err),
            .CONNABORTED => error.ConnectionAborted,
            .FAULT => |err| errnoBug(err),
            .INVAL => error.SocketNotListening,
            .NOTSOCK => |err| errnoBug(err),
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            .NOBUFS => error.SystemResources,
            .NOMEM => error.SystemResources,
            .OPNOTSUPP => |err| errnoBug(err),
            .PROTO => error.ProtocolFailure,
            .PERM => error.BlockedByFirewall,
            else => |err| errnoBug(err),
        };

        return res;
    }
}

pub fn errnoBug(err: posix.E) error{Unexpected} {
    if (builtin.mode == .debug) std.debug.panic("programmer bug caused syscall error: {t}", .{err});
    return error.Unexpected;
}

pub fn send(fd: fd_t, buffer: []const u8) SendError!usize {
    while (true) {
        const rc = system.sendto(fd, buffer.ptr, buffer.len, 0, null, 0);
        const res: SendError!usize = switch (posix.errno(rc)) {
            .SUCCESS => @intCast(rc),
            .ACCES => return error.AccessDenied,
            .AGAIN => return error.WouldBlock,
            .CONNREFUSED => return error.ConnectionRefused,
            .CONNRESET => return error.ConnectionResetByPeer,
            .INTR => continue,
            .INVAL => return error.UnreachableAddress,
            .MSGSIZE => return error.MessageTooBig,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .PIPE => return error.BrokenPipe,
            .AFNOSUPPORT => return error.AddressFamilyNotSupported,
            .LOOP => return error.SymLinkLoop,
            .NAMETOOLONG => return error.NameTooLong,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .HOSTUNREACH, .NETUNREACH => return error.NetworkUnreachable,
            .NOTCONN => return error.SocketNotConnected,
            .NETDOWN => return error.NetworkSubsystemFailed,
            .ADDRNOTAVAIL => return error.AddressNotAvailable,
            .BADF, .DESTADDRREQ, .FAULT, .ISCONN, .NOTSOCK, .OPNOTSUPP => unreachable,
            else => |err| return posix.unexpectedErrno(err),
        };

        return res;
    }
}

pub fn recv(fd: fd_t, buffer: []u8) RecvError!usize {
    while (true) {
        const rc = system.recvfrom(fd, buffer.ptr, buffer.len, 0, null, null);
        const res: RecvError!usize = switch (posix.errno(rc)) {
            .SUCCESS => @intCast(rc),
            .INTR => continue,
            .AGAIN => error.WouldBlock,
            .NOMEM => error.SystemResources,
            .CONNREFUSED => error.ConnectionRefused,
            .CONNRESET => error.ConnectionResetByPeer,
            .TIMEDOUT => error.ConnectionTimedOut,
            .BADF, .FAULT, .INVAL, .NOTSOCK => unreachable,
            else => |err| posix.unexpectedErrno(err),
        };
        return res;
    }
}

pub const SocketError = error{
    AccessDenied,
    AddressFamilyNotSupported,
    ProcessFdQuotaExceeded,
    ProtocolNotSupported,
    SocketTypeNotSupported,
    SystemFdQuotaExceeded,
    SystemResources,
} || posix.UnexpectedError;

pub fn socket(domain: u32, socket_type: u32, protocol: u32) SocketError!posix.socket_t {
    const have_sock_flags = !builtin.target.os.tag.isDarwin() and builtin.target.os.tag != .haiku;
    const filtered_sock_type = if (have_sock_flags)
        socket_type
    else
        socket_type & ~@as(u32, posix.SOCK.NONBLOCK | posix.SOCK.CLOEXEC);

    const rc = system.socket(domain, filtered_sock_type, protocol);
    switch (posix.errno(rc)) {
        .SUCCESS => {
            const fd: posix.socket_t = @intCast(rc);
            errdefer close(fd);
            if (!have_sock_flags) try setSockFlags(fd, socket_type);
            return fd;
        },
        .ACCES => return error.AccessDenied,
        .AFNOSUPPORT => return error.AddressFamilyNotSupported,
        .INVAL => return error.ProtocolNotSupported,
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => return error.SystemResources,
        .PROTONOSUPPORT => return error.ProtocolNotSupported,
        .PROTOTYPE => return error.SocketTypeNotSupported,
        else => |err| return posix.unexpectedErrno(err),
    }
}

fn setSockFlags(sock: posix.socket_t, flags: u32) !void {
    if ((flags & posix.SOCK.CLOEXEC) != 0) try setCloexec(sock);
    if ((flags & posix.SOCK.NONBLOCK) != 0) {
        const current = try getStatusFlags(sock);
        try setStatusFlags(sock, current | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
    }
}

pub fn setCloexec(fd: posix.fd_t) !void {
    while (true) switch (posix.errno(system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC)))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return posix.unexpectedErrno(err),
    };
}

fn getStatusFlags(fd: posix.fd_t) !u32 {
    while (true) {
        const rc = system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

fn setStatusFlags(fd: posix.fd_t, flags: u32) !void {
    while (true) switch (posix.errno(system.fcntl(fd, posix.F.SETFL, flags))) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return posix.unexpectedErrno(err),
    };
}

pub const ListenError = error{
    AddressInUse,
    FileDescriptorNotASocket,
    OperationNotSupported,
    SocketNotBound,
    SystemResources,
} || posix.UnexpectedError;

pub fn listen(sock: posix.socket_t, backlog: u31) ListenError!void {
    switch (posix.errno(system.listen(sock, backlog))) {
        .SUCCESS => return,
        .ADDRINUSE => return error.AddressInUse,
        .INVAL => return error.SocketNotBound,
        .MFILE, .NFILE, .NOBUFS, .NOMEM => return error.SystemResources,
        .NOTSOCK => return error.FileDescriptorNotASocket,
        .OPNOTSUPP => return error.OperationNotSupported,
        .BADF => unreachable,
        else => |err| return posix.unexpectedErrno(err),
    }
}

pub const BindError = error{
    AccessDenied,
    AddressFamilyNotSupported,
    AddressInUse,
    AddressNotAvailable,
    AlreadyBound,
    FileNotFound,
    NameTooLong,
    NotDir,
    ReadOnlyFileSystem,
    SymLinkLoop,
    SystemResources,
} || posix.UnexpectedError;

pub fn bind(sock: posix.socket_t, addr: *const posix.sockaddr, len: posix.socklen_t) BindError!void {
    switch (posix.errno(system.bind(sock, addr, len))) {
        .SUCCESS => return,
        .ACCES, .PERM => return error.AccessDenied,
        .ADDRINUSE => return error.AddressInUse,
        .AFNOSUPPORT => return error.AddressFamilyNotSupported,
        .ADDRNOTAVAIL => return error.AddressNotAvailable,
        .INVAL => return error.AlreadyBound,
        .LOOP => return error.SymLinkLoop,
        .NAMETOOLONG => return error.NameTooLong,
        .NOENT => return error.FileNotFound,
        .NOMEM => return error.SystemResources,
        .NOTDIR => return error.NotDir,
        .ROFS => return error.ReadOnlyFileSystem,
        .BADF, .FAULT, .NOTSOCK => unreachable,
        else => |err| return posix.unexpectedErrno(err),
    }
}

pub const mach = struct {
    const mach_port_flavor_t = c_int;

    pub extern "c" fn mach_port_set_attributes(
        task: system.ipc_space_t,
        name: system.mach_port_name_t,
        flavor: mach_port_flavor_t,
        info: *anyopaque,
        count: system.mach_msg_type_number_t,
    ) posix.system.kern_return_t;

    pub extern "c" fn mach_port_destroy(
        task: posix.system.ipc_space_t,
        name: posix.system.mach_port_name_t,
    ) posix.system.kern_return_t;

    pub fn drain(port: posix.system.mach_port_name_t) MachErr!void {
        var message: struct {
            header: system.mach_msg_header_t,
        } = undefined;

        while (true) {
            switch (system.mach_msg(
                &message.header,
                .{ .RCV = .{ .TIMEOUT = true } },
                0,
                @sizeOf(@TypeOf(message)),
                port,
                system.MACH.MSG.TIMEOUT_NONE,
                system.MACH.PORT.NULL,
            )) {
                .RCV_TIMED_OUT => return,
                .SUCCESS => {},
                .RCV_TOO_LARGE => {},
                .RCV_INVALID_NAME => return,
                else => return MachErr.Unexpected,
            }
        }
    }
};

pub fn kqueue() UnexpectedError!fd_t {
    const kq = posix.system.kqueue();

    switch (posix.errno(kq)) {
        .SUCCESS => {},
        else => |err| return posix.unexpectedErrno(err),
    }

    return kq;
}

pub fn kevent(
    kq: posix.fd_t,
    changelist: []const Kevent,
    eventlist: []Kevent,
    timeout: ?*const posix.timespec,
) !usize {
    while (true) {
        const rc = std.c.kevent64(
            kq,
            changelist.ptr,
            @intCast(changelist.len),
            eventlist.ptr,
            @intCast(eventlist.len),
            .{},
            timeout,
        );

        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .ACCES => return error.AccessDenied,
            .NOENT => return error.EventNotFound,
            .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }
    }
}

pub fn getTime(clk_id: std.c.clockid_t, tp: *timespec) void {
    switch (posix.errno(posix.system.clock_gettime(clk_id, tp))) {
        .SUCCESS => {},
        else => {},
    }
}

pub fn getsockoptError(fd: posix.socket_t) ConnectError!void {
    var err_code: c_int = 0;
    var err_len: posix.socklen_t = @sizeOf(c_int);

    const rc = std.c.getsockopt(
        fd,
        posix.SOL.SOCKET,
        posix.SO.ERROR,
        &err_code,
        &err_len,
    );

    switch (posix.errno(rc)) {
        .SUCCESS => {},
        else => |err| return posix.unexpectedErrno(err),
    }

    if (err_len != @sizeOf(c_int)) {
        return error.Unexpected;
    }

    if (err_code == 0) return;

    return switch (@as(posix.E, @fromBackingInt(@intCast(err_code)))) {
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .ADDRINUSE => error.AddressInUse,
        .ADDRNOTAVAIL => error.AddressNotAvailable,
        .AFNOSUPPORT => error.AddressFamilyNotSupported,
        .AGAIN, .INPROGRESS => error.WouldBlock,
        .ALREADY => error.ConnectionPending,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH, .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.ConnectionTimedOut,
        .NOENT => error.FileNotFound,
        .BADF, .FAULT, .ISCONN, .NOTSOCK, .PROTOTYPE, .CONNABORTED => unreachable,
        else => |err| posix.unexpectedErrno(err),
    };
}

pub fn setsockopt(fd: posix.fd_t, level: i32, option: u32, value: c_int) !void {
    try posix.setsockopt(fd, level, option, &std.mem.toBytes(value));
}
