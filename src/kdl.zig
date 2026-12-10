const std = @import("std");

pub const ParseError = error{ UnexpectedToken, InvalidNumber, InvalidEscape, UnterminatedString, UnterminatedMultilineString, UnterminatedRawString, UnterminatedBlockComment, UnexpectedEof, InvalidCharacter, InvalidIdentifier, OutOfMemory, MultilineStringIndentError, InputTooLarge, MaxDepthExceeded };

pub fn isParseError(err: anyerror) bool {
    inline for (@typeInfo(ParseError).error_set.error_names.?) |name| {
        if (err == @field(ParseError, name)) return true;
    }
    return false;
}
pub const ParseOptions = struct {
    max_depth: ?usize = null,
};
pub const DecodeError = error{ InvalidField, WrongValueType, OutOfRange };
pub const DecodeOptions = struct {};

/// Decoded view of a KDL value. Strings borrow from the `Document`.
pub const Value = union(enum) {
    string: []const u8,
    integer: i128,
    float: FloatValue,
    boolean: bool,
    null,

    /// `raw` keeps the source text of floats that do not survive an f64 roundtrip (e.g. `1e1000`).
    pub const FloatValue = struct { value: f64, raw: ?[]const u8 = null, has_exponent: bool = false, has_decimal: bool = true };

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
            .string => |s| try wStr(w, s),
            .integer => |i| try w.printInt(i, 10, .lower, .{}),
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

// --- Flat tape representation ---

/// String reference: a slice of the source, or (if `decoded`) of the document's unescaped-string buffer.
pub const Str = packed struct(u64) {
    off: u31,
    decoded: bool = false,
    len: u31,
    /// Known to be a valid bare identifier (written without quoting checks).
    bare: bool = false,
};

pub const Tag = enum(u8) { string, int, big_int, float, float_raw, true, false, null };

/// 16-byte packed value. `payload` is a `Str` (string, float_raw), i64 (int), f64 (float) or index into `bigs` (big_int).
/// `type_idx` is 1-based into `Tape.types` (0 = no annotation); `flags` bit0 = has_exponent, bit1 = has_decimal.
pub const RawValue = struct { payload: u64 = 0, type_idx: u32 = 0, tag: Tag, flags: u8 = 0 };
pub const RawProp = struct { name: Str, value: RawValue };
/// Nodes are stored in preorder: children are `[index + 1, end)`, the next sibling is at `end`.
pub const RawNode = struct { name: Str, type_idx: u32, args_start: u32, args_len: u32, props_start: u32, props_len: u32, end: u32 };

/// Owns a parsed document. `Node` handles point at the heap-allocated `Tape`, so the
/// `Document` itself may be moved or copied freely; handles stay valid until `deinit`.
pub const Document = struct {
    tape: *const Tape,
    slab: []align(8) u8,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Document) void {
        if (self.slab.len > 0) self.arena.child_allocator.free(self.slab);
        self.arena.deinit();
    }
    /// Top-level nodes.
    pub fn roots(self: *const Document) Nodes {
        return self.tape.roots();
    }
    pub fn getNode(self: *const Document, name: []const u8) ?Node {
        return self.tape.roots().find(name);
    }
    pub fn format(self: Document, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return self.tape.format(w);
    }
};

