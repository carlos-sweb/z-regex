//! Tier 0 (docs/REGEX_TIERS_PLAN.md): the linear-time VM for regular
//! patterns without Unicode data (F4a). It may import only `ir` (it reads
//! the HIR, and of a CharSet node only `set`), `utils` and `subject` (the
//! input it runs over): never `unicode`, the front end or `tier2`
//! (build.zig's layer table, checked by `zig build check-layers`).

const ir = @import("ir");

/// What T0 consumes: the HIR.
pub const hir = ir.hir;
pub const program = @import("program.zig");
pub const compile_mod = @import("compile.zig");
pub const pikevm = @import("pikevm.zig");
pub const pikevm_tagged = @import("pikevm_tagged.zig");
pub const prefilter = @import("prefilter.zig");
pub const shiftand = @import("shiftand.zig");
pub const teddy = @import("teddy.zig");
pub const string_trie = @import("string_trie.zig");
pub const dfa = @import("dfa.zig");
pub const onepass = @import("onepass.zig");
pub const bounded_bt = @import("bounded_bt.zig");

pub const Program = program.Program;
pub const Ineligible = compile_mod.Ineligible;
pub const check = compile_mod.check;
pub const compile = compile_mod.compile;
pub const compileWith = compile_mod.compileWith;
pub const compileAccepted = compile_mod.compileAccepted;
pub const VmScratch = pikevm.VmScratch;
pub const exec = pikevm.exec;
pub const execTagged = pikevm_tagged.execTagged;
pub const execCaptures = pikevm_tagged.execCaptures;
pub const existsAnchoredMatch = pikevm.existsAnchoredMatch;

test {
    _ = program;
    _ = compile_mod;
    _ = pikevm;
    _ = pikevm_tagged;
    _ = prefilter;
    _ = shiftand;
    _ = teddy;
    _ = string_trie;
    _ = dfa;
    _ = onepass;
    _ = bounded_bt;
}
