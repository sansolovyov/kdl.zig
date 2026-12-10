const std = @import("std");

pub const ParseError = error{ UnexpectedToken, InvalidNumber, InvalidEscape, UnterminatedString, UnterminatedMultilineString, UnterminatedRawString, UnterminatedBlockComment, UnexpectedEof, InvalidCharacter, InvalidIdentifier, OutOfMemory, MultilineStringIndentError };
pub const DecodeError = error{ InvalidField, WrongValueType, OutOfRange };
pub const DecodeOptions = struct {};

pub const Value = union(enum) {
    string: []const u8,
    integer: i128 align(8),
    float: FloatValue,
    boolean: bool,
    null,

    pub const FloatValue = struct { value: f64, raw: ?*const []const u8 = null, has_exponent: bool = false, has_decimal: bool = true };

    pub fn asString(self: Value) ?[]const u8 {
        return if (self == .string) self.string else null;
    }
    pub fn asInt(self: Value) ?i64 {
        return if (self.asInt128()) |i| std.math.cast(i64, i) else null;
    }
    pub fn asInt128(self: Value) ?i128 {
        return switch (self) {
            .integer => |i| i,
            .float => |f| @intFromFloat(f.value),
            else => null,
        };
    }
    pub fn asFloat(self: Value) ?f64 {
        return switch (self) {
            .float => |f| f.value,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
    }
    pub fn asBool(self: Value) ?bool {
        return if (self == .boolean) self.boolean else null;
    }
    pub fn isNull(self: Value) bool {
        return self == .null;
    }
    pub fn format(self: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .string => |s| try writeString(w, s),
            .integer => |i| {
                var b: [48]u8 = undefined;
                try wSlice(w, std.fmt.bufPrint(&b, "{d}", .{i}) catch unreachable);
            },
            .boolean => |b| try wSlice(w, if (b) "#true" else "#false"),
            .null => try wSlice(w, "#null"),
            .float => |fv| try formatFloat(w, fv),
        }
    }
};

pub const TypedValue = struct {
    type_annotation: ?[]const u8 = null,
    value: Value,

    pub fn format(self: TypedValue, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.type_annotation) |t| try wType(w, t);
        try self.value.format(w);
    }
};

pub const Property = struct { name: []const u8, value: TypedValue };

pub const Node = struct {
    type_annotation: ?[]const u8 = null,
    name: []const u8,
    arguments: []TypedValue = &.{},
    properties: []Property = &.{},
    children: []Node = &.{},

    pub fn getArg(self: Node, index: usize) ?TypedValue {
        return if (index < self.arguments.len) self.arguments[index] else null;
    }
    pub fn getProp(self: Node, name: []const u8) ?TypedValue {
        var i = self.properties.len;
        while (i > 0) : (i -= 1) if (std.mem.eql(u8, self.properties[i - 1].name, name)) return self.properties[i - 1].value;
        return null;
    }
    pub fn getChild(self: Node, name: []const u8) ?*const Node {
        for (self.children) |*c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }
    pub fn getChildren(self: Node, name: []const u8, buf: []Node) []Node {
        var n: usize = 0;
        for (self.children) |c| if (n < buf.len and std.mem.eql(u8, c.name, name)) {
            buf[n] = c;
            n += 1;
        };
        return buf[0..n];
    }
    pub fn format(self: Node, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.writeIndent(w, 0);
    }
    fn writeIndent(self: Node, w: *std.Io.Writer, depth: usize) std.Io.Writer.Error!void {
        try wSpaces(w, depth * 4);
        if (self.type_annotation) |t| try wType(w, t);
        try wStr(w, self.name);
        for (self.arguments) |arg| {
            try wByte(w, ' ');
            if (arg.type_annotation == null and arg.value == .string) try wStr(w, arg.value.string) else try arg.format(w);
        }
        for (self.properties) |p| {
            try wByte(w, ' ');
            try wStr(w, p.name);
            try wByte(w, '=');
            if (p.value.type_annotation == null and p.value.value == .string) try wStr(w, p.value.value.string) else try p.value.format(w);
        }
        if (self.children.len == 0) return wByte(w, '\n');
        try wSlice(w, " {\n");
        for (self.children) |c| try c.writeIndent(w, depth + 1);
        try wSpaces(w, depth * 4);
        return wSlice(w, "}\n");
    }
};

pub const Document = struct {
    nodes: []Node,
    arena: std.heap.ArenaAllocator,
    slab: []align(8) u8 = &.{},

    pub fn deinit(self: *Document) void {
        if (self.slab.len > 0) self.arena.child_allocator.free(self.slab);
        self.arena.deinit();
    }
    pub fn getNode(self: Document, name: []const u8) ?*const Node {
        for (self.nodes) |*n| if (std.mem.eql(u8, n.name, name)) return n;
        return null;
    }
    pub fn format(self: Document, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.nodes) |n| try n.writeIndent(w, 0);
    }
};

const F_IDENT: u8 = 1;
const F_SAFE: u8 = 2;
const F_ESC: u8 = 4;
const F_UTF8: u8 = 8;
const F_HWS: u8 = 16;
const F_VWS: u8 = 32;

const CHAR: [256]u8 = blk: {
    var t: [256]u8 = @splat(F_IDENT);
    for (0..0x21) |c| t[c] = if (c < 0x20) F_ESC else 0;
    t[' '] = F_HWS;
    t['\t'] |= F_HWS;
    t['\n'] |= F_VWS;
    t['\r'] |= F_VWS;
    t[0x7F] = F_ESC;
    for ("(){}[]/\\\"#;=") |c| t[c] = if (c == '"' or c == '\\') F_ESC else 0;
    for ('a'..'z' + 1) |c| t[c] |= F_SAFE;
    for ('A'..'Z' + 1) |c| t[c] |= F_SAFE;
    t['_'] |= F_SAFE;
    for ("tfni") |c| t[c] &= ~F_SAFE;
    for (0x80..256) |c| t[c] = F_UTF8;
    break :blk t;
};

fn utf8Info(s: []const u8) struct { kind: enum { other, ws, nl, bad }, len: u8 } {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ .kind = .other, .len = 0 };
    if (s.len < n) return .{ .kind = .other, .len = 0 };
    const cp = std.unicode.utf8Decode(s[0..n]) catch return .{ .kind = .other, .len = 0 };
    return .{ .len = n, .kind = switch (cp) {
        0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => .ws,
        0x0085, 0x2028, 0x2029 => .nl,
        0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF => .bad,
        else => .other,
    } };
}

