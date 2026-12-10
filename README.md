# kdl.zig

A [KDL Document Language](https://kdl.dev) v2 parser written in Zig.

## Features

- Full KDL v2 syntax support including:
  - Strings (quoted, raw, multiline)
  - Numbers (decimal, hex, octal, binary, scientific notation)
  - Booleans (`#true`, `#false`), null (`#null`), and special floats (`#inf`, `#-inf`, `#nan`)
  - Type annotations
  - Node children blocks
  - Comments (line, block, slashdash)
  - Line continuations
- Flat preorder tape: one up-front allocation, ~2x the input size in memory
- Zero dependencies beyond Zig standard library

## Status

**Production Ready** - Passes all 338 official KDL v2 test cases.

## Installation

Requires Zig 0.17.0 or newer.

Add as a Zig dependency in your `build.zig.zon`:

```zig
.dependencies = .{
    .kdl = .{
        .url = "https://github.com/user/kdl.zig/archive/refs/heads/main.tar.gz",
        // .hash = "...",
    },
},
```

Or just copy `src/kdl.zig` into your project.

## Quick Start

```zig
const std = @import("std");
const kdl = @import("kdl");

pub fn main() !void {
    const source =
        \\name "Alice"
        \\age 30
        \\active #true
    ;

    var doc = try kdl.parse(std.heap.page_allocator, source);
    defer doc.deinit();

    // Access nodes
    if (doc.getNode("name")) |node| {
        std.debug.print("Name: {s}\n", .{node.getArg(0).?.value.asString().?});
    }
}
```

## Struct decoding / encoding

For config-shaped KDL, `decodeInto` maps kebab-case node names to snake_case
struct fields, rejects unknown fields, and supports nested structs and optional
fields. It returns a decoded value plus owned backing storage for borrowed
string slices; call `deinit` when done. `encodeFrom` writes the same shape back
out.

```zig
const Config = struct {
    enabled: ?bool = null,
    camera: ?struct {
        width: ?u16 = null,
        height: ?u16 = null,
    } = null,
};

var decoded = try kdl.decodeInto(Config, allocator,
    \\enabled #true
    \\camera {
    \\    width 1920
    \\    height 1080
    \\}
);
defer decoded.deinit();

var output: std.Io.Writer.Allocating = .init(allocator);
defer output.deinit();
try kdl.encodeFrom(&output.writer, decoded.value);
```

Use `decodeIntoOptions` / `encodeFromOptions` to provide custom scalar parsing,
custom field-name matching, or indentation.

## Examples

### Parsing a Configuration File

```zig
const source =
    \\// Database configuration
    \\database {
    \\    host "localhost"
    \\    port 5432
    \\    name "myapp"
    \\    pool-size 10
    \\    ssl #true
    \\}
    \\
    \\server {
    \\    host "0.0.0.0"
    \\    port 8080
    \\    workers 4
    \\}
;

var doc = try kdl.parse(allocator, source);
defer doc.deinit();

// Access database config
const db = doc.getNode("database").?;
var it = db.children();
while (it.next()) |child| {
    std.debug.print("{s}: ", .{child.name()});
    if (child.getArg(0)) |arg| {
        // Print the first argument
        switch (arg.value) {
            .string => |s| std.debug.print("{s}\n", .{s}),
            .integer => |i| std.debug.print("{d}\n", .{i}),
            .boolean => |b| std.debug.print("{}\n", .{b}),
            else => std.debug.print("...\n", .{}),
        }
    }
}
```

### Working with Arguments and Properties

```zig
const source =
    \\node "arg1" "arg2" key="value" count=42
;

var doc = try kdl.parse(allocator, source);
defer doc.deinit();

const node = doc.getNode("node").?;

// Access arguments by index
const arg0 = node.getArg(0).?.value.asString().?;  // "arg1"
const arg1 = node.getArg(1).?.value.asString().?;  // "arg2"

// Access properties by name
const key = node.getProp("key").?.value.asString().?;  // "value"
const count = node.getProp("count").?.value.asInt().?; // 42
```

### Type Annotations

```zig
const source =
    \\node (u8)255 (date)"2024-01-15"
    \\(important)warning "Check this!"
;

var doc = try kdl.parse(allocator, source);
defer doc.deinit();

// Access type annotations on values
const val = doc.getNode("node").?.getArg(0).?;
std.debug.print("Type: {s}, Value: {d}\n", .{
    val.type_annotation.?,  // "u8"
    val.value.asInt().?,    // 255
});

// Access type annotations on nodes
const warning = doc.getNode("warning").?;
std.debug.print("Node type: {s}\n", .{warning.typeAnnotation().?}); // "important"
```

### Nested Children

```zig
const source =
    \\package {
    \\    name "my-app"
    \\    version "1.0.0"
    \\    
    \\    dependencies {
    \\        library "std" version="0.11.0"
    \\        library "json" version="1.2.3"
    \\    }
    \\    
    \\    scripts {
    \\        build "zig build"
    \\        test "zig build test"
    \\    }
    \\}
;

var doc = try kdl.parse(allocator, source);
defer doc.deinit();

const pkg = doc.getNode("package").?;

// Get nested children
if (pkg.getChild("dependencies")) |deps| {
    var libs = deps.children();
    while (libs.next()) |lib| {
        const name = lib.getArg(0).?.value.asString().?;
        const version = lib.getProp("version").?.value.asString().?;
        std.debug.print("  {s}: {s}\n", .{name, version});
    }
}
```

### Different Number Formats

```zig
const source =
    \\numbers {
    \\    decimal 1_000_000
    \\    hex 0xDEAD_BEEF
    \\    octal 0o755
    \\    binary 0b1010_1010
    \\    float 3.14159
    \\    scientific 6.022e23
    \\    negative -42
    \\}
;

var doc = try kdl.parse(allocator, source);
defer doc.deinit();

const numbers = doc.getNode("numbers").?;
var nums = numbers.children();
while (nums.next()) |child| {
    const val = child.getArg(0).?.value;
    switch (val) {
        .integer => |i| std.debug.print("{s}: {d}\n", .{child.name(), i}),
        .float => |f| std.debug.print("{s}: {d}\n", .{child.name(), f.value}),
        else => {},
    }
}
```

### Raw and Multiline Strings

```zig
const source =
    \\// Raw strings don't process escapes
    \\path #"C:\Users\name"#
    \\regex #"\d+\.\d+"#
    \\
    \\// Multiline strings
    \\description """
    \\    This is a multiline string.
    \\    Leading whitespace is dedented.
    \\    """
    \\
    \\// Multiline raw strings
    \\code #"""
    \\    fn main() {
    \\        println!("Hello!");
    \\    }
    \\    """#
;

var doc = try kdl.parse(allocator, source);
defer doc.deinit();

const path = doc.getNode("path").?.getArg(0).?.value.asString().?;
// path = "C:\Users\name" (backslash preserved)

const desc = doc.getNode("description").?.getArg(0).?.value.asString().?;
// desc = "This is a multiline string.\nLeading whitespace is dedented."
```

### Output Formatting

```zig
var doc = try kdl.parse(allocator, source);
defer doc.deinit();

// Format document back to KDL
var output: std.Io.Writer.Allocating = .init(allocator);
defer output.deinit();
try output.writer.print("{f}", .{doc});
std.debug.print("{s}\n", .{output.written()});
```

## API Reference

### Types

| Type | Description |
|------|-------------|
| `Document` | Owns the parsed document; `doc.tape` is the flat preorder `Tape` (`nodes`, `args`, `props`, decoded `strs`) |
| `Node` | Lightweight handle (`tape` + `index`) to a node |
| `Nodes` | Iterator over sibling nodes (`roots()`, `children()`) |
| `TypedValue` | A value with optional type annotation (decoded view) |
| `Value` | Union of string, integer (i128), float, boolean, or null (decoded view) |
| `Property` | A name-value pair (decoded view) |
| `RawNode` / `RawValue` / `RawProp` / `Str` | Low-level 32/16/24/8-byte tape records |

Nodes are stored in preorder: a node's children are `nodes[index + 1 .. end]` and its
next sibling is at `end`. Slashdashed content is dropped by truncating the tape, and
duplicate properties are removed at parse time (rightmost wins). `Node` handles point
at the heap-allocated tape, so the `Document` may be moved freely; handles stay valid until `deinit()`.

### Parsing

```zig
pub fn parse(allocator: Allocator, source: []const u8) ParseError!Document
```

### Document Methods

```zig
pub fn deinit(self: *Document) void
pub fn roots(self: *const Document) Nodes
pub fn getNode(self: *const Document, name: []const u8) ?Node
pub fn format(self: Document, writer: *std.Io.Writer) std.Io.Writer.Error!void
```

### Node Methods

```zig
pub fn name(self: Node) []const u8
pub fn typeAnnotation(self: Node) ?[]const u8
pub fn argCount(self: Node) usize
pub fn getArg(self: Node, index: usize) ?TypedValue
pub fn propCount(self: Node) usize
pub fn getPropAt(self: Node, index: usize) Property
pub fn getProp(self: Node, name: []const u8) ?TypedValue  // Duplicates resolved: rightmost wins
pub fn children(self: Node) Nodes
pub fn getChild(self: Node, name: []const u8) ?Node

// Nodes iterator
pub fn next(self: *Nodes) ?Node
pub fn find(self: Nodes, name: []const u8) ?Node
pub fn count(self: Nodes) usize
```

### Value Methods

```zig
pub fn asString(self: Value) ?[]const u8
pub fn asInt(self: Value) ?i64      // Returns null if out of i64 range
pub fn asInt128(self: Value) ?i128
pub fn asFloat(self: Value) ?f64
pub fn asBool(self: Value) ?bool
pub fn isNull(self: Value) bool
```

## Performance

Parsing builds a flat preorder tape with a single up-front allocation. Identifiers, raw
strings and quoted strings without escapes are stored as offsets into the source
(zero-copy), so **the source string must outlive the Document** (`decodeInto` keeps its
own copy). Escaped and multiline strings are decoded into one shared buffer.

Measured with `-OReleaseFast` on Apple Silicon against the pre-tape implementation:

| Input | parse | format | peak memory |
|-------|-------|--------|-------------|
| `html-standard.kdl` (21 MB) | 104 → 27 ms | 77 → 23 ms | 199 → 41 MB |
| `html-standard-compact.kdl` (16 MB) | 91 → 20 ms | 57 → 15 ms | 167 → 32 MB |
| 449-byte config | 3.2 → 0.78 µs | — | — |

## Building

The Zig version is pinned in `mise.toml`. With [mise](https://mise.jdx.dev):

```bash
mise trust
mise install
mise exec -- make test
```

Or with Zig 0.17.0 on your PATH:

```bash
# Run unit tests
zig build test

# Run official KDL v2 test suite (338 tests)
zig build test-suite
```

## License

MIT
