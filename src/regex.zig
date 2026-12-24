const std = @import("std");
const casefold = @import("casefold.zig");

const Error = error{ InvalidRegex, OutOfMemory };

inline fn lower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

pub const Span = struct {
    start: usize,
    end: usize,
};

const Class = [32]u8;

const empty_set: Class = [_]u8{0} ** 32;
const all_set: Class = [_]u8{0xff} ** 32;

inline fn emptyClass() Class {
    return empty_set;
}

inline fn setAdd(set: *Class, c: u8) void {
    set[c >> 3] |= @as(u8, 1) << @intCast(c & 7);
}

inline fn setHas(set: *const Class, c: u8) bool {
    return (set[c >> 3] & (@as(u8, 1) << @intCast(c & 7))) != 0;
}

inline fn setDel(set: *Class, c: u8) void {
    set[c >> 3] &= ~(@as(u8, 1) << @intCast(c & 7));
}

inline fn setAddRange(set: *Class, lo: u8, hi: u8) void {
    var c: usize = lo;
    while (c <= hi) : (c += 1) setAdd(set, @intCast(c));
}

inline fn setAddCase(set: *Class, c: u8) void {
    setAdd(set, c);
    if (c >= 'a' and c <= 'z') {
        setAdd(set, c - 32);
    } else if (c >= 'A' and c <= 'Z') {
        setAdd(set, c + 32);
    }
}

inline fn setAddRangeCase(set: *Class, lo: u8, hi: u8, ci: bool) void {
    var c: usize = lo;
    while (c <= hi) : (c += 1) {
        if (ci) setAddCase(set, @intCast(c)) else setAdd(set, @intCast(c));
    }
}

inline fn setUnion(dst: *Class, src: Class) void {
    for (dst, src) |*d, s| d.* |= s;
}

inline fn setNegate(set: *Class) void {
    for (set) |*b| b.* = ~b.*;
}

const byte_cost: [256]u16 = blk: {
    var t = [_]u16{50} ** 256;
    t[' '] = 150;
    t['\n'] = 100;
    t['\t'] = 40;
    t['\r'] = 20;
    for ('0'..'9' + 1) |c| t[c] = 30;
    t['_'] = 40;
    t['.'] = 35;
    t[','] = 30;
    t[';'] = 15;
    t[':'] = 15;
    t['('] = 20;
    t[')'] = 20;
    t['{'] = 15;
    t['}'] = 15;
    t['['] = 10;
    t[']'] = 10;
    t['<'] = 20;
    t['>'] = 20;
    t['='] = 30;
    t['+'] = 20;
    t['-'] = 30;
    t['/'] = 30;
    t['\\'] = 10;
    t['"'] = 20;
    t['\''] = 20;
    t['#'] = 10;
    t['*'] = 20;
    t['&'] = 10;
    t['|'] = 5;
    t['%'] = 5;
    t['@'] = 5;
    t['!'] = 5;
    t['?'] = 5;
    t['~'] = 2;
    t['^'] = 2;
    t['$'] = 2;
    const letters = "etaoinshrdlucmfwypvbgkjqxz";
    const costs = [_]u16{ 127, 91, 82, 75, 70, 67, 63, 61, 60, 43, 40, 28, 28, 24, 24, 22, 20, 20, 19, 15, 10, 8, 2, 2, 1, 1 };
    for (letters, costs) |c, cost| {
        t[c] = cost;
        t[c - 32] = @max(1, cost / 2);
    }
    break :blk t;
};

pub const Rare = struct {
    byte: u8,
    offset: usize,
    cost: u16,
};

pub fn chooseRare(pattern: []const u8) ?Rare {
    if (pattern.len == 0) return null;
    var best: usize = 0;
    var best_cost = byte_cost[pattern[0]];
    for (pattern[1..], 1..) |c, i| {
        const cost = byte_cost[c];
        if (cost < best_cost) {
            best = i;
            best_cost = cost;
        }
    }
    return .{ .byte = pattern[best], .offset = best, .cost = best_cost };
}

const rare_lane_count = std.simd.suggestVectorLength(u8) orelse 16;
const RareLane = @Vector(rare_lane_count, u8);
const RareMask = std.meta.Int(.unsigned, rare_lane_count);

inline fn eqlAt(haystack: []const u8, start: usize, needle: []const u8) bool {
    if (start + needle.len > haystack.len) return false;
    for (needle, 0..) |c, i| {
        if (haystack[start + i] != c) return false;
    }
    return true;
}

pub fn findRare(haystack: []const u8, from: usize, needle: []const u8, rare: u8, offset: usize) ?usize {
    if (needle.len == 0 or offset >= needle.len or from > haystack.len) return null;
    const rare_v: RareLane = @splat(rare);
    var i = from;
    while (i + rare_lane_count <= haystack.len) : (i += rare_lane_count) {
        const block: RareLane = haystack[i..][0..rare_lane_count].*;
        var mask: RareMask = @bitCast(block == rare_v);
        while (mask != 0) {
            const bit = @ctz(mask);
            const pos = i + bit;
            if (pos >= offset) {
                const start = pos - offset;
                if (start >= from and eqlAt(haystack, start, needle))
                    return start;
            }
            mask &= mask - 1;
        }
    }
    while (i < haystack.len) : (i += 1) {
        if (haystack[i] != rare or i < offset) continue;
        const start = i - offset;
        if (start < from) continue;
        if (eqlAt(haystack, start, needle)) return start;
    }
    return null;
}

const digit_set: Class = blk: {
    var set = empty_set;
    setAddRange(&set, '0', '9');
    break :blk set;
};

const word_set: Class = blk: {
    var set = empty_set;
    setAddRange(&set, 'a', 'z');
    setAddRange(&set, 'A', 'Z');
    setAddRange(&set, '0', '9');
    setAdd(&set, '_');
    break :blk set;
};

const space_set: Class = blk: {
    var set = empty_set;
    for ([_]u8{ ' ', '\t', '\n', '\r', 0x0b, 0x0c }) |c| setAdd(&set, c);
    break :blk set;
};

const digit_neg: Class = blk: {
    var set = digit_set;
    setNegate(&set);
    break :blk set;
};

const word_neg: Class = blk: {
    var set = word_set;
    setNegate(&set);
    break :blk set;
};

const space_neg: Class = blk: {
    var set = space_set;
    setNegate(&set);
    break :blk set;
};

const any_set: Class = blk: {
    var set = all_set;
    setDel(&set, '\n');
    break :blk set;
};

const Node = union(enum) {
    empty,
    literal: u8,
    any,
    class: Class,
    concat: struct { a: *Node, b: *Node },
    alt: struct { a: *Node, b: *Node },
    group: struct { index: usize, child: *Node },
    star: *Node,
    plus: *Node,
    opt: *Node,
    begin,
    end,
    word_boundary: bool,
};

const Elem = union(enum) {
    set: Class,
    ch: u8,
};

const Info = struct {
    first: Class,
    nullable: bool,
};

fn analyze(node: *const Node, ignore_case: bool) Info {
    switch (node.*) {
        .empty, .begin, .end, .word_boundary => return .{ .first = emptyClass(), .nullable = true },
        .literal => |c| {
            var set = emptyClass();
            if (ignore_case) setAddCase(&set, c) else setAdd(&set, c);
            return .{ .first = set, .nullable = false };
        },
        .any => return .{ .first = any_set, .nullable = false },
        .class => |set| return .{ .first = set, .nullable = false },
        .concat => |cc| {
            const a = analyze(cc.a, ignore_case);
            const b = analyze(cc.b, ignore_case);
            if (!a.nullable) return .{ .first = a.first, .nullable = false };
            var set = a.first;
            setUnion(&set, b.first);
            return .{ .first = set, .nullable = b.nullable };
        },
        .alt => |aa| {
            const a = analyze(aa.a, ignore_case);
            const b = analyze(aa.b, ignore_case);
            var set = a.first;
            setUnion(&set, b.first);
            return .{ .first = set, .nullable = a.nullable or b.nullable };
        },
        .group => |g| return analyze(g.child, ignore_case),
        .star => |child| {
            const c = analyze(child, ignore_case);
            return .{ .first = c.first, .nullable = true };
        },
        .opt => |child| {
            const c = analyze(child, ignore_case);
            return .{ .first = c.first, .nullable = true };
        },
        .plus => |child| {
            const c = analyze(child, ignore_case);
            return .{ .first = c.first, .nullable = c.nullable };
        },
    }
}

