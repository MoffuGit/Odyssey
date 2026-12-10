const std = @import("std");
const File = std.Io.File;
const assert = std.debug.assert;
const builtin = @import("builtin");
const max_path_len = @import("../constants.zig").max_path_len;
const scanner = @import("../scanner.zig");

const posix = std.posix;

pub const Walker = @This();

fd: std.c.fd_t,
buf: []align(8) u8,
alist: AttrList,
mask: scanner.Mask,
remaining: u32 = 0,
pos: usize = 0,
primed: bool = false,
path_buf: [max_path_len]u8 = undefined,
dir_len: usize,

/// `dir_path` prefixes every returned `RawEntry.path`; it may be empty.
pub fn init(fd: std.c.fd_t, dir_path: []const u8, buf: []align(8) u8, mask: scanner.Mask) Walker {
    var common: u32 = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE;
    if (mask.mtime) common |= ATTR_CMN_MODTIME;
    if (mask.ctime) common |= ATTR_CMN_CHGTIME;
    if (mask.atime) common |= ATTR_CMN_ACCTIME;
    if (mask.mode) common |= ATTR_CMN_ACCESSMASK;
    if (mask.inode) common |= ATTR_CMN_FILEID;

    var dir: u32 = 0;
    if (mask.nlink) dir |= ATTR_DIR_LINKCOUNT;

    var file: u32 = 0;
    if (mask.nlink) file |= ATTR_FILE_LINKCOUNT;
    if (mask.size) file |= ATTR_FILE_DATALENGTH;

    var self: Walker = .{
        .fd = fd,
        .buf = buf,
        .mask = mask,
        .alist = .{
            .bitmapcount = ATTR_BIT_MAP_COUNT,
            .commonattr = common,
            .dirattr = dir,
            .fileattr = file,
        },
        .dir_len = dir_path.len,
    };

    assert(dir_path.len < max_path_len);
    @memcpy(self.path_buf[0..dir_path.len], dir_path);
    if (dir_path.len > 0) {
        self.path_buf[dir_path.len] = '/';
        self.dir_len += 1;
    }

    return self;
}

fn refill(self: *Walker) !bool {
    while (true) {
        const n = getattrlistbulk(self.fd, &self.alist, self.buf.ptr, self.buf.len, FSOPT_NOFOLLOW);
        if (n < 0) {
            const e = std.c._errno().*;
            switch (@as(std.c.E, @fromBackingInt(@intCast(e)))) {
                .INTR => continue,
                .INVAL, .OPNOTSUPP => return if (self.primed) error.ReadFailed else error.Unsupported,
                .ACCES, .PERM => return error.PermissionDenied,
                else => return error.ReadFailed,
            }
        }
        if (n == 0) return false;
        self.primed = true;
        self.remaining = @intCast(n);
        self.pos = 0;
        return true;
    }
}

pub fn next(self: *Walker) !?scanner.RawEntry {
    outer: while (true) {
        if (self.remaining == 0) {
            if (!try self.refill()) return null;
        }

        const rec_start = self.pos;
        if (rec_start + 4 > self.buf.len) return error.ReadFailed;
        const reclen = readUnaligned(u32, self.buf, rec_start);
        if (reclen < 4 or rec_start + reclen > self.buf.len) return error.ReadFailed;
        self.pos = rec_start + reclen;
        self.remaining -= 1;

        var p = rec_start + 4;
        const ret = readUnaligned(AttributeSet, self.buf, p);
        p += @sizeOf(AttributeSet);

        if (ret.commonattr & ATTR_CMN_ERROR != 0) {
            const entry_err = readUnaligned(u32, self.buf, p);
            p += 4;
            // Entry-level error (eg dataless file fault): skip it.
            if (entry_err != 0) continue :outer;
        }

        var name: []const u8 = &.{};
        var meta: File.Stat = .{
            .inode = 0,
            .nlink = 0,
            .size = 0,
            .permissions = .fromMode(0),
            .kind = .unknown,
            .atime = null,
            .mtime = .zero,
            .ctime = .zero,
            .block_size = 0,
        };

        if (ret.commonattr & ATTR_CMN_NAME != 0) {
            const ref = readUnaligned(AttrRef, self.buf, p);
            const name_start: usize = if (ref.off >= 0)
                p + @as(usize, @intCast(ref.off))
            else blk: {
                const back: usize = @intCast(-ref.off);
                if (back > p) return error.ReadFailed;
                break :blk p - back;
            };
            // ref.len includes the trailing NUL.
            if (ref.len == 0 or name_start + ref.len > self.buf.len) return error.ReadFailed;
            name = self.buf[name_start .. name_start + ref.len - 1];
            p += @sizeOf(AttrRef);
        }

        if (ret.commonattr & ATTR_CMN_OBJTYPE != 0) {
            meta.kind = switch (readUnaligned(u32, self.buf, p)) {
                VREG => .file,
                VDIR => .directory,
                VLNK => .sym_link,
                else => .unknown,
            };
            p += 4;
        }

        if (ret.commonattr & ATTR_CMN_MODTIME != 0) {
            meta.mtime = timestamp(readUnaligned(Timespec, self.buf, p));
            p += @sizeOf(Timespec);
        }
        if (ret.commonattr & ATTR_CMN_CHGTIME != 0) {
            meta.ctime = timestamp(readUnaligned(Timespec, self.buf, p));
            p += @sizeOf(Timespec);
        }
        if (ret.commonattr & ATTR_CMN_ACCTIME != 0) {
            meta.atime = timestamp(readUnaligned(Timespec, self.buf, p));
            p += @sizeOf(Timespec);
        }
        if (ret.commonattr & ATTR_CMN_ACCESSMASK != 0) {
            meta.permissions = .fromMode(@intCast(readUnaligned(u32, self.buf, p) & 0o7777));
            p += 4;
        }
        if (ret.commonattr & ATTR_CMN_FILEID != 0) {
            meta.inode = readUnaligned(u64, self.buf, p);
            p += 8;
        }

        if (meta.kind == .directory) {
            if (ret.dirattr & ATTR_DIR_LINKCOUNT != 0) {
                meta.nlink = @intCast(readUnaligned(u32, self.buf, p));
                p += 4;
            }
        } else {
            if (ret.fileattr & ATTR_FILE_LINKCOUNT != 0) {
                meta.nlink = @intCast(readUnaligned(u32, self.buf, p));
                p += 4;
            }
            if (ret.fileattr & ATTR_FILE_DATALENGTH != 0) {
                meta.size = readUnaligned(u64, self.buf, p);
                p += 8;
            }
        }

        if (name.len == 0) continue :outer;

        const len = self.dir_len + name.len;
        if (len > max_path_len) return error.NameTooLong;
        @memcpy(self.path_buf[self.dir_len..len], name);

        return .{
            .path = self.path_buf[0..len],
            .name = self.path_buf[self.dir_len..len],
            .meta = meta,
        };
    }
}

