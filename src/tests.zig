const std = @import("std");
const testing = std.testing;
const kdl = @import("kdl.zig");
const parse = kdl.parse;

fn expectFormat(input: []const u8, expected: []const u8) !void {
    var doc = try parse(testing.allocator, input);
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.print("{f}", .{doc});
    try testing.expectEqualStrings(expected, out.written());
}

test "parse core syntax and formatting roundtrip" {
    const cases = .{
        .{ "", "" },
        .{ "node", "node\n" },
        .{ "node \"hello\"", "node hello\n" },
        .{ "node 1 2 3", "node 1 2 3\n" },
        .{ "node key=\"value\"", "node key=value\n" },
        .{ "node1\nnode2\nnode3", "node1\nnode2\nnode3\n" },
        .{ "(mytype)node", "(mytype)node\n" },
        .{ "node (u8)123", "node (u8)123\n" },
        .{ "node #true #false #null", "node #true #false #null\n" },
        .{ "floats #inf #-inf #nan", "floats #inf #-inf #nan\n" },
        .{ "node 3.14159 1.5e10", "node 3.14159 1.5E+10\n" },
        .{ "node 0xdeadbeef 0o755 0b11011011 -42 +42 -0x10 1_000_000 0b1010_", "node 3735928559 493 219 -42 42 -16 1000000 10\n" },
        .{ "node \"hello\\nworld\\t!\" \"\\u{1F600}\" \"hello\\   world\"", "node \"hello\\nworld\\t!\" 😀 helloworld\n" },
        .{ "node #\"hello\\nworld\"# ###\"\"#\"##\"###", "node \"hello\\\\nworld\" \"\\\"#\\\"##\"\n" },
        .{ "node // comment\nnode2 /* c */ 42\nnode3 /* a /* b */ c */ 7", "node\nnode2 42\nnode3 7\n" },
        .{ "/-node\nnode2 /-1 2 3 /-key=\"v\" other=\"ok\" /-{ child }", "node2 2 3 other=ok\n" },
        .{ "node 1 2 \\\n    3 4", "node 1 2 3 4\n" },
        .{ "node 1 2 \\  // c\n    3 4", "node 1 2 3 4\n" },
        .{ "node1; node2; node3", "node1\nnode2\nnode3\n" },
        .{ "parent { child1; child2 }", "parent {\n    child1\n    child2\n}\n" },
        .{ "\"node with spaces\" \"key with spaces\"=\"value\"", "\"node with spaces\" \"key with spaces\"=value\n" },
        .{ "node 1 key=2 3 other=4", "node 1 3 key=2 other=4\n" },
        .{ "node \"\"\"\n    hello\n    world\n    \"\"\"", "node \"hello\\nworld\"\n" },
        .{ "foo123~!@$%^&*.:'|?+ \"weeee\"", "foo123~!@$%^&*.:'|?+ weeee\n" },
        .{ "--flag\n.hidden\nnode arg prop=val", "--flag\n.hidden\nnode arg prop=val\n" },
        .{ "node { }", "node\n" },
        .{ "a { b { c { d } } }", "a {\n    b {\n        c {\n            d\n        }\n    }\n}\n" },
        .{ "(config)parent \"hello world\" enabled=#true {\n    child (u8)7\n}", "(config)parent \"hello world\" enabled=#true {\n    child (u8)7\n}\n" },
    };
    inline for (cases) |c| try expectFormat(c[0], c[1]);
}