fn setSingle(set: *const Class) ?u8 {
    var found: ?u8 = null;
    var i: usize = 0;
    while (i < 256) : (i += 1) {
        if (!setHas(set, @intCast(i))) continue;
        if (found != null) return null;
        found = @intCast(i);
    }
    return found;
}

const Parser = struct {
    pattern: []const u8,
    pos: usize = 0,
    ignore_case: bool,
    group_count: usize = 0,
    arena: std.mem.Allocator,

    fn make(self: *Parser, node: Node) Error!*Node {
        const n = try self.arena.create(Node);
        n.* = node;
        return n;
    }

    fn parse(self: *Parser) Error!*Node {
        const node = try self.parseAlt();
        if (self.pos != self.pattern.len) return error.InvalidRegex;
        return node;
    }

    fn makeFoldedLiteral(self: *Parser, cp: u21) Error!*Node {
        var variants_buf: [8]u21 = undefined;
        const variants = casefold.variants(casefold.fold(cp), &variants_buf);
        var node: ?*Node = null;
        for (variants) |variant| {
            var encoded: [4]u8 = undefined;
            const len = casefold.encode(variant, &encoded);
            if (len == 0) continue;
            var seq: ?*Node = null;
            for (encoded[0..len]) |byte| {
                const lit = try self.make(.{ .literal = byte });
                seq = if (seq) |s| try self.make(.{ .concat = .{ .a = s, .b = lit } }) else lit;
            }
            if (seq) |s| node = if (node) |n| try self.make(.{ .alt = .{ .a = n, .b = s } }) else s;
        }
        return node orelse self.make(.empty);
    }

    fn parseAlt(self: *Parser) Error!*Node {
        var node = try self.parseConcat();
        while (self.pos < self.pattern.len and self.pattern[self.pos] == '|') {
            self.pos += 1;
            const rhs = try self.parseConcat();
            node = try self.make(.{ .alt = .{ .a = node, .b = rhs } });
        }
        return node;
    }

    fn parseConcat(self: *Parser) Error!*Node {
        var parts = std.ArrayList(*Node).empty;
        defer parts.deinit(self.arena);
        while (self.pos < self.pattern.len) {
            const c = self.pattern[self.pos];
            if (c == '|' or c == ')') break;
            try parts.append(self.arena, try self.parseRepeat());
        }
        if (parts.items.len == 0) return self.make(.empty);
        var node = parts.items[0];
        for (parts.items[1..]) |part| node = try self.make(.{ .concat = .{ .a = node, .b = part } });
        return node;
    }

    fn parseRepeat(self: *Parser) Error!*Node {
        var node = try self.parseAtom();
        while (self.pos < self.pattern.len) {
            switch (self.pattern[self.pos]) {
                '*' => {
                    self.pos += 1;
                    node = try self.make(.{ .star = node });
                },
                '+' => {
                    self.pos += 1;
                    node = try self.make(.{ .plus = node });
                },
                '?' => {
                    self.pos += 1;
                    node = try self.make(.{ .opt = node });
                },
                else => break,
            }
        }
        return node;
    }

    fn parseAtom(self: *Parser) Error!*Node {
        if (self.pos >= self.pattern.len) return error.InvalidRegex;
        const c = self.pattern[self.pos];
        if (self.ignore_case and c >= 0x80) {
            const decoded = casefold.decode(self.pattern, self.pos);
            self.pos += decoded.len;
            return self.makeFoldedLiteral(decoded.cp);
        }
        self.pos += 1;
        switch (c) {
            '(' => {
                self.group_count += 1;
                const index = self.group_count;
                const inner = try self.parseAlt();
                if (self.pos >= self.pattern.len or self.pattern[self.pos] != ')') return error.InvalidRegex;
                self.pos += 1;
                return self.make(.{ .group = .{ .index = index, .child = inner } });
            },
            '[' => return self.parseClass(),
            '.' => return self.make(.any),
            '^' => return self.make(.begin),
            '$' => return self.make(.end),
            '\\' => return self.parseEscape(),
            '*', '+', '?' => return error.InvalidRegex,
            else => return self.make(.{ .literal = c }),
        }
    }

    fn parseEscape(self: *Parser) Error!*Node {
        if (self.pos >= self.pattern.len) return error.InvalidRegex;
        const c = self.pattern[self.pos];
        self.pos += 1;
        return switch (c) {
            'd' => self.make(.{ .class = digit_set }),
            'D' => self.make(.{ .class = digit_neg }),
            'w' => self.make(.{ .class = word_set }),
            'W' => self.make(.{ .class = word_neg }),
            's' => self.make(.{ .class = space_set }),
            'S' => self.make(.{ .class = space_neg }),
            'b' => self.make(.{ .word_boundary = true }),
            'B' => self.make(.{ .word_boundary = false }),
            'n' => self.make(.{ .literal = '\n' }),
            't' => self.make(.{ .literal = '\t' }),
            'r' => self.make(.{ .literal = '\r' }),
            else => self.make(.{ .literal = c }),
        };
    }

    fn readElem(self: *Parser) Error!Elem {
        const c = self.pattern[self.pos];
        if (c != '\\') {
            self.pos += 1;
            return .{ .ch = c };
        }
        self.pos += 1;
        if (self.pos >= self.pattern.len) return error.InvalidRegex;
        const e = self.pattern[self.pos];
        self.pos += 1;
        return switch (e) {
            'd' => .{ .set = digit_set },
            'D' => .{ .set = digit_neg },
            'w' => .{ .set = word_set },
            'W' => .{ .set = word_neg },
            's' => .{ .set = space_set },
            'S' => .{ .set = space_neg },
            'n' => .{ .ch = '\n' },
            't' => .{ .ch = '\t' },
            'r' => .{ .ch = '\r' },
            else => .{ .ch = e },
        };
    }

    fn parseClass(self: *Parser) Error!*Node {
        var set = emptyClass();
        var negate = false;
        if (self.pos < self.pattern.len and self.pattern[self.pos] == '^') {
            negate = true;
            self.pos += 1;
        }
        var first = true;
        while (self.pos < self.pattern.len) {
            if (self.pattern[self.pos] == ']' and !first) {
                self.pos += 1;
                if (negate) setNegate(&set);
                return self.make(.{ .class = set });
            }
            first = false;
            const lo = try self.readElem();
            if (self.pos + 1 < self.pattern.len and self.pattern[self.pos] == '-' and self.pattern[self.pos + 1] != ']') {
                self.pos += 1;
                const hi = try self.readElem();
                const lc = switch (lo) {
                    .ch => |c| c,
                    else => return error.InvalidRegex,
                };
                const hc = switch (hi) {
                    .ch => |c| c,
                    else => return error.InvalidRegex,
                };
                if (hc < lc) return error.InvalidRegex;
                setAddRangeCase(&set, lc, hc, self.ignore_case);
            } else switch (lo) {
                .ch => |c| if (self.ignore_case) setAddCase(&set, c) else setAdd(&set, c),
                .set => |s| setUnion(&set, s),
            }
        }
        return error.InvalidRegex;
    }
};

const Literal = struct {
    text: []const u8,
};

const AtomKind = enum { literal, any, class };

const Atom = struct {
    kind: AtomKind,
    byte: u8 = 0,
    set: Class = empty_set,
};

inline fn atomAt(atom: *const Atom, c: u8, ignore_case: bool) bool {
    return switch (atom.kind) {
        .literal => if (ignore_case) lower(atom.byte) == lower(c) else atom.byte == c,
        .any => c != '\n',
        .class => setHas(&atom.set, c),
    };
}

fn atomOf(node: *const Node) ?Atom {
    return switch (node.*) {
        .literal => |c| .{ .kind = .literal, .byte = c },
        .any => .{ .kind = .any },
        .class => |set| .{ .kind = .class, .set = set },
        else => null,
    };
}

const captured_slots_max = 4;

const CaptureSlots = struct {
    slots: [captured_slots_max]usize = undefined,
    len: u8 = 0,
};

fn unwrapGroups(node: *const Node, slots: *CaptureSlots) ?*const Node {
    var current = node;
    while (current.* == .group) {
        const g = current.group;
        if (slots.len >= captured_slots_max) return null;
        slots.slots[slots.len] = 2 * (g.index - 1);
        slots.len += 1;
        current = g.child;
    }
    return current;
}

