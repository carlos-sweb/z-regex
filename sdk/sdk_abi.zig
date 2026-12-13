//! Precompiled Zig SDK C-ABI bridge for `z-regex`.
//!
//! Lives outside `src/` so `z-regex`'s internal layer linter (`check-layers`),
//! `src/c_api.zig`, and `include/zregex.h` remain 100% untouched for external
//! C / Rust / V8-differential consumers.
//!
//! - Pulls in `c_api` at comptime so `libzregex.a` and `libzregex.so` continue
//!   to export all 40 official `zregex_*` C-ABI symbols declared in `zregex.h`.
//! - Exports `zregex_sdk_*` symbols backed by `std.heap.smp_allocator` (zero
//!   `libc`, thread-safe, no `DebugAllocator` overhead) and a thread-local
//!   `Scratch` with re-entrancy fallback for `sdk/zregex_sdk.zig`.

const std = @import("std");
const zregex = @import("zregex");

comptime {
    _ = @import("c_api");
}

const sdk_alloc = std.heap.smp_allocator;
const UNSET_SLOT: usize = std.math.maxInt(usize);
const empty_byte: [1]u8 = .{0};

pub const SdkRegex = struct {
    re: zregex.Regex,
    owned_pattern: []u8,
};

threadlocal var tls_scratch: zregex.Scratch = .init(sdk_alloc);
threadlocal var tls_scratch_busy: bool = false;

// Compile flag bits (must match `sdk/zregex_sdk.zig`).
const FLAG_CASE_INSENSITIVE: u32 = 1 << 0;
const FLAG_MULTILINE: u32 = 1 << 1;
const FLAG_DOT_ALL: u32 = 1 << 2;
const FLAG_STICKY: u32 = 1 << 3;
const FLAG_UNICODE: u32 = 1 << 4;
const FLAG_V: u32 = 1 << 5;
const FLAG_POSSESSIVE: u32 = 1 << 6;

fn mapCompileError(err: zregex.RegexError) u32 {
    return switch (err) {
        error.OutOfMemory => 1,
        error.IncompatibleFlags => 2,
        error.UnsupportedFeature => 3,
        error.TierUnavailable => 4,
        error.RecursionLimitExceeded => 5,
        error.StepLimitExceeded => 6,
        error.BacktrackStackExhausted => 7,
        else => 8,
    };
}

fn mapExecError(err: zregex.ExecError) c_int {
    return switch (err) {
        error.OutOfMemory => -1,
        error.StepLimitExceeded => -2,
        error.BacktrackStackExhausted => -3,
        error.InvalidIndex => -4,
        error.SlotsTooSmall => -5,
        error.InvalidCharSet => -6,
        error.UnexpectedEndOfBytecode => -7,
        error.UnknownOpcode => -8,
    };
}

pub export fn zregex_sdk_compile(
    pattern_ptr: [*]const u8,
    pattern_len: usize,
    flags_mask: u32,
    out_group_count: *u32,
    out_named_count: *usize,
    out_err_code: *u32,
) callconv(.c) ?*SdkRegex {
    const owned_pattern = sdk_alloc.dupe(u8, pattern_ptr[0..pattern_len]) catch {
        out_err_code.* = 1;
        return null;
    };
    errdefer sdk_alloc.free(owned_pattern);

    const opts: zregex.CompileOptions = .{
        .case_insensitive = (flags_mask & FLAG_CASE_INSENSITIVE) != 0,
        .multiline = (flags_mask & FLAG_MULTILINE) != 0,
        .dot_all = (flags_mask & FLAG_DOT_ALL) != 0,
        .sticky = (flags_mask & FLAG_STICKY) != 0,
        .unicode = (flags_mask & FLAG_UNICODE) != 0,
        .v = (flags_mask & FLAG_V) != 0,
        .possessive = (flags_mask & FLAG_POSSESSIVE) != 0,
    };

    var re = zregex.Regex.compileWithOptions(sdk_alloc, owned_pattern, opts) catch |err| {
        out_err_code.* = mapCompileError(err);
        return null;
    };
    errdefer re.deinit();

    const box = sdk_alloc.create(SdkRegex) catch {
        out_err_code.* = 1;
        return null;
    };
    box.* = .{
        .re = re,
        .owned_pattern = owned_pattern,
    };
    out_group_count.* = box.re.groupCount();
    out_named_count.* = box.re.compiled.named_groups.len;
    out_err_code.* = 0;
    return box;
}

pub export fn zregex_sdk_free(handle: ?*SdkRegex) callconv(.c) void {
    const h = handle orelse return;
    h.re.deinit();
    sdk_alloc.free(h.owned_pattern);
    sdk_alloc.destroy(h);
}