test "helpers, value conversions, and complex document" {
    var doc = try parse(testing.allocator,
        \\title "Hello, World"
        \\author "Alex" email="a@b.c" active=#true
        \\dup a=1 a=2
        \\contents {
        \\    section "First" {
        \\        paragraph "p1"
        \\        paragraph "p2"
        \\    }
        \\}
        \\numbers (u8)10 (i32)20 myfloat=(f32)1.5 #inf #-inf #nan #null
    );
    defer doc.deinit();

    try testing.expectEqual(@as(usize, 5), doc.roots().count());
    try testing.expectEqual(@as(usize, 8), doc.tape.nodes.len); // flat preorder tape
    try testing.expectEqualStrings("Hello, World", doc.getNode("title").?.getArg(0).?.value.asString().?);
    const author = doc.getNode("author").?;
    try testing.expectEqualStrings("a@b.c", author.getProp("email").?.value.asString().?);
    try testing.expectEqual(true, author.getProp("active").?.value.asBool().?);
    try testing.expectEqual(@as(i64, 2), doc.getNode("dup").?.getProp("a").?.value.asInt().?);
    const sec = doc.getNode("contents").?.getChild("section").?;
    try testing.expectEqualStrings("section", sec.name());
    try testing.expectEqualStrings("First", sec.getArg(0).?.value.asString().?);
    try testing.expectEqual(@as(usize, 2), sec.children().count());
    var it = sec.children();
    while (it.next()) |p| try testing.expectEqualStrings("paragraph", p.name());
    try testing.expectEqual(@as(usize, 1), doc.getNode("dup").?.propCount());
    try testing.expectEqualStrings("email", author.getPropAt(0).name);
    const nums = doc.getNode("numbers").?;
    try testing.expectEqualStrings("u8", nums.getArg(0).?.type_annotation.?);
    try testing.expectEqualStrings("f32", nums.getProp("myfloat").?.type_annotation.?);
    try testing.expectApproxEqAbs(@as(f64, 1.5), nums.getProp("myfloat").?.value.asFloat().?, 1e-6);
    try testing.expect(std.math.isPositiveInf(nums.getArg(2).?.value.asFloat().?));
    try testing.expect(std.math.isNegativeInf(nums.getArg(3).?.value.asFloat().?));
    try testing.expect(std.math.isNan(nums.getArg(4).?.value.asFloat().?));
    try testing.expect(nums.getArg(5).?.value.isNull());
}

test "node handles survive moving the Document" {
    var doc = try parse(testing.allocator, "a 1 { b 2 }");
    const b = doc.getNode("a").?.getChild("b").?;
    var moved = doc;
    defer moved.deinit();
    doc = undefined;
    try testing.expectEqualStrings("b", b.name());
    try testing.expectEqual(@as(i64, 2), b.getArg(0).?.value.asInt().?);
}

test "spec edge cases: disallowed bare keywords, disallowed control/bidi chars, unicode space quoting" {
    for ([_][]const u8{ "true", "false", "null", "inf", "nan" }) |bad| {
        try testing.expectError(error.UnexpectedToken, parse(testing.allocator, bad));
    }
    for ([_][]const u8{
        "node \"\x07\"",
        "node \"\x7f\"",
        "node \"\u{200E}\"",
        "node // \x07\n",
        "node /* \u{202E} */ 1",
    }) |bad| {
        try testing.expectError(error.InvalidCharacter, parse(testing.allocator, bad));
    }
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try kdl.writeString(&w, "a\u{00A0}b");
    try testing.expectEqualStrings("\"a\u{00A0}b\"", w.buffered());
}

test "format and encode propagate writer failures" {
    var doc = try parse(testing.allocator, "node 42");
    defer doc.deinit();
    var w: std.Io.Writer = .failing;
    try testing.expectError(error.WriteFailed, w.print("{f}", .{doc}));
    try testing.expectError(error.WriteFailed, kdl.encodeFrom(&w, .{ .count = @as(u8, 42) }));
}