fn writeCaptures(capture: *const CaptureSlots, caps: ?[]usize, start: usize, end: usize) void {
    const out = caps orelse return;
    var i: usize = 0;
    while (i < capture.len) : (i += 1) {
        const slot = capture.slots[i];
        if (slot + 1 < out.len) {
            out[slot] = start;
            out[slot + 1] = end;
        }
    }
}

fn atomEqual(a: *const Atom, b: *const Atom) bool {
    if (a.kind != b.kind) return false;
    return switch (a.kind) {
        .literal => a.byte == b.byte,
        .any => true,
        .class => std.mem.eql(u8, &a.set, &b.set),
    };
}

const RunFast = struct {
    atom: Atom,
    min_run: usize,
    capture: CaptureSlots = .{},
};

const PrefixRun = struct {
    prefix: []u8,
    run: Atom,
    min_run: usize,
    capture: CaptureSlots = .{},
    rare_byte: u8,
    rare_offset: usize,
};

fn detectRunFast(root: *const Node, arena: std.mem.Allocator) Error!?RunFast {
    var capture = CaptureSlots{};
    const inner = unwrapGroups(root, &capture) orelse return null;
    switch (inner.*) {
        .plus => |child| {
            const atom = atomOf(child) orelse return null;
            return .{ .atom = atom, .min_run = 1, .capture = capture };
        },
        .star => return null,
        .concat => {
            var items = std.ArrayList(*const Node).empty;
            try flattenConcat(inner, &items, arena);
            if (items.items.len == 0) return null;
            var atom: ?Atom = null;
            var min_run: usize = 0;
            var has_repeat = false;
            for (items.items) |item| {
                switch (item.*) {
                    .plus => |child| {
                        const a = atomOf(child) orelse return null;
                        if (atom) |*existing| {
                            if (!atomEqual(existing, &a)) return null;
                        } else atom = a;
                        min_run += 1;
                        has_repeat = true;
                    },
                    .star => |child| {
                        const a = atomOf(child) orelse return null;
                        if (atom) |*existing| {
                            if (!atomEqual(existing, &a)) return null;
                        } else atom = a;
                        has_repeat = true;
                    },
                    .literal, .any, .class => {
                        const a = atomOf(item) orelse return null;
                        if (atom) |*existing| {
                            if (!atomEqual(existing, &a)) return null;
                        } else atom = a;
                        min_run += 1;
                    },
                    else => return null,
                }
            }
            if (!has_repeat or min_run == 0) return null;
            return .{ .atom = atom.?, .min_run = min_run, .capture = capture };
        },
        else => return null,
    }
}

fn detectPrefixRun(root: *const Node, arena: std.mem.Allocator, gpa: std.mem.Allocator) Error!?PrefixRun {
    var items = std.ArrayList(*const Node).empty;
    try flattenConcat(root, &items, arena);
    const n = items.items.len;
    var prefix_len: usize = 0;
    while (prefix_len < n and isLiteralNode(items.items[prefix_len])) prefix_len += 1;
    if (prefix_len == 0 or prefix_len + 1 != n) return null;

    var capture = CaptureSlots{};
    const run_node = unwrapGroups(items.items[prefix_len], &capture) orelse return null;
    const run_info: struct { atom: Atom, min_run: usize } = switch (run_node.*) {
        .plus => |child| .{ .atom = atomOf(child) orelse return null, .min_run = 1 },
        .star => |child| .{ .atom = atomOf(child) orelse return null, .min_run = 0 },
        else => return null,
    };
    if (run_info.min_run == 0) return null;

    const prefix = try gpa.alloc(u8, prefix_len);
    errdefer gpa.free(prefix);
    var k: usize = 0;
    while (k < prefix_len) : (k += 1) {
        prefix[k] = items.items[k].literal;
    }
    const rare = chooseRare(prefix) orelse {
        gpa.free(prefix);
        return null;
    };
    return .{
        .prefix = prefix,
        .run = run_info.atom,
        .min_run = run_info.min_run,
        .capture = capture,
        .rare_byte = rare.byte,
        .rare_offset = rare.offset,
    };
}

fn fixedLen(node: *const Node) ?usize {
    return switch (node.*) {
        .literal, .any, .class => 1,
        .empty, .begin, .end, .word_boundary => 0,
        .concat => |cc| blk: {
            const a = fixedLen(cc.a) orelse break :blk null;
            const b = fixedLen(cc.b) orelse break :blk null;
            break :blk a + b;
        },
        .alt => |aa| blk: {
            const a = fixedLen(aa.a) orelse break :blk null;
            const b = fixedLen(aa.b) orelse break :blk null;
            if (a != b) break :blk null;
            break :blk a;
        },
        .group => |g| fixedLen(g.child),
        .star, .plus, .opt => null,
    };
}

fn isLiteralNode(node: *const Node) bool {
    return switch (node.*) {
        .literal => true,
        else => false,
    };
}

fn flattenConcat(node: *const Node, out: *std.ArrayList(*const Node), arena: std.mem.Allocator) Error!void {
    switch (node.*) {
        .concat => |cc| {
            try flattenConcat(cc.a, out, arena);
            try flattenConcat(cc.b, out, arena);
        },
        else => try out.append(arena, node),
    }
}

fn collectBranches(node: *const Node, out: *std.ArrayList(*const Node), arena: std.mem.Allocator) Error!void {
    switch (node.*) {
        .alt => |aa| {
            try collectBranches(aa.a, out, arena);
            try collectBranches(aa.b, out, arena);
        },
        else => try out.append(arena, node),
    }
}

fn branchLiteral(node: *const Node, out: *std.ArrayList(u8), arena: std.mem.Allocator) Error!bool {
    switch (node.*) {
        .empty => return true,
        .literal => |c| {
            try out.append(arena, c);
            return true;
        },
        .concat => |cc| {
            if (!try branchLiteral(cc.a, out, arena)) return false;
            return try branchLiteral(cc.b, out, arena);
        },
        else => return false,
    }
}

const Needle = struct {
    text: []const u8,
    offset: usize,
};

fn detectNeedle(root: *const Node, arena: std.mem.Allocator) Error!?Needle {
    var items = std.ArrayList(*const Node).empty;
    try flattenConcat(root, &items, arena);

    var offset: usize = 0;
    var i: usize = 0;
    var best_len: usize = 0;
    var best_start: usize = 0;
    var best_offset: usize = 0;

    while (i < items.items.len) {
        const node = items.items[i];
        if (isLiteralNode(node)) {
            const run_start = i;
            while (i < items.items.len and isLiteralNode(items.items[i])) : (i += 1) {}
            const run_len = i - run_start;
            if (run_len > best_len) {
                best_len = run_len;
                best_start = run_start;
                best_offset = offset;
            }
            offset += run_len;
            continue;
        }
        const len = fixedLen(node) orelse break;
        offset += len;
        i += 1;
    }

    if (best_len == 0) return null;
    const text = try arena.alloc(u8, best_len);
    var k: usize = 0;
    while (k < best_len) : (k += 1) {
        text[k] = switch (items.items[best_start + k].*) {
            .literal => |c| c,
            else => unreachable,
        };
    }
    return .{ .text = text, .offset = best_offset };
}

const AltFast = struct {
    literals: []Literal,
    buf: []u8,
    table: []u8,
};

fn detectLiteralAlt(root: *const Node, arena: std.mem.Allocator, gpa: std.mem.Allocator) Error!?AltFast {
    const is_alt = switch (root.*) {
        .alt => true,
        else => false,
    };
    if (!is_alt) return null;

    var branches = std.ArrayList(*const Node).empty;
    try collectBranches(root, &branches, arena);
    if (branches.items.len < 2) return null;

    const texts = try arena.alloc(std.ArrayList(u8), branches.items.len);
    var total: usize = 0;
    for (branches.items, texts) |branch, *text| {
        text.* = .empty;
        if (!try branchLiteral(branch, text, arena) or text.items.len < 2) return null;
        total += text.items.len;
    }

    const buf = try gpa.alloc(u8, total);
    errdefer gpa.free(buf);
    const literals = try gpa.alloc(Literal, branches.items.len);
    errdefer gpa.free(literals);
    const table = try gpa.alloc(u8, 8192);
    errdefer gpa.free(table);
    @memset(table, 0);

    var off: usize = 0;
    for (texts, literals) |text, *literal| {
        const len = text.items.len;
        @memcpy(buf[off .. off + len], text.items);
        literal.* = .{ .text = buf[off .. off + len] };
        const key = (@as(usize, text.items[0]) << 8) | text.items[1];
        table[key >> 3] |= @as(u8, 1) << @intCast(key & 7);
        off += len;
    }

    return .{ .literals = literals, .buf = buf, .table = table };
}

