# z-regex

An ECMA-262 regular expression engine in Zig, independent of the JavaScript engine that uses it.

[Benchmark results](https://carlos-sweb.github.io/z-regex/) against V8, the Rust `regex` crate, and PCRE2.

[![Zig 0.17+](https://img.shields.io/badge/zig-0.17%2B-orange)](https://ziglang.org/)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Test262 RegExp](https://img.shields.io/badge/test262%20RegExp-100%25%20(1878%2F1878)-brightgreen)](docs/API.md)

## What it is

- **Full ECMA-262 regular expressions** (including Annex B, Unicode `u`/`v` sets and properties of strings, ES2025 RegExp modifiers `(?ims-ims:...)`, and bidirectional lookbehind with captures, backreferences, and nested lookarounds).
- **Engine-agnostic host primitives:** does not implement the JS `RegExp` object or depend on any JS runtime/GC. Exposes `Regex.execAt` (zero-allocation search into caller-owned `MatchSlots`), `Regex.advanceIndex` (for empty matches), reusable per-thread `Scratch`, and WTF-8 / UTF-16 `Subject`s.
- **Zig convenience facade:** `find`, `findAt`, `findFrom`, `findAll`, `test_`, `matchFull`, `replace`, `replaceAll`, and `Regex.iterator`.
- **Stable C ABI (`include/zregex.h`):** 40 exported `zregex_*` symbols (`zig build`), verified in strict C11 via `zig build test-c-header`.

## Execution model

Every pattern is compiled once to a unified HIR and automatically routed at compile time to the fastest sound executor:

| Feature | Executor | Notes |
|---|---|---|
| Literals, quantifiers, classes, anchors, `\b`/`\B`, alternation, groups | **T0** | Linear time (`O(n·m)`, ReDoS-free): SIMD literal / class-run / Shift-And / Teddy / StringTrie fast paths, compile-time forward & reverse DFA, OnePass DFA + BoundedBt, Pike VM (plain & tagged) |
| Unicode `u`, `\p{…}` / `\P{…}`, Unicode case folding (`i`), `v` sets & properties of strings | **T0** | Runs in code-point mode on T0's fast paths, DFA, and VMs (`iv` cases where `MaybeSimpleCaseFolding` differs from `iu` return `error.UnsupportedFeature`) |
| ES2025 RegExp modifiers `(?ims-ims:...)` | **T0 / T2** | Supported across T0 (DFA, PikeVM, OnePass), T2 interpreter, and T2 native JIT |
| Backreferences, lookahead, lookbehind (fixed, variable, captures, backrefs, nested lookarounds, `u`/`v`) | **T2** | Explicit-stack backtracker + native JIT (`x86_64`, `aarch64`, `riscv64`), bounded by configurable `ExecLimits` |

## Quick start

Requires **Zig 0.17.0+**. Add the dependency:

```sh
zig fetch --save https://github.com/carlos-sweb/z-regex/archive/refs/tags/v0.9.7.tar.gz
```

In `build.zig`:

```zig
const zregex = b.dependency("zregex", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zregex", zregex.module("zregex"));
```

### Convenience facade

```zig
const std = @import("std");
const zregex = @import("zregex");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const re = try zregex.Regex.compile(allocator, "(\\d{3})-(\\d{4})");
    defer re.deinit();

    const text = "Call 555-1234 or 555-9876";
    if (try re.find(text)) |match| {
        defer match.deinit();
        std.debug.print("match: {s}\n", .{match.group(text)}); // 555-1234
        std.debug.print("group 1: {s}\n", .{match.getCapture(1, text).?}); // 555
    }
}
```

### Zero-allocation host API (`execAt` + `Scratch` + `Subject`)

```zig
const std = @import("std");
const zregex = @import("zregex");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}).init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const re = try zregex.Regex.compile(allocator, "(\\d{3})-(\\d{4})");
    defer re.deinit();

    // One Scratch per thread, reused across calls: 0 allocations once warm.
    var scratch = zregex.Scratch.init(allocator);
    defer scratch.deinit();

    // slots[2g], slots[2g + 1]: start and end of group g (group 0 = full match).
    var buf: [6]?usize = undefined;
    var out: zregex.MatchSlots = .{ .slots = buf[0..re.slotCount()] };

    const subject: zregex.Subject = .{ .wtf8 = "Call 555-1234 or 555-9876" };
    var index: usize = 0;
    while (try re.execAt(subject, index, &scratch, &out, .{})) {
        const start = buf[0].?;
        const end = buf[1].?;
        std.debug.print("[{d}, {d}) group 2 at [{d}, {d})\n", .{ start, end, buf[4].?, buf[5].? });
        index = if (end == start) re.advanceIndex(subject, end) else end;
    }

    // Same compiled regex on a UTF-16 subject (indices are UTF-16 code units):
    const units = std.unicode.utf8ToUtf16LeStringLiteral("tel 555-1234");
    if (try re.execAt(.{ .utf16 = units }, 0, &scratch, &out, .{})) {
        std.debug.print("utf16: [{d}, {d})\n", .{ buf[0].?, buf[1].? });
    }
}
```

### Allocation-free iterator & flags / execution budgets

```zig
const re = try zregex.Regex.compileWithOptions(allocator, "^hello$", .{
    .case_insensitive = true,
    .multiline = true,
});
defer re.deinit();

var scratch = zregex.Scratch.init(allocator);
defer scratch.deinit();
var buf: [2]?usize = undefined;
var out: zregex.MatchSlots = .{ .slots = buf[0..re.slotCount()] };

const limits: zregex.ExecLimits = .{
    .max_steps = 100_000,
    .max_backtrack_stack_bytes = 1 << 20,
};
var it = re.iterator(.{ .wtf8 = "say\nHELLO" }, &scratch, &out, limits);
while (try it.next()) |m| {
    std.debug.print("[{d}, {d})\n", .{ m.start, m.end });
}
```

More runnable examples live in [examples/README.md](examples/README.md) (`zig build examples`).

## Tier 2 native JIT

The Tier 2 backtracker JIT is **enabled by default** (`-Djit=true`) on:

- **`x86_64`**: Linux, macOS, Windows
- **`aarch64`**: Linux, macOS (Apple Silicon), Windows
- **`riscv64`**: Linux

On any other target (such as `wasm32` or BSDs), JIT emission compiles out automatically and Tier 2 runs on the portable bytecode interpreter with identical semantics. To opt out explicitly, pass `-Djit=false` on the CLI or `.jit = false` to `b.dependency("zregex", ...)`.

## Building and testing

```sh
zig build                  # shared library + zig-out/include/zregex.h
zig build test             # unit, integration, C header, and bytecode snapshot tests
zig build test -Djit=false # verify interpreter-only build without native JIT
zig build check-layers     # enforce module layering boundaries
zig build examples         # build all example binaries
zig build bench            # performance baseline (ReleaseFast)
```

Cross-engine benchmarks: see [bench/README.md](bench/README.md) and [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

## Documentation

- [docs/API.md](docs/API.md) — Stable Zig & C API contract, error codes, and execution limits
- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — Compilation pipeline, module layers, executors, and JIT
- [docs/BENCHMARKS.md](docs/BENCHMARKS.md) — Cross-engine benchmark methodology and results
- [CONTRIBUTING.md](CONTRIBUTING.md) — Development workflow and contribution guidelines

## License

MIT — see [LICENSE](LICENSE).
