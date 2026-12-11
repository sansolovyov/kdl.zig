# Changelog

## v0.2.4 - 2026-12-11

### Added

- `DecodeDiagnostics` (zero-allocation fixed-buffer error path tracker with `path()`, `leaf()`, `reset()`, `format()`) and `*Diag` variants of all decode functions (`decodeIntoDiag`, `decodeIntoOptionsDiag`, `decodeSliceIntoDiag`, `decodeSliceIntoOptionsDiag`, `decodeNodeIntoDiag`, `decodeNodeIntoOptionsDiag`, `decodeNodesIntoDiag`, `decodeNodesIntoOptionsDiag`).

### Changed

- Replaced code-unrolled `inline for` in struct decoding and encoding with static `.rodata` field descriptor tables and non-generic runtime loops (with comptime-sorted binary search for decoding structs of 8+ fields), reducing `decode + encode` LLVM IR by ~13.9x (O(1) per field) and cutting `ReleaseFast` compile time on large configs (~185 fields) by ~26% while preserving the existing public API.

## v0.2.3 - 2026-12-10

### Changed

- Reduced LLVM IR size and compile time by splitting cold paths (`parseType`, `readHashToken`, `scanWordUtf8`) and removing cascading `inline fn` expansions in `Reader.parseNode` (~11.7x smaller IR) and `Tape.writeNode` (~19.3x smaller IR), while keeping parse and format throughput unchanged.

## v0.2.2 - 2026-12-10

### Added

- `parseOptions(allocator, source, .{ .max_depth = ... })` and `error.MaxDepthExceeded` (also supported via `Options.max_depth` in `decodeIntoOptions` / `decodeSliceIntoOptions`), covering both regular blocks and `/-` slashdash blocks.
- `decodeSliceInto` / `decodeSliceIntoOptions` for in-place decoding/overlaying into an existing `*T` without copying the source buffer.
- `decodeNodeInto` / `decodeNodeIntoOptions`, `Node.asNodes()`, `Node.hasChildren()`, `Nodes.isEmpty()`, `Node.args()` (`Args`), `Node.props()` (`Props`), and `isParseError(err)`.

### Changed

- `Options.decodeNode` is now called before standard struct field matching (returning `false` falls through to field matching and `T.decodeKdlNode`, allowing pre-hooks and field rejections).
- Decoding an optional nested struct preserves its existing fields (`out.* orelse .{}`) instead of resetting them on overlay.

## v0.2.1 - 2026-12-10

### Fixed

- Fixed 32-bit compilation (`arm-linux-musleabihf`, `wasm32-freestanding`, etc.) by casting `v.payload` to `usize` when indexing `Tape.bigs`.
- Fixed decoding optional custom scalar structs (and optional `TypedValue`) in `decodeIntoOptions` without requiring default field values.

## v0.2.0 - 2026-12-10

- Parsing is 3.8–4.4x faster, formatting 3.4–3.8x faster and peak memory 4.8–5.3x lower on the 16–21 MB HTML-standard benchmarks; parsing a small config is ~4x faster.
- The library is a single file again: `src/kdl.zig` can be copied into a project as-is.

### Breaking

- Requires Zig 0.17.0.
- `Document` is a flat preorder tape (`doc.tape`). `Node` is a lightweight handle with `name()`, `typeAnnotation()`, `getArg`, `argCount`, `getProp`, `getPropAt`, `propCount`, `children()` and `getChild`; the `name`, `arguments`, `properties` and `children` fields and `Node.getChildren` are gone.
- `Document.getNode` and `Node.getChild` return `?Node` instead of `?*const Node`. Iterate children and top-level nodes with the new `Nodes` iterator (`doc.roots()`, `node.children()`: `next`, `find`, `count`).
- Duplicate properties are removed at parse time (rightmost wins), so `getPropAt`/`propCount` only see the effective properties.
- `format` methods and `writeString` take a `*std.Io.Writer`.
- `Tokenizer`, `Token` and `Parser` are no longer exported.
- Inputs of 2 GiB or more fail with `error.InputTooLarge`.

### Added

- Struct decoding and encoding: `decodeInto`, `decodeIntoOptions`, `decodeNodesInto`, `decodeNodesIntoOptions`, `encodeFrom`, `encodeFromOptions`, `nodeScalar`, `nodeString`, `nodeBool` and `nodeInt`, with kebab-case field names, optionals, enums, nested structs and custom scalar/node hooks.
- Low-level tape records `RawNode`, `RawValue`, `RawProp` and `Str` for zero-copy traversal.

### Fixed

- Disallowed code points (control characters, bidi marks, a non-leading BOM) are rejected inside strings and comments too, not only between tokens.
- `writeString` and the formatter quote strings containing Unicode whitespace and escape `U+0085`, `U+2028`, `U+2029`, bidi marks and BOM, so formatted output always parses back.
- `encodeFrom` writes `#inf`, `#-inf` and `#nan`, and keeps the decimal point for whole-number floats (`1.0`).

## v0.1.0 - 2026-05-28

- Initial release: KDL v2 parser and formatter passing the official test suite.