const FixedKind = enum { literal, any, class, begin, end, boundary };

const FixedCheck = struct {
    kind: FixedKind,
    byte: u8 = 0,
    set: Class = empty_set,
};

const Fixed = struct {
    checks: []FixedCheck,
    len: usize,
};

fn detectFixed(root: *const Node, arena: std.mem.Allocator, gpa: std.mem.Allocator) Error!?Fixed {
    const total = fixedLen(root) orelse return null;
    if (total == 0) return null;

    var items = std.ArrayList(*const Node).empty;
    try flattenConcat(root, &items, arena);

    var count: usize = 0;
    for (items.items) |node| {
        switch (node.*) {
            .empty => {},
            .literal, .any, .class, .begin, .end, .word_boundary => count += 1,
            else => return null,
        }
    }

    const checks = try gpa.alloc(FixedCheck, count);
    errdefer gpa.free(checks);
    var ci: usize = 0;
    var len: usize = 0;
    for (items.items) |node| {
        switch (node.*) {
            .empty => {},
            .literal => |c| {
                checks[ci] = .{ .kind = .literal, .byte = c };
                ci += 1;
                len += 1;
            },
            .any => {
                checks[ci] = .{ .kind = .any };
                ci += 1;
                len += 1;
            },
            .class => |set| {
                checks[ci] = .{ .kind = .class, .set = set };
                ci += 1;
                len += 1;
            },
            .begin => {
                checks[ci] = .{ .kind = .begin };
                ci += 1;
            },
            .end => {
                checks[ci] = .{ .kind = .end };
                ci += 1;
            },
            .word_boundary => |wb| {
                checks[ci] = .{ .kind = .boundary, .byte = if (wb) 1 else 0 };
                ci += 1;
            },
            else => unreachable,
        }
    }

    return .{ .checks = checks, .len = len };
}

const SuffixRun = struct {
    prefix: ?Atom,
    prefix_literal: []u8 = &.{},
    run: Atom,
    min_run: usize,
    suffix: []u8,
    capture: CaptureSlots = .{},
    rare_byte: u8,
    rare_offset: usize,
};

fn detectSuffixRun(root: *const Node, arena: std.mem.Allocator, gpa: std.mem.Allocator) Error!?SuffixRun {
    var items = std.ArrayList(*const Node).empty;
    try flattenConcat(root, &items, arena);
    const n = items.items.len;
    if (n == 0) return null;

    var end = n;
    while (end > 0 and isLiteralNode(items.items[end - 1])) end -= 1;
    if (end == n or end == 0) return null;

    var capture = CaptureSlots{};
    const run_node = unwrapGroups(items.items[end - 1], &capture) orelse return null;
    const run = switch (run_node.*) {
        .plus => |child| atomOf(child) orelse return null,
        .star => |child| atomOf(child) orelse return null,
        else => return null,
    };
    const min_run: usize = switch (run_node.*) {
        .plus => 1,
        .star => 0,
        else => unreachable,
    };

    const before = end - 1;
    var prefix: ?Atom = null;
    var prefix_literal: []u8 = &.{};
    var has_literal_prefix = false;
    if (before > 0) {
        var all_literal = true;
        for (items.items[0..before]) |item| {
            if (!isLiteralNode(item)) {
                all_literal = false;
                break;
            }
        }
        if (all_literal) {
            has_literal_prefix = true;
        } else {
            if (before != 1) return null;
            prefix = atomOf(items.items[0]) orelse return null;
        }
    }

    const suffix_len = n - end;
    const suffix = try gpa.alloc(u8, suffix_len);
    errdefer gpa.free(suffix);
    if (has_literal_prefix) {
        prefix_literal = try gpa.alloc(u8, before);
        for (items.items[0..before], 0..) |item, idx| prefix_literal[idx] = item.literal;
    }
    var k: usize = 0;
    while (k < suffix_len) : (k += 1) {
        suffix[k] = switch (items.items[end + k].*) {
            .literal => |c| c,
            else => unreachable,
        };
    }
    if (atomAt(&run, suffix[0], false)) {
        if (prefix_literal.len > 0) gpa.free(prefix_literal);
        gpa.free(suffix);
        return null;
    }
    const rare = chooseRare(suffix) orelse {
        if (prefix_literal.len > 0) gpa.free(prefix_literal);
        gpa.free(suffix);
        return null;
    };

    return .{
        .prefix = prefix,
        .prefix_literal = prefix_literal,
        .run = run,
        .min_run = min_run,
        .suffix = suffix,
        .capture = capture,
        .rare_byte = rare.byte,
        .rare_offset = rare.offset,
    };
}

const Op = enum { char, any, class, split, jmp, begin, end, word_boundary, save, match };

const Inst = struct {
    op: Op,
    c: u8 = 0,
    set: Class = [_]u8{0} ** 32,
    x: usize = 0,
    y: usize = 0,
    slot: usize = 0,
};

const Field = enum { x, y };

const Hole = struct {
    inst: usize,
    field: Field,
};

const Frag = struct {
    start: usize,
    holes: []Hole,
};

const Compiler = struct {
    prog: std.ArrayList(Inst) = .empty,
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    ignore_case: bool,

    fn emit(self: *Compiler, inst: Inst) Error!usize {
        const idx = self.prog.items.len;
        try self.prog.append(self.gpa, inst);
        return idx;
    }

    fn oneHole(self: *Compiler, inst: usize, field: Field) Error![]Hole {
        const holes = try self.arena.alloc(Hole, 1);
        holes[0] = .{ .inst = inst, .field = field };
        return holes;
    }

    fn joinHoles(self: *Compiler, a: []const Hole, b: []const Hole) Error![]Hole {
        const out = try self.arena.alloc(Hole, a.len + b.len);
        @memcpy(out[0..a.len], a);
        @memcpy(out[a.len..], b);
        return out;
    }

    fn patch(self: *Compiler, holes: []const Hole, target: usize) void {
        for (holes) |h| switch (h.field) {
            .x => self.prog.items[h.inst].x = target,
            .y => self.prog.items[h.inst].y = target,
        };
    }

    fn compileNode(self: *Compiler, node: *const Node) Error!Frag {
        switch (node.*) {
            .empty => {
                const idx = try self.emit(.{ .op = .jmp });
                return .{ .start = idx, .holes = try self.oneHole(idx, .x) };
            },
            .literal => |original| {
                const c = if (self.ignore_case) lower(original) else original;
                const idx = try self.emit(.{ .op = .char, .c = c });
                return .{ .start = idx, .holes = try self.oneHole(idx, .x) };
            },
            .any => {
                const idx = try self.emit(.{ .op = .any });
                return .{ .start = idx, .holes = try self.oneHole(idx, .x) };
            },
            .class => |set| {
                const idx = try self.emit(.{ .op = .class, .set = set });
                return .{ .start = idx, .holes = try self.oneHole(idx, .x) };
            },
            .begin => {
                const idx = try self.emit(.{ .op = .begin });
                return .{ .start = idx, .holes = try self.oneHole(idx, .x) };
            },
            .end => {
                const idx = try self.emit(.{ .op = .end });
                return .{ .start = idx, .holes = try self.oneHole(idx, .x) };
            },
            .word_boundary => |wb| {
                const idx = try self.emit(.{ .op = .word_boundary, .c = if (wb) 1 else 0 });
                return .{ .start = idx, .holes = try self.oneHole(idx, .x) };
            },
            .concat => |cc| {
                const l = try self.compileNode(cc.a);
                const r = try self.compileNode(cc.b);
                self.patch(l.holes, r.start);
                return .{ .start = l.start, .holes = r.holes };
            },
            .alt => |aa| {
                const split = try self.emit(.{ .op = .split });
                const l = try self.compileNode(aa.a);
                const r = try self.compileNode(aa.b);
                self.prog.items[split].x = l.start;
                self.prog.items[split].y = r.start;
                return .{ .start = split, .holes = try self.joinHoles(l.holes, r.holes) };
            },
            .group => |g| {
                const save_start = try self.emit(.{ .op = .save, .slot = 2 * (g.index - 1) });
                const child = try self.compileNode(g.child);
                self.prog.items[save_start].x = child.start;
                const save_end = try self.emit(.{ .op = .save, .slot = 2 * (g.index - 1) + 1 });
                self.patch(child.holes, save_end);
                return .{ .start = save_start, .holes = try self.oneHole(save_end, .x) };
            },
            .star => |child| {
                const split = try self.emit(.{ .op = .split });
                const c = try self.compileNode(child);
                self.prog.items[split].x = c.start;
                self.patch(c.holes, split);
                return .{ .start = split, .holes = try self.oneHole(split, .y) };
            },
            .plus => |child| {
                const c = try self.compileNode(child);
                const split = try self.emit(.{ .op = .split });
                self.prog.items[split].x = c.start;
                self.patch(c.holes, split);
                return .{ .start = c.start, .holes = try self.oneHole(split, .y) };
            },
            .opt => |child| {
                const split = try self.emit(.{ .op = .split });
                const c = try self.compileNode(child);
                self.prog.items[split].x = c.start;
                return .{ .start = split, .holes = try self.joinHoles(c.holes, try self.oneHole(split, .y)) };
            },
        }
    }

    fn finish(self: *Compiler, root: *const Node) Error![]Inst {
        const frag = try self.compileNode(root);
        const m = try self.emit(.{ .op = .match });
        self.patch(frag.holes, m);
        return try self.prog.toOwnedSlice(self.gpa);
    }
};

