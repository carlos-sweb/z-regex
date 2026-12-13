//! Zero-dependency Zig SDK wrapper over precompiled `libzregex.a` / `libzregex.so`.
//!
//! Drop-in replacement for `@import("zregex")` across `z-interpreter`, `z-value`,
//! `z-lexer`, `z-string`, `z-voca`, and `z-run` so Zig compiles ~260 lines of
//! wrapper code instead of 83,355 lines of Unicode tables + Tier 0/1/2 + JIT.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const version = "1.0.1";

const UNSET_SLOT: usize = std.math.maxInt(usize);

const FLAG_CASE_INSENSITIVE: u32 = 1 << 0;
const FLAG_MULTILINE: u32 = 1 << 1;
const FLAG_DOT_ALL: u32 = 1 << 2;
const FLAG_STICKY: u32 = 1 << 3;
const FLAG_UNICODE: u32 = 1 << 4;
const FLAG_V: u32 = 1 << 5;
const FLAG_POSSESSIVE: u32 = 1 << 6;

pub const RawHandle = opaque {};

extern fn zregex_sdk_compile(
    pattern_ptr: [*]const u8,
    pattern_len: usize,
    flags_mask: u32,
    out_group_count: *u32,
    out_named_count: *usize,
    out_err_code: *u32,
) callconv(.c) ?*RawHandle;

extern fn zregex_sdk_free(handle: ?*RawHandle) callconv(.c) void;

extern fn zregex_sdk_named_group(
    handle: *const RawHandle,
    idx: usize,
    out_len: *usize,
    out_group_index: *u16,
) callconv(.c) ?[*]const u8;

extern fn zregex_sdk_exec_wtf8(
    handle: *const RawHandle,
    subject_ptr: [*]const u8,
    subject_len: usize,
    index: usize,
    sticky: u8,
    out_slots: [*]usize,
    slots_len: usize,
    max_steps: usize,
    max_backtrack_stack_bytes: usize,
    max_memo_bytes: usize,
) callconv(.c) c_int;

extern fn zregex_sdk_exec_utf16(
    handle: *const RawHandle,
    subject_ptr: [*]const u16,
    subject_len: usize,
    index: usize,
    sticky: u8,
    out_slots: [*]usize,
    slots_len: usize,
    max_steps: usize,
    max_backtrack_stack_bytes: usize,
    max_memo_bytes: usize,
) callconv(.c) c_int;

extern fn zregex_sdk_advance_wtf8(
    handle: *const RawHandle,
    subject_ptr: [*]const u8,
    subject_len: usize,
    index: usize,
) callconv(.c) usize;

extern fn zregex_sdk_advance_utf16(
    handle: *const RawHandle,
    subject_ptr: [*]const u16,
    subject_len: usize,
    index: usize,
) callconv(.c) usize;

extern fn zregex_sdk_unicode_is_in_category(cp: u32, prop_id: u8) callconv(.c) bool;

pub const NamedGroup = struct {
    name: []const u8,
    index: u16,
};

pub const CompileOptions = struct {
    case_insensitive: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    sticky: bool = false,
    unicode: bool = false,
    v: bool = false,
    possessive: bool = false,
};

pub const Mode = enum {
    code_unit,
    code_point,
};

pub const Decoded = struct {
    value: u32,
    pos: usize,
    invalid: bool = false,
};

pub const IndexError = error{InvalidIndex};

pub const Subject = union(enum) {
    wtf8: []const u8,
    utf16: []const u16,

    pub fn len(self: Subject) usize {
        return switch (self) {
            inline else => |s| s.len,
        };
    }

    pub fn isPosition(self: Subject, i: usize) bool {
        return switch (self) {
            .utf16 => |s| i <= s.len,
            .wtf8 => |s| wtf8IsPosition(s, i),
        };
    }

    pub fn decodeAt(self: Subject, mode: Mode, i: usize) ?Decoded {
        return switch (self) {
            .utf16 => |s| utf16DecodeAt(s, mode, i),
            .wtf8 => |s| wtf8DecodeAt(s, mode, i),
        };
    }

    pub fn decodeBefore(self: Subject, mode: Mode, i: usize) ?Decoded {
        return switch (self) {
            .utf16 => |s| utf16DecodeBefore(s, mode, i),
            .wtf8 => |s| wtf8DecodeBefore(s, mode, i),
        };
    }

    pub fn charStart(self: Subject, mode: Mode, i: usize) usize {
        if (mode != .code_point) return i;
        return switch (self) {
            .utf16 => |s| if (i > 0 and i < s.len and isTrail(s[i]) and isLead(s[i - 1])) i - 1 else i,
            .wtf8 => |s| if (midOf(s, i) != null) i - 2 else i,
        };
    }

    pub fn advanceIndex(self: Subject, mode: Mode, i: usize) usize {
        if (i >= self.len()) return i + 1;
        return self.decodeAt(mode, i).?.pos;
    }
};