inline fn nlLen(s: []const u8) u8 {
    if (s.len == 0) return 0;
    return switch (s[0]) {
        '\n', 0x0B, 0x0C => 1,
        '\r' => if (s.len > 1 and s[1] == '\n') 2 else 1,
        0xC2, 0xE2 => if (utf8Info(s).kind == .nl) utf8Info(s).len else 0,
        else => 0,
    };
}

inline fn wsLen(s: []const u8) u8 {
    if (s.len == 0) return 0;
    if ((CHAR[s[0]] & F_HWS) != 0) return 1;
    return if (s[0] >= 0x80 and utf8Info(s).kind == .ws) utf8Info(s).len else 0;
}

inline fn isBadByte(s: []const u8) bool {
    return (s[0] < 0x20 and s[0] != '\t' and nlLen(s) == 0) or s[0] == 0x7F or (s[0] >= 0xE2 and utf8Info(s).kind == .bad);
}

inline fn isReservedOrNumeric(s: []const u8) bool {
    const c0 = s[0];
    if (c0 >= '0' and c0 <= '9') return true;
    if (s.len > 1 and ((c0 == '.' and s[1] >= '0' and s[1] <= '9') or
        ((c0 == '+' or c0 == '-') and ((s[1] >= '0' and s[1] <= '9') or (s[1] == '.' and s.len > 2 and s[2] >= '0' and s[2] <= '9'))))) return true;
    return switch (s.len) {
        3 => (c0 == 'i' and s[1] == 'n' and s[2] == 'f') or (c0 == 'n' and s[1] == 'a' and s[2] == 'n'),
        4 => blk: {
            const v: u32 = @bitCast(s[0..4].*);
            break :blk v == @as(u32, @bitCast(@as([4]u8, "true".*))) or v == @as(u32, @bitCast(@as([4]u8, "null".*))) or v == @as(u32, @bitCast(@as([4]u8, "-inf".*)));
        },
        5 => @as(u32, @bitCast(s[0..4].*)) == @as(u32, @bitCast(@as([4]u8, "fals".*))) and s[4] == 'e',
        else => false,
    };
}

inline fn wByte(w: *std.Io.Writer, b: u8) std.Io.Writer.Error!void {
    if (w.end < w.buffer.len) {
        w.buffer[w.end] = b;
        w.end += 1;
        return;
    }
    return w.writeByte(b);
}

inline fn wSlice(w: *std.Io.Writer, sl: []const u8) std.Io.Writer.Error!void {
    if (sl.len <= w.buffer.len - w.end) {
        const dst = w.buffer[w.end..];
        if (sl.len <= 8) {
            for (sl, 0..) |b, k| dst[k] = b;
        } else @memcpy(dst[0..sl.len], sl);
        w.end += sl.len;
        return;
    }
    return w.writeAll(sl);
}

inline fn wSpaces(w: *std.Io.Writer, count: usize) std.Io.Writer.Error!void {
    const sp: [64]u8 = @splat(' ');
    var rem = count;
    while (rem > 0) : (rem -= @min(rem, 64)) try wSlice(w, sp[0..@min(rem, 64)]);
}

inline fn wType(w: *std.Io.Writer, t: []const u8) std.Io.Writer.Error!void {
    try wByte(w, '(');
    try wStr(w, t);
    return wByte(w, ')');
}

fn formatFloat(w: *std.Io.Writer, fv: Value.FloatValue) std.Io.Writer.Error!void {
    if (fv.raw) |r| return wSlice(w, r.*);
    if (std.math.isNan(fv.value)) return wSlice(w, "#nan");
    if (std.math.isPositiveInf(fv.value)) return wSlice(w, "#inf");
    if (std.math.isNegativeInf(fv.value)) return wSlice(w, "#-inf");
    var buf: [64]u8 = undefined;
    const abs = @abs(fv.value);
    const sci = fv.has_exponent or (abs != 0 and (abs >= 1e10 or abs < 1e-4));
    const sl = (if (sci) std.fmt.bufPrint(&buf, "{e}", .{fv.value}) else std.fmt.bufPrint(&buf, "{d}", .{fv.value})) catch return w.print("{d}", .{fv.value});
    if (sci) {
        const e = std.mem.indexOfScalar(u8, sl, 'e') orelse return wSlice(w, sl);
        try wSlice(w, sl[0..e]);
        if (fv.has_decimal and std.mem.indexOfScalar(u8, sl[0..e], '.') == null) try wSlice(w, ".0");
        try wByte(w, 'E');
        if (e + 1 >= sl.len or (sl[e + 1] != '-' and sl[e + 1] != '+')) try wByte(w, '+');
        return wSlice(w, sl[e + 1 ..]);
    }
    try wSlice(w, sl);
    if (std.mem.indexOfScalar(u8, sl, '.') == null) try wSlice(w, ".0");
}

inline fn findEscSimd(s: []const u8, from: usize) usize {
    var j = from;
    while (j + 16 <= s.len) : (j += 16) {
        const v: @Vector(16, u8) = s[j..][0..16].*;
        const m = (v < @as(@Vector(16, u8), @splat(0x20))) | (v == @as(@Vector(16, u8), @splat('"'))) |
            (v == @as(@Vector(16, u8), @splat('\\'))) | (v == @as(@Vector(16, u8), @splat(0x7F))) |
            (v == @as(@Vector(16, u8), @splat(0xC2))) | (v == @as(@Vector(16, u8), @splat(0xE2))) | (v == @as(@Vector(16, u8), @splat(0xEF)));
        const bits: u16 = @bitCast(@as(@Vector(16, u1), @bitCast(m)));
        if (bits != 0) return j + @ctz(bits);
    }
    while (j < s.len) : (j += 1) if ((CHAR[s[j]] & F_ESC) != 0 or s[j] == 0xC2 or s[j] == 0xE2 or s[j] == 0xEF) return j;
    return s.len;
}

pub fn writeString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    return wStr(w, s);
}

inline fn wStr(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    if (s.len == 0) return wSlice(w, "\"\"");
    var can_bare = true;
    var first_esc = s.len;
    for (s, 0..) |c, i| {
        const f = CHAR[c];
        if ((f & F_IDENT) != 0) continue;
        if ((f & F_UTF8) != 0) {
            const u = utf8Info(s[i..]);
            if (u.kind != .other) {
                can_bare = false;
                first_esc = if (u.kind == .bad or u.kind == .nl) i else findEscSimd(s, i + u.len);
                break;
            }
            continue;
        }
        can_bare = false;
        first_esc = if ((f & F_ESC) != 0) i else findEscSimd(s, i + 1);
        break;
    }
    if (can_bare and ((CHAR[s[0]] & F_SAFE) != 0 or !isReservedOrNumeric(s))) return wSlice(w, s);
    if (first_esc == s.len and s.len + 2 <= w.buffer.len - w.end) {
        const dst = w.buffer[w.end..];
        dst[0] = '"';
        @memcpy(dst[1..][0..s.len], s);
        dst[1 + s.len] = '"';
        w.end += s.len + 2;
        return;
    }
    return writeQuotedSlow(w, s, first_esc);
}