const Thread = struct {
    pc: usize,
    start: usize,
};

const Task = struct {
    kind: enum { visit, restore },
    value: usize,
};

pub const Scratch = struct {
    clist: []Thread,
    nlist: []Thread,
    caps_a: []usize,
    caps_b: []usize,
    work_caps: []usize,
    undo_slots: []usize,
    undo_vals: []usize,
    tasks: []Task,
    seen: []u64,
    slots: usize,
    gen: u64 = 0,
    allocator: std.mem.Allocator,

    pub fn init(gpa: std.mem.Allocator, states: usize, slots: usize) !Scratch {
        const clist = try gpa.alloc(Thread, states);
        errdefer gpa.free(clist);
        const nlist = try gpa.alloc(Thread, states);
        errdefer gpa.free(nlist);
        const caps_a = try gpa.alloc(usize, states * slots);
        errdefer gpa.free(caps_a);
        const caps_b = try gpa.alloc(usize, states * slots);
        errdefer gpa.free(caps_b);
        const work_caps = try gpa.alloc(usize, slots);
        errdefer gpa.free(work_caps);
        const undo_slots = try gpa.alloc(usize, states + 1);
        errdefer gpa.free(undo_slots);
        const undo_vals = try gpa.alloc(usize, states + 1);
        errdefer gpa.free(undo_vals);
        const tasks = try gpa.alloc(Task, states * 4 + 8);
        errdefer gpa.free(tasks);
        const seen = try gpa.alloc(u64, states);
        errdefer gpa.free(seen);
        @memset(seen, 0);
        return .{
            .clist = clist,
            .nlist = nlist,
            .caps_a = caps_a,
            .caps_b = caps_b,
            .work_caps = work_caps,
            .undo_slots = undo_slots,
            .undo_vals = undo_vals,
            .tasks = tasks,
            .seen = seen,
            .slots = slots,
            .allocator = gpa,
        };
    }

    pub fn deinit(self: *Scratch) void {
        self.allocator.free(self.clist);
        self.allocator.free(self.nlist);
        self.allocator.free(self.caps_a);
        self.allocator.free(self.caps_b);
        self.allocator.free(self.work_caps);
        self.allocator.free(self.undo_slots);
        self.allocator.free(self.undo_vals);
        self.allocator.free(self.tasks);
        self.allocator.free(self.seen);
    }
};

const unmatched_capture = std.math.maxInt(usize);

fn addThread(
    scratch: *Scratch,
    prog: []const Inst,
    threads: []Thread,
    dest_caps: []usize,
    count: *usize,
    gen: u64,
    pc0: usize,
    start: usize,
    input: []const u8,
    pos: usize,
    src_caps: ?[]const usize,
) void {
    const slots = scratch.slots;
    const work = scratch.work_caps;
    if (slots > 0) {
        if (src_caps) |src| {
            @memcpy(work, src);
        } else {
            @memset(work, unmatched_capture);
        }
    }

    const tasks = scratch.tasks;
    var sp: usize = 0;
    tasks[sp] = .{ .kind = .visit, .value = pc0 };
    sp += 1;
    var undo_len: usize = 0;

    while (sp > 0) {
        sp -= 1;
        const task = tasks[sp];
        if (task.kind == .restore) {
            while (undo_len > task.value) {
                undo_len -= 1;
                work[scratch.undo_slots[undo_len]] = scratch.undo_vals[undo_len];
            }
            continue;
        }
        const pc = task.value;
        if (scratch.seen[pc] == gen) continue;
        scratch.seen[pc] = gen;
        const inst = prog[pc];
        switch (inst.op) {
            .jmp => {
                tasks[sp] = .{ .kind = .visit, .value = inst.x };
                sp += 1;
            },
            .save => {
                if (slots > 0 and inst.slot < slots) {
                    const mark = undo_len;
                    scratch.undo_slots[undo_len] = inst.slot;
                    scratch.undo_vals[undo_len] = work[inst.slot];
                    undo_len += 1;
                    work[inst.slot] = pos;
                    tasks[sp] = .{ .kind = .restore, .value = mark };
                    sp += 1;
                }
                tasks[sp] = .{ .kind = .visit, .value = inst.x };
                sp += 1;
            },
            .split => {
                const mark = undo_len;
                tasks[sp] = .{ .kind = .restore, .value = mark };
                sp += 1;
                tasks[sp] = .{ .kind = .visit, .value = inst.y };
                sp += 1;
                tasks[sp] = .{ .kind = .restore, .value = mark };
                sp += 1;
                tasks[sp] = .{ .kind = .visit, .value = inst.x };
                sp += 1;
            },
            .begin => {
                if (pos == 0 or input[pos - 1] == '\n') {
                    tasks[sp] = .{ .kind = .visit, .value = inst.x };
                    sp += 1;
                }
            },
            .end => {
                if (pos == input.len or input[pos] == '\n') {
                    tasks[sp] = .{ .kind = .visit, .value = inst.x };
                    sp += 1;
                }
            },
            .word_boundary => {
                const prev_word = pos > 0 and setHas(&word_set, input[pos - 1]);
                const next_word = pos < input.len and setHas(&word_set, input[pos]);
                if ((prev_word != next_word) == (inst.c != 0)) {
                    tasks[sp] = .{ .kind = .visit, .value = inst.x };
                    sp += 1;
                }
            },
            else => {
                const idx = count.*;
                threads[idx] = .{ .pc = pc, .start = start };
                if (slots > 0) @memcpy(dest_caps[idx * slots .. idx * slots + slots], work);
                count.* += 1;
            },
        }
    }
}

