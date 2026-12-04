//! T0's linear-time Bounded Backtracker for capture extraction (Block 1 / B3).
//!
//! Used as pass 2 of `pikevm_tagged.execCaptures` for T0/T1 programs with
//! capture groups that are NOT one-pass (e.g. `(Mr|Mrs|Miss)\.? ([A-Z][a-z]+)`
//! or `(a+)(a+)`), whenever the match span `[s, e]` fits within the visited
//! bitset budget (`max_visited_bytes`).
//!
//! **Strict linearity.** A 1-bit `visited[(pos - s) * ninsts + pc]` table
//! guarantees every `(pc, pos)` pair is explored at most once. Because T0
//! programs have no backreferences or lookarounds, whether `(pc, pos)` can
//! reach `(.match, e)` depends solely on `(pc, pos)`. Exploring `split.x`
//! before `split.y` on an explicit heap stack guarantees the first path
//! reaching `(.match, e)` has exact ECMA-262 leftmost-first capture values,
//! in `O((e - s + 1) * prog.insts.len)` time — zero `@memcpy` of slot rows
//! and zero native stack recursion.

const std = @import("std");
const Allocator = std.mem.Allocator;
const subject_mod = @import("subject");
const Mode = subject_mod.Mode;
const program = @import("program.zig");
const Program = program.Program;
const pikevm = @import("pikevm.zig");
const VmScratch = pikevm.VmScratch;

/// Maximum visited bitset size (256 KiB = 2,097,152 `(pos, pc)` states).
/// Spans above this cap fall back transparently to `pikevm_tagged.execTagged`.
pub const max_visited_bytes: usize = 256 * 1024;
pub const max_visited_bits: usize = max_visited_bytes * 8;

const inline_slots = 32;
const none: usize = std.math.maxInt(usize);

/// Explicit stack frame: either a pending lower-priority split branch or a
/// capture-slot restore entry undone on backtracking.
pub const BtFrame = union(enum) {
    alt: struct { pc: u32, pos: usize },
    restore: struct { slot: u32, old: usize },
};

/// Whether the match span `[s, e]` of `prog` fits inside the bounded bitset.
pub inline fn fits(prog: *const Program, s: usize, e: usize) bool {
    const span = (e - s) +| 1;
    return span *| prog.insts.len <= max_visited_bits;
}

/// Fill `slots[0..prog.nslots]` for the leftmost-first match anchored at `s`
/// and ending at `e`, using `scratch`'s reusable bitset and frame stack.
/// Caller must verify `fits(prog, s, e)` and `slots.len >= prog.nslots`.
pub fn exec(prog: *const Program, comptime Unit: type, input: []const Unit, mode: Mode, s: usize, e: usize, scratch: *VmScratch, slots: []?usize) Allocator.Error!bool {
    const ninsts = prog.insts.len;
    const ns = prog.nslots;
    const bits: usize = ((e - s) + 1) * ninsts;
    const words: usize = (bits + 63) / 64;
    try scratch.ensureBoundedBt(words, if (ns > inline_slots) ns else 0);

    const visited = scratch.bt_visited[0..words];
    @memset(visited, 0);
    scratch.bt_stack.clearRetainingCapacity();

    var stack_curr: [inline_slots]usize = undefined;
    const curr: []usize = if (ns <= inline_slots) stack_curr[0..ns] else scratch.curr[0..ns];
    @memset(curr, none);
    curr[0] = s;

    const vm: pikevm.Vm(Unit) = .{ .prog = prog, .input = input, .mode = mode };
    const insts = prog.insts;
    const gpa = scratch.gpa;
    const stack = &scratch.bt_stack;

    var pc: u32 = 0;
    var pos: usize = s;

    while (true) {
        const idx = (pos - s) * ninsts + pc;
        const w = idx >> 6;
        const mask = @as(u64, 1) << @intCast(idx & 63);
        var failed = (visited[w] & mask) != 0;
        if (!failed) {
            visited[w] |= mask;
            switch (insts[pc]) {
                .char => |c| {
                    if (pos < e) {
                        const d = vm.decodeAt(pos).?;
                        if (!d.invalid and d.value == c and d.pos <= e) {
                            pos = d.pos;
                            pc += 1;
                        } else {
                            failed = true;
                        }
                    } else {
                        failed = true;
                    }
                },
                .set => |i| {
                    if (pos < e) {
                        const d = vm.decodeAt(pos).?;
                        if (prog.sets[i].contains(d.value) and d.pos <= e) {
                            pos = d.pos;
                            pc += 1;
                        } else {
                            failed = true;
                        }
                    } else {
                        failed = true;
                    }
                },
                .jmp => |t| pc = t,
                .split => |sp| {
                    try stack.append(gpa, .{ .alt = .{ .pc = sp.y, .pos = pos } });
                    pc = sp.x;
                },
                .save => |slot| {
                    const old = curr[slot];
                    if (old != pos) {
                        try stack.append(gpa, .{ .restore = .{ .slot = slot, .old = old } });
                        curr[slot] = pos;
                    }
                    pc += 1;
                },
                .clear => |c| {
                    for (c.lo..c.hi) |k| {
                        const old = curr[k];
                        if (old != none) {
                            try stack.append(gpa, .{ .restore = .{ .slot = @intCast(k), .old = old } });
                            curr[k] = none;
                        }
                    }
                    pc += 1;
                },
                .assert => |a| {
                    if (vm.holds(a, pos)) {
                        pc += 1;
                    } else {
                        failed = true;
                    }
                },
                .fail => failed = true,
                .match => {
                    if (pos == e) {
                        curr[1] = e;
                        for (slots[0..ns], curr) |*o, v| o.* = if (v == none) null else v;
                        return true;
                    }
                    failed = true;
                },
            }
        }

        if (failed) {
            // Backtrack: undo capture writes until the next pending alternative.
            while (stack.pop()) |frame| switch (frame) {
                .restore => |r| curr[r.slot] = r.old,
                .alt => |a| {
                    pc = a.pc;
                    pos = a.pos;
                    break;
                },
            } else return false;
        }
    }
}