fn isLead(u: u32) bool {
    return u >= 0xD800 and u <= 0xDBFF;
}

fn isTrail(u: u32) bool {
    return u >= 0xDC00 and u <= 0xDFFF;
}

fn combine(lead: u32, trail: u32) u32 {
    return 0x10000 + ((lead - 0xD800) << 10) + (trail - 0xDC00);
}

fn utf16DecodeAt(s: []const u16, mode: Mode, i: usize) ?Decoded {
    if (i >= s.len) return null;
    const u: u32 = s[i];
    if (mode == .code_point and isLead(u) and i + 1 < s.len and isTrail(s[i + 1]))
        return .{ .value = combine(u, s[i + 1]), .pos = i + 2 };
    return .{ .value = u, .pos = i + 1 };
}

fn utf16DecodeBefore(s: []const u16, mode: Mode, i: usize) ?Decoded {
    if (i == 0 or i > s.len) return null;
    const u: u32 = s[i - 1];
    if (mode == .code_point and isTrail(u) and i >= 2 and isLead(s[i - 2]))
        return .{ .value = combine(s[i - 2], u), .pos = i - 2 };
    return .{ .value = u, .pos = i - 1 };
}

const Seq = struct { cp: u21, len: u3 };

fn seqAt(s: []const u8, i: usize) ?Seq {
    if (i >= s.len) return null;
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return null;
    if (i + n > s.len) return null;
    const bytes = s[i..][0..n];
    if (std.unicode.utf8Decode(bytes)) |cp| return .{ .cp = cp, .len = n } else |_| {}
    if (n == 3 and bytes[0] == 0xED and bytes[1] >= 0xA0 and bytes[1] <= 0xBF and bytes[2] & 0xC0 == 0x80) {
        const cp: u21 = (@as(u21, bytes[0] & 0x0F) << 12) | (@as(u21, bytes[1] & 0x3F) << 6) | (bytes[2] & 0x3F);
        return .{ .cp = cp, .len = 3 };
    }
    return null;
}

fn midOf(s: []const u8, i: usize) ?u21 {
    if (i < 2 or i >= s.len or s[i] & 0xC0 != 0x80) return null;
    const seq = seqAt(s, i - 2) orelse return null;
    return if (seq.len == 4) seq.cp else null;
}

fn leadOf(cp: u32) u32 {
    return 0xD800 + ((cp - 0x10000) >> 10);
}

fn trailOf(cp: u32) u32 {
    return 0xDC00 + ((cp - 0x10000) & 0x3FF);
}

fn wtf8IsPosition(s: []const u8, i: usize) bool {
    if (i > s.len) return false;
    if (i == s.len) return true;
    if (s[i] & 0xC0 != 0x80) return true;
    var k: usize = 1;
    while (k <= 3 and k <= i) : (k += 1) {
        if (seqAt(s, i - k)) |seq| {
            if (seq.len > k) return k == 2 and seq.len == 4;
        }
    }
    return true;
}

fn wtf8DecodeAt(s: []const u8, mode: Mode, i: usize) ?Decoded {
    if (i >= s.len) return null;
    if (s[i] < 0x80) return .{ .value = s[i], .pos = i + 1 };
    if (midOf(s, i)) |cp| return .{ .value = trailOf(cp), .pos = i + 2 };
    const seq = seqAt(s, i) orelse return .{ .value = s[i], .pos = i + 1, .invalid = true };
    if (seq.len == 4 and mode == .code_unit) return .{ .value = leadOf(seq.cp), .pos = i + 2 };
    return .{ .value = seq.cp, .pos = i + seq.len };
}