fn writeQuotedSlow(w: *std.Io.Writer, s: []const u8, first_esc: usize) std.Io.Writer.Error!void {
    try wByte(w, '"');
    var start: usize = 0;
    var i = first_esc;
    while (i < s.len) {
        const c = s[i];
        if (c == 0xC2 or c == 0xE2 or c == 0xEF) {
            const u = utf8Info(s[i..]);
            if (u.kind == .bad or u.kind == .nl) {
                if (i > start) try wSlice(w, s[start..i]);
                var ub: [10]u8 = undefined;
                const cp = std.unicode.utf8Decode(s[i..][0..u.len]) catch unreachable;
                try wSlice(w, std.fmt.bufPrint(&ub, "\\u{{{x}}}", .{cp}) catch unreachable);
                start = i + u.len;
                i = findEscSimd(s, start);
            } else i = findEscSimd(s, i + 1);
            continue;
        }
        if (i > start) try wSlice(w, s[start..i]);
        switch (c) {
            '\n' => try wSlice(w, "\\n"),
            '\r' => try wSlice(w, "\\r"),
            '\t' => try wSlice(w, "\\t"),
            '\\' => try wSlice(w, "\\\\"),
            '"' => try wSlice(w, "\\\""),
            0x08 => try wSlice(w, "\\b"),
            0x0C => try wSlice(w, "\\f"),
            else => {
                var ub: [8]u8 = undefined;
                try wSlice(w, std.fmt.bufPrint(&ub, "\\u{{{x}}}", .{c}) catch unreachable);
            },
        }
        start = i + 1;
        i = findEscSimd(s, start);
    }
    if (start < s.len) try wSlice(w, s[start..]);
    return wByte(w, '"');
}

fn Slab(comptime T: type) type {
    return struct {
        buf: []T = &.{},
        len: usize = 0,
        inline fn append(self: *@This(), aa: std.mem.Allocator, start: *usize, item: T) ParseError!void {
            if (self.len < self.buf.len) {
                self.buf[self.len] = item;
                self.len += 1;
                return;
            }
            return self.grow(aa, start, &.{item});
        }
        inline fn appendSlice(self: *@This(), aa: std.mem.Allocator, start: *usize, items: []const T) ParseError!void {
            if (self.len + items.len <= self.buf.len) {
                @memcpy(self.buf[self.len..][0..items.len], items);
                self.len += items.len;
                return;
            }
            return self.grow(aa, start, items);
        }
        fn grow(self: *@This(), aa: std.mem.Allocator, start: *usize, items: []const T) ParseError!void {
            @branchHint(.cold);
            const cur = self.len - start.*;
            const nb = try aa.alloc(T, @max(self.buf.len * 2, @max((cur + items.len) * 2, @as(usize, 64))));
            if (cur > 0) @memcpy(nb[0..cur], self.buf[start.*..self.len]);
            @memcpy(nb[cur..][0..items.len], items);
            self.buf = nb;
            start.* = 0;
            self.len = cur + items.len;
        }
    };
}

pub fn parse(allocator: std.mem.Allocator, raw_source: []const u8) ParseError!Document {
    return parseCore(allocator, raw_source, false);
}

fn parseCore(allocator: std.mem.Allocator, raw_source: []const u8, copy_source: bool) ParseError!Document {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var slab: []align(8) u8 = &.{};
    errdefer if (slab.len > 0) allocator.free(slab);

    var src = raw_source;
    var stack_nodes: [64]Node = undefined;
    var r = Reader{ .src = src, .gpa = allocator, .aa = arena.allocator(), .scratch = .initBuffer(&stack_nodes), .scratch_stack = &stack_nodes };
    defer if (r.scratch.items.ptr != @as([*]Node, &stack_nodes)) r.scratch.deinit(allocator);

    if (raw_source.len > 0) {
        const small = raw_source.len < 4096;
        const n_cap = if (small) @max(@as(usize, 8), raw_source.len / 16) else raw_source.len / 30;
        const a_cap = if (small) @max(@as(usize, 8), raw_source.len / 18) else raw_source.len / 48;
        const p_cap = if (small) @max(@as(usize, 4), raw_source.len / 48) else raw_source.len / 60;
        const s_cap = if (small) 0 else raw_source.len / 4;
        slab = try allocator.alignedAlloc(u8, .@"8", n_cap * @sizeOf(Node) + a_cap * @sizeOf(TypedValue) + p_cap * @sizeOf(Property) + s_cap + (if (copy_source) raw_source.len else 0));
        var off: usize = 0;
        r.node_slab.buf = @as([*]Node, @ptrCast(@alignCast(slab.ptr + off)))[0..n_cap];
        off += n_cap * @sizeOf(Node);
        r.arg_slab.buf = @as([*]TypedValue, @ptrCast(@alignCast(slab.ptr + off)))[0..a_cap];
        off += a_cap * @sizeOf(TypedValue);
        r.prop_slab.buf = @as([*]Property, @ptrCast(@alignCast(slab.ptr + off)))[0..p_cap];
        off += p_cap * @sizeOf(Property);
        r.str_slab.buf = slab[off .. off + s_cap];
        if (copy_source) {
            const dst = slab[off + s_cap ..][0..raw_source.len];
            @memcpy(dst, raw_source);
            src = dst;
        }
    }
    r.src = if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) src[3..] else src;
    return .{ .nodes = try r.parseNodeList(false, false), .arena = arena, .slab = slab };
}