test "struct decode and encode roundtrip, ownership, optionals, enums, custom scalars, floats" {
    const Mode = enum(u8) { low_power = 3, high_performance = 42 };
    const Child = struct { name: ?[]const u8 = null, count: ?u8 = null };
    const Config = struct {
        enabled: ?bool = null,
        mode: Mode = .low_power,
        fallback_mode: ?Mode = null,
        ratio: f64 = 1.0,
        child: ?Child = null,
    };

    const src = try testing.allocator.dupe(u8, "enabled #true\nmode high-performance\nratio 1.0\nchild {\n    name \"cam\\nera\"\n    count 7\n}\n");
    defer testing.allocator.free(src);
    var dec = try kdl.decodeInto(Config, testing.allocator, src);
    defer dec.deinit();
    @memset(src, 'x'); // Verify decoded slices do not alias caller buffer

    try testing.expectEqual(true, dec.value.enabled.?);
    try testing.expectEqual(Mode.high_performance, dec.value.mode);
    try testing.expectEqual(null, dec.value.fallback_mode);
    try testing.expectEqualStrings("cam\nera", dec.value.child.?.name.?);
    try testing.expectEqual(@as(u8, 7), dec.value.child.?.count.?);

    try testing.expectError(error.InvalidField, kdl.decodeInto(Config, testing.allocator, "child { typo 1 }\n"));
    try testing.expectError(error.InvalidField, kdl.decodeInto(Config, testing.allocator, "mode unknown\n"));

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try kdl.encodeFrom(&out.writer, dec.value);
    var rt = try kdl.decodeInto(Config, testing.allocator, out.written());
    defer rt.deinit();
    try testing.expectEqualStrings("cam\nera", rt.value.child.?.name.?);
    try testing.expectEqual(Mode.high_performance, rt.value.mode);

    // Custom scalar decode/encode + Value/TypedValue + special floats
    const Port = struct { value: u16 };
    const Opts = struct {
        pub fn isScalar(comptime T: type) bool {
            return T == Port;
        }
        pub fn decodeScalar(comptime T: type, node: kdl.Node) !?T {
            if (T == Port) return .{ .value = @intCast(try kdl.nodeInt(node)) };
            return null;
        }
        pub fn encodeScalar(writer: anytype, value: anytype) !bool {
            if (@TypeOf(value) == Port) {
                try writer.print("{d}", .{value.value});
                return true;
            }
            return false;
        }
    };
    const Custom = struct {
        port: Port = .{ .value = 123 },
        opt_port: ?Port = null,
        raw: kdl.Value = .{ .integer = 42 },
        typed: kdl.TypedValue = .{ .type_annotation = "u8", .value = .{ .integer = 7 } },
        opt_typed: ?kdl.TypedValue = null,
        inf_v: f64 = std.math.inf(f64),
    };
    var cout: std.Io.Writer.Allocating = .init(testing.allocator);
    defer cout.deinit();
    try kdl.encodeFromOptions(&cout.writer, Custom{
        .opt_port = .{ .value = 456 },
        .opt_typed = .{ .type_annotation = "i16", .value = .{ .integer = -9 } },
    }, Opts);
    try testing.expectEqualStrings("port 123\nopt-port 456\nraw 42\ntyped (u8)7\nopt-typed (i16)-9\ninf-v #inf\n", cout.written());
    var cdec = try kdl.decodeIntoOptions(Custom, testing.allocator, cout.written(), Opts);
    defer cdec.deinit();
    try testing.expectEqual(@as(u16, 123), cdec.value.port.value);
    try testing.expectEqual(@as(u16, 456), cdec.value.opt_port.?.value);
    try testing.expectEqualStrings("i16", cdec.value.opt_typed.?.type_annotation.?);
    try testing.expectEqual(@as(i64, -9), cdec.value.opt_typed.?.value.asInt().?);
    try testing.expect(std.math.isPositiveInf(cdec.value.inf_v));
}

test "parseOptions max_depth limit (blocks, slashdash, siblings, decodeIntoOptions)" {
    // max_depth = 0 allows only flat top-level nodes
    {
        var doc = try kdl.parseOptions(testing.allocator, "a 1\nb 2\n", .{ .max_depth = 0 });
        defer doc.deinit();
        try testing.expectEqual(@as(usize, 2), doc.roots().count());
    }
    try testing.expectError(error.MaxDepthExceeded, kdl.parseOptions(testing.allocator, "a { b }", .{ .max_depth = 0 }));

    // max_depth = 1 allows depth-1 siblings, rejects depth-2 (including slashdashed)
    {
        var doc = try kdl.parseOptions(testing.allocator, "a { b }\nc { d }\n", .{ .max_depth = 1 });
        defer doc.deinit();
        try testing.expectEqual(@as(usize, 2), doc.roots().count());
    }
    try testing.expectError(error.MaxDepthExceeded, kdl.parseOptions(testing.allocator, "a { b { c } }", .{ .max_depth = 1 }));
    try testing.expectError(error.MaxDepthExceeded, kdl.parseOptions(testing.allocator, "/- a { b { c } }", .{ .max_depth = 1 }));
    try testing.expectError(error.MaxDepthExceeded, kdl.parseOptions(testing.allocator, "a /-{ b { c } }", .{ .max_depth = 1 }));

    // max_depth = 2 allows depth 2, rejects depth 3
    {
        var doc = try kdl.parseOptions(testing.allocator, "a { b { c } }", .{ .max_depth = 2 });
        defer doc.deinit();
        try testing.expect(doc.getNode("a").?.getChild("b").?.getChild("c") != null);
    }
    try testing.expectError(error.MaxDepthExceeded, kdl.parseOptions(testing.allocator, "a { b { c { d } } }", .{ .max_depth = 2 }));

    // decodeIntoOptions respects Options.max_depth
    const DepthOpts = struct {
        pub const max_depth: ?usize = 1;
    };
    const Leaf = struct { x: u8 = 0 };
    const Root = struct { child: ?Leaf = null };
    try testing.expectError(error.MaxDepthExceeded, kdl.decodeIntoOptions(Root, testing.allocator, "child { sub { x 1 } }", DepthOpts));
}

