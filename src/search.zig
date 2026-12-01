const std = @import("std");
const regex = @import("regex.zig");

pub const Options = struct {
    pattern_only: bool = false,
    ignore_case: bool = false,
    regex: bool = false,
    dry_run: bool = false,
    quiet: bool = false,
    no_skip_list: bool = false,
    show_lines: bool = false,
    stats_json: bool = false,
    backup: bool = false,
    max_depth: ?usize = null,
    exts: []const []const u8 = &.{},
    extra_skip_dirs: []const []const u8 = &.{},
    excludes: []const []const u8 = &.{},
};

pub const Stats = struct {
    matches: std.atomic.Value(usize) = .init(0),
    files_matched: std.atomic.Value(usize) = .init(0),
    files_scanned: std.atomic.Value(usize) = .init(0),
    errors: std.atomic.Value(usize) = .init(0),

    pub fn addMatches(self: *Stats, n: usize) void {
        _ = self.matches.fetchAdd(n, .monotonic);
    }
    pub fn incFilesMatched(self: *Stats) void {
        _ = self.files_matched.fetchAdd(1, .monotonic);
    }
    pub fn incFilesScanned(self: *Stats) void {
        _ = self.files_scanned.fetchAdd(1, .monotonic);
    }
    pub fn incErrors(self: *Stats) void {
        _ = self.errors.fetchAdd(1, .monotonic);
    }
};

inline fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn eqCase(a: u8, b: u8, ci: bool) bool {
    return if (ci) lower(a) == lower(b) else a == b;
}

const lane_count = std.simd.suggestVectorLength(u8) orelse 16;
const Lane = @Vector(lane_count, u8);
const Mask = std.meta.Int(.unsigned, lane_count);

pub const Span = regex.Span;

pub const Compiled = struct {
    pattern: []const u8,
    ignore_case: bool,
    regex: ?regex.Regex = null,
    skip: [256]usize = undefined,
    first_lower: u8 = 0,
    last_lower: u8 = 0,

    pub fn init(gpa: std.mem.Allocator, pattern: []const u8, ignore_case: bool, use_regex: bool) !Compiled {
        var compiled = Compiled{ .pattern = pattern, .ignore_case = ignore_case };
        if (use_regex) {
            compiled.regex = try regex.Regex.compile(gpa, pattern, ignore_case);
            return compiled;
        }

        const n = pattern.len;
        for (&compiled.skip) |*s| s.* = n;
        if (n > 0) {
            var i: usize = 0;
            while (i < n - 1) : (i += 1) {
                const c = if (ignore_case) lower(pattern[i]) else pattern[i];
                compiled.skip[c] = n - 1 - i;
            }
        }
        compiled.first_lower = if (n > 0) (if (ignore_case) lower(pattern[0]) else pattern[0]) else 0;
        compiled.last_lower = if (n > 0) (if (ignore_case) lower(pattern[n - 1]) else pattern[n - 1]) else 0;
        return compiled;
    }

    pub fn deinit(self: *Compiled) void {
        if (self.regex) |*r| r.deinit();
    }
};

// two-byte SIMD prefilter (first+last of pattern) narrows candidates before
// the scalar BMH verification runs, cutting false positives on sparse data.
// Walks every set bit within a vector before advancing to the next block,
// so a run of false positives inside one lane doesn't restart the scan.
fn scanLanes(haystack: []const u8, pos: usize, first: u8, last: u8, offset: usize, m: *const Matcher) ?usize {
    const first_v: Lane = @splat(first);
    const last_v: Lane = @splat(last);
    var i = pos;
    while (i + offset + lane_count <= haystack.len) : (i += lane_count) {
        const a: Lane = haystack[i..][0..lane_count].*;
        const b: Lane = haystack[i + offset ..][0..lane_count].*;
        const hit = (a == first_v) & (b == last_v);
        var mask: Mask = @bitCast(hit);
        while (mask != 0) {
            const bit = @ctz(mask);
            const cand = i + bit;
            if (m.verify(haystack, cand)) return cand;
            mask &= mask - 1;
        }
    }
    return null;
}