pub export fn zregex_sdk_named_group(
    handle: *const SdkRegex,
    idx: usize,
    out_len: *usize,
    out_group_index: *u16,
) callconv(.c) ?[*]const u8 {
    const groups = handle.re.compiled.named_groups;
    if (idx >= groups.len) return null;
    const ng = groups[idx];
    out_len.* = ng.name.len;
    out_group_index.* = ng.index;
    return if (ng.name.len == 0) &empty_byte else ng.name.ptr;
}

fn execCommon(
    handle: *const SdkRegex,
    subject: zregex.Subject,
    index: usize,
    sticky: u8,
    out_slots: [*]usize,
    slots_len: usize,
    max_steps: usize,
    max_backtrack_stack_bytes: usize,
    max_memo_bytes: usize,
) c_int {
    const needed = handle.re.slotCount();
    if (slots_len < needed) return -5;

    var stack_slots: [64]?usize = undefined;
    const use_heap = needed > stack_slots.len;
    const opt_slots: []?usize = if (use_heap)
        (sdk_alloc.alloc(?usize, needed) catch return -1)
    else
        stack_slots[0..needed];
    defer if (use_heap) sdk_alloc.free(opt_slots);

    var match_slots: zregex.MatchSlots = .{ .slots = opt_slots };
    const limits: zregex.ExecLimits = .{
        .max_steps = max_steps,
        .max_backtrack_stack_bytes = max_backtrack_stack_bytes,
        .max_memo_bytes = max_memo_bytes,
    };

    var local_re = handle.re;
    local_re.sticky = (sticky != 0);

    const matched = blk: {
        if (!tls_scratch_busy) {
            tls_scratch_busy = true;
            defer tls_scratch_busy = false;
            break :blk local_re.execAt(subject, index, &tls_scratch, &match_slots, limits) catch |err| {
                return mapExecError(err);
            };
        } else {
            var fallback = zregex.Scratch.init(sdk_alloc);
            defer fallback.deinit();
            break :blk local_re.execAt(subject, index, &fallback, &match_slots, limits) catch |err| {
                return mapExecError(err);
            };
        }
    };

    if (!matched) return 0;

    for (0..needed) |i| {
        out_slots[i] = opt_slots[i] orelse UNSET_SLOT;
    }
    return 1;
}

pub export fn zregex_sdk_exec_wtf8(
    handle: *const SdkRegex,
    subject_ptr: [*]const u8,
    subject_len: usize,
    index: usize,
    sticky: u8,
    out_slots: [*]usize,
    slots_len: usize,
    max_steps: usize,
    max_backtrack_stack_bytes: usize,
    max_memo_bytes: usize,
) callconv(.c) c_int {
    return execCommon(
        handle,
        .{ .wtf8 = subject_ptr[0..subject_len] },
        index,
        sticky,
        out_slots,
        slots_len,
        max_steps,
        max_backtrack_stack_bytes,
        max_memo_bytes,
    );
}

pub export fn zregex_sdk_exec_utf16(
    handle: *const SdkRegex,
    subject_ptr: [*]const u16,
    subject_len: usize,
    index: usize,
    sticky: u8,
    out_slots: [*]usize,
    slots_len: usize,
    max_steps: usize,
    max_backtrack_stack_bytes: usize,
    max_memo_bytes: usize,
) callconv(.c) c_int {
    return execCommon(
        handle,
        .{ .utf16 = subject_ptr[0..subject_len] },
        index,
        sticky,
        out_slots,
        slots_len,
        max_steps,
        max_backtrack_stack_bytes,
        max_memo_bytes,
    );
}

pub export fn zregex_sdk_advance_wtf8(
    handle: *const SdkRegex,
    subject_ptr: [*]const u8,
    subject_len: usize,
    index: usize,
) callconv(.c) usize {
    return handle.re.advanceIndex(.{ .wtf8 = subject_ptr[0..subject_len] }, index);
}

pub export fn zregex_sdk_advance_utf16(
    handle: *const SdkRegex,
    subject_ptr: [*]const u16,
    subject_len: usize,
    index: usize,
) callconv(.c) usize {
    return handle.re.advanceIndex(.{ .utf16 = subject_ptr[0..subject_len] }, index);
}

pub export fn zregex_sdk_unicode_is_in_category(cp: u32, prop_id: u8) callconv(.c) bool {
    if (cp > 0x10FFFF) return false;
    const prop = std.enums.fromInt(zregex.unicode.UnicodeProperty, prop_id) orelse return false;
    return zregex.unicode.isInCategory(@intCast(cp), prop);
}
