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
- Struct decoding and encoding, in-place configuration overlays, and optional decode error paths
- Configurable maximum nesting depth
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
const Camera = struct {
    width: ?u16 = null,
    height: ?u16 = null,
};

const Config = struct {
    enabled: ?bool = null,
    camera: ?Camera = null,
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

### In-place decoding and overlays

Use `decodeSliceInto` to apply KDL to an existing struct without copying the
input. Fields absent from the input retain their current values, including fields
of an already initialized optional nested struct. If an optional nested struct is
null, it is initialized from its defaults before decoding its children.

For example, using the `Config` and `Camera` types above:

```zig
var cfg: Config = .{};
try kdl.decodeSliceInto(Config, &cfg, allocator,
    \\enabled #true
    \\camera { width 1920; height 1080 }
);
try kdl.decodeSliceInto(Config, &cfg, allocator, "camera { width 1280 }");

std.debug.assert(cfg.enabled.?);
std.debug.assert(cfg.camera.?.width.? == 1280);
std.debug.assert(cfg.camera.?.height.? == 1080);
```

For an already parsed document, use `decodeNodesInto` to apply a sequence of
sibling nodes, or `decodeNodeInto` to apply a single node. The latter matches the
node's own name against a field of the target struct; it is equivalent to
`decodeNodesInto(T, out, node.asNodes())`, not decoding just its children.

```zig
var doc = try kdl.parse(allocator, "camera { width 640; height 480 }");
defer doc.deinit();

const node = doc.getNode("camera").?;
var cfg: Config = .{};
try kdl.decodeNodeInto(Config, &cfg, node);

var camera: Camera = .{};
try kdl.decodeNodesInto(Camera, &camera, node.children());
std.debug.assert(camera.width.? == 640);
```

In-place decoding is **not transactional**: fields written before an error may
remain changed, including fields of a previously non-null optional struct.
A nested optional struct that was null is reset to null if decoding that
struct fails. A parse error in a slice-based decoder occurs before any
struct fields are decoded.

### Memory ownership

| API family (including `Options` and `Diag` variants) | Source and backing storage |
|---|---|
| `parse`, `parseOptions` | The document borrows the input; keep it alive and unchanged until `doc.deinit()`. |
| `decodeInto` | Returns `Decoded(T)` with a private copy of the input and an owned document. The original input may be freed or changed immediately. Call `decoded.deinit()` when done; any document-backed slices in `decoded.value` become invalid. |
| `decodeSliceInto` | Borrows the input during the call and frees its temporary document before returning. Use only when decoded fields do not retain any document-backed references. |
| `decodeNodeInto`, `decodeNodesInto` | Borrow from the caller's existing document. Keep that document and its backing source alive and unchanged for as long as any decoded fields reference them. |

In particular, do not use `decodeSliceInto` for borrowed `[]const u8` string
fields, or values such as `Value` and `TypedValue` that may contain borrowed
strings, raw float text or type annotations. Keeping the original input alive
is not enough: escaped and multiline strings may live in the temporary
document's decoded-string buffer. Use `decodeInto`, retain the parsed document,
or have custom hooks explicitly copy such data into caller-owned storage.

Custom hooks are responsible for the ownership and cleanup of any storage they
allocate themselves; `Decoded(T).deinit()` only releases the backing document.

### Decode diagnostics

When decoding a configuration, the returned Zig error tells you what went
wrong. Pass a `DecodeDiagnostics` to a `*Diag` variant to find out which node
failed:

```zig
var diag: kdl.DecodeDiagnostics = .{};

if (kdl.decodeIntoDiag(Config, allocator, "camera { width 70000 }", &diag)) |result| {
    var decoded = result;
    defer decoded.deinit();
    // Use decoded.value here.
} else |err| {
    if (kdl.isParseError(err)) {
        std.debug.print("Parse error: {s}\n", .{@errorName(err)});
    } else {
        std.debug.print("{s}: {f}\n", .{ @errorName(err), diag });
    }
    // OutOfRange: camera.width
    std.debug.assert(err == error.OutOfRange);
    std.debug.assert(std.mem.eql(u8, diag.path(), "camera.width"));
    std.debug.assert(std.mem.eql(u8, diag.leaf(), "width"));
}
```

The diagnostic contains a dot-separated path of decoded KDL node names (not
Zig field names). For example, an error in a node named `max-us` inside
`sensor { exposure { ... } }` has path `sensor.exposure.max-us`.

- `diag.path()` returns the recorded path; `diag.leaf()` returns its last
  recorded segment. `diag.format(writer)` writes the path; formatting with
  `{f}` does the same.
- Names are copied into a fixed 256-byte buffer with no extra allocations.
  Diagnostics remain valid after the temporary document (or a failed
  owning decode) has been freed. Returned slices borrow the diagnostic itself;
  copy them if they need to survive its reuse or destruction.
- If the next full segment (including the separator) does not fit, the
  existing prefix is retained and `diag.truncated` is set. In this case
  `leaf()` need not identify the actual failing node.
- Each decode call resets the diagnostic automatically, leaving an empty
  path on success or on a parse failure. Use `diag.reset()` to clear it
  manually. Pass `null` to disable diagnostics.
- Paths are relative to the supplied node sequence. A single-node decode
  includes that node's name, while decoding its children starts at the
  children. Names are not escaped and no sibling indices or source positions
  are recorded. Errors from custom hooks are attributed to the node being
  handled by the hook.

The same diagnostic can be reused for in-place overlays:

```zig
var cfg: Config = .{};
try kdl.decodeSliceIntoDiag(Config, &cfg, allocator, "camera { width 640 }", &diag);
std.debug.assert(diag.path().len == 0);
```

The built-in decode errors are:

| Error | Meaning |
|---|---|
| `error.InvalidField` | An unknown or unsupported field/node, or an unrecognized enum name. |
| `error.WrongValueType` | An incompatible value or node shape (e.g. a scalar field with extra arguments, properties, or child nodes). |
| `error.OutOfRange` | An integer value that cannot be represented by the target integer type. |

Parsing failures (including `error.MaxDepthExceeded` and
`error.OutOfMemory`) are returned directly. Use `kdl.isParseError(err)` to
test whether an error belongs to the `ParseError` error set; it is not a
source-location check or proof of where an error originated. Custom decoding
hooks may also return their own errors, which are propagated unchanged.

### Custom node hooks

If supplied, `Options.decodeNode(comptime T: type, out: *T, node: kdl.Node) !bool`
runs **before** standard field matching (since v0.2.2). Return `true` to handle the node
yourself, `false` to continue with normal field matching (and then
`T.decodeKdlNode` if no standard field matches), or an error to reject it.
This permits intercepting known fields, not just handling unknown nodes.

For example, to replace an optional section instead of merging it:

```zig
const ReplaceCamera = struct {
    pub fn decodeNode(comptime T: type, out: *T, node: kdl.Node) !bool {
        if (T == Config) {
            if (std.mem.eql(u8, node.name(), "camera")) {
                out.camera = null; // Reset, then let normal decoding handle the node.
            }
        }
        return false;
    }
};

var cfg: Config = .{ .camera = .{ .width = 1920, .height = 1080 } };
try kdl.decodeSliceIntoOptions(Config, &cfg, allocator,
    "camera { width 1280 }", ReplaceCamera);
std.debug.assert(cfg.camera.?.width.? == 1280);
std.debug.assert(cfg.camera.?.height == null);
```

### Custom scalar hooks

If you are upgrading from v0.2.3 or earlier, check any custom scalar hooks
that also declare `Options.isScalar(comptime T: type) bool`. With v0.2.4's
table-driven decoder and encoder (for `*std.Io.Writer`), standard scalar
fields such as `u16` and `bool` can bypass `decodeScalar` / `encodeScalar`
when `isScalar(T)` returns false. Previously these hooks were called for
ordinary scalar fields too.

If you intend to override a standard scalar type, either omit `isScalar`
when no custom struct types need to be classified as scalars, or include
that type in `isScalar` and handle it explicitly (return a value from
`decodeScalar` and `true` from `encodeScalar`). A hook for a type declared
custom cannot fall back to the built-in representation.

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

You can also iterate arguments and properties directly:

```zig
var args = node.args();
while (args.next()) |arg| {
    std.debug.print("{f}\n", .{arg});
}

var props = node.props();
while (props.next()) |prop| {
    std.debug.print("{s}={f}\n", .{ prop.name, prop.value });
}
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
| `Nodes` | Iterator over sibling nodes (`roots()`, `children()`, `asNodes()`) |
| `Args` / `Props` | Iterators over positional arguments / effective (deduplicated) properties |
| `Decoded(T)` | Decoded struct plus its owned backing document |
| `DecodeDiagnostics` | Fixed-buffer tracker for the path of a failed decode |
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
pub fn parseOptions(allocator: Allocator, source: []const u8, options: ParseOptions) ParseError!Document
pub fn isParseError(err: anyerror) bool
```

`ParseOptions.max_depth: ?usize = null` limits nested children blocks.
Top-level nodes are at depth 0: a limit of 0 permits no children blocks,
a limit of 1 permits one level, and `null` means no limit (the default).
Slashdashed blocks count toward the same limit. Exceeding it returns
`error.MaxDepthExceeded`.

```zig
var doc = try kdl.parseOptions(allocator, "camera { width 1920 }", .{ .max_depth = 1 });
defer doc.deinit();
```

For the source-based `decodeIntoOptions` and `decodeSliceIntoOptions` APIs
(including their `Diag` variants), declare the limit on your options type:

```zig
const Limited = struct {
    pub const max_depth: ?usize = 1;
};

var diag: kdl.DecodeDiagnostics = .{};
var decoded = try kdl.decodeIntoOptionsDiag(Config, allocator,
    "camera { width 1920 }", Limited, &diag);
defer decoded.deinit();
```

The node/iterator-based decoders operate on an already parsed document and do
not reapply this parsing limit.

### Struct Decoding / Encoding

Each decode API has four forms. The `Options` variants append a
`comptime Options: type` argument, and the `Diag` variants append a
`diag: ?*DecodeDiagnostics` argument (after `Options` when both are present).

| Base API and arguments | Options variant | Diagnostics variant | Options + diagnostics |
|---|---|---|---|
| `decodeInto(T, allocator, source)` | `decodeIntoOptions` | `decodeIntoDiag` | `decodeIntoOptionsDiag` |
| `decodeSliceInto(T, out, allocator, source)` | `decodeSliceIntoOptions` | `decodeSliceIntoDiag` | `decodeSliceIntoOptionsDiag` |
| `decodeNodeInto(T, out, node)` | `decodeNodeIntoOptions` | `decodeNodeIntoDiag` | `decodeNodeIntoOptionsDiag` |
| `decodeNodesInto(T, out, nodes)` | `decodeNodesIntoOptions` | `decodeNodesIntoDiag` | `decodeNodesIntoOptionsDiag` |

`T` is the target struct type. The owning `decodeInto` family returns
`!Decoded(T)` and starts from `T{}`. The other families return an error union with
a `void` payload and write into an initialized `out: *T`.
See [memory ownership](#memory-ownership) and [decode diagnostics](#decode-diagnostics)
for lifetime and error details.

```zig
pub fn encodeFrom(writer: anytype, value: anytype) !void
pub fn encodeFromOptions(writer: anytype, value: anytype, comptime Options: type) !void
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
pub fn args(self: Node) Args
pub fn getArg(self: Node, index: usize) ?TypedValue
pub fn propCount(self: Node) usize
pub fn props(self: Node) Props
pub fn getPropAt(self: Node, index: usize) Property
pub fn getProp(self: Node, name: []const u8) ?TypedValue  // Duplicates resolved: rightmost wins
pub fn hasChildren(self: Node) bool
pub fn children(self: Node) Nodes
pub fn asNodes(self: Node) Nodes
pub fn getChild(self: Node, name: []const u8) ?Node
```

`hasChildren()` checks whether any child nodes remain after slashdash handling
(an empty children block has no children). `asNodes()` returns a single-element
iterator over the node itself, not its children.

### Iterators

```zig
// Nodes
pub fn next(self: *Nodes) ?Node
pub fn find(self: Nodes, name: []const u8) ?Node
pub fn count(self: Nodes) usize
pub fn isEmpty(self: Nodes) bool

// Args
pub fn next(self: *Args) ?TypedValue
pub fn count(self: Args) usize
pub fn isEmpty(self: Args) bool

// Props
pub fn next(self: *Props) ?Property
pub fn find(self: Props, key: []const u8) ?TypedValue
pub fn count(self: Props) usize
pub fn isEmpty(self: Props) bool
```

`count()`, `isEmpty()` and `find()` (where available) inspect the remaining
elements without advancing the iterator. `Props` only yields effective
properties (rightmost wins for duplicates). All iterators borrow from the
document.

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

Recent releases also improve compilation cost (see [CHANGELOG.md](CHANGELOG.md)):

- v0.2.3 reduced generated LLVM IR for the parser and formatter's recursive
  node functions by ~11.7x and ~19.3x, respectively, with no observed change
  in parse or format throughput.
- v0.2.4 replaces unrolled struct decode/encode code with static field
  descriptor tables and runtime loops. Default decoding uses binary search
  for structs with at least eight eligible fields when names can be uniquely
  sorted; custom name matchers use linear search. Release benchmarks report
  ~13.9x smaller decode + encode LLVM IR and ~26% less `ReleaseFast`
  compilation time for large configs (~185 fields).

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