test "node iterators, hasChildren, isEmpty, asNodes, decodeNodeInto" {
    var doc = try parse(testing.allocator,
        \\empty
        \\item 10 (u8)20 a=1 b="two" a=3 {
        \\    child "ok"
        \\}
    );
    defer doc.deinit();

    const empty = doc.getNode("empty").?;
    try testing.expect(!empty.hasChildren());
    try testing.expect(empty.children().isEmpty());
    try testing.expect(empty.args().isEmpty());
    try testing.expect(empty.props().isEmpty());

    const item = doc.getNode("item").?;
    try testing.expect(item.hasChildren());
    try testing.expect(!item.children().isEmpty());

    var args_it = item.args();
    try testing.expectEqual(@as(usize, 2), args_it.count());
    try testing.expectEqual(@as(i64, 10), args_it.next().?.value.asInt().?);
    const second_arg = args_it.next().?;
    try testing.expectEqualStrings("u8", second_arg.type_annotation.?);
    try testing.expectEqual(@as(i64, 20), second_arg.value.asInt().?);
    try testing.expect(args_it.isEmpty());
    try testing.expect(args_it.next() == null);

    var props_it = item.props();
    try testing.expectEqual(@as(usize, 2), props_it.count());
    try testing.expectEqualStrings("two", props_it.find("b").?.value.asString().?);
    const p0 = props_it.next().?;
    try testing.expectEqualStrings("b", p0.name);
    try testing.expectEqualStrings("two", p0.value.value.asString().?);
    const p1 = props_it.next().?;
    try testing.expectEqualStrings("a", p1.name);
    try testing.expectEqual(@as(i64, 3), p1.value.value.asInt().?);
    try testing.expect(props_it.isEmpty());
    try testing.expect(props_it.next() == null);

    var single = item.asNodes();
    try testing.expect(!single.isEmpty());
    try testing.expectEqual(@as(usize, 1), single.count());
    try testing.expectEqualStrings("item", single.next().?.name());
    try testing.expect(single.isEmpty());
    try testing.expect(single.next() == null);

    const Target = struct { child: ?[]const u8 = null };
    var out: Target = .{};
    try kdl.decodeNodeInto(Target, &out, item.getChild("child").?);
    try testing.expectEqualStrings("ok", out.child.?);
}

