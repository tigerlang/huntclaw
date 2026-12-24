const std = @import("std");
const regex = @import("regex.zig");
const casefold = @import("casefold.zig");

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

fn hasNonAscii(bytes: []const u8) bool {
    for (bytes) |b| {
        if (b >= 0x80) return true;
    }
    return false;
}

fn foldPattern(gpa: std.mem.Allocator, pattern: []const u8) ![]u21 {
    var list = std.ArrayList(u21).empty;
    errdefer list.deinit(gpa);
    var pos: usize = 0;
    while (pos < pattern.len) {
        const decoded = casefold.decode(pattern, pos);
        try list.append(gpa, casefold.fold(decoded.cp));
        pos += decoded.len;
    }
    return list.toOwnedSlice(gpa);
}

pub const Span = regex.Span;

pub const Compiled = struct {
    pattern: []const u8,
    ignore_case: bool,
    regex: ?regex.Regex = null,
    skip: [256]usize = undefined,
    last_lower: u8 = 0,
    rare_byte: u8 = 0,
    rare_offset: usize = 0,
    use_rare: bool = false,
    allocator: std.mem.Allocator = undefined,
    folded_pattern: []u21 = &.{},
    use_folded: bool = false,

    pub fn init(gpa: std.mem.Allocator, pattern: []const u8, ignore_case: bool, use_regex: bool) !Compiled {
        var compiled = Compiled{ .pattern = pattern, .ignore_case = ignore_case, .allocator = gpa };
        if (use_regex) {
            compiled.regex = try regex.Regex.compile(gpa, pattern, ignore_case);
            return compiled;
        }
        if (ignore_case and hasNonAscii(pattern) and std.unicode.utf8ValidateSlice(pattern)) {
            compiled.folded_pattern = try foldPattern(gpa, pattern);
            compiled.use_folded = true;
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
        compiled.last_lower = if (n > 0) (if (ignore_case) lower(pattern[n - 1]) else pattern[n - 1]) else 0;
        if (!ignore_case and n >= 2) {
            if (regex.chooseRare(pattern)) |rare| {
                if (rare.cost <= 100) {
                    compiled.rare_byte = rare.byte;
                    compiled.rare_offset = rare.offset;
                    compiled.use_rare = true;
                }
            }
        }
        return compiled;
    }

    pub fn deinit(self: *Compiled) void {
        if (self.regex) |*r| r.deinit();
        if (self.folded_pattern.len > 0) self.allocator.free(self.folded_pattern);
    }
};

pub const Matcher = struct {
    compiled: *const Compiled,
    scratch: regex.Scratch = undefined,
    has_scratch: bool = false,

    pub fn init(gpa: std.mem.Allocator, compiled: *const Compiled) !Matcher {
        var matcher = Matcher{ .compiled = compiled };
        if (compiled.regex) |*r| {
            matcher.scratch = try regex.Scratch.init(gpa, r.prog.len, r.slots);
            matcher.has_scratch = true;
        }
        return matcher;
    }

    pub fn deinit(self: *Matcher) void {
        if (self.has_scratch) self.scratch.deinit();
    }

    // case-sensitive multi-byte patterns use a rare-byte SIMD prefilter;
    // single-byte and case-insensitive paths fall back to scalar BMH.
    fn findLiteral(self: *const Matcher, haystack: []const u8, from: usize) ?usize {
        const compiled = self.compiled;
        const n = compiled.pattern.len;
        if (n == 0 or n > haystack.len or from > haystack.len) return null;
        if (compiled.ignore_case or n < 2 or !compiled.use_rare) return self.findScalar(haystack, from);
        return regex.findRare(haystack, from, compiled.pattern, compiled.rare_byte, compiled.rare_offset);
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

    fn findFolded(self: *const Matcher, haystack: []const u8, from: usize) ?Span {
        const pattern = self.compiled.folded_pattern;
        if (pattern.len == 0 or from >= haystack.len) return null;
        var pos = from;
        while (pos < haystack.len) {
            const start = pos;
            var j: usize = 0;
            while (j < pattern.len and pos < haystack.len) : (j += 1) {
                const decoded = casefold.decode(haystack, pos);
                if (casefold.fold(decoded.cp) != pattern[j]) break;
                pos += decoded.len;
            }
            if (j == pattern.len) return .{ .start = start, .end = pos };
            pos = start;
            const decoded = casefold.decode(haystack, pos);
            pos += decoded.len;
        }
        return null;
    }

    pub fn findSpan(self: *Matcher, haystack: []const u8, from: usize) ?Span {
        if (self.compiled.regex) |*r| return r.find(&self.scratch, haystack, from);
        if (self.compiled.use_folded) return self.findFolded(haystack, from);
        const idx = self.findLiteral(haystack, from) orelse return null;
        return .{ .start = idx, .end = idx + self.compiled.pattern.len };
    }

    pub fn findSpanCaptures(self: *Matcher, haystack: []const u8, from: usize, caps: []usize) ?Span {
        if (self.compiled.regex) |*r| return r.findCaptures(&self.scratch, haystack, from, caps);
        return self.findSpan(haystack, from);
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

fn appendBytes(allocator: std.mem.Allocator, out: *[]u8, dst: *usize, bytes: []const u8) !void {
    try ensureCapacity(allocator, out, dst.* + bytes.len);
    @memcpy(out.*[dst.* .. dst.* + bytes.len], bytes);
    dst.* += bytes.len;
}

fn appendByte(allocator: std.mem.Allocator, out: *[]u8, dst: *usize, byte: u8) !void {
    try ensureCapacity(allocator, out, dst.* + 1);
    out.*[dst.*] = byte;
    dst.* += 1;
}

const Number = struct { value: usize, end: usize };

fn readNumber(bytes: []const u8, start: usize) ?Number {
    var i = start;
    var value: usize = 0;
    while (i < bytes.len and bytes[i] >= '0' and bytes[i] <= '9') : (i += 1) {
        const digit: usize = bytes[i] - '0';
        if (value > (std.math.maxInt(usize) - digit) / 10) {
            value = std.math.maxInt(usize);
        } else {
            value = value * 10 + digit;
        }
    }
    if (i == start) return null;
    return .{ .value = value, .end = i };
}

pub fn validateReplacement(replacement: []const u8, group_count: usize) bool {
    var i: usize = 0;
    while (i < replacement.len) {
        const c = replacement[i];
        if (c == '&') {
            i += 1;
            continue;
        }
        if (c == '$') {
            if (i + 1 < replacement.len and replacement[i + 1] == '$') {
                i += 2;
                continue;
            }
            if (i + 1 < replacement.len and replacement[i + 1] == '{') {
                if (readNumber(replacement, i + 2)) |num| {
                    if (num.end < replacement.len and replacement[num.end] == '}') {
                        if (num.value > group_count) return false;
                        i = num.end + 1;
                        continue;
                    }
                }
            } else if (readNumber(replacement, i + 1)) |num| {
                if (num.value > group_count) return false;
                i = num.end;
                continue;
            }
            i += 1;
            continue;
        }
        if (c == '\\') {
            if (i + 1 >= replacement.len) {
                i += 1;
                continue;
            }
            const next = replacement[i + 1];
            if (next == '\\' or next == '&' or next == '$') {
                i += 2;
                continue;
            }
            if (next == 'g' and i + 2 < replacement.len and replacement[i + 2] == '<') {
                if (readNumber(replacement, i + 3)) |num| {
                    if (num.end < replacement.len and replacement[num.end] == '>') {
                        if (num.value > group_count) return false;
                        i = num.end + 1;
                        continue;
                    }
                }
                i += 2;
                continue;
            }
            if (next >= '0' and next <= '9') {
                const num = readNumber(replacement, i + 1).?;
                if (num.value > group_count) return false;
                i = num.end;
                continue;
            }
            i += 2;
            continue;
        }
        i += 1;
    }
    return true;
}

fn appendGroup(
    allocator: std.mem.Allocator,
    out: *[]u8,
    dst: *usize,
    index: usize,
    haystack: []const u8,
    span: Span,
    caps: []const usize,
) !void {
    if (index == 0) {
        try appendBytes(allocator, out, dst, haystack[span.start..span.end]);
        return;
    }
    const slot = (index - 1) * 2;
    if (slot + 1 >= caps.len) return;
    const start = caps[slot];
    const end = caps[slot + 1];
    if (start == std.math.maxInt(usize) or end == std.math.maxInt(usize)) return;
    if (start > end or end > haystack.len) return;
    try appendBytes(allocator, out, dst, haystack[start..end]);
}

fn appendExpanded(
    allocator: std.mem.Allocator,
    out: *[]u8,
    dst: *usize,
    replacement: []const u8,
    haystack: []const u8,
    span: Span,
    caps: []const usize,
) !void {
    var i: usize = 0;
    while (i < replacement.len) {
        const c = replacement[i];
        if (c == '&') {
            try appendGroup(allocator, out, dst, 0, haystack, span, caps);
            i += 1;
            continue;
        }
        if (c == '$') {
            if (i + 1 < replacement.len and replacement[i + 1] == '$') {
                try appendByte(allocator, out, dst, '$');
                i += 2;
                continue;
            }
            if (i + 1 < replacement.len and replacement[i + 1] == '{') {
                if (readNumber(replacement, i + 2)) |num| {
                    if (num.end < replacement.len and replacement[num.end] == '}') {
                        try appendGroup(allocator, out, dst, num.value, haystack, span, caps);
                        i = num.end + 1;
                        continue;
                    }
                }
            } else if (readNumber(replacement, i + 1)) |num| {
                try appendGroup(allocator, out, dst, num.value, haystack, span, caps);
                i = num.end;
                continue;
            }
            try appendByte(allocator, out, dst, '$');
            i += 1;
            continue;
        }
        if (c == '\\') {
            if (i + 1 >= replacement.len) {
                try appendByte(allocator, out, dst, '\\');
                i += 1;
                continue;
            }
            const next = replacement[i + 1];
            if (next == '\\' or next == '&' or next == '$') {
                try appendByte(allocator, out, dst, next);
                i += 2;
                continue;
            }
            if (next == 'g' and i + 2 < replacement.len and replacement[i + 2] == '<') {
                if (readNumber(replacement, i + 3)) |num| {
                    if (num.end < replacement.len and replacement[num.end] == '>') {
                        try appendGroup(allocator, out, dst, num.value, haystack, span, caps);
                        i = num.end + 1;
                        continue;
                    }
                }
            } else if (next >= '0' and next <= '9') {
                const num = readNumber(replacement, i + 1).?;
                try appendGroup(allocator, out, dst, num.value, haystack, span, caps);
                i = num.end;
                continue;
            }
            try appendByte(allocator, out, dst, '\\');
            try appendByte(allocator, out, dst, next);
            i += 2;
            continue;
        }
        try appendByte(allocator, out, dst, c);
        i += 1;
    }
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

    const group_count: usize = if (compiled.regex) |r| r.num_groups else 0;
    var caps_storage: []usize = &.{};
    defer if (caps_storage.len > 0) allocator.free(caps_storage);
    if (group_count > 0) {
        caps_storage = try allocator.alloc(usize, group_count * 2);
    }
    const caps: []usize = caps_storage;

    const first = matcher.findSpanCaptures(haystack, 0, caps) orelse {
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
        try appendBytes(allocator, &out, &dst, chunk);
        if (is_regex) {
            try appendExpanded(allocator, &out, &dst, replacement, haystack, span, caps);
        } else {
            try appendBytes(allocator, &out, &dst, replacement);
        }
        found += 1;

        if (span.end == span.start) {
            if (span.end < haystack.len) {
                try appendByte(allocator, &out, &dst, haystack[span.end]);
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
        next = matcher.findSpanCaptures(haystack, search_from, caps);
    }

    const tail = haystack[src..];
    try appendBytes(allocator, &out, &dst, tail);

    return .{ .output = out[0..dst], .buffer = out, .matches = found };
}

test "regex captures survive full replacement pass" {
    const gpa = std.testing.allocator;
    const pattern = "((b).)([A-Z](1)+\\.)*([9-a]c)+|.?[0-9]";
    const haystack = "$+ [.|?^\n\\^a(\t1(\\)\t1-_0";
    var compiled = try Compiled.init(gpa, pattern, false, true);
    defer compiled.deinit();
    var matcher = try Matcher.init(gpa, &compiled);
    defer matcher.deinit();
    const result = try replaceAll(gpa, haystack, &matcher, "X");
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("$+ [.|?^\n\\^a(X(\\)X-X", result.output);
    try std.testing.expectEqual(@as(usize, 3), result.matches);

    const group_pattern = "([a-z])([a-z])([a-z])([a-z])([a-z])([a-z])";
    var grouped = try Compiled.init(gpa, group_pattern, false, true);
    defer grouped.deinit();
    var grouped_matcher = try Matcher.init(gpa, &grouped);
    defer grouped_matcher.deinit();
    const grouped_result = try replaceAll(gpa, "abcdefgh", &grouped_matcher, "$1$6");
    defer grouped_result.deinit(gpa);
    try std.testing.expectEqualStrings("afgh", grouped_result.output);
}