const Reader = struct {
    src: []const u8,
    pos: usize = 0,
    gpa: std.mem.Allocator,
    aa: std.mem.Allocator,
    node_slab: Slab(Node) = .{},
    arg_slab: Slab(TypedValue) = .{},
    prop_slab: Slab(Property) = .{},
    str_slab: Slab(u8) = .{},
    scratch: std.ArrayList(Node),
    scratch_stack: [*]Node,

    inline fn skipWs(self: *Reader, comptime allow_nl: bool) ParseError!bool {
        const s = self.src;
        const mask: u8 = if (allow_nl) F_HWS | F_VWS else F_HWS;
        var i = self.pos;
        var had_ws = allow_nl or i == 0;
        while (i < s.len and (CHAR[s[i]] & mask) != 0) : (i += 1) had_ws = true;
        self.pos = i;
        if (i >= s.len) return had_ws;
        const c = s[i];
        if ((c > 0x20 and c < 0x7F and c != '/' and c != '\\') or (!allow_nl and (c == '\n' or c == '\r')) or (c == '/' and i + 1 < s.len and s[i + 1] == '-')) return had_ws;
        return self.skipWsSlow(allow_nl, had_ws);
    }

    fn skipWsSlow(self: *Reader, allow_nl: bool, initial_ws: bool) ParseError!bool {
        @branchHint(.cold);
        var had_ws = initial_ws;
        const s = self.src;
        while (self.pos < s.len) {
            const c = s[self.pos];
            if ((CHAR[c] & F_HWS) != 0) {
                had_ws = true;
                self.pos += 1;
            } else if (allow_nl and nlLen(s[self.pos..]) != 0) {
                had_ws = true;
                self.pos += nlLen(s[self.pos..]);
            } else if (c == '/' and self.pos + 1 < s.len and (s[self.pos + 1] == '/' or s[self.pos + 1] == '*')) {
                had_ws = true;
                if (s[self.pos + 1] == '/') {
                    try self.skipLineComment();
                    if (!allow_nl) break;
                } else try self.skipBlockComment();
            } else if (c == '\\') {
                had_ws = true;
                self.pos += 1;
                while (self.pos < s.len) {
                    if (wsLen(s[self.pos..]) != 0) self.pos += wsLen(s[self.pos..]) else if (self.pos + 1 < s.len and s[self.pos] == '/' and s[self.pos + 1] == '*') try self.skipBlockComment() else if (self.pos + 1 < s.len and s[self.pos] == '/' and s[self.pos + 1] == '/') {
                        try self.skipLineComment();
                        break;
                    } else break;
                }
                if (self.pos < s.len) {
                    const n = nlLen(s[self.pos..]);
                    if (n == 0) return error.UnexpectedToken;
                    self.pos += n;
                }
            } else if (c < 0x80) {
                if ((c < 0x20 and nlLen(s[self.pos..]) == 0) or c == 0x7F) return error.InvalidCharacter;
                break;
            } else switch (utf8Info(s[self.pos..]).kind) {
                .ws => {
                    self.pos += utf8Info(s[self.pos..]).len;
                    had_ws = true;
                },
                .bad => return error.InvalidCharacter,
                else => break,
            }
        }
        return had_ws;
    }

    fn skipLineComment(self: *Reader) ParseError!void {
        self.pos += 2;
        while (self.pos < self.src.len and nlLen(self.src[self.pos..]) == 0) : (self.pos += 1) if (isBadByte(self.src[self.pos..])) return error.InvalidCharacter;
    }

    fn skipBlockComment(self: *Reader) ParseError!void {
        const s = self.src;
        self.pos += 2;
        var depth: usize = 1;
        while (self.pos < s.len) {
            if (self.pos + 1 < s.len and s[self.pos] == '/' and s[self.pos + 1] == '*') {
                depth += 1;
                self.pos += 2;
            } else if (self.pos + 1 < s.len and s[self.pos] == '*' and s[self.pos + 1] == '/') {
                depth -= 1;
                self.pos += 2;
                if (depth == 0) return;
            } else {
                if (isBadByte(s[self.pos..])) return error.InvalidCharacter;
                self.pos += 1;
            }
        }
        return error.UnterminatedBlockComment;
    }

    fn parseNodeList(self: *Reader, in_block: bool, discard: bool) ParseError![]Node {
        const base = self.scratch.items.len;
        defer self.scratch.shrinkRetainingCapacity(base);
        while (true) {
            _ = try self.skipWs(true);
            if (self.pos >= self.src.len) {
                if (in_block) return error.UnexpectedToken;
                break;
            }
            const c = self.src[self.pos];
            if (in_block and c == '}') break;
            if (c == ';') return error.UnexpectedToken;
            if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '-') {
                self.pos += 2;
                _ = try self.skipWs(true);
                try self.parseNode(null);
                continue;
            }
            if (discard) {
                try self.parseNode(null);
            } else {
                if (self.scratch.items.len == self.scratch.capacity) {
                    if (self.scratch.items.ptr == self.scratch_stack) {
                        var heap: std.ArrayList(Node) = try .initCapacity(self.gpa, 256);
                        heap.appendSliceAssumeCapacity(self.scratch.items);
                        self.scratch = heap;
                    } else try self.scratch.ensureUnusedCapacity(self.gpa, 1);
                }
                const idx = self.scratch.items.len;
                _ = self.scratch.addOneAssumeCapacity();
                try self.parseNode(idx);
            }
        }
        const count = self.scratch.items.len - base;
        if (discard or count == 0) return &.{};
        var dummy = self.node_slab.len;
        try self.node_slab.appendSlice(self.aa, &dummy, self.scratch.items[base..]);
        return self.node_slab.buf[self.node_slab.len - count .. self.node_slab.len];
    }

    fn parseNode(self: *Reader, slot_idx: ?usize) ParseError!void {
        const discard = slot_idx == null;
        const type_ann = try self.parseOptType(discard);
        const name = (try self.readToken(false, discard)).val.string;
        var args_start = self.arg_slab.len;
        var props_start = self.prop_slab.len;
        var args_sl: []TypedValue = &.{};
        var props_sl: []Property = &.{};
        var children: []Node = &.{};
        var in_children = false;
        var has_actual = false;
        var cached_ws: ?bool = null;

        while (true) {
            const had_ws = if (cached_ws) |ws| blk: {
                cached_ws = null;
                break :blk ws;
            } else try self.skipWs(false);
            if (self.pos >= self.src.len) break;
            const c = self.src[self.pos];
            if (c == '\n' or c == ';') {
                self.pos += 1;
                break;
            }
            if (c == '}') break;
            if ((c == '\r' or c == 0x0B or c == 0x0C or c >= 0xC2) and nlLen(self.src[self.pos..]) != 0) {
                self.pos += nlLen(self.src[self.pos..]);
                break;
            }
            const is_sd = c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '-';
            if (is_sd) {
                self.pos += 2;
                _ = try self.skipWs(true);
            }
            if (self.pos < self.src.len and self.src[self.pos] == '{') {
                if (!is_sd and has_actual) return error.UnexpectedToken;
                if (!in_children and !discard) {
                    args_sl = self.arg_slab.buf[args_start..self.arg_slab.len];
                    props_sl = self.prop_slab.buf[props_start..self.prop_slab.len];
                }
                in_children = true;
                if (!is_sd) has_actual = true;
                self.pos += 1;
                const parsed = try self.parseNodeList(true, discard or is_sd);
                if (!is_sd) children = parsed;
                self.pos += 1;
                if (self.pos < self.src.len and (self.src[self.pos] == '\n' or self.src[self.pos] == ';')) {
                    self.pos += 1;
                    break;
                }
                continue;
            }
            if (in_children or (!is_sd and !had_ws)) return error.UnexpectedToken;
            cached_ws = try self.parseEntry(&args_start, &props_start, discard or is_sd);
        }
        if (slot_idx) |idx| {
            if (!in_children) {
                args_sl = self.arg_slab.buf[args_start..self.arg_slab.len];
                props_sl = self.prop_slab.buf[props_start..self.prop_slab.len];
            }
            self.scratch.items[idx] = .{ .type_annotation = type_ann, .name = name, .arguments = args_sl, .properties = props_sl, .children = children };
        }
    }

    inline fn parseOptType(self: *Reader, discard: bool) ParseError!?[]const u8 {
        if (self.pos >= self.src.len or self.src[self.pos] != '(') return null;
        self.pos += 1;
        _ = try self.skipWs(false);
        const t = (try self.readToken(false, discard)).val.string;
        _ = try self.skipWs(false);
        if (self.pos >= self.src.len or self.src[self.pos] != ')') return error.UnexpectedToken;
        self.pos += 1;
        _ = try self.skipWs(false);
        return t;
    }

    inline fn parseEntry(self: *Reader, args_start: *usize, props_start: *usize, discard: bool) ParseError!?bool {
        const type_ann = try self.parseOptType(discard);
        const tok = try self.readToken(true, discard);
        var next_ws: ?bool = null;
        if (tok.is_str and self.pos < self.src.len) {
            const nc = self.src[self.pos];
            if (nc != '=' and nc != '\n' and nc != ';' and nc != '}' and nc != '{') next_ws = try self.skipWs(false);
            if (self.pos < self.src.len and self.src[self.pos] == '=') {
                if (type_ann != null) return error.UnexpectedToken;
                self.pos += 1;
                _ = try self.skipWs(false);
                const val = TypedValue{ .type_annotation = try self.parseOptType(discard), .value = (try self.readToken(true, discard)).val };
                if (!discard) {
                    const existing = self.prop_slab.buf[props_start.*..self.prop_slab.len];
                    for (existing, 0..) |ep, idx| if (ep.name.len == tok.val.string.len and std.mem.eql(u8, ep.name, tok.val.string)) {
                        std.mem.copyForwards(Property, existing[idx .. existing.len - 1], existing[idx + 1 ..]);
                        existing[existing.len - 1] = .{ .name = tok.val.string, .value = val };
                        return null;
                    };
                    try self.prop_slab.append(self.aa, props_start, .{ .name = tok.val.string, .value = val });
                }
                return null;
            }
            if (nc == '\n' or nc == ';' or nc == '}' or nc == '{') next_ws = false;
        }
        if (!discard) try self.arg_slab.append(self.aa, args_start, .{ .type_annotation = type_ann, .value = tok.val });
        return next_ws;
    }

    inline fn readToken(self: *Reader, comptime allow_value: bool, discard: bool) ParseError!struct { val: Value, is_str: bool } {
        if (self.pos >= self.src.len) return error.UnexpectedToken;
        const c = self.src[self.pos];
        if (c == '"') return .{ .val = .{ .string = try self.readQuoted(discard) }, .is_str = true };
        if ((CHAR[c] & (F_IDENT | F_UTF8)) != 0) {
            const word = try self.scanWord();
            if ((CHAR[c] & F_SAFE) == 0 and isReservedOrNumeric(word)) {
                if (allow_value and (c == '+' or c == '-' or c == '.' or (c >= '0' and c <= '9')))
                    return .{ .val = try self.parseNumber(word, discard), .is_str = false };
                return error.UnexpectedToken;
            }
            if (c == 'r' and self.pos < self.src.len and self.src[self.pos] == '"') return error.UnexpectedToken;
            return .{ .val = .{ .string = word }, .is_str = true };
        }
        if (c == '#') {
            var hc: usize = 0;
            while (self.pos + hc < self.src.len and self.src[self.pos + hc] == '#') hc += 1;
            if (self.pos + hc < self.src.len and self.src[self.pos + hc] == '"') {
                if (self.pos + hc + 2 < self.src.len and self.src[self.pos + hc + 1] == '"' and self.src[self.pos + hc + 2] == '"')
                    return .{ .val = .{ .string = try self.readMultiline(hc, true, discard) }, .is_str = true };
                self.pos += hc + 1;
                const start = self.pos;
                while (self.pos < self.src.len) : (self.pos += 1) {
                    if (self.src[self.pos] == '"' and self.pos + 1 + hc <= self.src.len and std.mem.allEqual(u8, self.src[self.pos + 1 ..][0..hc], '#')) {
                        const inner = self.src[start..self.pos];
                        self.pos += 1 + hc;
                        return .{ .val = .{ .string = inner }, .is_str = true };
                    }
                    if (nlLen(self.src[self.pos..]) != 0) return error.UnterminatedRawString;
                    if (isBadByte(self.src[self.pos..])) return error.InvalidCharacter;
                }
                return error.UnterminatedRawString;
            }
            if (!allow_value or hc != 1) return error.UnexpectedToken;
            self.pos += 1;
            const kw = try self.scanWord();
            const kws = .{ .{ "true", Value{ .boolean = true } }, .{ "false", Value{ .boolean = false } }, .{ "null", Value.null }, .{ "inf", Value{ .float = .{ .value = std.math.inf(f64) } } }, .{ "-inf", Value{ .float = .{ .value = -std.math.inf(f64) } } }, .{ "nan", Value{ .float = .{ .value = std.math.nan(f64) } } } };
            inline for (kws) |pair| if (std.mem.eql(u8, kw, pair[0])) return .{ .val = pair[1], .is_str = false };
        }
        return error.UnexpectedToken;
    }

    inline fn scanWord(self: *Reader) ParseError![]const u8 {
        const s = self.src;
        const start = self.pos;
        var i = start;
        while (i < s.len and (CHAR[s[i]] & F_IDENT) != 0) i += 1;
        if (i < s.len and (CHAR[s[i]] & F_UTF8) != 0) {
            while (i < s.len) : (i += 1) {
                if ((CHAR[s[i]] & F_IDENT) != 0) continue;
                if ((CHAR[s[i]] & F_UTF8) == 0) break;
                switch (utf8Info(s[i..]).kind) {
                    .other => {},
                    .bad => return error.InvalidCharacter,
                    .ws, .nl => break,
                }
            }
        }
        self.pos = i;
        return if (i > start) s[start..i] else error.UnexpectedToken;
    }

    fn readQuoted(self: *Reader, discard: bool) ParseError![]const u8 {
        const s = self.src;
        if (self.pos + 2 < s.len and s[self.pos + 1] == '"' and s[self.pos + 2] == '"') return self.readMultiline(0, false, discard);
        var i = self.pos + 1;
        if (i < s.len and s[i] == '"') {
            self.pos = i + 1;
            return "";
        }
        const start = i;
        var out_start = self.str_slab.len;
        var seg = start;
        var esc = false;
        while (true) {
            while (i + 16 <= s.len) : (i += 16) {
                const v: @Vector(16, u8) = s[i..][0..16].*;
                const sp = (v == @as(@Vector(16, u8), @splat('"'))) | (v == @as(@Vector(16, u8), @splat('\\'))) |
                    (v < @as(@Vector(16, u8), @splat(0x20))) | (v >= @as(@Vector(16, u8), @splat(0x7F)));
                const mask: u16 = @bitCast(@as(@Vector(16, u1), @bitCast(sp)));
                if (mask != 0) {
                    i += @ctz(mask);
                    break;
                }
            }
            if (i >= s.len) return error.UnterminatedString;
            const c = s[i];
            if (c == '"') {
                self.pos = i + 1;
                if (!esc) return s[start..i];
                if (!discard and i > seg) try self.str_slab.appendSlice(self.aa, &out_start, s[seg..i]);
                if (discard) {
                    self.str_slab.len = out_start;
                    return "";
                }
                return self.str_slab.buf[out_start..self.str_slab.len];
            }
            if (c == '\\') {
                if (!discard and i > seg) try self.str_slab.appendSlice(self.aa, &out_start, s[seg..i]);
                esc = true;
                i += 1;
                var tmp: [4]u8 = undefined;
                const dec = try decodeEscape(s, &i, &tmp);
                if (!discard and dec.len == 1) try self.str_slab.append(self.aa, &out_start, dec[0]) else if (!discard and dec.len > 1) try self.str_slab.appendSlice(self.aa, &out_start, dec);
                seg = i;
                continue;
            }
            if (c < 0x20 or c >= 0x7F) {
                if (nlLen(s[i..]) != 0) return error.UnterminatedString;
                if (isBadByte(s[i..])) return error.InvalidCharacter;
            }
            i += 1;
        }
    }

    fn decodeEscape(s: []const u8, idx: *usize, tmp: *[4]u8) ParseError![]const u8 {
        var i = idx.*;
        if (i >= s.len) return error.UnterminatedString;
        const c = s[i];
        i += 1;
        if (switch (c) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '\\' => '\\',
            '"' => '"',
            'b' => 0x08,
            'f' => 0x0C,
            's' => ' ',
            else => @as(?u8, null),
        }) |b| {
            tmp[0] = b;
            idx.* = i;
            return tmp[0..1];
        }
        if (c == 'u') {
            if (i >= s.len or s[i] != '{') return error.InvalidEscape;
            const end = std.mem.indexOfScalarPos(u8, s, i + 1, '}') orelse return error.InvalidEscape;
            const hex = s[i + 1 .. end];
            if (hex.len == 0 or hex.len > 6) return error.InvalidEscape;
            const len = std.unicode.utf8Encode(std.fmt.parseInt(u21, hex, 16) catch return error.InvalidEscape, tmp) catch return error.InvalidEscape;
            idx.* = end + 1;
            return tmp[0..len];
        }
        i -= 1;
        if (wsLen(s[i..]) + nlLen(s[i..]) == 0) return error.InvalidEscape;
        while (i < s.len and wsLen(s[i..]) + nlLen(s[i..]) != 0) i += wsLen(s[i..]) + nlLen(s[i..]);
        idx.* = i;
        return &.{};
    }

    fn readMultiline(self: *Reader, hc: usize, raw: bool, discard: bool) ParseError![]const u8 {
        @branchHint(.cold);
        const s = self.src;
        const err = if (raw) error.UnterminatedRawString else error.UnterminatedMultilineString;
        self.pos += hc + 3;
        const nl = nlLen(s[self.pos..]);
        if (nl == 0) return err;
        self.pos += nl;
        const body_start = self.pos;
        const body = while (self.pos + 2 + hc < s.len) {
            if (s[self.pos] == '"' and s[self.pos + 1] == '"' and s[self.pos + 2] == '"' and std.mem.allEqual(u8, s[self.pos + 3 ..][0..hc], '#')) {
                const b = s[body_start..self.pos];
                self.pos += 3 + hc;
                break b;
            }
            if (!raw and s[self.pos] == '\\') {
                if (self.pos + 1 >= s.len) return err;
                self.pos += 2;
            } else {
                if (isBadByte(s[self.pos..])) return error.InvalidCharacter;
                self.pos += 1;
            }
        } else return err;

        var i: usize = 0;
        var last_line: usize = 0;
        var tmp: [4]u8 = undefined;
        while (i < body.len) {
            if (nlLen(body[i..]) != 0) {
                i += nlLen(body[i..]);
                last_line = i;
            } else if (!raw and body[i] == '\\') {
                i += 1;
                _ = try decodeEscape(body, &i, &tmp);
            } else i += 1;
        }
        var p_end = last_line;
        while (p_end < body.len and wsLen(body[p_end..]) != 0) p_end += wsLen(body[p_end..]);
        const prefix = body[last_line..p_end];
        var tail = p_end;
        while (tail < body.len) {
            if (!raw and body[tail] == '\\' and tail + 1 < body.len and wsLen(body[tail + 1 ..]) + nlLen(body[tail + 1 ..]) != 0) {
                tail += 1;
                while (tail < body.len and wsLen(body[tail..]) + nlLen(body[tail..]) != 0) tail += wsLen(body[tail..]) + nlLen(body[tail..]);
                continue;
            }
            return error.MultilineStringIndentError;
        }
        if (last_line == 0) return "";
        const content_end = if (last_line >= 2 and body[last_line - 2] == '\r' and body[last_line - 1] == '\n') last_line - 2 else if (last_line >= 3 and utf8Info(body[last_line - 3 .. last_line]).kind == .nl) last_line - 3 else if (last_line >= 2 and utf8Info(body[last_line - 2 .. last_line]).kind == .nl) last_line - 2 else last_line - 1;

        const out = try self.aa.alloc(u8, body.len);
        var out_len: usize = 0;
        i = 0;
        var line_idx: usize = 0;
        while (true) : (line_idx += 1) {
            if (line_idx > 0) {
                out[out_len] = '\n';
                out_len += 1;
            }
            const ws_start = i;
            while (i < content_end and wsLen(body[i..]) != 0) i += wsLen(body[i..]);
            const indent = body[ws_start..i];
            const before = out_len;
            const has_prefix = std.mem.startsWith(u8, indent, prefix);
            if (has_prefix) {
                const rem = indent[prefix.len..];
                @memcpy(out[out_len..][0..rem.len], rem);
                out_len += rem.len;
            }
            const after = out_len;
            const hit_end = while (i < content_end) {
                if (nlLen(body[i..]) != 0) {
                    i += nlLen(body[i..]);
                    break false;
                }
                if (!raw and body[i] == '\\') {
                    i += 1;
                    const dec = try decodeEscape(body, &i, &tmp);
                    @memcpy(out[out_len..][0..dec.len], dec);
                    out_len += dec.len;
                } else {
                    out[out_len] = body[i];
                    out_len += 1;
                    i += 1;
                }
            } else true;
            if (out_len == after) out_len = before else if (!has_prefix) return error.MultilineStringIndentError;
            if (hit_end) break;
        }
        return if (discard) "" else out[0..out_len];
    }

    fn stripUnderscores(src: []const u8, neg: bool, buf: *[128]u8) ParseError![]const u8 {
        var n: usize = 0;
        if (neg) {
            buf[0] = '-';
            n = 1;
        }
        for (src) |c| if (c != '_') {
            if (n >= buf.len) return error.InvalidNumber;
            buf[n] = c;
            n += 1;
        };
        return buf[0..n];
    }

    fn parseNumber(self: *Reader, word: []const u8, discard: bool) ParseError!Value {
        var i: usize = if (word[0] == '-' or word[0] == '+') 1 else 0;
        const neg = word[0] == '-';
        if (i >= word.len) return error.InvalidNumber;
        var clean: [128]u8 = undefined;
        if (word[i] == '0' and i + 1 < word.len) {
            const base: u8 = switch (word[i + 1]) {
                'x', 'X' => 16,
                'o', 'O' => 8,
                'b', 'B' => 2,
                else => 0,
            };
            if (base != 0) {
                i += 2;
                if (i >= word.len or word[i] == '_') return error.InvalidNumber;
                return .{ .integer = std.fmt.parseInt(i128, try stripUnderscores(word[i..], neg, &clean), base) catch return error.InvalidNumber };
            }
        }
        if (word[i] < '0' or word[i] > '9') return error.InvalidNumber;
        var has_dot = false;
        var has_exp = false;
        var fast: u64 = 0;
        var digits: usize = 0;
        var frac: usize = 0;
        while (i < word.len and ((word[i] >= '0' and word[i] <= '9') or word[i] == '_')) : (i += 1) if (word[i] != '_') {
            if (digits < 18) fast = fast * 10 + (word[i] - '0');
            digits += 1;
        };
        if (i < word.len and word[i] == '.') {
            has_dot = true;
            i += 1;
            if (i >= word.len or word[i] < '0' or word[i] > '9') return error.InvalidNumber;
            while (i < word.len and ((word[i] >= '0' and word[i] <= '9') or word[i] == '_')) : (i += 1) if (word[i] != '_') {
                if (digits < 15) fast = fast * 10 + (word[i] - '0');
                digits += 1;
                frac += 1;
            };
        }
        if (i < word.len and (word[i] == 'e' or word[i] == 'E')) {
            has_exp = true;
            i += 1;
            if (i < word.len and (word[i] == '+' or word[i] == '-')) i += 1;
            var ed: usize = 0;
            while (i < word.len and ((word[i] >= '0' and word[i] <= '9') or word[i] == '_')) : (i += 1) if (word[i] != '_') {
                ed += 1;
            };
            if (ed == 0) return error.InvalidNumber;
        }
        if (i != word.len) return error.InvalidNumber;
        if (!has_dot and !has_exp and digits <= 18) return .{ .integer = if (neg) -@as(i128, @intCast(fast)) else @intCast(fast) };
        if (has_dot and !has_exp and digits <= 15 and frac <= 9) {
            const p10 = [_]f64{ 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9 };
            const fv = @as(f64, @floatFromInt(fast)) / p10[frac];
            return .{ .float = .{ .value = if (neg) -fv else fv, .has_exponent = false, .has_decimal = true } };
        }
        const stripped = try stripUnderscores(word, false, &clean);
        if (!has_dot and !has_exp) return .{ .integer = std.fmt.parseInt(i128, stripped, 10) catch return error.InvalidNumber };
        const f = std.fmt.parseFloat(f64, stripped) catch return error.InvalidNumber;
        var raw_ptr: ?*const []const u8 = null;
        if (!discard and (std.math.isInf(f) or (f == 0 and has_exp)) and !std.mem.eql(u8, stripped, "0.0")) {
            const p = try self.aa.create([]const u8);
            p.* = word;
            raw_ptr = p;
        }
        return .{ .float = .{ .value = f, .raw = raw_ptr, .has_exponent = has_exp, .has_decimal = has_dot } };
    }
};

