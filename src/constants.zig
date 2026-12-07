const std = @import("std");
const mem = std.mem;

pub const max_path_len = 4096;
pub const simd_chunk_bytes = 16;
