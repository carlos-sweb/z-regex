//! Self-contained native JIT infrastructure for z-regex (leaf layer).
//!
//! Owns portable W^X executable code memory (`code_memory.zig`), machine code
//! assemblers for x86-64 (`x64_asm.zig`), AArch64 (`a64_asm.zig`), and RISC-V 64
//! (`rv64_asm.zig`), plus the portable `Masm` macro-assembler (`masm.zig`).
//! Depends only on `build_options` and `std` so any execution tier can consume
//! it without violating `check-layers`.

const builtin = @import("builtin");
const build_options = @import("build_options");

pub const code_memory = @import("code_memory.zig");
pub const x64_asm = @import("x64_asm.zig");
pub const a64_asm = @import("a64_asm.zig");
pub const rv64_asm = @import("rv64_asm.zig");
pub const masm = @import("masm.zig");

pub const Backend = masm.Backend;
pub const host_backend = masm.host_backend;
pub const Masm = masm.Masm;
pub const MasmFor = masm.MasmFor;

pub const is_supported_target: bool = switch (builtin.cpu.arch) {
    .x86_64 => switch (builtin.os.tag) {
        .linux, .macos, .windows => true,
        else => false,
    },
    .aarch64 => switch (builtin.os.tag) {
        .linux, .macos, .windows => true,
        else => false,
    },
    .riscv64 => builtin.os.tag == .linux,
    else => false,
};

/// Compile-time switch: true when `-Djit=true` and the target supports
/// native execution (`x86_64`, `aarch64`, or `riscv64`). False compiles all
/// JIT emission out cleanly.
pub const enabled: bool = build_options.enable_jit and is_supported_target;

test {
    _ = code_memory;
    _ = x64_asm;
    _ = a64_asm;
    _ = rv64_asm;
    _ = masm;
}