fn wtf8DecodeBefore(s: []const u8, mode: Mode, i: usize) ?Decoded {
    if (i == 0 or i > s.len) return null;
    if (midOf(s, i)) |cp| return .{ .value = leadOf(cp), .pos = i - 2 };
    if (s[i - 1] < 0x80) return .{ .value = s[i - 1], .pos = i - 1 };
    var k: usize = 1;
    while (k <= 4 and k <= i) : (k += 1) {
        if (seqAt(s, i - k)) |seq| {
            if (seq.len != k) break;
            if (seq.len == 4 and mode == .code_unit) return .{ .value = trailOf(seq.cp), .pos = i - 2 };
            return .{ .value = seq.cp, .pos = i - k };
        }
        if (s[i - k] & 0xC0 != 0x80) break;
    }
    return .{ .value = s[i - 1], .pos = i - 1, .invalid = true };
}

pub const Scratch = struct {
    pub fn init(_: Allocator) Scratch {
        return .{};
    }

    pub fn deinit(_: *Scratch) void {}
};

pub const ExecLimits = struct {
    max_steps: usize = 1_000_000,
    max_backtrack_stack_bytes: usize = 64 << 20,
    max_memo_bytes: usize = 1 << 20,
};

pub const ExecError = error{
    OutOfMemory,
    UnknownOpcode,
    UnexpectedEndOfBytecode,
    StepLimitExceeded,
    InvalidCharSet,
    BacktrackStackExhausted,
    InvalidIndex,
    SlotsTooSmall,
};

pub const RegexError = ExecError || error{
    InvalidSyntax,
    IncompatibleFlags,
    UnsupportedFeature,
    TierUnavailable,
    RecursionLimitExceeded,
    UnresolvedLabels,
    BufferTooSmall,
};

pub const MatchSlots = struct {
    slots: []?usize,
};

pub const Capture = struct {
    start: ?usize = null,
    end: ?usize = null,

    pub fn isValid(self: Capture) bool {
        return self.start != null and self.end != null;
    }

    pub fn len(self: Capture) usize {
        if (!self.isValid()) return 0;
        return self.end.? - self.start.?;
    }
};

pub const CaptureIndices = struct {
    start: usize,
    end: usize,
};

pub const MatchResult = struct {
    matched: bool,
    start: usize,
    end: usize,
    captures: []Capture,
    allocator: Allocator,
    named_groups: []const NamedGroup = &.{},

    pub fn deinit(self: MatchResult) void {
        self.allocator.free(self.captures);
    }

    pub fn group(self: MatchResult, input: []const u8) []const u8 {
        if (!self.matched) return "";
        return input[self.start..self.end];
    }

    pub fn getCapture(self: MatchResult, index: usize, input: []const u8) ?[]const u8 {
        if (!self.matched or index >= self.captures.len) return null;
        const cap = self.captures[index];
        if (!cap.isValid()) return null;
        return input[cap.start.?..cap.end.?];
    }

    pub fn getNamedCapture(self: MatchResult, name: []const u8, input: []const u8) ?[]const u8 {
        for (self.named_groups) |ng| {
            if (std.mem.eql(u8, ng.name, name)) {
                if (self.getCapture(ng.index, input)) |value| return value;
            }
        }
        return null;
    }

    pub fn getCaptureIndices(self: MatchResult, index: usize) ?CaptureIndices {
        if (!self.matched or index >= self.captures.len) return null;
        const cap = self.captures[index];
        if (!cap.isValid()) return null;
        return .{ .start = cap.start.?, .end = cap.end.? };
    }

    pub fn getNamedCaptureIndices(self: MatchResult, name: []const u8) ?CaptureIndices {
        for (self.named_groups) |ng| {
            if (std.mem.eql(u8, ng.name, name)) {
                if (self.getCaptureIndices(ng.index)) |value| return value;
            }
        }
        return null;
    }
};