/// Flat preorder storage of a document (see `RawNode`).
pub const Tape = struct {
    src: []const u8,
    nodes: []RawNode,
    args: []RawValue,
    props: []RawProp,
    types: []Str,
    bigs: []i128,
    strs: []u8,

    pub fn str(self: *const Tape, s: Str) []const u8 {
        return (if (s.decoded) self.strs else self.src)[s.off..][0..s.len];
    }
    pub fn typeName(self: *const Tape, type_idx: u32) ?[]const u8 {
        return if (type_idx == 0) null else self.str(self.types[type_idx - 1]);
    }
    pub fn value(self: *const Tape, v: RawValue) Value {
        return switch (v.tag) {
            .string => .{ .string = self.str(@bitCast(v.payload)) },
            .int => .{ .integer = @as(i64, @bitCast(v.payload)) },
            .big_int => .{ .integer = self.bigs[@intCast(v.payload)] },
            .float => .{ .float = .{ .value = @bitCast(v.payload), .has_exponent = v.flags & 1 != 0, .has_decimal = v.flags & 2 != 0 } },
            .float_raw => blk: {
                const raw = self.str(@bitCast(v.payload));
                var buf: [128]u8 = undefined;
                const f = std.fmt.parseFloat(f64, Reader.stripUnderscores(raw, false, &buf) catch unreachable) catch unreachable;
                break :blk .{ .float = .{ .value = f, .raw = raw, .has_exponent = v.flags & 1 != 0, .has_decimal = v.flags & 2 != 0 } };
            },
            .true => .{ .boolean = true },
            .false => .{ .boolean = false },
            .null => .null,
        };
    }
    pub fn typed(self: *const Tape, v: RawValue) TypedValue {
        return .{ .type_annotation = self.typeName(v.type_idx), .value = self.value(v) };
    }
    pub fn roots(self: *const Tape) Nodes {
        return .{ .tape = self, .index = 0, .end = @intCast(self.nodes.len) };
    }
    fn format(self: *const Tape, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var i: u32 = 0;
        while (i < self.nodes.len) : (i = self.nodes[i].end) try self.writeNode(w, i, 0);
    }

    fn writeNode(d: *const Tape, w: *std.Io.Writer, i: u32, depth: usize) std.Io.Writer.Error!void {
        const n = d.nodes[i];
        try wSpaces(w, depth * 4);
        if (n.type_idx != 0) try wType(w, d.str(d.types[n.type_idx - 1]));
        try d.writeStr(w, n.name);
        for (d.args[n.args_start..][0..n.args_len]) |a| {
            try wByte(w, ' ');
            try d.writeValue(w, a);
        }
        for (d.props[n.props_start..][0..n.props_len]) |p| {
            try wByte(w, ' ');
            try d.writeStr(w, p.name);
            try wByte(w, '=');
            try d.writeValue(w, p.value);
        }
        if (n.end == i + 1) return wByte(w, '\n');
        try wSlice(w, " {\n");
        var c = i + 1;
        while (c < n.end) : (c = d.nodes[c].end) try d.writeNode(w, c, depth + 1);
        try wSpaces(w, depth * 4);
        return wSlice(w, "}\n");
    }
    inline fn writeStr(d: *const Tape, w: *std.Io.Writer, s: Str) std.Io.Writer.Error!void {
        return if (s.bare) wSlice(w, d.str(s)) else wStr(w, d.str(s));
    }
    fn writeValue(d: *const Tape, w: *std.Io.Writer, v: RawValue) std.Io.Writer.Error!void {
        if (v.type_idx != 0) try wType(w, d.str(d.types[v.type_idx - 1]));
        switch (v.tag) {
            .string => try d.writeStr(w, @bitCast(v.payload)),
            .int => try w.printInt(@as(i64, @bitCast(v.payload)), 10, .lower, .{}),
            else => try d.value(v).format(w),
        }
    }
};

/// Lightweight handle to a node inside a `Document` (valid until the document is deinitialized).
pub const Node = struct {
    tape: *const Tape,
    index: u32,

    pub fn raw(self: Node) RawNode {
        return self.tape.nodes[self.index];
    }
    pub fn name(self: Node) []const u8 {
        return self.tape.str(self.raw().name);
    }
    pub fn typeAnnotation(self: Node) ?[]const u8 {
        return self.tape.typeName(self.raw().type_idx);
    }
    pub fn argCount(self: Node) usize {
        return self.raw().args_len;
    }
    pub fn args(self: Node) Args {
        const n = self.raw();
        return .{ .tape = self.tape, .items = self.tape.args[n.args_start..][0..n.args_len] };
    }
    pub fn getArg(self: Node, i: usize) ?TypedValue {
        const n = self.raw();
        return if (i < n.args_len) self.tape.typed(self.tape.args[n.args_start + i]) else null;
    }
    pub fn propCount(self: Node) usize {
        return self.raw().props_len;
    }
    /// Properties are deduplicated at parse time (rightmost wins).
    pub fn props(self: Node) Props {
        const n = self.raw();
        return .{ .tape = self.tape, .items = self.tape.props[n.props_start..][0..n.props_len] };
    }
    /// Properties are deduplicated at parse time (rightmost wins).
    pub fn getPropAt(self: Node, i: usize) Property {
        const p = self.tape.props[self.raw().props_start + i];
        return .{ .name = self.tape.str(p.name), .value = self.tape.typed(p.value) };
    }
    pub fn getProp(self: Node, key: []const u8) ?TypedValue {
        const n = self.raw();
        for (self.tape.props[n.props_start..][0..n.props_len]) |p| if (std.mem.eql(u8, self.tape.str(p.name), key)) return self.tape.typed(p.value);
        return null;
    }
    pub fn hasChildren(self: Node) bool {
        return self.raw().end != self.index + 1;
    }
    pub fn children(self: Node) Nodes {
        return .{ .tape = self.tape, .index = self.index + 1, .end = self.raw().end };
    }
    /// Returns a single-element `Nodes` iterator yielding only this node.
    pub fn asNodes(self: Node) Nodes {
        return .{ .tape = self.tape, .index = self.index, .end = self.raw().end };
    }
    pub fn getChild(self: Node, key: []const u8) ?Node {
        return self.children().find(key);
    }
    pub fn format(self: Node, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return self.tape.writeNode(w, self.index, 0);
    }
};