// ------------------------------------------------------------------ tests

const testing = std.testing;
const ir = @import("ir");
const hir = ir.hir;
const compile_mod = @import("compile.zig");
const pikevm_tagged = @import("pikevm_tagged.zig");

fn lit(comptime s: []const u8) hir.Node {
    const units = comptime blk: {
        var u: [s.len]hir.LitUnit = undefined;
        for (s, 0..) |c, i| u[i] = .{ .value = c };
        const out = u;
        break :blk out;
    };
    return .{ .literal = .{ .units = &units } };
}

fn setNode(ranges: []const ir.charset.Range) hir.Node {
    return .{ .char_set = .{ .set = .{ .ranges = ranges }, .inverted = false, .encoding_hint = .set } };
}

fn rep(body: *const hir.Node, min: u32, max: ?u32) hir.Node {
    return .{ .repeat = .{ .min = min, .max = max, .policy = .greedy, .syntax_form = .counted, .body = body } };
}

fn group(index: u16, body: *const hir.Node) hir.Node {
    return .{ .capture = .{ .index = index, .name = null, .body = body } };
}

fn expectSameAsTaggedVm(root: *const hir.Node, mode: Mode, input: []const u8) !void {
    const p = try compile_mod.compileWith(testing.allocator, root, .{ .prefilters = false, .dfa = false, .code_point = mode == .code_point, .tagged = true });
    defer p.deinit(testing.allocator);
    var scratch = VmScratch.init(testing.allocator);
    defer scratch.deinit();
    var want: [32]?usize = undefined;
    var got: [32]?usize = undefined;
    const ns = p.nslots;

    for (0..input.len + 1) |i| for ([_]bool{ false, true }) |sticky| {
        const vm_r = pikevm_tagged.execTagged(&p, u8, input, mode, i, sticky, null, &scratch, want[0..ns]) catch |err| {
            try testing.expectEqual(error.InvalidIndex, err);
            continue;
        };
        if (!vm_r) continue;
        try testing.expect(fits(&p, want[0].?, want[1].?));
        const ok = try exec(&p, u8, input, mode, want[0].?, want[1].?, &scratch, got[0..ns]);
        try testing.expect(ok);
        try testing.expectEqualSlices(?usize, want[0..ns], got[0..ns]);
    };
}

test "bounded_bt: non-one-pass title (Mr|Mrs|Miss)\\.? ([A-Z][a-z]+) and ambiguous (a+)(a+)" {
    const mr = lit("Mr");
    const mrs = lit("Mrs");
    const miss = lit("Miss");
    const title_alt: hir.Node = .{ .alt = &.{ &mr, &mrs, &miss } };
    const g1 = group(1, &title_alt);
    const dot = lit(".");
    const opt_dot = rep(&dot, 0, 1);
    const sp = lit(" ");
    const upper = setNode(&.{.{ .lo = 'A', .hi = 'Z' }});
    const lower = setNode(&.{.{ .lo = 'a', .hi = 'z' }});
    const lower_p = rep(&lower, 1, null);
    const name_seq: hir.Node = .{ .seq = &.{ &upper, &lower_p } };
    const g2 = group(2, &name_seq);
    const title: hir.Node = .{ .seq = &.{ &g1, &opt_dot, &sp, &g2 } };
    try expectSameAsTaggedVm(&title, .code_unit, "said Mr. Darcy and Mrs. Bennet and Miss Bingley and Mr Collins");

    const a = lit("a");
    const ap = rep(&a, 1, null);
    const ga1 = group(1, &ap);
    const ga2 = group(2, &ap);
    const ambig: hir.Node = .{ .seq = &.{ &ga1, &ga2 } };
    try expectSameAsTaggedVm(&ambig, .code_unit, "baaaaab");

    // Nullable repeat phase product: `((a*)*)*`
    const astar = rep(&a, 0, null);
    const ng2 = group(2, &astar);
    const mid = rep(&ng2, 0, null);
    const ng1 = group(1, &mid);
    const outer = rep(&ng1, 0, null);
    try expectSameAsTaggedVm(&outer, .code_unit, "aa");
    try expectSameAsTaggedVm(&outer, .code_unit, "");
}

test "bounded_bt: linear on adversarial (a+)+a without exponential blowup" {
    const a = lit("a");
    const ap = rep(&a, 1, null);
    const g1 = group(1, &ap);
    const outer = rep(&g1, 1, null);
    const pat: hir.Node = .{ .seq = &.{ &outer, &a } };
    const input: [35]u8 = @splat('a');
    try expectSameAsTaggedVm(&pat, .code_unit, &input);
}

test "bounded_bt: no leak on allocation failure" {
    const a = lit("a");
    const ap = rep(&a, 1, null);
    const g1 = group(1, &ap);
    const g2 = group(2, &ap);
    const ambig: hir.Node = .{ .seq = &.{ &g1, &g2 } };
    const p = try compile_mod.compileWith(testing.allocator, &ambig, .{ .prefilters = false, .dfa = false, .tagged = true });
    defer p.deinit(testing.allocator);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn f(gpa: Allocator, prog: *const Program) !void {
            var scratch = VmScratch.init(gpa);
            defer scratch.deinit();
            var slots: [6]?usize = undefined;
            const ok = try exec(prog, u8, "aaaaa", .code_unit, 0, 5, &scratch, &slots);
            try testing.expect(ok);
        }
    }.f, .{&p});
}