pub const AttrList = extern struct {
    bitmapcount: u16,
    reserved: u16 = 0,
    commonattr: u32 = 0,
    volattr: u32 = 0,
    dirattr: u32 = 0,
    fileattr: u32 = 0,
    forkattr: u32 = 0,
};

pub const AttributeSet = extern struct {
    commonattr: u32,
    volattr: u32,
    dirattr: u32,
    fileattr: u32,
    forkattr: u32,
};

const ATTR_BIT_MAP_COUNT: u16 = 5;

// <sys/attr.h> common attribute bits
const ATTR_CMN_NAME: u32 = 0x00000001;
const ATTR_CMN_OBJTYPE: u32 = 0x00000008;
const ATTR_CMN_MODTIME: u32 = 0x00000400;
const ATTR_CMN_CHGTIME: u32 = 0x00000800;
const ATTR_CMN_ACCTIME: u32 = 0x00001000;
const ATTR_CMN_ACCESSMASK: u32 = 0x00020000;
const ATTR_CMN_FILEID: u32 = 0x02000000;
const ATTR_CMN_ERROR: u32 = 0x20000000;
const ATTR_CMN_RETURNED_ATTRS: u32 = 0x80000000;

const ATTR_DIR_LINKCOUNT: u32 = 0x00000001;

const ATTR_FILE_LINKCOUNT: u32 = 0x00000001;
const ATTR_FILE_DATALENGTH: u32 = 0x00000200;

const FSOPT_NOFOLLOW: u64 = 0x00000001;

// <sys/vnode.h> object types
const VREG: u32 = 1;
const VDIR: u32 = 2;
const VLNK: u32 = 5;

const Timespec = extern struct { sec: i64, nsec: i64 };
const AttrRef = extern struct { off: i32, len: u32 };

extern "c" fn getattrlistbulk(
    dirfd: c_int,
    alist: *const AttrList,
    attrbuf: *anyopaque,
    bufsize: usize,
    options: u64,
) c_int;

extern "c" fn __getdirentries64(fd: c_int, buf: [*]u8, bufsize: usize, basep: *u64) isize;

/// macOS `struct dirent` (64-bit inode): ino(8) seekoff(8) reclen(2)
pub const DIRENT_TYPE_OFF = 20;
pub const DIRENT_NAME_OFF = 21;

pub const DType = struct {
    pub const UNKNOWN: u8 = 0;
    pub const DIR: u8 = 4;
    pub const REG: u8 = 8;
    pub const LNK: u8 = 10;
};

inline fn readUnaligned(comptime T: type, buf: []const u8, pos: usize) T {
    var v: T = undefined;
    @memcpy(@as([*]u8, @ptrCast(&v))[0..@sizeOf(T)], buf[pos..][0..@sizeOf(T)]);
    return v;
}

inline fn timestamp(ts: Timespec) std.Io.Timestamp {
    return .fromNanoseconds(@as(i96, ts.sec) * std.time.ns_per_s + ts.nsec);
}