// --- Node scalar accessors & struct decode/encode ---

pub fn nodeScalar(node: *const Node) DecodeError!TypedValue {
    return if (node.arguments.len == 1 and node.properties.len == 0 and node.children.len == 0) node.arguments[0] else error.WrongValueType;
}
pub fn nodeString(node: *const Node) DecodeError![]const u8 {
    return (try nodeScalar(node)).value.asString() orelse error.WrongValueType;
}
pub fn nodeBool(node: *const Node) DecodeError!bool {
    return (try nodeScalar(node)).value.asBool() orelse error.WrongValueType;
}
pub fn nodeInt(node: *const Node) DecodeError!i128 {
    return switch ((try nodeScalar(node)).value) {
        .integer => |i| i,
        else => error.WrongValueType,
    };
}

pub fn Decoded(comptime T: type) type {
    return struct {
        value: T,
        doc: Document,
        pub fn deinit(self: *@This()) void {
            self.doc.deinit();
        }
    };
}

pub fn decodeInto(comptime T: type, allocator: std.mem.Allocator, source: []const u8) !Decoded(T) {
    return decodeIntoOptions(T, allocator, source, DecodeOptions);
}

pub fn decodeIntoOptions(comptime T: type, allocator: std.mem.Allocator, source: []const u8, comptime Options: type) !Decoded(T) {
    var doc = try parseCore(allocator, source, true);
    errdefer doc.deinit();
    var val: T = .{};
    try decodeNodesIntoOptions(T, &val, doc.nodes, Options);
    return .{ .value = val, .doc = doc };
}