test "decodeSliceInto overlay, Options.decodeNode pre-hook, and isParseError" {
    const Section = struct {
        a: u16 = 0,
        b: u16 = 0,
        points: u8 = 0,

        pub fn decodeKdlNode(self: *@This(), node: kdl.Node) !bool {
            if (std.mem.eql(u8, node.name(), "point")) {
                self.points += 1;
                return true;
            }
            return false;
        }
    };
    const Config = struct {
        rate: u16 = 10,
        section: ?Section = null,
        reset_section: ?Section = null,
        forbidden: u16 = 0,
        override_val: u16 = 0,
    };

    const OverlayOpts = struct {
        pub const max_depth: ?usize = 4;
        pub fn decodeNode(comptime T: type, out: *T, node: kdl.Node) !bool {
            if (T == Config) {
                if (std.mem.eql(u8, node.name(), "forbidden")) return error.InvalidField;
                if (std.mem.eql(u8, node.name(), "reset-section")) {
                    out.reset_section = null; // reset before standard decoding
                    return false;
                }
                if (std.mem.eql(u8, node.name(), "override-val")) {
                    out.override_val = @as(u16, @intCast(try kdl.nodeInt(node))) * 10;
                    return true;
                }
            }
            return false;
        }
    };

    var cfg: Config = .{};
    try kdl.decodeSliceInto(Config, &cfg, testing.allocator,
        \\rate 30
        \\section {
        \\    a 1
        \\    b 2
        \\    point
        \\}
        \\reset-section {
        \\    a 10
        \\    b 20
        \\}
    );
    try testing.expectEqual(@as(u16, 30), cfg.rate);
    try testing.expectEqual(@as(u16, 1), cfg.section.?.a);
    try testing.expectEqual(@as(u16, 2), cfg.section.?.b);
    try testing.expectEqual(@as(u8, 1), cfg.section.?.points);

    // Overlay second layer: `section` preserves `a=1` and appends `point`,
    // `reset-section` is cleared by Options.decodeNode pre-hook before decoding,
    // `override-val` is intercepted and scaled by 10.
    try kdl.decodeSliceIntoOptions(Config, &cfg, testing.allocator,
        \\section {
        \\    b 99
        \\    point
        \\}
        \\reset-section {
        \\    b 5
        \\}
        \\override-val 7
    , OverlayOpts);
    try testing.expectEqual(@as(u16, 30), cfg.rate);
    try testing.expectEqual(@as(u16, 1), cfg.section.?.a);
    try testing.expectEqual(@as(u16, 99), cfg.section.?.b);
    try testing.expectEqual(@as(u8, 2), cfg.section.?.points);
    try testing.expectEqual(@as(u16, 0), cfg.reset_section.?.a);
    try testing.expectEqual(@as(u16, 5), cfg.reset_section.?.b);
    try testing.expectEqual(@as(u16, 70), cfg.override_val);

    // Forbidden field rejected by Options.decodeNode before standard field matching
    try testing.expectError(error.InvalidField, kdl.decodeSliceIntoOptions(Config, &cfg, testing.allocator, "forbidden 1\n", OverlayOpts));

    // isParseError helper
    try testing.expect(kdl.isParseError(error.UnexpectedToken));
    try testing.expect(kdl.isParseError(error.MaxDepthExceeded));
    try testing.expect(!kdl.isParseError(error.InvalidField));
    try testing.expect(!kdl.isParseError(error.WrongValueType));
}

test "DecodeDiagnostics error paths, rollback, reuse, and formatting" {
    const Exposure = struct {
        auto_exposure: bool = true,
        max_us: u16 = 1000,
    };
    const Sensor = struct {
        width: u16 = 1920,
        exposure: ?Exposure = null,
    };
    const Config = struct {
        enabled: bool = false,
        sensor: Sensor = .{},
        opt_sensor: ?Sensor = null,
    };

    var diag: kdl.DecodeDiagnostics = .{};
    var cfg: Config = .{};

    // Deep nested OutOfRange
    try testing.expectError(error.OutOfRange, kdl.decodeSliceIntoDiag(
        Config,
        &cfg,
        testing.allocator,
        "sensor { width 1280; exposure { max-us 99999 } }\n",
        &diag,
    ));
    try testing.expectEqualStrings("sensor.exposure.max-us", diag.path());
    try testing.expectEqualStrings("max-us", diag.leaf());
    try testing.expect(!diag.truncated);

    // Optional nested struct stays null when decoding fails
    try testing.expect(cfg.sensor.exposure == null);

    // Format helper
    var fmt_buf: [64]u8 = undefined;
    var fmt_w: std.Io.Writer = .fixed(&fmt_buf);
    try fmt_w.print("{f}", .{diag});
    try testing.expectEqualStrings("sensor.exposure.max-us", fmt_w.buffered());

    // Reuse diag on a new error (escaped node name survives doc.deinit in decodeSliceIntoDiag)
    try testing.expectError(error.InvalidField, kdl.decodeSliceIntoDiag(
        Config,
        &cfg,
        testing.allocator,
        "opt-sensor { \"bad\\nfield\" 1 }\n",
        &diag,
    ));
    try testing.expectEqualStrings("opt-sensor.bad\nfield", diag.path());
    try testing.expectEqualStrings("bad\nfield", diag.leaf());
    try testing.expect(cfg.opt_sensor == null);

    // Reuse diag on success resets path to empty
    try kdl.decodeSliceIntoDiag(Config, &cfg, testing.allocator, "enabled #true\nsensor { width 640 }\n", &diag);
    try testing.expectEqualStrings("", diag.path());
    try testing.expectEqual(@as(u16, 640), cfg.sensor.width);

    // Parse error leaves path empty
    try testing.expectError(error.UnexpectedToken, kdl.decodeSliceIntoDiag(Config, &cfg, testing.allocator, "enabled true\n", &diag));
    try testing.expectEqualStrings("", diag.path());

    // decodeIntoDiag and decodeNodeIntoDiag / decodeNodesIntoDiag
    try testing.expectError(error.WrongValueType, kdl.decodeIntoDiag(Config, testing.allocator, "enabled 123\n", &diag));
    try testing.expectEqualStrings("enabled", diag.path());

    var doc = try parse(testing.allocator, "sensor { exposure { auto-exposure \"nope\" } }\n");
    defer doc.deinit();
    try testing.expectError(error.WrongValueType, kdl.decodeNodeIntoDiag(Config, &cfg, doc.getNode("sensor").?, &diag));
    try testing.expectEqualStrings("sensor.exposure.auto-exposure", diag.path());
}