pub const MatchIterator = struct {
    re: *const Regex,
    subject: Subject,
    scratch: *Scratch,
    out: *MatchSlots,
    limits: ExecLimits,
    index: usize = 0,
    done: bool = false,

    pub const Match = struct {
        start: usize,
        end: usize,
        slots: []const ?usize,
    };

    pub fn next(self: *MatchIterator) ExecError!?Match {
        if (self.done or self.index >= self.subject.len()) {
            self.done = true;
            return null;
        }
        errdefer self.done = true;
        if (!try self.re.execAt(self.subject, self.index, self.scratch, self.out, self.limits)) {
            self.done = true;
            return null;
        }
        const start = self.out.slots[0].?;
        const end = self.out.slots[1].?;
        if (start >= self.subject.len()) {
            self.done = true;
            return null;
        }
        self.index = if (end == start) self.re.advanceIndex(self.subject, end) else end;
        return .{
            .start = start,
            .end = end,
            .slots = self.out.slots[0..self.re.slotCount()],
        };
    }
};

pub const CompiledMeta = struct {
    group_count: u32,
    named_groups: []const NamedGroup,
};

pub const Regex = struct {
    allocator: Allocator,
    handle: *RawHandle,
    compiled: CompiledMeta,
    owned_named_groups: []NamedGroup = &.{},
    pattern: []const u8,
    sticky: bool = false,
    limits: ExecLimits = .{},

    const Self = @This();

    pub fn compile(allocator: Allocator, pattern: []const u8) RegexError!Self {
        return compileWithOptions(allocator, pattern, .{});
    }

    pub fn compileWithOptions(allocator: Allocator, pattern: []const u8, options: CompileOptions) RegexError!Self {
        var mask: u32 = 0;
        if (options.case_insensitive) mask |= FLAG_CASE_INSENSITIVE;
        if (options.multiline) mask |= FLAG_MULTILINE;
        if (options.dot_all) mask |= FLAG_DOT_ALL;
        if (options.sticky) mask |= FLAG_STICKY;
        if (options.unicode) mask |= FLAG_UNICODE;
        if (options.v) mask |= FLAG_V;
        if (options.possessive) mask |= FLAG_POSSESSIVE;

        var group_count: u32 = 0;
        var named_count: usize = 0;
        var err_code: u32 = 0;
        const handle = zregex_sdk_compile(
            pattern.ptr,
            pattern.len,
            mask,
            &group_count,
            &named_count,
            &err_code,
        ) orelse {
            return switch (err_code) {
                1 => error.OutOfMemory,
                2 => error.IncompatibleFlags,
                3 => error.UnsupportedFeature,
                4 => error.TierUnavailable,
                5 => error.RecursionLimitExceeded,
                6 => error.StepLimitExceeded,
                7 => error.BacktrackStackExhausted,
                else => error.InvalidSyntax,
            };
        };
        errdefer zregex_sdk_free(handle);

        var owned_named: []NamedGroup = &.{};
        if (named_count > 0) {
            owned_named = try allocator.alloc(NamedGroup, named_count);
            for (0..named_count) |i| {
                var name_len: usize = 0;
                var grp_idx: u16 = 0;
                const name_ptr = zregex_sdk_named_group(handle, i, &name_len, &grp_idx) orelse unreachable;
                owned_named[i] = .{
                    .name = name_ptr[0..name_len],
                    .index = grp_idx,
                };
            }
        }

        return .{
            .allocator = allocator,
            .handle = handle,
            .compiled = .{
                .group_count = group_count,
                .named_groups = owned_named,
            },
            .owned_named_groups = owned_named,
            .pattern = pattern,
            .sticky = options.sticky,
        };
    }

    pub fn deinit(self: Self) void {
        if (self.owned_named_groups.len > 0) {
            self.allocator.free(self.owned_named_groups);
        }
        zregex_sdk_free(self.handle);
    }

    pub fn getPattern(self: Self) []const u8 {
        return self.pattern;
    }

    pub fn groupCount(self: Self) u32 {
        return self.compiled.group_count;
    }

    pub fn slotCount(self: Self) usize {
        return 2 * (@as(usize, self.compiled.group_count) + 1);
    }

    pub fn execAt(
        self: *const Self,
        subject: Subject,
        index: usize,
        _: *Scratch,
        out: *MatchSlots,
        limits: ExecLimits,
    ) ExecError!bool {
        const needed = self.slotCount();
        if (out.slots.len < needed) return error.SlotsTooSmall;

        var stack_raw: [64]usize = undefined;
        const use_heap = needed > stack_raw.len;
        const raw_slots: []usize = if (use_heap)
            (self.allocator.alloc(usize, needed) catch return error.OutOfMemory)
        else
            stack_raw[0..needed];
        defer if (use_heap) self.allocator.free(raw_slots);

        const rc: c_int = switch (subject) {
            .wtf8 => |s| zregex_sdk_exec_wtf8(
                self.handle,
                s.ptr,
                s.len,
                index,
                @intFromBool(self.sticky),
                raw_slots.ptr,
                raw_slots.len,
                limits.max_steps,
                limits.max_backtrack_stack_bytes,
                limits.max_memo_bytes,
            ),
            .utf16 => |s| zregex_sdk_exec_utf16(
                self.handle,
                s.ptr,
                s.len,
                index,
                @intFromBool(self.sticky),
                raw_slots.ptr,
                raw_slots.len,
                limits.max_steps,
                limits.max_backtrack_stack_bytes,
                limits.max_memo_bytes,
            ),
        };

        if (rc == 0) return false;
        if (rc < 0) {
            return switch (rc) {
                -1 => error.OutOfMemory,
                -2 => error.StepLimitExceeded,
                -3 => error.BacktrackStackExhausted,
                -4 => error.InvalidIndex,
                -5 => error.SlotsTooSmall,
                -6 => error.InvalidCharSet,
                -7 => error.UnexpectedEndOfBytecode,
                else => error.UnknownOpcode,
            };
        }

        for (0..needed) |i| {
            out.slots[i] = if (raw_slots[i] == UNSET_SLOT) null else raw_slots[i];
        }
        return true;
    }

    pub fn advanceIndex(self: Self, subject: Subject, index: usize) usize {
        return switch (subject) {
            .wtf8 => |s| zregex_sdk_advance_wtf8(self.handle, s.ptr, s.len, index),
            .utf16 => |s| zregex_sdk_advance_utf16(self.handle, s.ptr, s.len, index),
        };
    }

    pub fn iterator(
        self: *const Self,
        subject: Subject,
        scratch: *Scratch,
        out: *MatchSlots,
        limits: ExecLimits,
    ) MatchIterator {
        return .{
            .re = self,
            .subject = subject,
            .scratch = scratch,
            .out = out,
            .limits = limits,
        };
    }

    pub fn matchFull(self: Self, input: []const u8) RegexError!bool {
        const m = (try self.execResult(input, 0, true)) orelse return false;
        defer m.deinit();
        return m.end == input.len;
    }

    pub fn test_(self: Self, input: []const u8) RegexError!bool {
        return self.matchFull(input);
    }

    pub fn find(self: Self, input: []const u8) RegexError!?MatchResult {
        return self.execResult(input, 0, self.sticky);
    }

    pub fn findAt(self: Self, input: []const u8, start_pos: usize) RegexError!?MatchResult {
        return self.execResult(input, start_pos, true);
    }

    pub fn findFrom(self: Self, input: []const u8, start_pos: usize) RegexError!?MatchResult {
        return self.execResult(input, start_pos, false);
    }

    pub fn findAll(self: Self, input: []const u8) RegexError!std.ArrayListUnmanaged(MatchResult) {
        var matches: std.ArrayListUnmanaged(MatchResult) = .empty;
        errdefer {
            for (matches.items) |match| match.deinit();
            matches.deinit(self.allocator);
        }
        var pos: usize = 0;
        while (pos < input.len) {
            const match = (try self.execResult(input, pos, self.sticky)) orelse break;
            if (match.start >= input.len) {
                match.deinit();
                break;
            }
            matches.append(self.allocator, match) catch |err| {
                match.deinit();
                return err;
            };
            pos = match.end;
            if (match.end == match.start) pos = self.advanceIndex(.{ .wtf8 = input }, pos);
        }
        return matches;
    }

    fn execResult(self: *const Self, input: []const u8, index: usize, sticky_override: bool) RegexError!?MatchResult {
        var stack_slots: [64]?usize = undefined;
        const n = self.slotCount();
        const use_heap = n > stack_slots.len;
        const slots = if (use_heap) try self.allocator.alloc(?usize, n) else stack_slots[0..n];
        defer if (use_heap) self.allocator.free(slots);

        var local = self.*;
        local.sticky = sticky_override;
        var scratch: Scratch = .{};
        var out: MatchSlots = .{ .slots = slots };
        const found = local.execAt(.{ .wtf8 = input }, index, &scratch, &out, self.limits) catch |err| switch (err) {
            error.InvalidIndex => return null,
            error.SlotsTooSmall => unreachable,
            else => |e| return e,
        };
        if (!found) return null;

        const groups = @as(usize, self.compiled.group_count) + 1;
        const captures = try self.allocator.alloc(Capture, groups);
        captures[0] = .{};
        for (captures[1..], 1..) |*c, g| {
            c.* = .{ .start = slots[2 * g], .end = slots[2 * g + 1] };
        }
        return MatchResult{
            .matched = true,
            .start = slots[0].?,
            .end = slots[1].?,
            .captures = captures,
            .allocator = self.allocator,
            .named_groups = self.compiled.named_groups,
        };
    }
};