pub fn decodeNodesInto(comptime T: type, out: *T, nodes: []const Node) !void {
    return decodeNodesIntoOptions(T, out, nodes, DecodeOptions);
}

pub fn decodeNodesIntoOptions(comptime T: type, out: *T, nodes: []const Node, comptime Options: type) !void {
    const info = @typeInfo(T).@"struct";
    for (nodes) |*node| {
        var handled = false;
        inline for (info.field_names, info.field_types) |fname, FT| {
            if (comptime @typeInfo(FT) == .optional or isScalarType(FT) or @typeInfo(FT) == .@"struct") {
                if (!handled and nameMatches(fname, node.name, Options)) {
                    try decodeField(FT, &@field(out.*, fname), node, Options);
                    handled = true;
                }
            }
        }
        if (!handled and comptime @hasDecl(T, "decodeKdlNode")) handled = try T.decodeKdlNode(out, node);
        if (!handled and comptime @hasDecl(Options, "decodeNode")) handled = try Options.decodeNode(T, out, node);
        if (!handled) return error.InvalidField;
    }
}

fn decodeField(comptime T: type, out: *T, node: *const Node, comptime Options: type) !void {
    if (@typeInfo(T) == .optional) {
        const C = @typeInfo(T).optional.child;
        var v: C = if (@typeInfo(C) == .@"struct") .{} else undefined;
        try decodeField(C, &v, node, Options);
        out.* = v;
        return;
    }
    const custom = comptime (@hasDecl(Options, "isScalar") and Options.isScalar(T));
    if (comptime @hasDecl(Options, "decodeScalar")) {
        if (try Options.decodeScalar(T, node)) |v| {
            out.* = v;
            return;
        }
        if (custom) return error.WrongValueType;
    } else if (custom) return error.WrongValueType;
    if (comptime isScalarType(T)) {
        const tv = try nodeScalar(node);
        out.* = if (T == bool) tv.value.asBool() orelse return error.WrongValueType else if (T == []const u8) tv.value.asString() orelse return error.WrongValueType else if (T == Value) tv.value else if (T == TypedValue) tv else switch (@typeInfo(T)) {
            .int => switch (tv.value) {
                .integer => |i| std.math.cast(T, i) orelse return error.OutOfRange,
                else => return error.WrongValueType,
            },
            .float => switch (tv.value) {
                .float => |f| @floatCast(f.value),
                .integer => |i| @floatFromInt(i),
                else => return error.WrongValueType,
            },
            .@"enum" => |info| blk: {
                const s = tv.value.asString() orelse return error.WrongValueType;
                inline for (info.field_names, info.field_values) |fnm, fv| if (nameMatches(fnm, s, Options)) break :blk @fromBackingInt(@intCast(fv));
                return error.InvalidField;
            },
            else => @compileError("unsupported KDL scalar type: " ++ @typeName(T)),
        };
        return;
    }
    if (comptime @typeInfo(T) == .@"struct") {
        if (node.arguments.len != 0 or node.properties.len != 0) return error.WrongValueType;
        return decodeNodesIntoOptions(T, out, node.children, Options);
    }
    @compileError("unsupported KDL decode field type: " ++ @typeName(T));
}