test "table-driven decode/encode: binary search (>=16 fields), exotic ints, custom matchers" {
    const BigFlat = struct {
        f01: u8 = 0,
        f02: u16 = 0,
        f03: u32 = 0,
        f04: u64 = 0,
        f05: i8 = 0,
        f06: i16 = 0,
        f07: i32 = 0,
        f08: i64 = 0,
        f09: f32 = 0,
        f10: f64 = 0,
        f11: bool = false,
        f12: ?u16 = null,
        f13: ?bool = null,
        f14: u4 = 0,
        f15: ?u12 = null,
        f16: usize = 0,
        f17: isize = 0,
        ignored_arr: [2]u8 = .{ 1, 2 },
    };

    var bf: BigFlat = .{};
    try kdl.decodeSliceInto(BigFlat, &bf, testing.allocator,
        \\f17 -77
        \\f01 12
        \\f14 15
        \\f15 4095
        \\f11 #true
        \\f12 1234
        \\f09 2.5
        \\f16 999
    );
    try testing.expectEqual(@as(u8, 12), bf.f01);
    try testing.expectEqual(@as(u4, 15), bf.f14);
    try testing.expectEqual(@as(u12, 4095), bf.f15.?);
    try testing.expectEqual(true, bf.f11);
    try testing.expectEqual(@as(u16, 1234), bf.f12.?);
    try testing.expectEqual(@as(usize, 999), bf.f16);
    try testing.expectEqual(@as(isize, -77), bf.f17);
    try testing.expectError(error.OutOfRange, kdl.decodeSliceInto(BigFlat, &bf, testing.allocator, "f14 16\n"));

    // Custom runtime fieldNameMatches (exact snake_case match) + writeFieldName
    const SnakeOpts = struct {
        pub fn fieldNameMatches(field_name: []const u8, node_name: []const u8) bool {
            return std.mem.eql(u8, field_name, node_name);
        }
        pub fn writeFieldName(writer: anytype, name: []const u8) !void {
            try writer.writeAll(name);
        }
    };
    const SnakeCfg = struct {
        my_value: u16 = 0,
        my_mode: enum { fast_mode, slow_mode } = .fast_mode,
    };
    var sc: SnakeCfg = .{};
    try kdl.decodeSliceIntoOptions(SnakeCfg, &sc, testing.allocator, "my_value 42\nmy_mode slow_mode\n", SnakeOpts);
    try testing.expectEqual(@as(u16, 42), sc.my_value);
    try testing.expectEqual(SnakeCfg{ .my_value = 42, .my_mode = .slow_mode }, sc);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try kdl.encodeFromOptions(&out.writer, sc, SnakeOpts);
    try testing.expectEqualStrings("my_value 42\nmy_mode slow-mode\n", out.written());

    // Comptime fieldNameMatches variant
    const ComptimeMatchOpts = struct {
        pub fn fieldNameMatches(comptime field_name: []const u8, node_name: []const u8) bool {
            return std.mem.eql(u8, field_name, node_name);
        }
    };
    var sc2: SnakeCfg = .{};
    try kdl.decodeSliceIntoOptions(SnakeCfg, &sc2, testing.allocator, "my_value 7\nmy_mode slow_mode\n", ComptimeMatchOpts);
    try testing.expectEqual(@as(u16, 7), sc2.my_value);
    try testing.expectEqual(SnakeCfg{ .my_value = 7, .my_mode = .slow_mode }, sc2);
}