pub const Regex = struct {
    prog: []Inst,
    ignore_case: bool,
    nullable: bool,
    prefilter: bool,
    single_first: ?u8,
    first_bytes: [256]bool,
    run_fast: ?RunFast = null,
    prefix_run: ?PrefixRun = null,
    fixed: ?Fixed = null,
    literals: []Literal = &.{},
    literal_buf: []u8 = &.{},
    alt_table: []u8 = &.{},
    needle: ?[]u8 = null,
    needle_offset: usize = 0,
    needle_rare: u8 = 0,
    needle_rare_offset: usize = 0,
    suffix_run: ?SuffixRun = null,
    num_groups: usize = 0,
    slots: usize = 0,
    allocator: std.mem.Allocator,

    pub fn compile(gpa: std.mem.Allocator, pattern: []const u8, ignore_case: bool) Error!Regex {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var parser = Parser{ .pattern = pattern, .ignore_case = ignore_case, .arena = arena };
        const root = try parser.parse();
        const num_groups = parser.group_count;
        const info = analyze(root, ignore_case);

        var compiler = Compiler{ .arena = arena, .gpa = gpa, .ignore_case = ignore_case };
        defer compiler.prog.deinit(gpa);
        const prog = try compiler.finish(root);
        errdefer gpa.free(prog);

        const run_fast = try detectRunFast(root, arena);
        var prefix_run: ?PrefixRun = null;
        var fixed: ?Fixed = null;
        var alt_fast: ?AltFast = null;
        var needle: ?Needle = null;
        var suffix_run: ?SuffixRun = null;
        if (run_fast == null) {
            fixed = try detectFixed(root, arena, gpa);
            if (fixed == null and !ignore_case) {
                prefix_run = try detectPrefixRun(root, arena, gpa);
                if (prefix_run == null) {
                    alt_fast = try detectLiteralAlt(root, arena, gpa);
                    if (alt_fast == null) {
                        suffix_run = try detectSuffixRun(root, arena, gpa);
                        if (suffix_run == null) needle = try detectNeedle(root, arena);
                    }
                }
            }
        }

        var first_bytes = [_]bool{false} ** 256;
        var all = true;
        var i: usize = 0;
        while (i < 256) : (i += 1) {
            const hit = setHas(&info.first, @intCast(i));
            first_bytes[i] = hit;
            if (!hit) all = false;
        }

        var regex = Regex{
            .prog = prog,
            .ignore_case = ignore_case,
            .nullable = info.nullable,
            .prefilter = !all,
            .single_first = setSingle(&info.first),
            .first_bytes = first_bytes,
            .run_fast = run_fast,
            .prefix_run = prefix_run,
            .fixed = fixed,
            .suffix_run = suffix_run,
            .num_groups = num_groups,
            .slots = num_groups * 2,
            .allocator = gpa,
        };

        if (alt_fast) |af| {
            regex.literals = af.literals;
            regex.literal_buf = af.buf;
            regex.alt_table = af.table;
        } else if (needle) |n| {
            const copy = try gpa.alloc(u8, n.text.len);
            @memcpy(copy, n.text);
            regex.needle = copy;
            regex.needle_offset = n.offset;
            if (chooseRare(copy)) |rare| {
                regex.needle_rare = rare.byte;
                regex.needle_rare_offset = rare.offset;
            }
        }

        return regex;
    }

    pub fn deinit(self: *Regex) void {
        if (self.fixed) |f| self.allocator.free(f.checks);
        if (self.literal_buf.len > 0) self.allocator.free(self.literal_buf);
        if (self.literals.len > 0) self.allocator.free(self.literals);
        if (self.alt_table.len > 0) self.allocator.free(self.alt_table);
        if (self.prefix_run) |pr| self.allocator.free(pr.prefix);
        if (self.suffix_run) |sr| {
            if (sr.prefix_literal.len > 0) self.allocator.free(sr.prefix_literal);
            self.allocator.free(sr.suffix);
        }
        if (self.needle) |n| self.allocator.free(n);
        self.allocator.free(self.prog);
    }

    fn nextCandidate(self: *const Regex, input: []const u8, from: usize) ?usize {
        if (from >= input.len) return null;
        if (self.single_first) |byte| return std.mem.indexOfScalarPos(u8, input, from, byte);
        var i = from;
        while (i < input.len) : (i += 1) {
            if (self.first_bytes[input[i]]) return i;
        }
        return null;
    }

    fn findRun(self: *const Regex, input: []const u8, from: usize, caps: ?[]usize) ?Span {
        const rf = self.run_fast orelse return null;
        var i = from;
        while (i < input.len) {
            if (!atomAt(&rf.atom, input[i], self.ignore_case)) {
                i += 1;
                continue;
            }
            const start = i;
            i += 1;
            while (i < input.len and atomAt(&rf.atom, input[i], self.ignore_case)) : (i += 1) {}
            if (i - start >= rf.min_run) {
                writeCaptures(&rf.capture, caps, start, i);
                return .{ .start = start, .end = i };
            }
        }
        return null;
    }

    pub fn countRun(self: *const Regex, input: []const u8) ?usize {
        const rf = self.run_fast orelse return null;
        var n: usize = 0;
        var i: usize = 0;
        while (i < input.len) {
            if (!atomAt(&rf.atom, input[i], self.ignore_case)) {
                i += 1;
                continue;
            }
            const start = i;
            i += 1;
            while (i < input.len and atomAt(&rf.atom, input[i], self.ignore_case)) i += 1;
            if (i - start >= rf.min_run) n += 1;
        }
        return n;
    }

    fn findPrefixRun(self: *const Regex, input: []const u8, from: usize, caps: ?[]usize) ?Span {
        const pr = self.prefix_run orelse return null;
        var search = from;
        while (true) {
            const start = findRare(input, search, pr.prefix, pr.rare_byte, pr.rare_offset) orelse return null;
            const run_start = start + pr.prefix.len;
            var end = run_start;
            while (end < input.len and atomAt(&pr.run, input[end], self.ignore_case)) : (end += 1) {}
            if (end - run_start >= pr.min_run) {
                writeCaptures(&pr.capture, caps, run_start, end);
                return .{ .start = start, .end = end };
            }
            search = start + 1;
        }
    }

    fn matchFixed(self: *const Regex, input: []const u8, start: usize) bool {
        const checks = (self.fixed orelse return false).checks;
        var pos = start;
        for (checks) |*check| {
            switch (check.kind) {
                .literal => {
                    if (pos >= input.len) return false;
                    const c = input[pos];
                    const hit = if (self.ignore_case) lower(check.byte) == lower(c) else check.byte == c;
                    if (!hit) return false;
                    pos += 1;
                },
                .any => {
                    if (pos >= input.len or input[pos] == '\n') return false;
                    pos += 1;
                },
                .class => {
                    if (pos >= input.len or !setHas(&check.set, input[pos])) return false;
                    pos += 1;
                },
                .begin => {
                    if (!(pos == 0 or input[pos - 1] == '\n')) return false;
                },
                .end => {
                    if (!(pos == input.len or input[pos] == '\n')) return false;
                },
                .boundary => {
                    const prev_word = pos > 0 and setHas(&word_set, input[pos - 1]);
                    const next_word = pos < input.len and setHas(&word_set, input[pos]);
                    if ((prev_word != next_word) != (check.byte != 0)) return false;
                },
            }
        }
        return true;
    }

    fn findFixed(self: *const Regex, input: []const u8, from: usize) ?Span {
        const fixed = self.fixed orelse return null;
        var search = from;
        while (self.nextCandidate(input, search)) |cand| {
            if (self.matchFixed(input, cand)) return .{ .start = cand, .end = cand + fixed.len };
            search = cand + 1;
        }
        return null;
    }

    fn findLiteralAlt(self: *const Regex, input: []const u8, from: usize) ?Span {
        if (self.literals.len == 0) return null;
        const table = self.alt_table;
        var i = from;
        while (i + 1 < input.len) : (i += 1) {
            const key = (@as(usize, input[i]) << 8) | input[i + 1];
            if ((table[key >> 3] & (@as(u8, 1) << @intCast(key & 7))) == 0) continue;
            for (self.literals) |literal| {
                const text = literal.text;
                if (i + text.len <= input.len and std.mem.eql(u8, input[i .. i + text.len], text))
                    return .{ .start = i, .end = i + text.len };
            }
        }
        return null;
    }

    fn findNeedle(self: *const Regex, scratch: *Scratch, input: []const u8, from: usize) ?Span {
        const needle = self.needle orelse return null;
        const offset = self.needle_offset;
        if (from > input.len or offset > input.len - from) return null;
        var search = from + offset;
        while (true) {
            const needle_start = findRare(input, search, needle, self.needle_rare, self.needle_rare_offset) orelse return null;
            const start = needle_start - offset;
            if (start >= from) {
                if (self.execute(scratch, input, start, true, null)) |span| {
                    if (span.start >= from) return span;
                }
            }
            search = needle_start + 1;
        }
    }

    fn findSuffixRun(self: *const Regex, input: []const u8, from: usize, caps: ?[]usize) ?Span {
        const sr = self.suffix_run orelse return null;
        var search = from;
        while (true) {
            const suffix_pos = findRare(input, search, sr.suffix, sr.rare_byte, sr.rare_offset) orelse return null;

            var run_begin = suffix_pos;
            while (run_begin > 0 and atomAt(&sr.run, input[run_begin - 1], self.ignore_case)) run_begin -= 1;

            var start: ?usize = null;
            var run_start: usize = 0;
            if (sr.prefix) |prefix| {
                if (run_begin > 0) {
                    const p = run_begin - 1;
                    if (p >= from and atomAt(&prefix, input[p], self.ignore_case) and suffix_pos - (p + 1) >= sr.min_run) {
                        start = p;
                        run_start = p + 1;
                    }
                }
                if (start == null) {
                    var p = @max(run_begin, from);
                    while (p + 1 + sr.min_run <= suffix_pos) : (p += 1) {
                        if (atomAt(&prefix, input[p], self.ignore_case)) {
                            start = p;
                            run_start = p + 1;
                            break;
                        }
                    }
                }
            } else if (sr.prefix_literal.len > 0) {
                const plen = sr.prefix_literal.len;
                var q = @max(run_begin, from + plen);
                const q_end = suffix_pos -| sr.min_run;
                while (q <= q_end) : (q += 1) {
                    if (q >= plen and std.mem.eql(u8, input[q - plen .. q], sr.prefix_literal)) {
                        start = q - plen;
                        run_start = q;
                        break;
                    }
                }
            } else {
                const p = @max(run_begin, from);
                if (p + sr.min_run <= suffix_pos) {
                    start = p;
                    run_start = p;
                }
            }

            if (start) |s| {
                if (s >= from) {
                    writeCaptures(&sr.capture, caps, run_start, suffix_pos);
                    return .{ .start = s, .end = suffix_pos + sr.suffix.len };
                }
            }
            search = suffix_pos + 1;
        }
    }

    fn execute(self: *const Regex, scratch: *Scratch, input: []const u8, from: usize, seed_only: bool, out_caps: ?[]usize) ?Span {
        if (from > input.len) return null;
        const prog = self.prog;
        const slots = self.slots;
        var clen: usize = 0;
        var nlen: usize = 0;
        var matched: ?Span = null;
        var pos = from;

        if (seed_only) {
            scratch.gen += 1;
            addThread(scratch, prog, scratch.clist, scratch.caps_a, &clen, scratch.gen, 0, pos, input, pos, null);
            if (clen == 0) return null;
        }

        while (true) {
            if (!seed_only and matched == null) {
                if (clen == 0) scratch.gen += 1;
                addThread(scratch, prog, scratch.clist, scratch.caps_a, &clen, scratch.gen, 0, pos, input, pos, null);
            }

            scratch.gen += 1;
            nlen = 0;
            var i: usize = 0;
            while (i < clen) : (i += 1) {
                const t = scratch.clist[i];
                const inst = prog[t.pc];
                const caps = if (slots > 0) scratch.caps_a[i * slots .. i * slots + slots] else &[_]usize{};
                switch (inst.op) {
                    .char => {
                        if (pos < input.len) {
                            const hc = if (self.ignore_case) lower(input[pos]) else input[pos];
                            if (hc == inst.c)
                                addThread(scratch, prog, scratch.nlist, scratch.caps_b, &nlen, scratch.gen, inst.x, t.start, input, pos + 1, if (slots > 0) caps else null);
                        }
                    },
                    .any => {
                        if (pos < input.len and input[pos] != '\n')
                            addThread(scratch, prog, scratch.nlist, scratch.caps_b, &nlen, scratch.gen, inst.x, t.start, input, pos + 1, if (slots > 0) caps else null);
                    },
                    .class => {
                        if (pos < input.len and setHas(&inst.set, input[pos]))
                            addThread(scratch, prog, scratch.nlist, scratch.caps_b, &nlen, scratch.gen, inst.x, t.start, input, pos + 1, if (slots > 0) caps else null);
                    },
                    .match => {
                        const span = Span{ .start = t.start, .end = pos };
                        const take = if (matched) |m| span.start <= m.start else true;
                        if (take) {
                            matched = span;
                            if (out_caps) |out| {
                                if (slots > 0) @memcpy(out[0..slots], caps);
                            }
                        }
                        break;
                    },
                    else => {},
                }
            }

            if (pos >= input.len) break;
            if (nlen == 0) {
                if (seed_only or matched != null) break;
                clen = 0;
                pos += 1;
                continue;
            }

            const tmp_threads = scratch.clist;
            scratch.clist = scratch.nlist;
            scratch.nlist = tmp_threads;
            const tmp_caps = scratch.caps_a;
            scratch.caps_a = scratch.caps_b;
            scratch.caps_b = tmp_caps;
            clen = nlen;
            pos += 1;
        }

        return matched;
    }

    pub fn findCaptures(self: *const Regex, scratch: *Scratch, input: []const u8, from: usize, caps: []usize) ?Span {
        if (self.run_fast) |rf| {
            if (rf.capture.len == self.num_groups) return self.findRun(input, from, caps);
        }
        if (self.prefix_run) |pr| {
            if (pr.capture.len == self.num_groups) return self.findPrefixRun(input, from, caps);
        }
        if (self.fixed != null and self.num_groups == 0) return self.findFixed(input, from);
        if (self.suffix_run) |sr| {
            if (sr.capture.len == self.num_groups) return self.findSuffixRun(input, from, caps);
        }
        if (self.literals.len > 0 and self.num_groups == 0) return self.findLiteralAlt(input, from);
        if (self.num_groups == 0) return self.find(scratch, input, from);
        return self.execute(scratch, input, from, false, caps);
    }

    pub fn find(self: *const Regex, scratch: *Scratch, input: []const u8, from: usize) ?Span {
        if (self.run_fast != null) return self.findRun(input, from, null);
        if (self.prefix_run != null) return self.findPrefixRun(input, from, null);
        if (self.fixed != null) return self.findFixed(input, from);
        if (self.suffix_run != null) return self.findSuffixRun(input, from, null);
        if (self.literals.len > 0) return self.findLiteralAlt(input, from);
        if (self.needle != null) return self.findNeedle(scratch, input, from);
        if (!self.prefilter or self.nullable) return self.execute(scratch, input, from, false, null);
        var search = from;
        while (self.nextCandidate(input, search)) |cand| {
            if (self.execute(scratch, input, cand, true, null)) |span| return span;
            search = cand + 1;
        }
        return null;
    }
};