fn isScalarType(comptime T: type) bool {
    return T == bool or T == []const u8 or T == Value or T == TypedValue or @typeInfo(T) == .int or @typeInfo(T) == .float or @typeInfo(T) == .@"enum";
}

fn comptimeKebab(comptime name: []const u8) *const [name.len]u8 {
    comptime {
        var out: [name.len]u8 = undefined;
        for (name, 0..) |c, i| out[i] = if (c == '_') '-' else c;
        const final = out;
        return &final;
    }
}

fn nameMatches(comptime field_name: []const u8, node_name: []const u8, comptime Options: type) bool {
    if (comptime @hasDecl(Options, "fieldNameMatches")) return Options.fieldNameMatches(field_name, node_name);
    const kebab = comptime comptimeKebab(field_name);
    return node_name.len == kebab.len and std.mem.eql(u8, node_name, kebab);
}

pub fn encodeFrom(writer: anytype, value: anytype) !void {
    return encodeFromOptions(writer, value, DecodeOptions);
}

pub fn encodeFromOptions(writer: anytype, value: anytype, comptime Options: type) !void {
    return encodeStruct(writer, value, Options, 0);
}

fn encodeStruct(writer: anytype, value: anytype, comptime Options: type, comptime depth: usize) !void {
    const info = @typeInfo(@TypeOf(value)).@"struct";
    const unit = if (comptime @hasDecl(Options, "indent")) Options.indent else "    ";
    const indent = comptime blk: {
        var out: [unit.len * depth]u8 = undefined;
        for (0..depth) |d| @memcpy(out[d * unit.len ..][0..unit.len], unit);
        const final = out;
        break :blk &final;
    };
    inline for (info.field_names, info.field_types) |fname, FT| {
        const raw_v = @field(value, fname);
        const maybe_v = if (comptime @typeInfo(FT) == .optional) raw_v else @as(?FT, raw_v);
        if (maybe_v) |v| {
            const T = @TypeOf(v);
            const is_custom = comptime (@hasDecl(Options, "isScalar") and Options.isScalar(T));
            if (comptime isScalarType(T) or is_custom) {
                try writeFieldPrefix(writer, indent, fname, " ", Options);
                var custom_done = false;
                if (comptime @hasDecl(Options, "encodeScalar")) {
                    custom_done = try Options.encodeScalar(writer, v);
                    if (!custom_done and is_custom) return error.WrongValueType;
                } else if (is_custom) return error.WrongValueType;
                if (comptime !is_custom) if (!custom_done) {
                    if (T == bool) try writer.writeAll(if (v) "#true" else "#false") else if (T == []const u8) try wStr(writer, v) else if (T == Value or T == TypedValue) try v.format(writer) else switch (@typeInfo(T)) {
                        .int, .comptime_int => try writer.print("{d}", .{v}),
                        .float, .comptime_float => try formatFloat(writer, .{ .value = @floatCast(v) }),
                        .@"enum" => switch (v) {
                            inline else => |tag| try writer.writeAll(comptime comptimeKebab(@tagName(tag))),
                        },
                        else => @compileError("unsupported KDL encode scalar type: " ++ @typeName(T)),
                    }
                };
                try writer.writeByte('\n');
            } else if (comptime @typeInfo(T) == .@"struct") {
                try writeFieldPrefix(writer, indent, fname, " {\n", Options);
                try encodeStruct(writer, v, Options, depth + 1);
                try writer.writeAll(comptime (indent ++ "}\n"));
            } else @compileError("unsupported KDL encode field type: " ++ @typeName(T));
        }
    }
}

fn writeFieldPrefix(writer: anytype, comptime indent: []const u8, comptime name: []const u8, comptime suffix: []const u8, comptime Options: type) !void {
    if (comptime @hasDecl(Options, "writeFieldName")) {
        try writer.writeAll(indent);
        try Options.writeFieldName(writer, name);
        return writer.writeAll(suffix);
    }
    return writer.writeAll(comptime (indent ++ comptimeKebab(name) ++ suffix));
}

test {
    _ = @import("tests.zig");
}
