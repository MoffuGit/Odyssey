const std = @import("std");
const mem = std.mem;
const builtin = @import("builtin");

pub const KiB = 1 << 10;
pub const MiB = 1 << 20;

pub const max_path_len = 4096;
pub const simd_chunk_bytes = 16;

pub const profiler_handshake_timeout_ms = 3000;

pub const scanner_update_interval = if (builtin.mode == .debug) 2000 else 100;

pub const entities_capacity = 128;