fn findOnce(pattern: []const u8, input: []const u8) !?Span {
    var re = try Regex.compile(std.testing.allocator, pattern, false);
    defer re.deinit();
    var scratch = try Scratch.init(std.testing.allocator, re.prog.len, re.slots);
    defer scratch.deinit();
    return re.find(&scratch, input, 0);
}

fn countOnce(pattern: []const u8, input: []const u8) !usize {
    var re = try Regex.compile(std.testing.allocator, pattern, false);
    defer re.deinit();
    var scratch = try Scratch.init(std.testing.allocator, re.prog.len, re.slots);
    defer scratch.deinit();
    var n: usize = 0;
    var pos: usize = 0;
    while (re.find(&scratch, input, pos)) |span| {
        n += 1;
        pos = if (span.end > span.start) span.end else span.end + 1;
        if (pos > input.len) break;
    }
    return n;
}

test "literals, dot and classes" {
    const a = (try findOnce("a.c", "xxabcxx")).?;
    try std.testing.expectEqual(@as(usize, 2), a.start);
    try std.testing.expectEqual(@as(usize, 5), a.end);

    const b = (try findOnce("[a-c]+", "xxabcd")).?;
    try std.testing.expectEqual(@as(usize, 2), b.start);
    try std.testing.expectEqual(@as(usize, 5), b.end);

    const c = (try findOnce("[^a]+", "aaabbb")).?;
    try std.testing.expectEqual(@as(usize, 3), c.start);
    try std.testing.expectEqual(@as(usize, 6), c.end);
}

test "quantifiers are greedy" {
    const a = (try findOnce("a+", "baaa")).?;
    try std.testing.expectEqual(@as(usize, 1), a.start);
    try std.testing.expectEqual(@as(usize, 4), a.end);

    const b = (try findOnce("ab?c", "ac abc")).?;
    try std.testing.expectEqual(@as(usize, 0), b.start);
    try std.testing.expectEqual(@as(usize, 2), b.end);
}

test "groups, alternation and escapes" {
    const a = (try findOnce("(ab|cd)+", "xxcdabxx")).?;
    try std.testing.expectEqual(@as(usize, 2), a.start);
    try std.testing.expectEqual(@as(usize, 6), a.end);

    const b = (try findOnce("\\d+", "id=12345;")).?;
    try std.testing.expectEqual(@as(usize, 3), b.start);
    try std.testing.expectEqual(@as(usize, 8), b.end);

    const c = (try findOnce("\\w+", " - hello_1 ")).?;
    try std.testing.expectEqual(@as(usize, 3), c.start);
    try std.testing.expectEqual(@as(usize, 10), c.end);
}