pub const unicode = struct {
    /// Must match `z-regex/src/unicode/properties.zig` `UnicodeProperty` 1:1.
    pub const UnicodeProperty = enum(u8) {
        L,
        Lu,
        Ll,
        Lt,
        Lm,
        Lo,
        M,
        Mn,
        Mc,
        Me,
        N,
        Nd,
        Nl,
        No,
        P,
        Pc,
        Pd,
        Ps,
        Pe,
        Pi,
        Pf,
        Po,
        S,
        Sm,
        Sc,
        Sk,
        So,
        Z,
        Zs,
        Zl,
        Zp,
        C,
        Cc,
        Cf,
        Co,
        Cs,
        ASCII_Hex_Digit,
        Bidi_Control,
        Dash,
        Deprecated,
        Diacritic,
        Extender,
        Hex_Digit,
        IDS_Binary_Operator,
        IDS_Trinary_Operator,
        Ideographic,
        Join_Control,
        Logical_Order_Exception,
        Noncharacter_Code_Point,
        Pattern_Syntax,
        Pattern_White_Space,
        Quotation_Mark,
        Radical,
        Regional_Indicator,
        Sentence_Terminal,
        Soft_Dotted,
        Terminal_Punctuation,
        Unified_Ideograph,
        Variation_Selector,
        White_Space,
        Alphabetic,
        Cased,
        Case_Ignorable,
        Changes_When_Casefolded,
        Changes_When_Casemapped,
        Changes_When_Lowercased,
        Changes_When_Titlecased,
        Changes_When_Uppercased,
        Default_Ignorable_Code_Point,
        Grapheme_Base,
        Grapheme_Extend,
        ID_Continue,
        ID_Start,
        Lowercase,
        Math,
        Uppercase,
        XID_Continue,
        XID_Start,
        Emoji,
        Emoji_Component,
        Emoji_Modifier,
        Emoji_Modifier_Base,
        Emoji_Presentation,
        Extended_Pictographic,
        Bidi_Mirrored,
        Assigned,
        ASCII,
        Any,
        LC,
        Changes_When_NFKC_Casefolded,
        Cn,
    };

    pub fn isInCategory(cp: u21, cat: UnicodeProperty) bool {
        return zregex_sdk_unicode_is_in_category(@intCast(cp), @backingInt(cat));
    }
};

pub fn test_(allocator: Allocator, pattern: []const u8, input: []const u8) RegexError!bool {
    var re = try Regex.compile(allocator, pattern);
    defer re.deinit();
    return re.matchFull(input);
}

pub fn find(allocator: Allocator, pattern: []const u8, input: []const u8) RegexError!?MatchResult {
    var re = try Regex.compile(allocator, pattern);
    defer re.deinit();
    return re.find(input);
}

pub fn findAll(allocator: Allocator, pattern: []const u8, input: []const u8) RegexError!std.ArrayListUnmanaged(MatchResult) {
    var re = try Regex.compile(allocator, pattern);
    defer re.deinit();
    return re.findAll(input);
}
