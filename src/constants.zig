const std = @import("std");
const mem = std.mem;
const builtin = @import("builtin");

pub const KiB = 1 << 10;
pub const MiB = 1 << 20;

pub const max_path_len = 4096;
pub const simd_chunk_bytes = 16;

pub const profiler_message_size_max = 1 * MiB;
pub const profiler_client_recv_size = 64 * KiB;
pub const profiler_server_send_size = 64 * KiB;
pub const profiler_connect_backoff_min_ms = 200;
pub const profiler_connect_backoff_max_ms = 5000;
pub const profiler_session_name_max = 256;
pub const profiler_thread_name_max = 64;

pub const profiler_client_quit_ms = 1000;
pub const profiler_handshake_timeout_ms = 3000;
pub const profiler_tcp_keepidle_s = 5;
pub const profiler_tcp_keepintvl_s = 2;
pub const profiler_tcp_keepcnt = 3;
pub const profiler_thread_queue_size = 32768;
pub const profiler_cmd_queue_size = 1024;

pub const scanner_update_interval = if (builtin.mode == .debug) 2000 else 100;

pub const entities_capacity = 128;