test "line anchors and empty matches" {
    const a = (try findOnce("^b", "a\nb")).?;
    try std.testing.expectEqual(@as(usize, 2), a.start);
    try std.testing.expectEqual(@as(usize, 3), a.end);

    const b = (try findOnce("a$", "ba\ncd")).?;
    try std.testing.expectEqual(@as(usize, 1), b.start);
    try std.testing.expectEqual(@as(usize, 2), b.end);

    const c = (try findOnce("x?", "abc")).?;
    try std.testing.expectEqual(@as(usize, 0), c.start);
    try std.testing.expectEqual(@as(usize, 0), c.end);
}

test "suffix runs" {
    const a = (try findOnce("[A-Za-z_][A-Za-z0-9_]*\\(", "123abc(foo)")).?;
    try std.testing.expectEqual(@as(usize, 3), a.start);
    try std.testing.expectEqual(@as(usize, 7), a.end);

    const b = (try findOnce("\\w+\\(", "123abc(foo)")).?;
    try std.testing.expectEqual(@as(usize, 0), b.start);
    try std.testing.expectEqual(@as(usize, 7), b.end);

    const c = (try findOnce("a+bc", "xxaaabc")).?;
    try std.testing.expectEqual(@as(usize, 2), c.start);
    try std.testing.expectEqual(@as(usize, 7), c.end);

    const d = (try findOnce("ab*c", "xxabbbc")).?;
    try std.testing.expectEqual(@as(usize, 2), d.start);
    try std.testing.expectEqual(@as(usize, 7), d.end);
}

test "word boundaries" {
    const a = (try findOnce("\\bfoo\\b", "foobar foo")).?;
    try std.testing.expectEqual(@as(usize, 7), a.start);
    try std.testing.expectEqual(@as(usize, 10), a.end);

    const b = (try findOnce("\\Boo", "foo")).?;
    try std.testing.expectEqual(@as(usize, 1), b.start);
    try std.testing.expectEqual(@as(usize, 3), b.end);

    const c = (try findOnce("\\b\\w+\\b", "  hi  ")).?;
    try std.testing.expectEqual(@as(usize, 2), c.start);
    try std.testing.expectEqual(@as(usize, 4), c.end);
}

test "nullable and zero-width scan continuation" {
    try std.testing.expectEqual(@as(usize, 4), try countOnce("\\b", "abc def\n"));
    try std.testing.expectEqual(@as(usize, 2), try countOnce("\\B", "abc"));
    try std.testing.expectEqual(@as(usize, 1), try countOnce("$", "abc"));
    try std.testing.expectEqual(@as(usize, 3), try countOnce("^", "one\ntwo\nthree"));
}

test "ambiguous suffix runs stay greedy" {
    const a = (try findOnce(".+_", "a___--")).?;
    try std.testing.expectEqual(@as(usize, 0), a.start);
    try std.testing.expectEqual(@as(usize, 4), a.end);

    const b = (try findOnce("a*a", "aa")).?;
    try std.testing.expectEqual(@as(usize, 0), b.start);
    try std.testing.expectEqual(@as(usize, 2), b.end);

    const c = (try findOnce("a+a", "aaa")).?;
    try std.testing.expectEqual(@as(usize, 0), c.start);
    try std.testing.expectEqual(@as(usize, 3), c.end);
}

test "needle offset shifts candidate start" {
    const a = (try findOnce("\\dabc?", "1abc")).?;
    try std.testing.expectEqual(@as(usize, 0), a.start);
    try std.testing.expectEqual(@as(usize, 4), a.end);

    const b = (try findOnce("[a-cA-C]1.?", "a1b")).?;
    try std.testing.expectEqual(@as(usize, 0), b.start);
    try std.testing.expectEqual(@as(usize, 3), b.end);

    const c = (try findOnce("[ac]c.?", "accb\n")).?;
    try std.testing.expectEqual(@as(usize, 0), c.start);
    try std.testing.expectEqual(@as(usize, 3), c.end);
}

test "nullable alternatives keep priority" {
    try std.testing.expectEqual(@as(usize, 4), try countOnce("(\\B|\\w\\s)?", "aa "));
    try std.testing.expectEqual(@as(usize, 4), try countOnce("(\\B|\\w\\s)?", "abc"));
}

test "invalid patterns" {
    try std.testing.expectError(error.InvalidRegex, Regex.compile(std.testing.allocator, "(", false));
    try std.testing.expectError(error.InvalidRegex, Regex.compile(std.testing.allocator, "[a-", false));
    try std.testing.expectError(error.InvalidRegex, Regex.compile(std.testing.allocator, "*a", false));
}

test "capture groups" {
    var re = try Regex.compile(std.testing.allocator, "(a+)(b?)", false);
    defer re.deinit();
    var scratch = try Scratch.init(std.testing.allocator, re.prog.len, re.slots);
    defer scratch.deinit();
    var caps: [4]usize = undefined;
    const span = re.findCaptures(&scratch, "xaaaby", 0, &caps).?;
    try std.testing.expectEqual(@as(usize, 1), span.start);
    try std.testing.expectEqual(@as(usize, 5), span.end);
    try std.testing.expectEqual(@as(usize, 1), caps[0]);
    try std.testing.expectEqual(@as(usize, 4), caps[1]);
    try std.testing.expectEqual(@as(usize, 4), caps[2]);
    try std.testing.expectEqual(@as(usize, 5), caps[3]);
}

test "unmatched capture group" {
    var re = try Regex.compile(std.testing.allocator, "(a)(b)?(c)", false);
    defer re.deinit();
    var scratch = try Scratch.init(std.testing.allocator, re.prog.len, re.slots);
    defer scratch.deinit();
    var caps: [6]usize = undefined;
    const span = re.findCaptures(&scratch, "ac", 0, &caps).?;
    try std.testing.expectEqual(@as(usize, 2), span.end);
    try std.testing.expectEqual(@as(usize, 0), caps[0]);
    try std.testing.expectEqual(@as(usize, 1), caps[1]);
    try std.testing.expectEqual(std.math.maxInt(usize), caps[2]);
    try std.testing.expectEqual(@as(usize, 1), caps[4]);
    try std.testing.expectEqual(@as(usize, 2), caps[5]);
}

test "unicode case folding" {
    const re = try Regex.compile(std.testing.allocator, "привет", true);
    defer {
        var copy = re;
        copy.deinit();
    }
    var scratch = try Scratch.init(std.testing.allocator, re.prog.len, re.slots);
    defer scratch.deinit();
    const span = re.find(&scratch, "xxПРИВЕТyy", 0).?;
    try std.testing.expectEqual(@as(usize, 2), span.start);
    try std.testing.expectEqual(@as(usize, 14), span.end);
}

test "prefix and suffix run captures" {
    var re = try Regex.compile(std.testing.allocator, "const (\\w+)", false);
    defer re.deinit();
    var scratch = try Scratch.init(std.testing.allocator, re.prog.len, re.slots);
    defer scratch.deinit();
    var caps: [2]usize = undefined;
    const span = re.findCaptures(&scratch, "xx const foo!!", 0, &caps).?;
    try std.testing.expectEqual(@as(usize, 3), span.start);
    try std.testing.expectEqual(@as(usize, 12), span.end);
    try std.testing.expectEqual(@as(usize, 9), caps[0]);
    try std.testing.expectEqual(@as(usize, 12), caps[1]);

    var re2 = try Regex.compile(std.testing.allocator, "(\\w+)\\(", false);
    defer re2.deinit();
    var scratch2 = try Scratch.init(std.testing.allocator, re2.prog.len, re2.slots);
    defer scratch2.deinit();
    var caps2: [2]usize = undefined;
    const span2 = re2.findCaptures(&scratch2, "xx foo(bar", 0, &caps2).?;
    try std.testing.expectEqual(@as(usize, 3), span2.start);
    try std.testing.expectEqual(@as(usize, 7), span2.end);
    try std.testing.expectEqual(@as(usize, 3), caps2[0]);
    try std.testing.expectEqual(@as(usize, 6), caps2[1]);
}

test "adjacent repeated atoms" {
    const a = (try findOnce("[A-Z][A-Z]+", "x A BC D")).?;
    try std.testing.expectEqual(@as(usize, 4), a.start);
    try std.testing.expectEqual(@as(usize, 6), a.end);
    try std.testing.expectEqual(@as(usize, 1), try countOnce("[A-Z][A-Z]+", "x A BC D"));
}