/// Iterator over a node's positional arguments.
pub const Args = struct {
    tape: *const Tape,
    items: []const RawValue,
    index: usize = 0,

    pub fn next(self: *Args) ?TypedValue {
        if (self.index >= self.items.len) return null;
        defer self.index += 1;
        return self.tape.typed(self.items[self.index]);
    }
    pub fn isEmpty(self: Args) bool {
        return self.index >= self.items.len;
    }
    pub fn count(self: Args) usize {
        return self.items.len - self.index;
    }
};

/// Iterator over a node's deduplicated properties.
pub const Props = struct {
    tape: *const Tape,
    items: []const RawProp,
    index: usize = 0,

    pub fn next(self: *Props) ?Property {
        if (self.index >= self.items.len) return null;
        defer self.index += 1;
        const p = self.items[self.index];
        return .{ .name = self.tape.str(p.name), .value = self.tape.typed(p.value) };
    }
    pub fn find(self: Props, key: []const u8) ?TypedValue {
        for (self.items[self.index..]) |p| if (std.mem.eql(u8, self.tape.str(p.name), key)) return self.tape.typed(p.value);
        return null;
    }
    pub fn isEmpty(self: Props) bool {
        return self.index >= self.items.len;
    }
    pub fn count(self: Props) usize {
        return self.items.len - self.index;
    }
};