pub const Matcher = struct {
    compiled: *const Compiled,
    scratch: regex.Scratch = undefined,
    has_scratch: bool = false,

    pub fn init(gpa: std.mem.Allocator, compiled: *const Compiled) !Matcher {
        var matcher = Matcher{ .compiled = compiled };
        if (compiled.regex) |*r| {
            matcher.scratch = try regex.Scratch.init(gpa, r.prog.len);
            matcher.has_scratch = true;
        }
        return matcher;
    }

    pub fn deinit(self: *Matcher) void {
        if (self.has_scratch) self.scratch.deinit();
    }

    fn verify(self: *const Matcher, haystack: []const u8, pos: usize) bool {
        const pattern = self.compiled.pattern;
        var j: usize = 1;
        while (j + 1 < pattern.len) : (j += 1) {
            if (!eqCase(haystack[pos + j], pattern[j], self.compiled.ignore_case)) return false;
        }
        return true;
    }

    // case-sensitive single-byte pattern and case-insensitive paths fall back
    // to scalar BMH; the case-sensitive multi-byte path gets the SIMD prefilter.
    fn findLiteral(self: *const Matcher, haystack: []const u8, from: usize) ?usize {
        const compiled = self.compiled;
        const n = compiled.pattern.len;
        if (n == 0 or n > haystack.len or from > haystack.len) return null;
        if (compiled.ignore_case or n < 2) return self.findScalar(haystack, from);

        const offset = n - 1;
        const simd_limit = if (haystack.len >= offset + lane_count) haystack.len - offset - lane_count + 1 else from;
        if (from < simd_limit) {
            if (scanLanes(haystack, from, compiled.first_lower, compiled.last_lower, offset, self)) |cand| return cand;
        }
        return self.findScalar(haystack, @max(simd_limit, from));
    }

    fn findScalar(self: *const Matcher, haystack: []const u8, from: usize) ?usize {
        const compiled = self.compiled;
        const n = compiled.pattern.len;
        var pos = from;
        const last = n - 1;
        const last_c = compiled.last_lower;
        while (pos + n <= haystack.len) {
            const hc = if (compiled.ignore_case) lower(haystack[pos + last]) else haystack[pos + last];
            if (hc == last_c) {
                var j: usize = 0;
                var ok = true;
                while (j < n) : (j += 1) {
                    if (!eqCase(haystack[pos + j], compiled.pattern[j], compiled.ignore_case)) {
                        ok = false;
                        break;
                    }
                }
                if (ok) return pos;
            }
            pos += compiled.skip[hc];
        }
        return null;
    }

    pub fn findSpan(self: *Matcher, haystack: []const u8, from: usize) ?Span {
        if (self.compiled.regex) |*r| return r.find(&self.scratch, haystack, from);
        const idx = self.findLiteral(haystack, from) orelse return null;
        return .{ .start = idx, .end = idx + self.compiled.pattern.len };
    }

    pub fn find(self: *Matcher, haystack: []const u8, from: usize) ?usize {
        const span = self.findSpan(haystack, from) orelse return null;
        return span.start;
    }

    pub fn count(self: *Matcher, haystack: []const u8) usize {
        if (self.compiled.regex) |*r| {
            if (r.countRun(haystack)) |n| return n;
        }
        var n: usize = 0;
        var pos: usize = 0;
        while (self.findSpan(haystack, pos)) |span| {
            n += 1;
            pos = if (span.end > span.start) span.end else span.end + 1;
            if (pos > haystack.len) break;
        }
        return n;
    }
};

pub const Result = struct {
    output: []u8,
    buffer: []u8,
    matches: usize,

    pub fn deinit(self: *const Result, allocator: std.mem.Allocator) void {
        allocator.free(self.buffer);
    }
};

fn ensureCapacity(allocator: std.mem.Allocator, out: *[]u8, needed: usize) !void {
    if (needed <= out.len) return;
    const new_cap = @max(needed, out.len + (out.len >> 1) + 64);
    out.* = try allocator.realloc(out.*, new_cap);
}

// builds replaced output into caller-owned buffer, allocator picked by caller
pub fn replaceAll(allocator: std.mem.Allocator, haystack: []const u8, matcher: *Matcher, replacement: []const u8) !Result {
    const compiled = matcher.compiled;
    const pat_len = compiled.pattern.len;
    const is_regex = compiled.regex != null;
    if (pat_len == 0 and !is_regex) {
        const dup = try allocator.dupe(u8, haystack);
        return .{ .output = dup, .buffer = dup, .matches = 0 };
    }

    const first = matcher.findSpan(haystack, 0) orelse {
        const dup = try allocator.dupe(u8, haystack);
        return .{ .output = dup, .buffer = dup, .matches = 0 };
    };

    // single pass: grow into a spare-capacity buffer, geometric doubling on overflow.
    // when the replacement is no longer than the pattern and the match is literal,
    // the output can only shrink or stay the same size no matter how many matches
    // there are, so sizing the buffer for one match is always enough — no realloc,
    // ever. regex matches have variable length, so they take the generous path.
    const initial_size = if (!is_regex and replacement.len <= pat_len)
        haystack.len - pat_len + replacement.len + 64
    else
        haystack.len + (haystack.len >> 2) + replacement.len + 64;
    var out = try allocator.alloc(u8, initial_size);
    errdefer allocator.free(out);

    var src: usize = 0;
    var dst: usize = 0;
    var found: usize = 0;
    var search_from: usize = 0;
    var next: ?Span = first;
    while (next) |span| {
        const chunk = haystack[src..span.start];
        try ensureCapacity(allocator, &out, dst + chunk.len + replacement.len);
        @memcpy(out[dst .. dst + chunk.len], chunk);
        dst += chunk.len;
        @memcpy(out[dst .. dst + replacement.len], replacement);
        dst += replacement.len;
        found += 1;

        if (span.end == span.start) {
            if (span.end < haystack.len) {
                try ensureCapacity(allocator, &out, dst + 1);
                out[dst] = haystack[span.end];
                dst += 1;
                src = span.end + 1;
                search_from = span.end + 1;
            } else {
                src = span.end;
                search_from = haystack.len + 1;
            }
        } else {
            src = span.end;
            search_from = span.end;
        }
        next = matcher.findSpan(haystack, search_from);
    }

    const tail = haystack[src..];
    try ensureCapacity(allocator, &out, dst + tail.len);
    @memcpy(out[dst .. dst + tail.len], tail);
    dst += tail.len;

    return .{ .output = out[0..dst], .buffer = out, .matches = found };
}
