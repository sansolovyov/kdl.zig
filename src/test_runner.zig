const std = @import("std");
const kdl = @import("kdl.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const test_dir = if (args.len > 1) args[1] else "tests/test_cases";

    var passed: usize = 0;
    var failed: usize = 0;
    var skipped: usize = 0;

    const input_path = try std.fs.path.join(allocator, &.{ test_dir, "input" });
    defer allocator.free(input_path);
    const expected_path = try std.fs.path.join(allocator, &.{ test_dir, "expected_kdl" });
    defer allocator.free(expected_path);

    var input_dir = try std.Io.Dir.cwd().openDir(io, input_path, .{ .iterate = true });
    defer input_dir.close(io);
    var expected_dir = try std.Io.Dir.cwd().openDir(io, expected_path, .{});
    defer expected_dir.close(io);

    var iter = input_dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".kdl")) continue;
        const is_fail = std.mem.indexOf(u8, entry.name, "_fail") != null;

        const input = input_dir.readFileAlloc(io, entry.name, allocator, .limited(1024 * 1024)) catch |err| {
            std.debug.print("SKIP {s}: cannot read input: {}\n", .{ entry.name, err });
            skipped += 1;
            continue;
        };
        defer allocator.free(input);

        var doc = kdl.parse(allocator, input) catch |err| {
            if (is_fail) passed += 1 else {
                std.debug.print("FAIL {s}: parse error: {}\n", .{ entry.name, err });
                failed += 1;
            }
            continue;
        };
        defer doc.deinit();

        if (is_fail) {
            std.debug.print("FAIL {s}: expected parse failure but succeeded\n", .{entry.name});
            failed += 1;
            continue;
        }

        const expected_raw = expected_dir.readFileAlloc(io, entry.name, allocator, .limited(1024 * 1024)) catch {
            passed += 1;
            continue;
        };
        defer allocator.free(expected_raw);

        // Normalize CRLF -> LF in-place for cross-platform comparison
        var exp_len: usize = 0;
        for (expected_raw) |c| if (c != '\r') {
            expected_raw[exp_len] = c;
            exp_len += 1;
        };

        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        output.writer.print("{f}", .{doc}) catch |err| {
            std.debug.print("FAIL {s}: format error: {any}\n", .{ entry.name, err });
            failed += 1;
            continue;
        };

        const got = std.mem.trim(u8, output.written(), "\n\r ");
        const exp = std.mem.trim(u8, expected_raw[0..exp_len], "\n\r ");
        if (std.mem.eql(u8, got, exp)) passed += 1 else {
            std.debug.print("FAIL {s}:\n  expected:\n{s}\n  got:\n{s}\n", .{ entry.name, exp, got });
            failed += 1;
        }
    }

    std.debug.print("\n{} passed, {} failed, {} skipped\n", .{ passed, failed, skipped });
    if (failed > 0) std.process.exit(1);
}
