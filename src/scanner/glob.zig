//! Glob matching used by the gitignore matcher: fnmatch-style segment
//! matching, bash extended globs (opt-in via `Flags.extglob`), `**` path
//! matching and SIMD path helpers.
// SOURCE: https://github.com/dmtrKovalenko/zlob/tree/main
// (src/fnmatch.zig, src/path_matcher.zig, src/compiled_pattern.zig, src/pattern_context.zig)
// LICENSE: [ZLOB]

const std = @import("std");
const mem = std.mem;
const builtin = @import("builtin");

const path_sep_is_windows = builtin.os.tag == .windows;

/// True when `ch` is a path separator on the current platform.
pub inline fn isPathSep(ch: u8) bool {
    return ch == '/' or (path_sep_is_windows and ch == '\\');
}

pub fn indexOfCharSIMD(s: []const u8, needle: u8) ?usize {
    const vec_len = std.simd.suggestVectorLength(u8) orelse 16;

    if (s.len >= vec_len) {
        const Vec = @Vector(vec_len, u8);
        const MaskInt = @Int(.unsigned, vec_len);
        const needle_vec: Vec = @splat(needle);
        var i: usize = 0;
        while (i + vec_len <= s.len) : (i += vec_len) {
            const chunk: Vec = s[i..][0..vec_len].*;
            const mask = @as(MaskInt, @bitCast(chunk == needle_vec));
            if (mask != 0) return i + @ctz(mask);
        }

        for (s[i..], i..) |c, idx| {
            if (c == needle) return idx;
        }
        return null;
    }
    return mem.indexOfScalar(u8, s, needle);
}

/// SIMD-accelerated check for basic glob wildcards (*, ?, [).
pub fn hasWildcardsBasic(s: []const u8) bool {
    const vec_len = std.simd.suggestVectorLength(u8) orelse 16;

    if (s.len >= vec_len) {
        const Vec = @Vector(vec_len, u8);
        const MaskInt = @Int(.unsigned, vec_len);
        const star_vec: Vec = @splat('*');
        const question_vec: Vec = @splat('?');
        const bracket_vec: Vec = @splat('[');

        var i: usize = 0;
        while (i + vec_len <= s.len) : (i += vec_len) {
            const chunk: Vec = s[i..][0..vec_len].*;
            const has_star = chunk == star_vec;
            const has_question = chunk == question_vec;
            const has_bracket = chunk == bracket_vec;
            const combined = has_star | has_question | has_bracket;
            const mask = @as(MaskInt, @bitCast(combined));
            if (mask != 0) return true;
        }
        for (s[i..]) |ch| {
            if (ch == '*' or ch == '?' or ch == '[') return true;
        }
        return false;
    }
    for (s) |ch| {
        if (ch == '*' or ch == '?' or ch == '[') return true;
    }
    return false;
}

/// Check if pattern contains extglob sequences: ?( *( +( @( !(
/// These are two-character sequences where the second char is '('
/// Uses SIMD to quickly scan for '(' characters, then checks preceding byte.
pub fn containsExtglob(s: []const u8) bool {
    if (s.len < 2) return false;

    const vec_len = std.simd.suggestVectorLength(u8) orelse 16;

    if (s.len >= vec_len + 1) {
        const Vec = @Vector(vec_len, u8);
        const MaskInt = @Int(.unsigned, vec_len);
        const paren_vec: Vec = @splat('(');

        // Start from index 1 since we need to check s[i-1]
        var i: usize = 1;
        while (i + vec_len <= s.len) : (i += vec_len) {
            const chunk: Vec = s[i..][0..vec_len].*;
            const mask = @as(MaskInt, @bitCast(chunk == paren_vec));
            if (mask != 0) {
                // Found '(' in this chunk - check preceding bytes
                var remaining_mask = mask;
                while (remaining_mask != 0) {
                    const bit_pos = @ctz(remaining_mask);
                    const paren_idx = i + bit_pos;
                    // Check if preceding character is an extglob prefix
                    switch (s[paren_idx - 1]) {
                        '?', '*', '+', '@', '!' => return true,
                        else => {},
                    }
                    // Clear this bit
                    remaining_mask &= remaining_mask - 1;
                }
            }
        }

        // Handle remainder
        while (i < s.len) : (i += 1) {
            if (s[i] == '(') {
                switch (s[i - 1]) {
                    '?', '*', '+', '@', '!' => return true,
                    else => {},
                }
            }
        }
        return false;
    }

    // Fallback for short strings
    var i: usize = 0;
    while (i + 1 < s.len) : (i += 1) {
        if (s[i + 1] == '(') {
            switch (s[i]) {
                '?', '*', '+', '@', '!' => return true,
                else => {},
            }
        }
    }
    return false;
}

/// Maximum number of path components the in-memory matcher can split a path
/// into.
pub const MAX_PATH_COMPONENTS: usize = 128;

