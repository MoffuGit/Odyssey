const std = @import("std");
const mem = std.mem;
const builtin = @import("builtin");

pub const MiB = 1 << 20;

pub const max_path_len = 4096;
pub const simd_chunk_bytes = 16;

pub const profiler_message_size_max = 1 * MiB;
pub const profiler_connect_backoff_min_ms = 200;
pub const profiler_connect_backoff_max_ms = 5000;

pub const scanner_update_interval = if (builtin.mode == .debug) 2000 else 100;