/// Iterator over sibling nodes.
pub const Nodes = struct {
    tape: *const Tape,
    index: u32,
    end: u32,

    pub fn next(self: *Nodes) ?Node {
        if (self.index >= self.end) return null;
        defer self.index = self.tape.nodes[self.index].end;
        return .{ .tape = self.tape, .index = self.index };
    }
    pub fn isEmpty(self: Nodes) bool {
        return self.index >= self.end;
    }
    pub fn find(self: Nodes, key: []const u8) ?Node {
        var it = self;
        while (it.next()) |n| if (std.mem.eql(u8, n.name(), key)) return n;
        return null;
    }
    pub fn count(self: Nodes) usize {
        var it = self;
        var n: usize = 0;
        while (it.next()) |_| n += 1;
        return n;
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

fn wSlice(w: *std.Io.Writer, sl: []const u8) std.Io.Writer.Error!void {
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

fn wSpaces(w: *std.Io.Writer, count: usize) std.Io.Writer.Error!void {
    const sp: [64]u8 = @splat(' ');
    var rem = count;
    while (rem > 0) : (rem -= @min(rem, 64)) try wSlice(w, sp[0..@min(rem, 64)]);
}

fn wType(w: *std.Io.Writer, t: []const u8) std.Io.Writer.Error!void {
    try wByte(w, '(');
    try wStr(w, t);
    return wByte(w, ')');
}

fn formatFloat(w: *std.Io.Writer, fv: Value.FloatValue) std.Io.Writer.Error!void {
    if (fv.raw) |r| return wSlice(w, r);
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

fn findEscSimd(s: []const u8, from: usize) usize {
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

fn wStr(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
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

        inline fn add(self: *@This(), aa: std.mem.Allocator, item: T) ParseError!void {
            if (self.len == self.buf.len) try self.grow(aa, 1);
            self.buf[self.len] = item;
            self.len += 1;
        }
        inline fn appendSlice(self: *@This(), aa: std.mem.Allocator, items: []const T) ParseError!void {
            try self.ensure(aa, items.len);
            @memcpy(self.buf[self.len..][0..items.len], items);
            self.len += items.len;
        }
        inline fn ensure(self: *@This(), aa: std.mem.Allocator, n: usize) ParseError!void {
            if (self.len + n > self.buf.len) try self.grow(aa, n);
        }
        fn grow(self: *@This(), aa: std.mem.Allocator, n: usize) ParseError!void {
            @branchHint(.cold);
            const nb = try aa.alloc(T, @max(self.buf.len * 2, self.len + n, 64));
            @memcpy(nb[0..self.len], self.buf[0..self.len]);
            self.buf = nb;
        }
        fn slice(self: @This()) []T {
            return self.buf[0..self.len];
        }
    };
}

pub fn parse(allocator: std.mem.Allocator, source: []const u8) ParseError!Document {
    return parseCore(allocator, source, false, .{});
}

pub fn parseOptions(allocator: std.mem.Allocator, source: []const u8, options: ParseOptions) ParseError!Document {
    return parseCore(allocator, source, false, options);
}

var empty_tape: Tape = .{ .src = "", .nodes = &.{}, .args = &.{}, .props = &.{}, .types = &.{}, .bigs = &.{}, .strs = &.{} };

fn carve(comptime T: type, slab: []align(8) u8, off: *usize, n: usize) []T {
    defer off.* += n * @sizeOf(T);
    return @as([*]T, @ptrCast(@alignCast(slab.ptr + off.*)))[0..n];
}

fn parseCore(allocator: std.mem.Allocator, raw_source: []const u8, copy_source: bool, options: ParseOptions) ParseError!Document {
    if (raw_source.len >= 1 << 31) return error.InputTooLarge;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    var r = Reader{ .src = raw_source, .aa = arena.allocator(), .max_depth = options.max_depth };
    var slab: []align(8) u8 = &.{};
    var tape: *Tape = &empty_tape;
    errdefer if (slab.len > 0) allocator.free(slab);

    if (raw_source.len > 0) {
        // Capacity estimates; the arena absorbs any overflow.
        const n = raw_source.len;
        const nc = n / 26 + 4;
        const ac = n / 48 + 4;
        const pc = n / 64 + 4;
        const sc = (n / 8 + 7) & ~@as(usize, 7);
        slab = try allocator.alignedAlloc(u8, .@"8", @sizeOf(Tape) + nc * @sizeOf(RawNode) + ac * @sizeOf(RawValue) + pc * @sizeOf(RawProp) + sc + (if (copy_source) n else 0));
        var off: usize = 0;
        tape = &carve(Tape, slab, &off, 1)[0];
        r.nodes.buf = carve(RawNode, slab, &off, nc);
        r.args.buf = carve(RawValue, slab, &off, ac);
        r.props.buf = carve(RawProp, slab, &off, pc);
        r.strs.buf = carve(u8, slab, &off, sc);
        if (copy_source) {
            const dst = carve(u8, slab, &off, n);
            @memcpy(dst, raw_source);
            r.src = dst;
        }
    }
    if (std.mem.startsWith(u8, r.src, "\xEF\xBB\xBF")) r.src = r.src[3..];
    try r.parseNodes(false);
    if (slab.len > 0) tape.* = .{ .src = r.src, .nodes = r.nodes.slice(), .args = r.args.slice(), .props = r.props.slice(), .types = r.types.slice(), .bigs = r.bigs.slice(), .strs = r.strs.slice() };
    return .{ .tape = tape, .slab = slab, .arena = arena };
}

inline fn srcStr(start: usize, end: usize, bare: bool) Str {
    return .{ .off = @intCast(start), .len = @intCast(end - start), .bare = bare };
}

inline fn strVal(s: Str) RawValue {
    return .{ .tag = .string, .payload = @bitCast(s) };
}

const Reader = struct {
    src: []const u8,
    pos: usize = 0,
    depth: usize = 0,
    max_depth: ?usize = null,
    aa: std.mem.Allocator,
    nodes: Slab(RawNode) = .{},
    args: Slab(RawValue) = .{},
    props: Slab(RawProp) = .{},
    types: Slab(Str) = .{},
    bigs: Slab(i128) = .{},
    strs: Slab(u8) = .{},

    const Mark = [6]usize;
    fn mark(self: *const Reader) Mark {
        return .{ self.nodes.len, self.args.len, self.props.len, self.types.len, self.bigs.len, self.strs.len };
    }
    /// Slashdash: everything parsed since `m` is dropped by truncating the tape.
    fn reset(self: *Reader, m: Mark) void {
        self.nodes.len, self.args.len, self.props.len, self.types.len, self.bigs.len, self.strs.len = m;
    }
    fn str(self: *const Reader, s: Str) []const u8 {
        return (if (s.decoded) self.strs.buf else self.src)[s.off..][0..s.len];
    }
    fn intVal(self: *Reader, v: i128) ParseError!RawValue {
        if (std.math.cast(i64, v)) |small| return .{ .tag = .int, .payload = @bitCast(small) };
        try self.bigs.add(self.aa, v);
        return .{ .tag = .big_int, .payload = self.bigs.len - 1 };
    }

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

    fn parseNodes(self: *Reader, in_block: bool) ParseError!void {
        if (in_block) {
            if (self.max_depth) |limit| if (self.depth >= limit) return error.MaxDepthExceeded;
            self.depth += 1;
        }
        defer if (in_block) {
            self.depth -= 1;
        };
        while (true) {
            _ = try self.skipWs(true);
            if (self.pos >= self.src.len) return if (in_block) error.UnexpectedToken else {};
            const c = self.src[self.pos];
            if (in_block and c == '}') return;
            if (c == ';') return error.UnexpectedToken;
            if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '-') {
                self.pos += 2;
                _ = try self.skipWs(true);
                const m = self.mark();
                try self.parseNode();
                self.reset(m);
            } else try self.parseNode();
        }
    }

    fn parseNode(self: *Reader) ParseError!void {
        const type_idx = try self.parseOptType();
        const name: Str = @bitCast((try self.readToken(false)).payload);
        const idx = self.nodes.len;
        try self.nodes.add(self.aa, undefined);
        const args_start = self.args.len;
        const props_start = self.props.len;
        var args_len: usize = 0;
        var props_len: usize = 0;
        var entries_done = false;
        var has_children = false;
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
                if (!is_sd and has_children) return error.UnexpectedToken;
                if (!entries_done) {
                    args_len = self.args.len - args_start;
                    props_len = self.dedupProps(props_start);
                }
                entries_done = true;
                self.pos += 1;
                const m = self.mark();
                try self.parseNodes(true);
                if (is_sd) self.reset(m) else has_children = true;
                self.pos += 1;
                if (self.pos < self.src.len and (self.src[self.pos] == '\n' or self.src[self.pos] == ';')) {
                    self.pos += 1;
                    break;
                }
                continue;
            }
            if (entries_done or (!is_sd and !had_ws)) return error.UnexpectedToken;
            const m = if (is_sd) self.mark() else undefined;
            cached_ws = try self.parseEntry();
            if (is_sd) self.reset(m);
        }
        if (!entries_done) {
            args_len = self.args.len - args_start;
            props_len = self.dedupProps(props_start);
        }
        self.nodes.buf[idx] = .{ .name = name, .type_idx = type_idx, .args_start = @intCast(args_start), .args_len = @intCast(args_len), .props_start = @intCast(props_start), .props_len = @intCast(props_len), .end = @intCast(self.nodes.len) };
    }

    /// Drops duplicate properties of the current node (rightmost wins); returns the remaining count.
    inline fn dedupProps(self: *Reader, props_start: usize) usize {
        const ps = self.props.buf[props_start..self.props.len];
        if (ps.len < 2) return ps.len;
        return self.dedupSlow(ps, props_start);
    }
    fn dedupSlow(self: *Reader, ps: []RawProp, props_start: usize) usize {
        var kept: usize = 0;
        outer: for (ps, 0..) |p, i| {
            for (ps[i + 1 ..]) |q| if (q.name.len == p.name.len and std.mem.eql(u8, self.str(q.name), self.str(p.name))) continue :outer;
            ps[kept] = p;
            kept += 1;
        }
        self.props.len = props_start + kept;
        return kept;
    }

    inline fn parseOptType(self: *Reader) ParseError!u32 {
        if (self.pos >= self.src.len or self.src[self.pos] != '(') return 0;
        return self.parseType();
    }

    fn parseType(self: *Reader) ParseError!u32 {
        @branchHint(.cold);
        self.pos += 1;
        _ = try self.skipWs(false);
        try self.types.add(self.aa, @bitCast((try self.readToken(false)).payload));
        _ = try self.skipWs(false);
        if (self.pos >= self.src.len or self.src[self.pos] != ')') return error.UnexpectedToken;
        self.pos += 1;
        _ = try self.skipWs(false);
        return @intCast(self.types.len);
    }

    fn parseEntry(self: *Reader) ParseError!?bool {
        const type_idx = try self.parseOptType();
        var tok = try self.readToken(true);
        var next_ws: ?bool = null;
        if (tok.tag == .string and self.pos < self.src.len) {
            const nc = self.src[self.pos];
            if (nc != '=' and nc != '\n' and nc != ';' and nc != '}' and nc != '{') next_ws = try self.skipWs(false);
            if (self.pos < self.src.len and self.src[self.pos] == '=') {
                if (type_idx != 0) return error.UnexpectedToken;
                self.pos += 1;
                _ = try self.skipWs(false);
                const vt = try self.parseOptType();
                var val = try self.readToken(true);
                val.type_idx = vt;
                try self.props.add(self.aa, .{ .name = @bitCast(tok.payload), .value = val });
                return null;
            }
            if (nc == '\n' or nc == ';' or nc == '}' or nc == '{') next_ws = false;
        }
        tok.type_idx = type_idx;
        try self.args.add(self.aa, tok);
        return next_ws;
    }

    inline fn readToken(self: *Reader, comptime allow_value: bool) ParseError!RawValue {
        if (self.pos >= self.src.len) return error.UnexpectedToken;
        const c = self.src[self.pos];
        if (c == '"') return strVal(try self.readQuoted());
        if ((CHAR[c] & (F_IDENT | F_UTF8)) != 0) {
            const start = self.pos;
            const word = try self.scanWord();
            if ((CHAR[c] & F_SAFE) == 0 and isReservedOrNumeric(word)) {
                if (allow_value and (c == '+' or c == '-' or c == '.' or (c >= '0' and c <= '9')))
                    return self.parseNumber(word, start);
                return error.UnexpectedToken;
            }
            if (c == 'r' and self.pos < self.src.len and self.src[self.pos] == '"') return error.UnexpectedToken;
            return strVal(srcStr(start, self.pos, true));
        }
        if (c == '#') return self.readHashToken(allow_value);
        return error.UnexpectedToken;
    }

    fn readHashToken(self: *Reader, allow_value: bool) ParseError!RawValue {
        var hc: usize = 0;
        while (self.pos + hc < self.src.len and self.src[self.pos + hc] == '#') hc += 1;
        if (self.pos + hc < self.src.len and self.src[self.pos + hc] == '"') {
            if (self.pos + hc + 2 < self.src.len and self.src[self.pos + hc + 1] == '"' and self.src[self.pos + hc + 2] == '"')
                return strVal(try self.readMultiline(hc, true));
            self.pos += hc + 1;
            const start = self.pos;
            while (self.pos < self.src.len) : (self.pos += 1) {
                if (self.src[self.pos] == '"' and self.pos + 1 + hc <= self.src.len and std.mem.allEqual(u8, self.src[self.pos + 1 ..][0..hc], '#')) {
                    const s = srcStr(start, self.pos, false);
                    self.pos += 1 + hc;
                    return strVal(s);
                }
                if (nlLen(self.src[self.pos..]) != 0) return error.UnterminatedRawString;
                if (isBadByte(self.src[self.pos..])) return error.InvalidCharacter;
            }
            return error.UnterminatedRawString;
        }
        if (!allow_value or hc != 1) return error.UnexpectedToken;
        self.pos += 1;
        const kw = try self.scanWord();
        const kws = .{
            .{ "true", RawValue{ .tag = .true } },
            .{ "false", RawValue{ .tag = .false } },
            .{ "null", RawValue{ .tag = .null } },
            .{ "inf", RawValue{ .tag = .float, .payload = @bitCast(std.math.inf(f64)), .flags = 2 } },
            .{ "-inf", RawValue{ .tag = .float, .payload = @bitCast(-std.math.inf(f64)), .flags = 2 } },
            .{ "nan", RawValue{ .tag = .float, .payload = @bitCast(std.math.nan(f64)), .flags = 2 } },
        };
        inline for (kws) |pair| if (std.mem.eql(u8, kw, pair[0])) return pair[1];
        return error.UnexpectedToken;
    }

    inline fn scanWord(self: *Reader) ParseError![]const u8 {
        const s = self.src;
        const start = self.pos;
        var i = start;
        while (i < s.len and (CHAR[s[i]] & F_IDENT) != 0) i += 1;
        if (i < s.len and (CHAR[s[i]] & F_UTF8) != 0) return self.scanWordUtf8(start, i);
        self.pos = i;
        return if (i > start) s[start..i] else error.UnexpectedToken;
    }

    fn scanWordUtf8(self: *Reader, start: usize, initial: usize) ParseError![]const u8 {
        @branchHint(.cold);
        const s = self.src;
        var i = initial;
        while (i < s.len) : (i += 1) {
            if ((CHAR[s[i]] & F_IDENT) != 0) continue;
            if ((CHAR[s[i]] & F_UTF8) == 0) break;
            switch (utf8Info(s[i..]).kind) {
                .other => {},
                .bad => return error.InvalidCharacter,
                .ws, .nl => break,
            }
        }
        self.pos = i;
        return if (i > start) s[start..i] else error.UnexpectedToken;
    }

    fn readQuoted(self: *Reader) ParseError!Str {
        const s = self.src;
        if (self.pos + 2 < s.len and s[self.pos + 1] == '"' and s[self.pos + 2] == '"') return self.readMultiline(0, false);
        var i = self.pos + 1;
        const start = i;
        const out_start = self.strs.len;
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
                if (!esc) return srcStr(start, i, false);
                try self.strs.appendSlice(self.aa, s[seg..i]);
                return .{ .off = @intCast(out_start), .decoded = true, .len = @intCast(self.strs.len - out_start) };
            }
            if (c == '\\') {
                try self.strs.appendSlice(self.aa, s[seg..i]);
                esc = true;
                i += 1;
                var tmp: [4]u8 = undefined;
                try self.strs.appendSlice(self.aa, try decodeEscape(s, &i, &tmp));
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
    fn readMultiline(self: *Reader, hc: usize, raw: bool) ParseError!Str {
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
        if (last_line == 0) return .{ .off = 0, .len = 0 };
        const content_end = if (last_line >= 2 and body[last_line - 2] == '\r' and body[last_line - 1] == '\n') last_line - 2 else if (last_line >= 3 and utf8Info(body[last_line - 3 .. last_line]).kind == .nl) last_line - 3 else if (last_line >= 2 and utf8Info(body[last_line - 2 .. last_line]).kind == .nl) last_line - 2 else last_line - 1;

        try self.strs.ensure(self.aa, body.len);
        const out = self.strs.buf[self.strs.len..];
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
        const off = self.strs.len;
        self.strs.len += out_len;
        return .{ .off = @intCast(off), .decoded = true, .len = @intCast(out_len) };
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

    fn parseNumber(self: *Reader, word: []const u8, start: usize) ParseError!RawValue {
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
                return self.intVal(std.fmt.parseInt(i128, try stripUnderscores(word[i..], neg, &clean), base) catch return error.InvalidNumber);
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
        if (!has_dot and !has_exp and digits <= 18) return .{ .tag = .int, .payload = @bitCast(if (neg) -@as(i64, @intCast(fast)) else @as(i64, @intCast(fast))) };
        if (has_dot and !has_exp and digits <= 15 and frac <= 9) {
            const p10 = [_]f64{ 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9 };
            const fv = @as(f64, @floatFromInt(fast)) / p10[frac];
            return .{ .tag = .float, .payload = @bitCast(if (neg) -fv else fv), .flags = 2 };
        }
        const stripped = try stripUnderscores(word, false, &clean);
        if (!has_dot and !has_exp) return self.intVal(std.fmt.parseInt(i128, stripped, 10) catch return error.InvalidNumber);
        const f = std.fmt.parseFloat(f64, stripped) catch return error.InvalidNumber;
        const flags: u8 = @as(u8, @intFromBool(has_exp)) | @as(u8, @intFromBool(has_dot)) << 1;
        if ((std.math.isInf(f) or (f == 0 and has_exp)) and !std.mem.eql(u8, stripped, "0.0"))
            return .{ .tag = .float_raw, .payload = @bitCast(srcStr(start, start + word.len, false)), .flags = flags };
        return .{ .tag = .float, .payload = @bitCast(f), .flags = flags };
    }
};

// --- Node scalar accessors & struct decode/encode ---

pub fn nodeScalar(node: Node) DecodeError!TypedValue {
    const n = node.raw();
    if (n.args_len != 1 or n.props_len != 0 or n.end != node.index + 1) return error.WrongValueType;
    return node.tape.typed(node.tape.args[n.args_start]);
}
pub fn nodeString(node: Node) DecodeError![]const u8 {
    return (try nodeScalar(node)).value.asString() orelse error.WrongValueType;
}
pub fn nodeBool(node: Node) DecodeError!bool {
    return (try nodeScalar(node)).value.asBool() orelse error.WrongValueType;
}
pub fn nodeInt(node: Node) DecodeError!i128 {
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
    const max_depth: ?usize = if (comptime @hasDecl(Options, "max_depth")) Options.max_depth else null;
    var doc = try parseCore(allocator, source, true, .{ .max_depth = max_depth });
    errdefer doc.deinit();
    var val: T = .{};
    try decodeNodesIntoOptions(T, &val, doc.roots(), Options);
    return .{ .value = val, .doc = doc };
}

/// Parses `source` without copying it and decodes into an existing `*T` in place.
/// The temporary `Document` is freed before returning, so decoded fields must not borrow slices from `source`
/// (use `decodeInto` / `decodeIntoOptions` when `T` contains `[]const u8` fields).
pub fn decodeSliceInto(comptime T: type, out: *T, allocator: std.mem.Allocator, source: []const u8) !void {
    return decodeSliceIntoOptions(T, out, allocator, source, DecodeOptions);
}

pub fn decodeSliceIntoOptions(comptime T: type, out: *T, allocator: std.mem.Allocator, source: []const u8, comptime Options: type) !void {
    const max_depth: ?usize = if (comptime @hasDecl(Options, "max_depth")) Options.max_depth else null;
    var doc = try parseCore(allocator, source, false, .{ .max_depth = max_depth });
    defer doc.deinit();
    try decodeNodesIntoOptions(T, out, doc.roots(), Options);
}

pub fn decodeNodeInto(comptime T: type, out: *T, node: Node) !void {
    return decodeNodeIntoOptions(T, out, node, DecodeOptions);
}

pub fn decodeNodeIntoOptions(comptime T: type, out: *T, node: Node, comptime Options: type) !void {
    return decodeNodesIntoOptions(T, out, node.asNodes(), Options);
}

pub fn decodeNodesInto(comptime T: type, out: *T, nodes: Nodes) !void {
    return decodeNodesIntoOptions(T, out, nodes, DecodeOptions);
}

pub fn decodeNodesIntoOptions(comptime T: type, out: *T, nodes: Nodes, comptime Options: type) !void {
    const info = @typeInfo(T).@"struct";
    var it = nodes;
    while (it.next()) |node| {
        const name = node.name();
        var handled = false;
        if (comptime @hasDecl(Options, "decodeNode")) handled = try Options.decodeNode(T, out, node);
        if (!handled) {
            inline for (info.field_names, info.field_types) |fname, FT| {
                if (comptime @typeInfo(FT) == .optional or isScalarType(FT) or isCustomScalar(FT, Options) or @typeInfo(FT) == .@"struct") {
                    if (!handled and nameMatches(fname, name, Options)) {
                        try decodeField(FT, &@field(out.*, fname), node, Options);
                        handled = true;
                    }
                }
            }
        }
        if (!handled and comptime @hasDecl(T, "decodeKdlNode")) handled = try T.decodeKdlNode(out, node);
        if (!handled) return error.InvalidField;
    }
}

fn decodeField(comptime T: type, out: *T, node: Node, comptime Options: type) !void {
    if (@typeInfo(T) == .optional) {
        const C = @typeInfo(T).optional.child;
        var v: C = if (comptime @typeInfo(C) == .@"struct" and !isScalarType(C) and !isCustomScalar(C, Options))
            (out.* orelse .{})
        else
            undefined;
        try decodeField(C, &v, node, Options);
        out.* = v;
        return;
    }
    const custom = comptime isCustomScalar(T, Options);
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
        const n = node.raw();
        if (n.args_len != 0 or n.props_len != 0) return error.WrongValueType;
        return decodeNodesIntoOptions(T, out, node.children(), Options);
    }
    @compileError("unsupported KDL decode field type: " ++ @typeName(T));
}

fn isScalarType(comptime T: type) bool {
    return T == bool or T == []const u8 or T == Value or T == TypedValue or @typeInfo(T) == .int or @typeInfo(T) == .float or @typeInfo(T) == .@"enum";
}

fn isCustomScalar(comptime T: type, comptime Options: type) bool {
    return @hasDecl(Options, "isScalar") and Options.isScalar(T);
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
            const is_custom = comptime isCustomScalar(T, Options);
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
