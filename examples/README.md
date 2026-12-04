# z-regex Examples

Practical examples demonstrating both the convenience facade and the zero-allocation host API of `z-regex` (Zig 0.17+).

## Building and running

All examples are wired into `build.zig` so they stay verified against the current library API:

```sh
zig build examples
./zig-out/bin/basic_usage
./zig-out/bin/capture_groups
./zig-out/bin/find_all
./zig-out/bin/validation
./zig-out/bin/zero_alloc_host
```

## Available Examples

### 1. `basic_usage.zig`
- Compiling patterns (`Regex.compile`)
- Full-input checks (`test_`) vs substring search (`find`)
- Anchors (`^`, `$`), metacharacters and one-shot convenience helpers

### 2. `capture_groups.zig`
- Numbered and nested capturing groups
- Extracting optional and structured captures via `MatchResult.getCapture`

### 3. `find_all.zig`
- Finding every match in an input (`Regex.findAll`, `zregex.findAll`)
- Alternation and empty-result handling

### 4. `validation.zig`
- Exact format validation with anchors and quantifiers
- Batch validation by compiling once and reusing the `Regex`

### 5. `zero_alloc_host.zig`
Recommended pattern for JS engines, scanners and latency-sensitive callers:
- `Regex.compileWithOptions` (e.g. `.unicode = true`) + `ExecLimits`
- Reusable `Scratch` (zero allocations once warm) and caller-owned `MatchSlots`
- `Regex.iterator` over WTF-8 bytes
- `Regex.execAt` + `Regex.advanceIndex` loop over UTF-16 code units (`Subject`)

## Notes

- Use `std.heap.DebugAllocator(.{}).init` (Zig 0.17) during development to catch leaks.
- Always call `deinit()` on compiled `Regex`, `Scratch` and `MatchResult` values.
- `MatchResult` slices borrow from the original input buffer, so keep the input alive while inspecting matches.
- See [docs/API.md](../docs/API.md) for the stable API contract (Zig and `include/zregex.h`) and [docs/LIMITATIONS.md](../docs/LIMITATIONS.md) for supported ECMA-262 features.
