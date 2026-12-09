# Contributing to z-regex

Thank you for contributing to `z-regex`.

## Prerequisites

- **Zig 0.17.0+** ([ziglang.org](https://ziglang.org/download/))
- **Git**

## Setup

```sh
git clone https://github.com/carlos-sweb/z-regex.git
cd z-regex
zig version          # 0.17.0+
zig build test
zig build check-layers
```

## Development workflow

1. **Keep module boundaries intact:** `build.zig` defines the allowed import graph (`tier0` must never import `unicode` or `frontend`). Verify with `zig build check-layers`.
2. **Respect the API contract:** see [docs/API.md](docs/API.md). Public root declarations, `RegexError`, `ExecError`, and `include/zregex.h` are verified by `zig build test`.
3. **Format code** before committing:
   ```sh
   zig fmt --check src/ tests/ tools/ examples/ bench/
   ```
4. **Verify both JIT and interpreter paths** when touching Tier 2:
   ```sh
   zig build test
   zig build test -Djit=false
   ```
5. **Test UTF-8/WTF-8 and UTF-16** and both T0/T2 routing when changing matching semantics. Behavior changes are judged against ECMA-262, Test262, and V8 (`zig build differential-v8`).

## Reporting bugs

Include:
- Zig version and OS/architecture
- Pattern, flags, input, expected result, and actual result
- Minimal Zig reproduction:

```zig
const std = @import("std");
const zregex = @import("zregex");

test "minimal repro" {
    const a = std.testing.allocator;
    const re = try zregex.Regex.compileWithOptions(a, "café", .{
        .case_insensitive = true,
        .unicode = true,
    });
    defer re.deinit();

    const m = (try re.find("CAFÉ")).?;
    defer m.deinit();
    try std.testing.expectEqualStrings("CAFÉ", m.group("CAFÉ"));
}
```

## Benchmarks

If your change affects hot paths, run the baseline before and after:

```sh
zig build bench
```

For cross-engine comparisons (V8, Rust `regex`, PCRE2), see [bench/README.md](bench/README.md).