/// Split `path` into components on `/` (and `\\` on Windows) using the
/// caller's buffer. Returns null when `path` would produce more components
/// than `buffer` can hold — callers must treat that as a no-match rather than
/// silently operating on a truncated component slice (a partial split would
/// drop trailing components and produce false negatives on doublestar
/// patterns).
pub fn splitPathComponentsNormalized(path: []const u8, buffer: [][]const u8) ?[][]const u8 {
    const vec_len = std.simd.suggestVectorLength(u8) orelse 16;

    if (path.len >= vec_len) {
        const Vec = @Vector(vec_len, u8);
        const MaskInt = @Int(.unsigned, vec_len);
        const slash_vec: Vec = @splat('/');
        const back_vec: Vec = @splat('\\');
        var idx: usize = 0;
        var start: usize = 0;
        var i: usize = 0;

        while (i + vec_len <= path.len) : (i += vec_len) {
            const chunk: Vec = path[i..][0..vec_len].*;
            const slash_mask = @as(MaskInt, @bitCast(chunk == slash_vec));
            var mask = if (path_sep_is_windows)
                slash_mask | @as(MaskInt, @bitCast(chunk == back_vec))
            else
                slash_mask;
            while (mask != 0) {
                const offset = @ctz(mask);
                const pos = i + offset;
                if (pos > start) {
                    if (idx >= buffer.len) return null;
                    buffer[idx] = path[start..pos];
                    idx += 1;
                }
                start = pos + 1;
                mask &= mask - 1;
            }
        }

        while (i < path.len) : (i += 1) {
            if (isPathSep(path[i])) {
                if (i > start) {
                    if (idx >= buffer.len) return null;
                    buffer[idx] = path[start..i];
                    idx += 1;
                }
                start = i + 1;
            }
        }

        if (start < path.len) {
            if (idx >= buffer.len) return null;
            buffer[idx] = path[start..];
            idx += 1;
        }

        return buffer[0..idx];
    }

    // Fallback for short paths.
    var idx: usize = 0;
    var seg_start: usize = 0;
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        if (isPathSep(path[i])) {
            if (i > seg_start) {
                if (idx >= buffer.len) return null;
                buffer[idx] = path[seg_start..i];
                idx += 1;
            }
            seg_start = i + 1;
        }
    }
    if (seg_start < path.len) {
        if (idx >= buffer.len) return null;
        buffer[idx] = path[seg_start..];
        idx += 1;
    }
    return buffer[0..idx];
}

// ============================================================================
// fnmatch
// ============================================================================

pub const Flags = struct {
    /// Treat backslash as a literal character instead of an escape.
    noescape: bool = false,
    /// Enable bash extended globs: ?() *() +() @() !()
    extglob: bool = false,
};

/// Match a string against a pattern with flags.
pub inline fn fnmatch(pattern: []const u8, string: []const u8, flags: Flags) bool {
    if (flags.extglob and containsExtglob(pattern)) {
        return matchExtglob(pattern, string);
    }
    return fnmatchCore(pattern, string, !flags.noescape);
}

fn fnmatchCore(pattern: []const u8, string: []const u8, enable_escapes: bool) bool {
    var pi: usize = 0;
    var si: usize = 0;

    // Fast path: scan literal prefix before first wildcard or escape.
    // This avoids per-character switch overhead for the common case of
    // patterns like "src/foo/bar*.zig" where most chars are literal.
    while (pi < pattern.len) {
        const p = pattern[pi];
        if (p == '*' or p == '?' or p == '[') break;
        if (enable_escapes and p == '\\') break;
        if (si >= string.len or string[si] != p) return false;
        pi += 1;
        si += 1;
    }

    // If pattern exhausted after literal prefix, check if string also exhausted
    if (pi >= pattern.len) return si == string.len;

    // Saved positions for star backtracking (only one star needs to be active
    // at a time — a new star supersedes the previous one)
    var star_pi: usize = 0;
    var star_si: usize = 0;
    var have_star = false;

    while (si < string.len or pi < pattern.len) {
        if (pi < pattern.len) {
            const pc = pattern[pi];

            // Handle POSIX escape sequences
            if (enable_escapes and pc == '\\') {
                if (pi + 1 < pattern.len) {
                    pi += 1; // skip backslash, look at escaped char
                    if (si < string.len and pattern[pi] == string[si]) {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                } else {
                    // Trailing backslash — match literal backslash
                    if (si < string.len and string[si] == '\\') {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                }
                // Fall through to star backtrack
                if (have_star and star_si < string.len) {
                    pi = star_pi;
                    star_si += 1;
                    si = star_si;
                    continue;
                }
                return false;
            }

            switch (pc) {
                '*' => {
                    // Skip consecutive stars (** treated same as * here)
                    pi += 1;
                    while (pi < pattern.len and pattern[pi] == '*') pi += 1;

                    // If star is at end of pattern, it matches everything
                    if (pi >= pattern.len) return true;

                    // SIMD optimization: if the next pattern char after * is a literal,
                    // use simdFindChar to jump directly to candidate positions in the
                    // string instead of advancing one char at a time on each backtrack.
                    const next_pc = pattern[pi];
                    const next_is_literal = next_pc != '*' and next_pc != '?' and next_pc != '[' and
                        !(enable_escapes and next_pc == '\\');
                    if (next_is_literal) {
                        // Find next occurrence of the literal char starting from si
                        if (simdFindChar(string[si..], next_pc)) |offset| {
                            star_pi = pi;
                            star_si = si + offset; // will be incremented on backtrack
                            si = si + offset;
                            have_star = true;
                        } else {
                            // Literal char not found anywhere — no match possible
                            return false;
                        }
                    } else {
                        // Save position for backtracking
                        star_pi = pi;
                        star_si = si;
                        have_star = true;
                    }
                    continue;
                },
                '?' => {
                    if (si < string.len) {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                    // else fall through to star backtrack
                },
                '[' => {
                    if (si < string.len) {
                        const result = matchBracketBitmap(pattern, pi, string[si]);
                        if (result.matched) {
                            pi = result.new_pi;
                            si += 1;
                            continue;
                        }
                    }
                    // else fall through to star backtrack
                },
                else => {
                    if (si < string.len and pc == string[si]) {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                    // else fall through to star backtrack
                },
            }
        }

        // Mismatch — try to backtrack to last star
        if (have_star and star_si < string.len) {
            star_si += 1;
            // SIMD-accelerated backtrack: if the char after * is a literal,
            // jump to its next occurrence instead of trying every position
            if (star_pi < pattern.len) {
                const next_pc = pattern[star_pi];
                const next_is_literal = next_pc != '*' and next_pc != '?' and next_pc != '[' and
                    !(enable_escapes and next_pc == '\\');
                if (next_is_literal) {
                    if (simdFindChar(string[star_si..], next_pc)) |offset| {
                        star_si += offset;
                    } else {
                        return false;
                    }
                }
            }
            pi = star_pi;
            si = star_si;
            continue;
        }

        return false;
    }

    return true;
}

// ============================================================================
// SIMD utilities
// ============================================================================
fn simdFindChar(haystack: []const u8, needle: u8) ?usize {
    const vec_len = std.simd.suggestVectorLength(u8) orelse 16;

    if (haystack.len >= vec_len) {
        const Vec = @Vector(vec_len, u8);
        const MaskInt = @Int(.unsigned, vec_len);
        const needle_vec: Vec = @splat(needle);

        var i: usize = 0;
        while (i + vec_len <= haystack.len) : (i += vec_len) {
            const chunk: Vec = haystack[i..][0..vec_len].*;
            const matches = chunk == needle_vec;
            const mask = @as(MaskInt, @bitCast(matches));
            if (mask != 0) {
                return i + @ctz(mask);
            }
        }
        for (haystack[i..], i..) |ch, idx| {
            if (ch == needle) return idx;
        }
        return null;
    }
    // Fallback for short strings
    for (haystack, 0..) |ch, idx| {
        if (ch == needle) return idx;
    }
    return null;
}

/// Match a bracket expression starting at pattern[bracket_pos] (the '[').
/// Returns whether the character matched and the pattern index after the closing ']'.
/// Handles negation (! and ^), ranges (a-z), and POSIX classes ([[:alpha:]]).
inline fn matchBracketBitmap(pattern: []const u8, bracket_pos: usize, ch: u8) struct { matched: bool, new_pi: usize } {
    var pi = bracket_pos + 1; // skip '['
    if (pi >= pattern.len) return .{ .matched = false, .new_pi = pi };

    var negate = false;
    if (pattern[pi] == '!' or pattern[pi] == '^') {
        negate = true;
        pi += 1;
    }

    const bracket_start = pi;

    // Build a 256-bit bitmap for the character set
    var bitmap: [32]u8 = @splat(0);

    while (pi < pattern.len) {
        const set_c = pattern[pi];

        // First character is always part of set (even if it's ']')
        if (set_c == ']' and pi > bracket_start) break;

        // Check for POSIX character class [[:class:]]
        if (set_c == '[' and pi + 2 < pattern.len and pattern[pi + 1] == ':') {
            const class_result = parsePosixCharClass(pattern, pi);
            if (class_result.valid) {
                addPosixClassToBitmap(&bitmap, class_result.class_type);
                pi = class_result.end_pi;
                continue;
            }
        }

        pi += 1;

        if (pi + 1 < pattern.len and pattern[pi] == '-' and pattern[pi + 1] != ']') {
            // Range like [a-z]
            pi += 1;
            const range_end = pattern[pi];
            pi += 1;
            setBitmapRange(&bitmap, set_c, range_end);
        } else {
            // Single character
            bitmap[set_c >> 3] |= @as(u8, 1) << @as(u3, @truncate(set_c & 7));
        }
    }

    // Skip the closing ']'
    if (pi < pattern.len and pattern[pi] == ']') pi += 1;

    // Branchless bitmap lookup
    var matched = (bitmap[ch >> 3] & (@as(u8, 1) << @as(u3, @truncate(ch & 7)))) != 0;
    if (negate) matched = !matched;

    return .{ .matched = matched, .new_pi = pi };
}

const PosixCharClass = enum {
    alpha,
    digit,
    alnum,
    space,
    blank,
    lower,
    upper,
    punct,
    xdigit,
    cntrl,
    graph,
    print,
    invalid,
};

fn parsePosixCharClass(pattern: []const u8, start_pi: usize) struct { valid: bool, class_type: PosixCharClass, end_pi: usize } {
    if (start_pi + 2 >= pattern.len) return .{ .valid = false, .class_type = .invalid, .end_pi = start_pi };
    if (pattern[start_pi] != '[' or pattern[start_pi + 1] != ':') {
        return .{ .valid = false, .class_type = .invalid, .end_pi = start_pi };
    }

    var pi = start_pi + 2;
    const class_start = pi;

    while (pi + 1 < pattern.len) {
        if (pattern[pi] == ':' and pattern[pi + 1] == ']') {
            const class_name = pattern[class_start..pi];
            const class_type = getPosixClassType(class_name);
            if (class_type != .invalid) {
                return .{ .valid = true, .class_type = class_type, .end_pi = pi + 2 };
            }
            return .{ .valid = false, .class_type = .invalid, .end_pi = start_pi };
        }
        pi += 1;
    }

    return .{ .valid = false, .class_type = .invalid, .end_pi = start_pi };
}

fn getPosixClassType(name: []const u8) PosixCharClass {
    if (mem.eql(u8, name, "alpha")) return .alpha;
    if (mem.eql(u8, name, "digit")) return .digit;
    if (mem.eql(u8, name, "alnum")) return .alnum;
    if (mem.eql(u8, name, "space")) return .space;
    if (mem.eql(u8, name, "blank")) return .blank;
    if (mem.eql(u8, name, "lower")) return .lower;
    if (mem.eql(u8, name, "upper")) return .upper;
    if (mem.eql(u8, name, "punct")) return .punct;
    if (mem.eql(u8, name, "xdigit")) return .xdigit;
    if (mem.eql(u8, name, "cntrl")) return .cntrl;
    if (mem.eql(u8, name, "graph")) return .graph;
    if (mem.eql(u8, name, "print")) return .print;
    return .invalid;
}

/// Comptime-precomputed 256-bit bitmap for each POSIX character class.
fn posixClassBitmap(comptime class_type: PosixCharClass) [32]u8 {
    var bitmap: [32]u8 = @splat(0);
    switch (class_type) {
        .alpha => {
            addRangeToBitmap(&bitmap, 'A', 'Z');
            addRangeToBitmap(&bitmap, 'a', 'z');
        },
        .digit => {
            addRangeToBitmap(&bitmap, '0', '9');
        },
        .alnum => {
            addRangeToBitmap(&bitmap, 'A', 'Z');
            addRangeToBitmap(&bitmap, 'a', 'z');
            addRangeToBitmap(&bitmap, '0', '9');
        },
        .space => {
            const space_chars = [_]u8{ ' ', '\t', '\n', '\r', 0x0C, 0x0B };
            for (space_chars) |sc| {
                bitmap[sc >> 3] |= @as(u8, 1) << @as(u3, @truncate(sc & 7));
            }
        },
        .blank => {
            bitmap[' ' >> 3] |= @as(u8, 1) << @as(u3, @truncate(' ' & 7));
            bitmap['\t' >> 3] |= @as(u8, 1) << @as(u3, @truncate('\t' & 7));
        },
        .lower => {
            addRangeToBitmap(&bitmap, 'a', 'z');
        },
        .upper => {
            addRangeToBitmap(&bitmap, 'A', 'Z');
        },
        .punct => {
            const punct_chars = "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~";
            for (punct_chars) |pc| {
                bitmap[pc >> 3] |= @as(u8, 1) << @as(u3, @truncate(pc & 7));
            }
        },
        .xdigit => {
            addRangeToBitmap(&bitmap, '0', '9');
            addRangeToBitmap(&bitmap, 'A', 'F');
            addRangeToBitmap(&bitmap, 'a', 'f');
        },
        .cntrl => {
            addRangeToBitmap(&bitmap, 0x00, 0x1F);
            bitmap[0x7F >> 3] |= @as(u8, 1) << @as(u3, @truncate(0x7F & 7));
        },
        .graph => {
            addRangeToBitmap(&bitmap, 0x21, 0x7E);
        },
        .print => {
            addRangeToBitmap(&bitmap, 0x20, 0x7E);
        },
        .invalid => {},
    }
    return bitmap;
}

/// Lookup table of precomputed POSIX class bitmaps, indexed by enum value.
const posix_class_bitmaps = blk: {
    const classes = std.meta.tags(PosixCharClass);
    var table: [classes.len][32]u8 = undefined;
    for (classes) |class| {
        table[@backingInt(class)] = posixClassBitmap(class);
    }
    break :blk table;
};

fn addPosixClassToBitmap(bitmap: *[32]u8, class_type: PosixCharClass) void {
    const class_bits: @Vector(32, u8) = posix_class_bitmaps[@backingInt(class_type)];
    const current: @Vector(32, u8) = bitmap.*;
    bitmap.* = current | class_bits;
}

inline fn addRangeToBitmap(bitmap: *[32]u8, start: u8, end: u8) void {
    setBitmapRange(bitmap, start, end);
}

/// Set all bits in [start, end] using byte-wide masks instead of one bit per
/// iteration. Equivalent to looping start..end and OR-ing each bit, but does
/// at most 32 byte stores regardless of range width.
inline fn setBitmapRange(bitmap: *[32]u8, start: u8, end: u8) void {
    if (start > end) return;
    const first_byte: usize = start >> 3;
    const last_byte: usize = end >> 3;
    const first_mask = @as(u8, 0xFF) << @as(u3, @truncate(start & 7));
    const last_mask = @as(u8, 0xFF) >> @as(u3, @truncate(7 - (end & 7)));
    if (first_byte == last_byte) {
        bitmap[first_byte] |= first_mask & last_mask;
        return;
    }
    bitmap[first_byte] |= first_mask;
    var b = first_byte + 1;
    while (b < last_byte) : (b += 1) {
        bitmap[b] = 0xFF;
    }
    bitmap[last_byte] |= last_mask;
}

// Extended glob from bash (extglob)
//
// Implements bash-style extended globbing patterns:
// - ?(pattern-list) - zero or one occurrence
// - *(pattern-list) - zero or more occurrences
// - +(pattern-list) - one or more occurrences
// - @(pattern-list) - exactly one of the patterns
// - !(pattern-list) - anything except the patterns
//
// Pattern-list is '|'-separated. Nested extglobs are NOT supported.
// Standalone !(pattern) at pattern start is NOT supported; use *.!(js) instead.

pub const ExtglobType = enum {
    /// ?(pattern-list) - zero or one occurrence
    question,
    /// *(pattern-list) - zero or more occurrences
    star,
    /// +(pattern-list) - one or more occurrences
    plus,
    /// @(pattern-list) - exactly one of the patterns
    at,
    /// !(pattern-list) - anything except the patterns
    not,
};

/// Detect if an extglob starts at the given position.
pub fn detectExtglobAt(pattern: []const u8, pos: usize) ?ExtglobType {
    if (pos >= pattern.len) return null;
    if (pos + 1 >= pattern.len) return null;
    if (pattern[pos + 1] != '(') return null;

    return switch (pattern[pos]) {
        '?' => .question,
        '*' => .star,
        '+' => .plus,
        '@' => .at,
        '!' => .not,
        else => null,
    };
}

/// Find the matching closing parenthesis for an extglob.
/// Handles nested parentheses correctly.
pub fn findClosingParen(pattern: []const u8, open_pos: usize) ?usize {
    if (open_pos >= pattern.len or pattern[open_pos] != '(') return null;

    var depth: usize = 1;
    var i = open_pos + 1;

    while (i < pattern.len) : (i += 1) {
        switch (pattern[i]) {
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            '\\' => {
                if (i + 1 < pattern.len) i += 1;
            },
            else => {},
        }
    }

    return null;
}

// alternatives are not using the same code as braces because extglob
// is very complicated and allows absolute mixing of thos thus it's hard to keep
// the code shared (the extglob support was mostly written by llm)
pub fn splitAlternatives(content: []const u8, buffer: *[32][]const u8) [][]const u8 {
    var count: usize = 0;
    var start: usize = 0;
    var depth: usize = 0;
    var i: usize = 0;

    while (i < content.len) : (i += 1) {
        switch (content[i]) {
            '(' => depth += 1,
            ')' => {
                if (depth > 0) depth -= 1;
            },
            '|' => {
                if (depth == 0) {
                    if (count < 32) {
                        buffer[count] = content[start..i];
                        count += 1;
                    }
                    start = i + 1;
                }
            },
            '\\' => {
                if (i + 1 < content.len) i += 1;
            },
            else => {},
        }
    }

    // Add the last alternative
    if (count < 32) {
        buffer[count] = content[start..];
        count += 1;
    }

    return buffer[0..count];
}

/// Match a string against a pattern containing extglob constructs.
pub fn matchExtglob(pattern: []const u8, string: []const u8) bool {
    return matchExtglobImpl(pattern, string, 0, 0);
}

fn matchExtglobImpl(pattern: []const u8, string: []const u8, pat_start: usize, str_start: usize) bool {
    var pi = pat_start;
    var si = str_start;

    // Saved positions for star backtracking
    var star_pi: usize = 0;
    var star_si: usize = 0;
    var have_star = false;

    while (si < string.len or pi < pattern.len) {
        if (pi < pattern.len) {
            // Check for extglob at current position
            if (detectExtglobAt(pattern, pi)) |ext_type| {
                const open_paren = pi + 1;
                const close_paren = findClosingParen(pattern, open_paren) orelse {
                    // Malformed extglob — treat prefix char as literal
                    if (si < string.len and string[si] == pattern[pi]) {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                    if (have_star and star_si < string.len) {
                        pi = star_pi;
                        star_si += 1;
                        si = star_si;
                        continue;
                    }
                    return false;
                };

                const content = pattern[open_paren + 1 .. close_paren];
                const rest_pattern = pattern[close_paren + 1 ..];

                var alt_buffer: [32][]const u8 = undefined;
                const alternatives = splitAlternatives(content, &alt_buffer);

                // Try matching the extglob construct.
                // If it succeeds, we're done (rest_pattern handles the tail).
                // If it fails and we have a saved star, backtrack.
                if (matchExtglobType(ext_type, alternatives, rest_pattern, string, si)) {
                    return true;
                }

                // Extglob didn't match — try star backtrack
                if (have_star and star_si < string.len) {
                    pi = star_pi;
                    star_si += 1;
                    si = star_si;
                    continue;
                }
                return false;
            }

            const ch = pattern[pi];

            switch (ch) {
                '*' => {
                    pi += 1;
                    while (pi < pattern.len and pattern[pi] == '*') pi += 1;
                    star_pi = pi;
                    star_si = si;
                    have_star = true;
                    continue;
                },
                '?' => {
                    if (si < string.len) {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                },
                '[' => {
                    if (si < string.len) {
                        const result = matchBracketBitmap(pattern, pi, string[si]);
                        if (result.matched) {
                            pi = result.new_pi;
                            si += 1;
                            continue;
                        }
                    }
                },
                '\\' => {
                    if (pi + 1 < pattern.len) {
                        pi += 1;
                        if (si < string.len and pattern[pi] == string[si]) {
                            pi += 1;
                            si += 1;
                            continue;
                        }
                    }
                    // Fall through to star backtrack
                    if (have_star and star_si < string.len) {
                        pi = star_pi;
                        star_si += 1;
                        si = star_si;
                        continue;
                    }
                    return false;
                },
                else => {
                    if (si < string.len and ch == string[si]) {
                        pi += 1;
                        si += 1;
                        continue;
                    }
                },
            }
        }

        // Mismatch — try to backtrack to last star
        if (have_star and star_si < string.len) {
            pi = star_pi;
            star_si += 1;
            si = star_si;
            continue;
        }

        return false;
    }

    return true;
}

fn matchExtglobType(
    ext_type: ExtglobType,
    alternatives: []const []const u8,
    rest_pattern: []const u8,
    string: []const u8,
    str_pos: usize,
) bool {
    return switch (ext_type) {
        .at => matchAt(alternatives, rest_pattern, string, str_pos),
        .question => matchQuestion(alternatives, rest_pattern, string, str_pos),
        .star => matchStar(alternatives, rest_pattern, string, str_pos),
        .plus => matchPlus(alternatives, rest_pattern, string, str_pos),
        .not => matchNot(alternatives, rest_pattern, string, str_pos),
    };
}

/// @(a|b) - Match exactly one of the alternatives
fn matchAt(alternatives: []const []const u8, rest_pattern: []const u8, string: []const u8, str_pos: usize) bool {
    for (alternatives) |alt| {
        if (tryMatchAlternative(alt, rest_pattern, string, str_pos)) return true;
    }
    return false;
}

/// ?(a|b) - Match zero or one occurrence
fn matchQuestion(alternatives: []const []const u8, rest_pattern: []const u8, string: []const u8, str_pos: usize) bool {
    // Zero occurrences
    if (matchExtglobImpl(rest_pattern, string, 0, str_pos)) return true;
    // One occurrence
    return matchAt(alternatives, rest_pattern, string, str_pos);
}

/// *(a|b) - Match zero or more occurrences
fn matchStar(alternatives: []const []const u8, rest_pattern: []const u8, string: []const u8, str_pos: usize) bool {
    // Zero occurrences
    if (matchExtglobImpl(rest_pattern, string, 0, str_pos)) return true;
    // One or more
    return matchPlus(alternatives, rest_pattern, string, str_pos);
}

/// +(a|b) - Match one or more occurrences
fn matchPlus(alternatives: []const []const u8, rest_pattern: []const u8, string: []const u8, str_pos: usize) bool {
    // Use a visited bitset to avoid exponential re-exploration of the same string positions.
    // Supports strings up to 1024 chars; beyond that falls back to unguarded recursion.
    var visited: [1024 / 8]u8 = @splat(0);
    return matchPlusInner(alternatives, rest_pattern, string, str_pos, &visited);
}

fn matchPlusInner(alternatives: []const []const u8, rest_pattern: []const u8, string: []const u8, str_pos: usize, visited: *[1024 / 8]u8) bool {
    // Memoization: if we've already tried this str_pos and it failed, skip it
    if (str_pos < 1024) {
        const byte_idx = str_pos >> 3;
        const bit_mask = @as(u8, 1) << @as(u3, @truncate(str_pos & 7));
        if (visited[byte_idx] & bit_mask != 0) return false;
        visited[byte_idx] |= bit_mask;
    }

    for (alternatives) |alt| {
        var end_pos = str_pos;
        while (end_pos <= string.len) : (end_pos += 1) {
            const candidate = string[str_pos..end_pos];
            if (fnmatchCore(alt, candidate, true)) {
                if (matchExtglobImpl(rest_pattern, string, 0, end_pos)) return true;
                if (end_pos > str_pos) {
                    if (matchPlusInner(alternatives, rest_pattern, string, end_pos, visited)) return true;
                }
            }
        }
    }
    return false;
}

/// !(a|b) - Match anything except the alternatives
fn matchNot(alternatives: []const []const u8, rest_pattern: []const u8, string: []const u8, str_pos: usize) bool {
    var end_pos = str_pos;
    while (end_pos <= string.len) : (end_pos += 1) {
        const candidate = string[str_pos..end_pos];

        var matches_any = false;
        for (alternatives) |alt| {
            if (fnmatchCore(alt, candidate, true)) {
                matches_any = true;
                break;
            }
        }

        if (!matches_any) {
            if (matchExtglobImpl(rest_pattern, string, 0, end_pos)) return true;
        }
    }

    return false;
}

fn tryMatchAlternative(alt: []const u8, rest_pattern: []const u8, string: []const u8, str_pos: usize) bool {
    var end_pos = str_pos;
    while (end_pos <= string.len) : (end_pos += 1) {
        const candidate = string[str_pos..end_pos];
        if (fnmatchCore(alt, candidate, true)) {
            if (matchExtglobImpl(rest_pattern, string, 0, end_pos)) return true;
        }
    }
    return false;
}

// ============================================================================
// Path matching
// ============================================================================

/// Match pre-split pattern segments against a path that still needs splitting.
pub fn matchGlobSimplePresplit(pat_segments: [][]const u8, path: []const u8) bool {
    var path_segments_buf: [MAX_PATH_COMPONENTS][]const u8 = undefined;
    if (splitPathComponentsNormalized(path, &path_segments_buf)) |path_segments| {
        return matchSegmentsSimple(pat_segments, path_segments, 0, 0);
    }

    // Deep paths exceed the fixed stack buffer. Match directly against the raw
    // path instead of turning a valid pattern into a false negative or
    // allocating on this hot path.
    return matchSegmentsStreaming(pat_segments, path, 0, 0);
}

/// Match pre-split pattern segments against pre-split path segments.
pub fn matchGlobSimplePresplitWithPath(
    pat_segments: [][]const u8,
    path_segments: [][]const u8,
) bool {
    return matchSegmentsSimple(pat_segments, path_segments, 0, 0);
}

/// True when a pattern segment acts as a recursive `**`
/// (git matcher treats double stars as anything that is more than 2 stars while glibc not)
inline fn isDoubleStarSegment(seg: []const u8) bool {
    return seg.len >= 2 and mem.allEqual(u8, seg, '*');
}

const PathSegment = struct {
    text: []const u8,
    next_offset: usize,
};

inline fn nextPathSegment(path: []const u8, initial_offset: usize) ?PathSegment {
    var start = initial_offset;
    while (start < path.len and isPathSep(path[start])) : (start += 1) {}
    if (start == path.len) return null;

    var end = start;
    while (end < path.len and !isPathSep(path[end])) : (end += 1) {}
    return .{ .text = path[start..end], .next_offset = end };
}

/// Unbounded fallback for paths that do not fit the fixed pre-split buffer.
/// Pattern segments are already compiled; only the path is consumed lazily.
fn matchSegmentsStreaming(
    pattern_segments: []const []const u8,
    path: []const u8,
    initial_pat_idx: usize,
    initial_path_offset: usize,
) bool {
    var pat_idx = initial_pat_idx;
    var path_offset = initial_path_offset;

    while (true) {
        if (pat_idx >= pattern_segments.len) {
            return nextPathSegment(path, path_offset) == null;
        }

        const current_pattern = pattern_segments[pat_idx];
        if (isDoubleStarSegment(current_pattern)) {
            if (pat_idx + 1 >= pattern_segments.len) {
                return nextPathSegment(path, path_offset) != null;
            }

            if (matchSegmentsStreaming(pattern_segments, path, pat_idx + 1, path_offset)) {
                return true;
            }

            var scan_offset = path_offset;
            while (nextPathSegment(path, scan_offset)) |segment| {
                scan_offset = segment.next_offset;
                if (matchSegmentsStreaming(pattern_segments, path, pat_idx + 1, scan_offset)) {
                    return true;
                }
            }
            return false;
        }

        const segment = nextPathSegment(path, path_offset) orelse return false;
        if (!fnmatch(current_pattern, segment.text, .{})) return false;

        pat_idx += 1;
        path_offset = segment.next_offset;
    }
}

/// Core recursive segment matching for `**` patterns (no allocation, no PERIOD).
fn matchSegmentsSimple(
    pattern_segments: []const []const u8,
    path_segments: []const []const u8,
    initial_pat_idx: usize,
    initial_path_idx: usize,
) bool {
    var pat_idx = initial_pat_idx;
    var path_idx = initial_path_idx;

    while (true) {
        if (pat_idx >= pattern_segments.len) {
            return path_idx >= path_segments.len;
        }

        const current_pattern = pattern_segments[pat_idx];

        if (isDoubleStarSegment(current_pattern)) {
            if (pat_idx + 1 >= pattern_segments.len) {
                // A trailing `**` means "everything below", so it has to consume
                // at least one segment: git matches `a/**` against `a/f.txt` but
                // not against `a` itself.
                return path_idx < path_segments.len;
            }

            // Fast path: when the tail after `**` has no further `**`
            // we can quickly match the segment even if it contains additional
            // syntax like ranges or braces (which should be resolved at this point)
            // and save the time by applying full segment matching corpus
            const tail = pattern_segments[pat_idx + 1 ..];
            var tail_has_double_star = false;
            for (tail) |seg| {
                if (isDoubleStarSegment(seg)) {
                    tail_has_double_star = true;
                    break;
                }
            }
            if (!tail_has_double_star) {
                const remaining = path_segments.len - path_idx;
                if (remaining < tail.len) return false;
                const start = path_segments.len - tail.len;
                for (tail, path_segments[start..]) |tail_segment, pattern_segment| {
                    if (!fnmatch(tail_segment, pattern_segment, .{})) return false;
                }
                return true;
            }

            if (matchSegmentsSimple(pattern_segments, path_segments, pat_idx + 1, path_idx)) {
                return true;
            }

            var skip: usize = 1;
            while (path_idx + skip <= path_segments.len) : (skip += 1) {
                if (matchSegmentsSimple(pattern_segments, path_segments, pat_idx + 1, path_idx + skip)) {
                    return true;
                }
            }
            return false;
        }

        if (path_idx >= path_segments.len) {
            return false;
        }

        if (!fnmatch(current_pattern, path_segments[path_idx], .{})) {
            return false;
        }

        pat_idx += 1;
        path_idx += 1;
    }
}

// ============================================================================
// Tests
// ============================================================================

test "fnmatch - basic patterns" {
    try std.testing.expect(fnmatch("*.txt", "file.txt", .{}));
    try std.testing.expect(!fnmatch("*.txt", "file.log", .{}));
    try std.testing.expect(fnmatch("test?", "test1", .{}));
    try std.testing.expect(!fnmatch("test?", "test12", .{}));
}

test "fnmatch - bracket expressions" {
    try std.testing.expect(fnmatch("[abc]", "a", .{}));
    try std.testing.expect(fnmatch("[abc]", "b", .{}));
    try std.testing.expect(!fnmatch("[abc]", "d", .{}));
    try std.testing.expect(fnmatch("[a-z]", "m", .{}));
    try std.testing.expect(!fnmatch("[a-z]", "5", .{}));
}

test "fnmatch - escape sequences" {
    try std.testing.expect(fnmatch("\\*", "*", .{}));
    try std.testing.expect(!fnmatch("\\*", "a", .{}));
    try std.testing.expect(fnmatch("\\?", "?", .{}));
}

test "fnmatch - empty patterns" {
    try std.testing.expect(fnmatch("", "", .{}));
    try std.testing.expect(!fnmatch("", "a", .{}));
    try std.testing.expect(fnmatch("*", "", .{}));
    try std.testing.expect(fnmatch("*", "anything", .{}));
}

test "fnmatchCore - iterative star does not overflow stack" {
    try std.testing.expect(fnmatchCore("*.rs", "hello.rs", true));
    try std.testing.expect(!fnmatchCore("*.rs", "hello.txt", true));
    try std.testing.expect(fnmatchCore("a*b*c*d", "aXbYcZd", true));
    try std.testing.expect(!fnmatchCore("a*b*c*d", "aXbYcZ", true));
}

test "detectExtglobAt - basic detection" {
    const testing = std.testing;

    try testing.expectEqual(ExtglobType.question, detectExtglobAt("?(foo)", 0).?);
    try testing.expectEqual(ExtglobType.star, detectExtglobAt("*(foo)", 0).?);
    try testing.expectEqual(ExtglobType.plus, detectExtglobAt("+(foo)", 0).?);
    try testing.expectEqual(ExtglobType.at, detectExtglobAt("@(foo)", 0).?);
    try testing.expectEqual(ExtglobType.not, detectExtglobAt("!(foo)", 0).?);

    try testing.expect(detectExtglobAt("foo", 0) == null);
    try testing.expect(detectExtglobAt("?foo", 0) == null);
    try testing.expect(detectExtglobAt("*", 0) == null);
    try testing.expect(detectExtglobAt("", 0) == null);
}

test "containsExtglob - detection" {
    const testing = std.testing;

    try testing.expect(containsExtglob("?(foo)"));
    try testing.expect(containsExtglob("*.!(js)"));
    try testing.expect(containsExtglob("foo@(bar|baz)"));
    try testing.expect(containsExtglob("+(a)"));

    try testing.expect(!containsExtglob("foo"));
    try testing.expect(!containsExtglob("*.txt"));
    try testing.expect(!containsExtglob("?"));
    try testing.expect(!containsExtglob("*"));
    try testing.expect(!containsExtglob(""));
}

test "findClosingParen - basic" {
    const testing = std.testing;

    try testing.expectEqual(@as(?usize, 4), findClosingParen("(foo)", 0));
    try testing.expectEqual(@as(?usize, 8), findClosingParen("(foo|bar)", 0));
    try testing.expectEqual(@as(?usize, 9), findClosingParen("(foo(bar))", 0));
    try testing.expectEqual(@as(?usize, null), findClosingParen("(foo", 0));
    try testing.expectEqual(@as(?usize, null), findClosingParen("foo)", 0));
}

test "splitAlternatives - basic" {
    const testing = std.testing;

    var buffer: [32][]const u8 = undefined;

    const alts1 = splitAlternatives("foo|bar|baz", &buffer);
    try testing.expectEqual(@as(usize, 3), alts1.len);
    try testing.expectEqualStrings("foo", alts1[0]);
    try testing.expectEqualStrings("bar", alts1[1]);
    try testing.expectEqualStrings("baz", alts1[2]);

    const alts2 = splitAlternatives("single", &buffer);
    try testing.expectEqual(@as(usize, 1), alts2.len);
    try testing.expectEqualStrings("single", alts2[0]);

    const alts3 = splitAlternatives("", &buffer);
    try testing.expectEqual(@as(usize, 1), alts3.len);
    try testing.expectEqualStrings("", alts3[0]);

    const alts4 = splitAlternatives("a(b|c)|d", &buffer);
    try testing.expectEqual(@as(usize, 2), alts4.len);
    try testing.expectEqualStrings("a(b|c)", alts4[0]);
    try testing.expectEqualStrings("d", alts4[1]);
}
// Extglob unit tests (via fnmatch.fnmatch with .extglob = true)
// ============================================================================

const extglob_flags: Flags = .{ .extglob = true };

fn matchExtglobFlags(pattern: []const u8, string: []const u8) bool {
    return fnmatch(pattern, string, extglob_flags);
}

test "fnmatch extglob - @() matches exactly one alternative" {
    try std.testing.expect(matchExtglobFlags("@(foo|bar)", "foo"));
    try std.testing.expect(matchExtglobFlags("@(foo|bar)", "bar"));
    try std.testing.expect(!matchExtglobFlags("@(foo|bar)", "baz"));
    try std.testing.expect(!matchExtglobFlags("@(foo|bar)", "foobar"));
    try std.testing.expect(!matchExtglobFlags("@(foo|bar)", ""));
}

test "fnmatch extglob - @() with prefix and suffix" {
    try std.testing.expect(matchExtglobFlags("test.@(c|h|cpp)", "test.c"));
    try std.testing.expect(matchExtglobFlags("test.@(c|h|cpp)", "test.h"));
    try std.testing.expect(matchExtglobFlags("test.@(c|h|cpp)", "test.cpp"));
    try std.testing.expect(!matchExtglobFlags("test.@(c|h|cpp)", "test.txt"));
}

test "fnmatch extglob - ?(pattern) zero or one" {
    try std.testing.expect(matchExtglobFlags("file?(.bak).txt", "file.txt"));
    try std.testing.expect(matchExtglobFlags("file?(.bak).txt", "file.bak.txt"));
    try std.testing.expect(!matchExtglobFlags("file?(.bak).txt", "file.bak.bak.txt"));
}

test "fnmatch extglob - *(pattern) zero or more" {
    try std.testing.expect(matchExtglobFlags("a*(X)b", "ab"));
    try std.testing.expect(matchExtglobFlags("a*(X)b", "aXb"));
    try std.testing.expect(matchExtglobFlags("a*(X)b", "aXXb"));
    try std.testing.expect(matchExtglobFlags("a*(X)b", "aXXXb"));
    try std.testing.expect(!matchExtglobFlags("a*(X)b", "aYb"));
}

test "fnmatch extglob - +(pattern) one or more" {
    try std.testing.expect(!matchExtglobFlags("a+(X)b", "ab"));
    try std.testing.expect(matchExtglobFlags("a+(X)b", "aXb"));
    try std.testing.expect(matchExtglobFlags("a+(X)b", "aXXb"));
    try std.testing.expect(matchExtglobFlags("a+(X)b", "aXXXb"));
}

test "fnmatch extglob - !(pattern) negation" {
    try std.testing.expect(matchExtglobFlags("*.!(js)", "file.txt"));
    try std.testing.expect(matchExtglobFlags("*.!(js)", "file.ts"));
    try std.testing.expect(!matchExtglobFlags("*.!(js)", "file.js"));
}

test "fnmatch extglob - !(pattern) with multiple alternatives" {
    try std.testing.expect(!matchExtglobFlags("*.!(js|ts)", "app.js"));
    try std.testing.expect(!matchExtglobFlags("*.!(js|ts)", "app.ts"));
    try std.testing.expect(matchExtglobFlags("*.!(js|ts)", "app.zig"));
    try std.testing.expect(matchExtglobFlags("*.!(js|ts)", "app.html"));
}

test "fnmatch extglob - combined with regular wildcards" {
    try std.testing.expect(matchExtglobFlags("test_@(foo|bar).*", "test_foo.c"));
    try std.testing.expect(matchExtglobFlags("test_@(foo|bar).*", "test_bar.h"));
    try std.testing.expect(!matchExtglobFlags("test_@(foo|bar).*", "test_baz.c"));
}

test "fnmatch extglob - single alternative" {
    try std.testing.expect(matchExtglobFlags("@(foo).txt", "foo.txt"));
    try std.testing.expect(!matchExtglobFlags("@(foo).txt", "bar.txt"));
}

test "fnmatch extglob - multiple extglobs in pattern" {
    try std.testing.expect(matchExtglobFlags("@(src|lib)/*.@(c|h)", "src/main.c"));
    try std.testing.expect(matchExtglobFlags("@(src|lib)/*.@(c|h)", "lib/util.h"));
    try std.testing.expect(!matchExtglobFlags("@(src|lib)/*.@(c|h)", "test/test.c"));
}

test "fnmatch extglob - disabled by default" {
    // Without extglob flag, these should NOT match as extglob patterns
    // @(foo|bar) should be treated as literal characters
    try std.testing.expect(!fnmatch("@(foo|bar)", "foo", .{}));
    try std.testing.expect(!fnmatch("+(X)", "X", .{}));
}

test "fnmatch extglob - malformed extglob treated as literal" {
    // Missing closing paren - should fall back to literal matching
    try std.testing.expect(!matchExtglobFlags("@(foo", "foo"));
}

test "fnmatch extglob - +(a|b) with mixed alternatives" {
    try std.testing.expect(matchExtglobFlags("+(a|b)", "a"));
    try std.testing.expect(matchExtglobFlags("+(a|b)", "b"));
    try std.testing.expect(matchExtglobFlags("+(a|b)", "ab"));
    try std.testing.expect(matchExtglobFlags("+(a|b)", "ba"));
    try std.testing.expect(matchExtglobFlags("+(a|b)", "aaa"));
    try std.testing.expect(!matchExtglobFlags("+(a|b)", ""));
    try std.testing.expect(!matchExtglobFlags("+(a|b)", "c"));
}

test "fnmatch extglob - empty alternatives" {
    // @(|foo) means empty string or "foo"
    try std.testing.expect(matchExtglobFlags("@(|foo)bar", "bar"));
    try std.testing.expect(matchExtglobFlags("@(|foo)bar", "foobar"));
}

test "fnmatch - noescape flag treats backslash as literal" {
    const noescape: Flags = .{ .noescape = true };
    try std.testing.expect(!fnmatch("\\*", "*", noescape));
    try std.testing.expect(fnmatch("\\*", "\\anything", noescape));
}
