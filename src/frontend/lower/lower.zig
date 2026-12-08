//! Lowering: parser AST -> HIR (docs/REGEX_TIERS_PLAN.md, F2c).
//!
//! **Case folding (F5b).** Under `i` without `v`, every character set is
//! widened at compile time to the union of its members' Canonicalize classes
//! (`fold.zig`, `unicode.casefold`): `unicode` with `u`, `legacy` without.
//! A literal character whose class isn't its ASCII case pair becomes a
//! set: every non-ASCII one (a singleton if it only matches itself, so the
//! code generator's old case pair doesn't apply) and, with `u`, `k`/`s`
//! (with the Kelvin sign and the long s). Classes fold their literals,
//! ranges and properties (the properties from the generated delta), then
//! apply their own negation; a `\W` member is the complement of the extended
//! WordCharacters. A set folding widens beyond what its bytecode encoding
//! can hold (a property opcode, a byte range, a 256-bit table) is encoded
//! as a CHAR_SET instead. The executors match the widened set as it is.
//!
//! **Under `v` with `i` (F7c-0)** literals and classes fold as under `iu`
//! (the `unicode` mode). What `v`'s MaybeSimpleCaseFolding would treat
//! differently from `iu` is `error.UnsupportedFeature` (F5c, 1.x):
//! - every property escape, `\p{...}` or `\P{...}`, alone, in a class or in
//!   a set operation (under `v` a `\P{...}` complements after folding; and
//!   V8, the reference, doesn't match the Kelvin sign with `\p{ASCII}`);
//! - a negated class whose members aren't closed under the folding;
//! - a set operation (`--`, `&&`) with an operand that isn't closed under
//!   the folding (a closed one folds to itself, so the operation on the
//!   unfolded operands is the spec's).
//!
//! Needs the Unicode tables (property ranges, case mapping), so it lives
//! outside `ir/`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../parser/ast.zig");
const hir = @import("ir").hir;
const charset_mod = @import("ir").charset;
const properties = @import("unicode").properties;
const casefold = @import("unicode").casefold;
const fold_mod = @import("fold.zig");
const build_options = @import("build_options");
const Lexer = @import("../parser/lexer.zig").Lexer;
const Parser = @import("../parser/parser.zig").Parser;

const AstNode = ast.Node;
const Node = hir.Node;
const CharSet = charset_mod.CharSet;
const Range = charset_mod.Range;
const MAX_CODEPOINT = charset_mod.MAX_CODEPOINT;

pub const LowerError = error{ OutOfMemory, InvalidPattern, UnsupportedFeature };

pub const GroupName = struct { name: []const u8, index: u16 };

/// Lexer modes: what the pattern's grammar is (`CompileOptions.unicode`,
/// `.v`, `.possessive`; the flags that change only matching are
/// `hir.Flags`).
pub const LexOptions = struct {
    unicode: bool = false,
    v: bool = false,
    possessive: bool = false,
};

/// The shared front end of `compile()` and `analyze()` (F2d): lex, parse
/// and lower one pattern, so both see exactly the same HIR. Heap-allocated
/// because the parser keeps a pointer to the lexer. The AST, the parser's
/// group names and the HIR arena all live until `deinit`.
pub const Frontend = struct {
    gpa: Allocator,
    lexer: Lexer,
    parser: Parser,
    ast: *AstNode,
    arena: std.heap.ArenaAllocator,
    /// The HIR: a root ModifierScope carrying the flags.
    root: *const Node,

    /// Parse errors (and the lowering's own) are returned as is; the lexer's
    /// record of a known deviation (D10) is in `lexer.deviation`.
    pub fn init(gpa: Allocator, pattern: []const u8, lex: LexOptions, flags: hir.Flags) !*Frontend {
        const self = try gpa.create(Frontend);
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.lexer = Lexer.init(pattern);
        self.lexer.unicode_mode = lex.unicode or lex.v;
        self.lexer.v_mode = lex.v;
        self.lexer.code_units = !(lex.unicode or lex.v);
        self.lexer.possessive = lex.possessive;

        self.parser = try Parser.init(gpa, &self.lexer);
        errdefer self.parser.deinit();
        self.ast = try self.parser.parse();
        errdefer self.ast.deinit();

        self.arena = std.heap.ArenaAllocator.init(gpa);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        const names = try arena.alloc(GroupName, self.parser.group_names.items.len);
        for (self.parser.group_names.items, names) |entry, *n| n.* = .{ .name = entry.name, .index = entry.index };
        self.root = try lower(arena, self.ast, flags, names, lex);
        return self;
    }

    pub fn deinit(self: *Frontend) void {
        self.arena.deinit();
        self.ast.deinit();
        self.parser.deinit();
        self.gpa.destroy(self);
    }
};

/// Lower `root` into a HIR tree allocated in `arena` (free the arena to free
/// the tree). The result is the root `ModifierScope`, carrying `flags`.
/// `names` (index -> name of each named group) is borrowed. `lex` says which
/// case folding `i` means (F5b).
pub fn lower(arena: Allocator, root: *const AstNode, flags: hir.Flags, names: []const GroupName, lex: LexOptions) LowerError!*const Node {
    const unicode_mode = lex.unicode or lex.v;
    const fold: ?casefold.FoldMode = if (!flags.ignore_case) null else if (unicode_mode) .unicode else .legacy;
    var l: Lowerer = .{
        .arena = arena,
        .flags = flags,
        .names = names,
        .unicode_mode = unicode_mode,
        .v_mode = lex.v,
        .fold = fold,
        .v_fold = flags.ignore_case and lex.v,
    };
    const body = try l.lowerNode(root);
    return l.make(.{ .modifier_scope = .{ .flags = flags, .body = body } });
}

const Lowerer = struct {
    arena: Allocator,
    /// The flags of the scope being lowered (root or nested `modifier_group`).
    flags: hir.Flags,
    names: []const GroupName,
    /// Pattern-wide grammar modes (`u`/`v`), invariant across modifier scopes.
    unicode_mode: bool = false,
    v_mode: bool = false,
    /// F5b's folding under `i` (null without `i`; `unicode` under `v` too
    /// since F7c-0).
    fold: ?casefold.FoldMode = null,
    /// `v` with `i` (F7c-0): what `v` folds unlike `iu` is
    /// `error.UnsupportedFeature` (see the file comment).
    v_fold: bool = false,

    fn make(self: *Lowerer, node: Node) LowerError!*const Node {
        const p = try self.arena.create(Node);
        p.* = node;
        return p;
    }

    fn only(n: *const AstNode) LowerError!*const AstNode {
        if (n.children.items.len != 1) return error.InvalidPattern;
        return n.children.items[0];
    }

    /// Only dispatches (F2a's rule for recursive descent): the kinds that
    /// nest go to small helpers on the recursive path, every leaf to the
    /// `noinline` `lowerLeaf`, so a nesting level's frame stays small.
    fn lowerNode(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        return switch (n.type) {
            .sequence => self.lowerSequence(n),
            .alternation => self.lowerAlternation(n),
            .group => self.lowerGroup(n),
            .non_capturing_group => self.lowerNode(try only(n)),
            .modifier_group => self.lowerModifierGroup(n),
            .star, .plus, .question, .repeat, .lazy_star, .lazy_plus, .lazy_question, .lazy_repeat, .possessive_star, .possessive_plus, .possessive_question => self.repeat(n),
            .lookahead, .negative_lookahead, .lookbehind, .negative_lookbehind => self.look(n),
            else => self.lowerLeaf(n),
        };
    }

    /// `\N` is group N. `\k<name>` is every group of that name, in order
    /// (more than one only with duplicate names; `generateBackRef` says why
    /// matching them in sequence is right).
    fn backref(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        const name: ?[]const u8 = if (!n.backref_named) null else for (self.names) |g| {
            if (g.index == n.group_index) break g.name;
        } else null;
        var count: usize = 0;
        if (name) |nm| {
            for (self.names) |g| count += @intFromBool(std.mem.eql(u8, g.name, nm));
        }
        const indices = try self.arena.alloc(u16, @max(count, 1));
        if (name) |nm| {
            var i: usize = 0;
            for (self.names) |g| if (std.mem.eql(u8, g.name, nm)) {
                indices[i] = g.index;
                i += 1;
            };
        } else indices[0] = n.group_index;
        return self.make(.{ .backref = .{ .indices = indices } });
    }

    noinline fn lowerLeaf(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        return switch (n.type) {
            .char => self.literalUnit(.{ .value = n.char_value, .raw_byte = n.char_value > 0x7F }),
            .back_ref => self.backref(n),
            .anchor_start => self.make(.{ .assert = .caret }),
            .anchor_end => self.make(.{ .assert = .dollar }),
            .word_boundary => self.make(.{ .assert = .word_boundary }),
            .not_word_boundary => self.make(.{ .assert = .not_word_boundary }),
            .dot => self.lowerDot(),
            .char_range => self.lowerByteRange(n),
            .unicode_property, .unicode_script, .unicode_script_extensions => self.lowerProperty(n),
            .char_class => if (hasStrings(n)) self.lowerClassStrings(n) else self.lowerClass(n),
            .class_set_op => if (hasStrings(n)) self.lowerClassStrings(n) else self.lowerClassSetOp(n),
            .string_property => self.lowerClassStrings(n),
            else => error.InvalidPattern,
        };
    }

    fn lowerGroup(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        const body = try self.lowerNode(try only(n));
        return self.make(.{ .capture = .{ .index = n.group_index, .name = self.nameOf(n.group_index), .body = body } });
    }

    fn lowerModifierGroup(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        var next_flags = self.flags;
        if (n.mod_add & 1 != 0) next_flags.ignore_case = true;
        if (n.mod_add & 2 != 0) next_flags.multiline = true;
        if (n.mod_add & 4 != 0) next_flags.dot_all = true;
        if (n.mod_remove & 1 != 0) next_flags.ignore_case = false;
        if (n.mod_remove & 2 != 0) next_flags.multiline = false;
        if (n.mod_remove & 4 != 0) next_flags.dot_all = false;

        const saved_flags = self.flags;
        const saved_fold = self.fold;
        const saved_v_fold = self.v_fold;
        self.flags = next_flags;
        self.fold = if (!next_flags.ignore_case) null else if (self.unicode_mode) .unicode else .legacy;
        self.v_fold = next_flags.ignore_case and self.v_mode;
        defer {
            self.flags = saved_flags;
            self.fold = saved_fold;
            self.v_fold = saved_v_fold;
        }

        const body = try self.lowerNode(try only(n));
        if (body.* == .empty or std.meta.eql(next_flags, saved_flags)) return body;
        return self.make(.{ .modifier_scope = .{ .flags = next_flags, .body = body } });
    }

    fn maxOf(n: *const AstNode) ?u32 {
        return if (n.repeat_max == std.math.maxInt(u32)) null else n.repeat_max;
    }

    /// `names` is in source order, which is increasing index order (the
    /// parser registers a name when it assigns the group's index).
    fn nameOf(self: *Lowerer, index: u16) ?[]const u8 {
        var lo: usize = 0;
        var hi: usize = self.names.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const g = self.names[mid];
            if (g.index == index) return g.name;
            if (g.index < index) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    noinline fn literalUnit(self: *Lowerer, unit: hir.LitUnit) LowerError!*const Node {
        if (self.fold) |mode| if (!unit.raw_byte) {
            // Under `i`, a character whose class isn't its ASCII case pair
            // (which the executors fold themselves) is the set of its class.
            const class = casefold.class(unit.value, mode);
            if (unit.value >= 0x80 or (class != null and class.?.len > 2)) {
                const one = [_]u32{unit.value};
                return self.charSetNode(try pointsSet(self.arena, class orelse &one), false, .set);
            }
        };
        const units = try self.arena.alloc(hir.LitUnit, 1);
        units[0] = unit;
        return self.make(.{ .literal = .{ .units = units } });
    }

    /// Every quantifier, keeping the syntax that produced it
    /// (`hir.SyntaxForm`, semantic) and its policy.
    fn repeat(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        const body = try self.lowerNode(try only(n));
        const shape: struct { min: u32, max: ?u32, policy: hir.Policy, form: hir.SyntaxForm } = switch (n.type) {
            .star => .{ .min = 0, .max = null, .policy = .greedy, .form = .star },
            .plus => .{ .min = 1, .max = null, .policy = .greedy, .form = .plus },
            .question => .{ .min = 0, .max = 1, .policy = .greedy, .form = .question },
            .repeat => .{ .min = n.repeat_min, .max = maxOf(n), .policy = .greedy, .form = .counted },
            .lazy_star => .{ .min = 0, .max = null, .policy = .lazy, .form = .star },
            .lazy_plus => .{ .min = 1, .max = null, .policy = .lazy, .form = .plus },
            .lazy_question => .{ .min = 0, .max = 1, .policy = .lazy, .form = .question },
            .lazy_repeat => .{ .min = n.repeat_min, .max = maxOf(n), .policy = .lazy, .form = .counted },
            .possessive_star => .{ .min = 0, .max = null, .policy = .possessive, .form = .star },
            .possessive_plus => .{ .min = 1, .max = null, .policy = .possessive, .form = .plus },
            .possessive_question => .{ .min = 0, .max = 1, .policy = .possessive, .form = .question },
            else => unreachable,
        };
        return self.make(.{ .repeat = .{ .min = shape.min, .max = shape.max, .policy = shape.policy, .syntax_form = shape.form, .body = body } });
    }

    fn look(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        const body = try self.lowerNode(try only(n));
        const behind = n.type == .lookbehind or n.type == .negative_lookbehind;
        const negated = n.type == .negative_lookahead or n.type == .negative_lookbehind;
        return self.make(.{ .look = .{ .behind = behind, .negated = negated, .body = body } });
    }

    /// A parser `.sequence` is either one multi-byte literal character (its
    /// `char_value` set to the code point, its children the bytes) or an
    /// ordinary concatenation. Adjacent literals merge; empty items (an
    /// empty `(?:)`) generate nothing, so they are dropped.
    noinline fn lowerSequence(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        if (n.char_value != 0) return self.literalUnit(.{ .value = n.char_value });

        var items: std.ArrayListUnmanaged(*const Node) = .empty;
        var pending: std.ArrayListUnmanaged(hir.LitUnit) = .empty;
        for (n.children.items) |child| {
            const lowered = try self.lowerNode(child);
            switch (lowered.*) {
                .empty => {},
                .literal => |lit| try pending.appendSlice(self.arena, lit.units),
                .seq => |inner| {
                    try self.flushLiteral(&items, &pending);
                    try items.appendSlice(self.arena, inner);
                },
                else => {
                    try self.flushLiteral(&items, &pending);
                    try items.append(self.arena, lowered);
                },
            }
        }
        try self.flushLiteral(&items, &pending);
        return switch (items.items.len) {
            0 => self.make(.empty),
            1 => items.items[0],
            else => self.make(.{ .seq = items.items }),
        };
    }

    fn flushLiteral(self: *Lowerer, items: *std.ArrayListUnmanaged(*const Node), pending: *std.ArrayListUnmanaged(hir.LitUnit)) LowerError!void {
        if (pending.items.len == 0) return;
        const units = try pending.toOwnedSlice(self.arena);
        try items.append(self.arena, try self.make(.{ .literal = .{ .units = units } }));
    }

    /// The parser's alternation is binary and nested to the left
    /// (`a|b|c` = `((a|b)|c)`); flatten that chain into one n-ary Alt, which
    /// the code generator emits nested to the left again.
    noinline fn lowerAlternation(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        var branches: std.ArrayListUnmanaged(*const AstNode) = .empty;
        var cur = n;
        while (true) {
            if (cur.children.items.len != 2) return error.InvalidPattern;
            try branches.append(self.arena, cur.children.items[1]);
            const left = cur.children.items[0];
            if (left.type != .alternation) {
                try branches.append(self.arena, left);
                break;
            }
            cur = left;
        }
        std.mem.reverse(*const AstNode, branches.items);
        const items = try self.arena.alloc(*const Node, branches.items.len);
        for (branches.items, items) |b, *out| out.* = try self.lowerNode(b);
        return self.make(.{ .alt = items });
    }

    // -------------------------------------------------------------------------
    // Character sets
    // -------------------------------------------------------------------------

    /// A set of single code points.
    fn pointsSet(arena: Allocator, points: []const u32) LowerError!CharSet {
        const ranges = try arena.alloc(Range, points.len);
        for (points, ranges) |p, *rg| rg.* = .{ .lo = p, .hi = p };
        return CharSet.fromRanges(arena, ranges);
    }

    /// `members` folded under F5b's `i` (unchanged without it), and the
    /// encoding that can still hold them: a property opcode or a byte
    /// range only if folding added nothing, a 256-bit table only if every
    /// member is below 256 (under `i` the code generator builds an ASCII
    /// byte range's table from the set too), else a CHAR_SET.
    fn folded(self: *Lowerer, members: CharSet, hint: hir.EncodingHint) LowerError!struct { set: CharSet, hint: hir.EncodingHint } {
        const mode = self.fold orelse return .{ .set = members, .hint = hint };
        const set = try fold_mod.foldSet(self.arena, members, mode);
        return .{ .set = set, .hint = keptHint(hint, members, set) };
    }

    fn keptHint(hint: hir.EncodingHint, before: CharSet, after: CharSet) hir.EncodingHint {
        const max = if (after.ranges.len == 0) 0 else after.ranges[after.ranges.len - 1].hi;
        return switch (hint) {
            .dot, .set => hint,
            .bitmap => if (max <= 0xFF) hint else .set,
            .byte_range => |r| if (after.eql(before) or (r.hi <= 0x7F and max <= 0xFF)) hint else .set,
            .property => if (after.eql(before)) hint else .set,
        };
    }

    /// `members` is the set before the node's own negation; `set` (what
    /// matches) is its complement when `inverted`.
    fn charSetNode(self: *Lowerer, members: CharSet, inverted: bool, hint: hir.EncodingHint) LowerError!*const Node {
        return self.charSetNodeFrom(members, inverted, hint, .{});
    }

    fn charSetNodeFrom(self: *Lowerer, members: CharSet, inverted: bool, hint: hir.EncodingHint, origin: hir.AnalysisOrigin) LowerError!*const Node {
        const set = if (inverted) try members.complement(self.arena) else members;
        return self.make(.{ .char_set = .{ .set = set, .inverted = inverted, .encoding_hint = hint, .analysis_origin = origin } });
    }

    // -------------------------------------------------------------------------
    // Classes with strings (`v`: `\q{...}`, properties of strings; F5c)
    // -------------------------------------------------------------------------

    /// Whether a class has a `\q{...}` string that isn't one character or a
    /// property of strings, at any depth. Every other class is lowered as a
    /// set of code points, exactly as before F5c.
    fn hasStrings(n: *const AstNode) bool {
        return switch (n.type) {
            .class_string, .string_property => true,
            .char_class, .class_set_op => for (n.children.items) |child| {
                if (hasStrings(child)) break true;
            } else false,
            else => false,
        };
    }

    /// What a `v` class with strings holds: its single code points, its
    /// strings of two code points or more (sorted, unique) and whether it
    /// holds the empty string. Under `iv` the strings are simple-case-folded
    /// (MaybeSimpleCaseFolding), so the set operations compare them folded.
    const ClassStrings = struct {
        chars: CharSet,
        strings: []const []const u32,
        empty: bool,
    };

    fn lessString(_: void, a: []const u32, b: []const u32) bool {
        return std.mem.order(u32, a, b) == .lt;
    }

    /// `list` sorted, without duplicates. A property's part comes sorted
    /// already (the generator sorts it): then there is nothing to do.
    fn uniqueStrings(list: [][]const u32) []const []const u32 {
        if (list.len < 2) return list;
        for (1..list.len) |i| {
            if (!lessString({}, list[i - 1], list[i])) break;
        } else return list;
        std.sort.heap([]const u32, list, {}, lessString);
        var n: usize = 0;
        for (list) |str| {
            if (n > 0 and std.mem.eql(u32, list[n - 1], str)) continue;
            list[n] = str;
            n += 1;
        }
        return list[0..n];
    }

    /// The strings of `a` that are (`keep` true) or aren't in `b`; both
    /// sorted and unique.
    fn filterStrings(self: *Lowerer, a: []const []const u32, b: []const []const u32, keep: bool) LowerError![]const []const u32 {
        var out: std.ArrayListUnmanaged([]const u32) = .empty;
        var j: usize = 0;
        for (a) |str| {
            while (j < b.len and lessString({}, b[j], str)) j += 1;
            const in_b = j < b.len and std.mem.eql(u32, b[j], str);
            if (in_b == keep) try out.append(self.arena, str);
        }
        return out.items;
    }

    /// One string of a `\q{...}` or a property of strings, folded under `iv`.
    fn foldedString(self: *Lowerer, cps: []const u32) LowerError![]const u32 {
        const mode = self.fold orelse return cps;
        const out = try self.arena.alloc(u32, cps.len);
        for (cps, out) |cp, *o| o.* = casefold.canonicalize(cp, mode);
        return out;
    }

    /// The value of a class, a set operation, a property of strings or one
    /// of their members.
    fn classStringsValue(self: *Lowerer, n: *const AstNode) LowerError!ClassStrings {
        switch (n.type) {
            .char_class => {
                var ranges: std.ArrayListUnmanaged(Range) = .empty;
                var strings: std.ArrayListUnmanaged([]const u32) = .empty;
                var chars = try CharSet.fromRanges(self.arena, &.{});
                var empty = false;
                for (n.children.items) |child| switch (child.type) {
                    .char => try ranges.append(self.arena, .{ .lo = child.char_value, .hi = child.char_value }),
                    .char_range => {
                        // Under `iv` a `\W` member is the complement of the
                        // extended WordCharacters, not its ranges folded
                        // (`classMembersFolded`); not with strings yet.
                        if (child.not_word and self.fold != null) return error.UnsupportedFeature;
                        try ranges.append(self.arena, .{ .lo = child.range_start, .hi = child.range_end });
                    },
                    .unicode_property, .unicode_script, .unicode_script_extensions => chars = try chars.unionWith(try self.propertyMembers(child), self.arena),
                    .class_string => {
                        if (child.children.items.len == 0) {
                            empty = true;
                            continue;
                        }
                        const cps = try self.arena.alloc(u32, child.children.items.len);
                        for (child.children.items, cps) |c, *cp| cp.* = c.char_value;
                        try strings.append(self.arena, try self.foldedString(cps));
                    },
                    .char_class, .class_set_op, .string_property => {
                        const inner = try self.classStringsValue(child);
                        chars = try chars.unionWith(inner.chars, self.arena);
                        try strings.appendSlice(self.arena, inner.strings);
                        empty = empty or inner.empty;
                    },
                    else => return error.InvalidPattern,
                };
                chars = try chars.unionWith(try CharSet.fromRanges(self.arena, ranges.items), self.arena);
                if (n.inverted) {
                    // MayContainStrings (the parser) keeps strings out of a
                    // negated class.
                    if (strings.items.len > 0 or empty) return error.InvalidPattern;
                    // Under `iv` a negated class must be closed under the
                    // folding (F7c-0).
                    if (self.fold) |mode| if (!(try fold_mod.foldSet(self.arena, chars, mode)).eql(chars)) return error.UnsupportedFeature;
                    chars = try chars.complement(self.arena);
                }
                return .{ .chars = chars, .strings = uniqueStrings(strings.items), .empty = empty };
            },
            .class_set_op => {
                const operands = n.children.items;
                if (operands.len < 2) return error.InvalidPattern;
                const op: ast.ClassSetOp = @fromBackingInt(@intCast(n.char_value));
                var acc = try self.classStringsOperand(operands[0]);
                for (operands[1..]) |operand| {
                    const right = try self.classStringsOperand(operand);
                    acc = switch (op) {
                        .intersection => .{
                            .chars = try acc.chars.intersect(right.chars, self.arena),
                            .strings = try self.filterStrings(acc.strings, right.strings, true),
                            .empty = acc.empty and right.empty,
                        },
                        .difference => .{
                            .chars = try acc.chars.difference(right.chars, self.arena),
                            .strings = try self.filterStrings(acc.strings, right.strings, false),
                            .empty = acc.empty and !right.empty,
                        },
                    };
                }
                if (n.inverted) {
                    if (acc.strings.len > 0 or acc.empty) return error.InvalidPattern;
                    acc.chars = try acc.chars.complement(self.arena);
                }
                return acc;
            },
            .string_property => {
                const prop: properties.StringProperty = @fromBackingInt(@intCast(n.char_value));
                // Without `-Dproperties_of_strings` only Emoji_Keycap_Sequence
                // parses, and only its table is referenced (so linked).
                const segments = if (build_options.properties_of_strings) properties.stringPropertySegments(prop) else blk: {
                    if (prop != .Emoji_Keycap_Sequence) return error.InvalidPattern;
                    break :blk properties.keycapSegments();
                };
                var ranges: std.ArrayListUnmanaged(Range) = .empty;
                var strings: std.ArrayListUnmanaged([]const u32) = .empty;
                for (segments) |seg| {
                    for (seg.singles()) |r| try ranges.append(self.arena, .{ .lo = r.start, .hi = r.end });
                    try strings.ensureUnusedCapacity(self.arena, seg.stringCount());
                    for (0..seg.stringCount()) |i| {
                        const cps = try self.arena.alloc(u32, seg.stringLen(i));
                        seg.decode(i, cps);
                        strings.appendAssumeCapacity(try self.foldedString(cps));
                    }
                }
                return .{ .chars = try CharSet.fromRanges(self.arena, ranges.items), .strings = uniqueStrings(strings.items), .empty = false };
            },
            .unicode_property, .unicode_script, .unicode_script_extensions => return .{ .chars = try self.propertyMembers(n), .strings = &.{}, .empty = false },
            else => return error.InvalidPattern,
        }
    }

    /// An operand of `--`/`&&` with strings: under `iv` its code points must
    /// be closed under the folding (F7c-0); its strings are folded already.
    fn classStringsOperand(self: *Lowerer, n: *const AstNode) LowerError!ClassStrings {
        const value = try self.classStringsValue(n);
        if (self.fold) |mode| if (!(try fold_mod.foldSet(self.arena, value.chars, mode)).eql(value.chars)) return error.UnsupportedFeature;
        return value;
    }

    /// A class with strings, as ECMA-262 compiles it (CompileAtom): the
    /// strings longest first, then the single code points, then the empty
    /// string, each alternative tried in that order. The strings are
    /// factored by prefix (a trie): strings with different first code points
    /// can't both match, and under one prefix the longer continuations still
    /// come first, so the order is the same.
    noinline fn lowerClassStrings(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        if (self.v_fold and hasProperty(n)) return error.UnsupportedFeature;
        const value = try self.classStringsValue(n);
        var alts: std.ArrayListUnmanaged(*const Node) = .empty;
        if (value.strings.len > 0) try self.appendTrie(&alts, value.strings, 0, 0);
        if (!value.chars.isEmpty()) {
            const f = try self.folded(value.chars, .set);
            try alts.append(self.arena, try self.charSetNodeFrom(f.set, false, f.hint, .{ .property = hasProperty(n), .set_operation = true }));
        }
        if (value.empty) try alts.append(self.arena, try self.make(.empty));
        return switch (alts.items.len) {
            // No member left (`[\q{ab}&&a]`): never matches.
            0 => self.charSetNodeFrom(try CharSet.fromRanges(self.arena, &.{}), false, .set, .{ .set_operation = true }),
            1 => alts.items[0],
            else => self.make(.{ .alt = alts.items }),
        };
    }

    /// Past this many branching levels the trie stops factoring and lists
    /// the rest of each string (`\q{a|aa|aaa|...}` would nest one level per
    /// string); the order, longest first, is the same.
    const max_trie_depth = 64;

    /// The alternatives matching `strings` (sorted, unique) from code point
    /// `at` on: one per first code point, the continuations under it, and
    /// last a string that ends at `at` (the empty continuation).
    fn appendTrie(self: *Lowerer, alts: *std.ArrayListUnmanaged(*const Node), strings: []const []const u32, at: usize, depth: usize) LowerError!void {
        var ends = false;
        var i: usize = 0;
        if (depth >= max_trie_depth) {
            // Flat: every remaining string, longest first.
            const rest = try self.arena.dupe([]const u32, strings);
            std.sort.heap([]const u32, rest, {}, longerFirst);
            for (rest) |str| {
                if (str.len == at) {
                    ends = true;
                    continue;
                }
                try alts.append(self.arena, try self.literalOf(str[at..]));
            }
            if (ends) try alts.append(self.arena, try self.make(.empty));
            return;
        }
        while (i < strings.len) {
            if (strings[i].len == at) {
                // Sorted lexicographically, the string that ends here comes
                // first among those sharing its prefix.
                ends = true;
                i += 1;
                continue;
            }
            const first = strings[i][at];
            var j = i + 1;
            while (j < strings.len and strings[j].len > at and strings[j][at] == first) j += 1;
            const group = strings[i..j];
            // The prefix every string of the group shares from `at`.
            var common: usize = 1;
            prefix: while (true) : (common += 1) {
                for (group) |str| {
                    if (str.len <= at + common or str[at + common] != group[0][at + common]) break :prefix;
                }
            }
            const head = try self.literalOf(group[0][at .. at + common]);
            var inner: std.ArrayListUnmanaged(*const Node) = .empty;
            try self.appendTrie(&inner, group, at + common, depth + 1);
            const tail: ?*const Node = switch (inner.items.len) {
                0 => null,
                1 => if (inner.items[0].* == .empty) null else inner.items[0],
                else => try self.make(.{ .alt = inner.items }),
            };
            try alts.append(self.arena, if (tail) |t| try self.make(.{ .seq = try self.arena.dupe(*const Node, &.{ head, t }) }) else head);
            i = j;
        }
        if (ends) try alts.append(self.arena, try self.make(.empty));
    }

    fn longerFirst(_: void, a: []const u32, b: []const u32) bool {
        return a.len > b.len;
    }

    /// The code points of `cps` in sequence, each as a literal is lowered
    /// (under `i`, the set of its class when the executors don't fold it).
    fn literalOf(self: *Lowerer, cps: []const u32) LowerError!*const Node {
        var items: std.ArrayListUnmanaged(*const Node) = .empty;
        var pending: std.ArrayListUnmanaged(hir.LitUnit) = .empty;
        for (cps) |cp| {
            const unit = try self.literalUnit(.{ .value = cp });
            switch (unit.*) {
                .literal => |lit| try pending.appendSlice(self.arena, lit.units),
                else => {
                    try self.flushLiteral(&items, &pending);
                    try items.append(self.arena, unit);
                },
            }
        }
        try self.flushLiteral(&items, &pending);
        return if (items.items.len == 1) items.items[0] else self.make(.{ .seq = items.items });
    }

    /// Whether a class or a set-operation operand has a `\p`/`\P` member.
    fn hasProperty(n: *const AstNode) bool {
        return switch (n.type) {
            .unicode_property, .unicode_script, .unicode_script_extensions => true,
            .char_class, .class_set_op => for (n.children.items) |child| {
                if (hasProperty(child)) break true;
            } else false,
            else => false,
        };
    }

    noinline fn lowerDot(self: *Lowerer) LowerError!*const Node {
        const dot_all = self.flags.dot_all;
        // `.` without `s` excludes the LineTerminators \n, \r, U+2028, U+2029.
        const set = if (dot_all)
            try CharSet.fromRanges(self.arena, &.{.{ .lo = 0, .hi = MAX_CODEPOINT }})
        else
            try CharSet.fromRanges(self.arena, &.{ .{ .lo = 0, .hi = '\n' - 1 }, .{ .lo = '\n' + 1, .hi = '\r' - 1 }, .{ .lo = '\r' + 1, .hi = 0x2027 }, .{ .lo = 0x202A, .hi = MAX_CODEPOINT } });
        return self.make(.{ .char_set = .{ .set = set, .inverted = false, .encoding_hint = .{ .dot = .{ .dot_all = dot_all } } } });
    }

    /// A standalone range: `\d`/`\D`, or a class whose only member is an
    /// ASCII range (`[a-z]`). CHAR_RANGE(_INV) over bytes, or under `i` a
    /// bitmap with both cases of its ASCII letters.
    noinline fn lowerByteRange(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        if (n.range_start > 0xFF or n.range_end > 0xFF) return error.InvalidPattern;
        var ranges = [_]Range{.{ .lo = n.range_start, .hi = n.range_end }};
        const hint: hir.EncodingHint = .{ .byte_range = .{ .lo = @intCast(n.range_start), .hi = @intCast(n.range_end) } };
        if (self.fold != null) {
            const f = try self.folded(try CharSet.fromRanges(self.arena, &ranges), hint);
            return self.charSetNode(f.set, n.inverted, f.hint);
        }
        const fold = self.flags.ignore_case and n.range_end <= 0x7F;
        const members = if (fold) try self.asciiFolded(&ranges) else try CharSet.fromRanges(self.arena, &ranges);
        return self.charSetNode(members, n.inverted, hint);
    }

    noinline fn lowerProperty(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        if (self.v_fold) return error.UnsupportedFeature;
        // The property's own code points; a standalone `\P{...}` is the
        // node's `inverted`, applied once by `charSetNode` (the opcode's
        // `_INV` form), not by `propertyMembers`.
        const members = try self.propertyTable(n);
        const kind: hir.PropertyKind = switch (n.type) {
            .unicode_property => .general_category,
            .unicode_script => .script,
            .unicode_script_extensions => .script_extensions,
            else => unreachable,
        };
        if (n.char_value > 0xFF) return error.InvalidPattern;
        if (self.fold != null and propertyDelta(n).len > 0) {
            // Under `iu`: the closure of the property, or of its complement,
            // from the generated delta. An empty delta adds nothing to
            // either (no class crosses the property's edge): the property
            // opcode stays.
            return self.charSetNodeFrom(try self.foldedProperty(n), false, .set, .{ .property = true });
        }
        return self.charSetNodeFrom(members, n.inverted, .{ .property = .{ .kind = kind, .value = @intCast(n.char_value) } }, .{ .property = true });
    }

    noinline fn lowerClassSetOp(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        if (self.v_fold and hasProperty(n)) return error.UnsupportedFeature;
        return self.charSetNodeFrom(try self.classSetOpMembers(n), n.inverted, .set, .{ .property = hasProperty(n), .set_operation = true });
    }

    /// A `[...]` class, routed exactly as the code generator did before F2c.
    noinline fn lowerClass(self: *Lowerer, n: *const AstNode) LowerError!*const Node {
        const children = n.children.items;
        // `[]` (D3): an empty table, never matches.
        if (children.len == 0 and !n.inverted) return self.charSetNode(try CharSet.fromRanges(self.arena, &.{}), false, .set);
        if (self.v_fold) {
            if (hasProperty(n)) return error.UnsupportedFeature;
            if (n.inverted) {
                const plain = try self.classMembers(n, false);
                if (!(try fold_mod.foldSet(self.arena, plain, .unicode)).eql(plain)) return error.UnsupportedFeature;
            }
        }

        for (children) |child| switch (child.type) {
            .unicode_property, .unicode_script, .unicode_script_extensions => return self.charSetNodeFrom(try self.classMembersAny(n), n.inverted, .set, .{ .property = true }),
            // A union with a nested class (`v`): `[[a]b]`, `[a-z[0-9]_]`.
            .char_class, .class_set_op => return self.charSetNodeFrom(try self.classMembersAny(n), n.inverted, .set, .{ .property = hasProperty(n), .set_operation = true }),
            else => {},
        };
        var needs_set = false;
        for (children) |child| switch (child.type) {
            .char => needs_set = needs_set or child.char_value > 0x7F,
            .char_range => needs_set = needs_set or child.range_start > 0x7F or child.range_end > 0x7F,
            else => return error.InvalidPattern,
        };
        if (needs_set) return self.charSetNode(try self.classMembersAny(n), n.inverted, .set);

        // A lone member is generated as itself: `[a]` is the literal `a`,
        // `[a-z]` a byte range.
        if (children.len == 1 and !n.inverted) return self.lowerNode(children[0]);

        // The ASCII bitmap: under `i`, both cases of every ASCII letter of
        // its literals and ranges.
        var ranges: std.ArrayListUnmanaged(Range) = .empty;
        for (children) |child| switch (child.type) {
            .char => try ranges.append(self.arena, .{ .lo = child.char_value, .hi = child.char_value }),
            .char_range => try ranges.append(self.arena, .{ .lo = child.range_start, .hi = child.range_end }),
            else => unreachable,
        };
        if (self.fold != null) {
            // Folding may reach past ASCII (with `u`: the long s, the
            // Kelvin sign), and a `\W` member is the complement of the
            // extended WordCharacters: the class's own members, folded.
            const members = try self.classMembersFolded(n);
            const plain = try CharSet.fromRanges(self.arena, ranges.items);
            return self.charSetNode(members, n.inverted, keptHint(.bitmap, plain, members));
        }
        const members = if (self.flags.ignore_case) try self.asciiFolded(ranges.items) else try CharSet.fromRanges(self.arena, ranges.items);
        return self.charSetNode(members, n.inverted, .bitmap);
    }

    /// A class's members: folded under F5b's `i`, else the pre-F5b rule.
    fn classMembersAny(self: *Lowerer, n: *const AstNode) LowerError!CharSet {
        if (self.fold != null) return self.classMembersFolded(n);
        return self.classMembers(n, self.flags.ignore_case);
    }

    /// F5b: the union of a class's members' closures, without its own
    /// `[^...]`. Literals and ranges fold as one set; each property folds
    /// from its delta; `\W`'s ranges under `u` are the complement of the
    /// extended WordCharacters (closed already).
    fn classMembersFolded(self: *Lowerer, n: *const AstNode) LowerError!CharSet {
        const mode = self.fold.?;
        var plain: std.ArrayListUnmanaged(Range) = .empty;
        var acc: ?CharSet = null;
        var not_word = false;
        for (n.children.items) |child| switch (child.type) {
            .char => try plain.append(self.arena, .{ .lo = child.char_value, .hi = child.char_value }),
            .char_range => if (child.not_word and mode == .unicode) {
                not_word = true;
            } else try plain.append(self.arena, .{ .lo = child.range_start, .hi = child.range_end }),
            .unicode_property, .unicode_script, .unicode_script_extensions => {
                const p = try self.foldedProperty(child);
                acc = if (acc) |a| try a.unionWith(p, self.arena) else p;
            },
            // A nested class (`iv`): closed under the folding, or
            // UnsupportedFeature (`classSetOperand`).
            .char_class, .class_set_op => {
                const c = try self.classSetOperand(child);
                acc = if (acc) |a| try a.unionWith(c, self.arena) else c;
            },
            else => return error.InvalidPattern,
        };
        if (plain.items.len > 0 or acc == null) {
            const f = try fold_mod.foldSet(self.arena, try CharSet.fromRanges(self.arena, plain.items), mode);
            acc = if (acc) |a| try a.unionWith(f, self.arena) else f;
        }
        if (not_word) {
            const word = try CharSet.fromRanges(self.arena, &.{ .{ .lo = '0', .hi = '9' }, .{ .lo = 'A', .hi = 'Z' }, .{ .lo = '_', .hi = '_' }, .{ .lo = 'a', .hi = 'z' } });
            const extended = try fold_mod.foldSet(self.arena, word, .unicode);
            acc = try acc.?.unionWith(try extended.complement(self.arena), self.arena);
        }
        return acc.?;
    }

    /// A `\p{...}`/`\P{...}` node's `u` closure (F5b), negation included.
    fn foldedProperty(self: *Lowerer, n: *const AstNode) LowerError!CharSet {
        const delta = propertyDelta(n);
        if (delta.len == 0) return self.propertyMembers(n);
        return fold_mod.foldProperty(self.arena, try self.propertyTable(n), delta, n.inverted);
    }

    /// What the `u` closure adds to a `\p{...}` node's property (F5b).
    fn propertyDelta(n: *const AstNode) []const properties.CodepointRange {
        return switch (n.type) {
            .unicode_property => properties.propertyFoldDelta(@fromBackingInt(@intCast(n.char_value))),
            .unicode_script => properties.scriptFoldDelta(@intCast(n.char_value)),
            .unicode_script_extensions => properties.scriptExtensionsFoldDelta(@intCast(n.char_value)),
            else => &.{},
        };
    }

    /// `ranges` plus the other case of every ASCII letter in them.
    fn asciiFolded(self: *Lowerer, ranges: []const Range) LowerError!CharSet {
        var all: std.ArrayListUnmanaged(Range) = .empty;
        try all.appendSlice(self.arena, ranges);
        for (ranges) |r| {
            if (intersect(r, 'a', 'z')) |x| try all.append(self.arena, .{ .lo = x.lo - 32, .hi = x.hi - 32 });
            if (intersect(r, 'A', 'Z')) |x| try all.append(self.arena, .{ .lo = x.lo + 32, .hi = x.hi + 32 });
        }
        return CharSet.fromRanges(self.arena, all.items);
    }

    fn intersect(r: Range, lo: u32, hi: u32) ?Range {
        const a = @max(r.lo, lo);
        const b = @min(r.hi, hi);
        return if (a <= b) .{ .lo = a, .hi = b } else null;
    }

    /// The union of a class's members, without its own `[^...]`. With
    /// `fold`, a literal also adds its simple case-fold pair; ranges and
    /// properties don't fold (see the file comment).
    fn classMembers(self: *Lowerer, n: *const AstNode, fold: bool) LowerError!CharSet {
        var literal: std.ArrayListUnmanaged(Range) = .empty;
        var props: std.ArrayListUnmanaged(*const AstNode) = .empty;
        for (n.children.items) |child| switch (child.type) {
            .char => {
                try literal.append(self.arena, .{ .lo = child.char_value, .hi = child.char_value });
                if (fold) {
                    if (casefold.toUpper(child.char_value) orelse casefold.toLower(child.char_value)) |opposite| {
                        try literal.append(self.arena, .{ .lo = opposite, .hi = opposite });
                    }
                }
            },
            .char_range => try literal.append(self.arena, .{ .lo = child.range_start, .hi = child.range_end }),
            .unicode_property, .unicode_script, .unicode_script_extensions, .char_class, .class_set_op => try props.append(self.arena, child),
            else => return error.InvalidPattern,
        };
        var acc = try CharSet.fromRanges(self.arena, literal.items);
        for (props.items) |p| {
            // A nested class (`v`) is its own set, with its own `[^...]`.
            const set = if (p.type == .char_class or p.type == .class_set_op) try self.classSetOperand(p) else try self.propertyMembers(p);
            acc = try acc.unionWith(set, self.arena);
        }
        return acc;
    }

    /// A `\p{...}` node's code points; `\P{...}` (its `inverted`) is the
    /// complement.
    fn propertyMembers(self: *Lowerer, n: *const AstNode) LowerError!CharSet {
        const set = try self.propertyTable(n);
        return if (n.inverted) set.complement(self.arena) else set;
    }

    /// A `\p{...}`/`\P{...}` node's property table as a CharSet, ignoring
    /// its negation.
    fn propertyTable(self: *Lowerer, n: *const AstNode) LowerError!CharSet {
        const table = switch (n.type) {
            .unicode_property => properties.propertyRanges(@fromBackingInt(@intCast(n.char_value))),
            .unicode_script => properties.scriptRanges(@intCast(n.char_value)),
            .unicode_script_extensions => properties.scriptExtensionsRanges(@intCast(n.char_value)),
            else => return error.InvalidPattern,
        };
        // The generated tables are sorted and merged, and share `Range`'s
        // layout: view them in place instead of copying (a copy of `\p{L}` is
        // ~5.5 KiB per compile).
        comptime {
            const T = std.meta.Child(@TypeOf(table));
            std.debug.assert(@sizeOf(T) == @sizeOf(Range) and @offsetOf(T, "start") == @offsetOf(Range, "lo") and @offsetOf(T, "end") == @offsetOf(Range, "hi"));
        }
        _ = self;
        return CharSet.borrowed(@ptrCast(table));
    }

    /// One operand of a `v` set operation, or a nested class in a union: a
    /// class (its members, then its own `[^...]` as a complement), a nested
    /// set operation (likewise) or a bare `\p{...}`. Not folded: under `iv`
    /// it must be closed under the folding (F7c-0).
    fn classSetOperand(self: *Lowerer, n: *const AstNode) LowerError!CharSet {
        const set = switch (n.type) {
            .char_class => blk: {
                const members = try self.classMembers(n, false);
                break :blk if (n.inverted) try members.complement(self.arena) else members;
            },
            .class_set_op => blk: {
                const members = try self.classSetOpMembers(n);
                break :blk if (n.inverted) try members.complement(self.arena) else members;
            },
            .unicode_property, .unicode_script, .unicode_script_extensions => try self.propertyMembers(n),
            else => return error.InvalidPattern,
        };
        // Under `iv` (F7c-0): an operand closed under the folding folds to
        // itself, so the operation on the unfolded operands is the spec's.
        // Any other needs `v`'s MaybeSimpleCaseFolding (F5c, 1.x).
        if (self.fold) |mode| if (!(try fold_mod.foldSet(self.arena, set, mode)).eql(set)) return error.UnsupportedFeature;
        return set;
    }

    /// `[A--B--C]` / `[A&&B&&C]` without the outermost `[^...]` (the node's
    /// `inverted`, applied by `charSetNode`): the operator from left to right.
    fn classSetOpMembers(self: *Lowerer, n: *const AstNode) LowerError!CharSet {
        const operands = n.children.items;
        if (operands.len < 2) return error.InvalidPattern;
        const op: ast.ClassSetOp = @fromBackingInt(@intCast(n.char_value));
        var acc = try self.classSetOperand(operands[0]);
        for (operands[1..]) |operand| {
            const right = try self.classSetOperand(operand);
            acc = switch (op) {
                .intersection => try acc.intersect(right, self.arena),
                .difference => try acc.difference(right, self.arena),
            };
        }
        return acc;
    }
};

// =============================================================================
// Tests
// =============================================================================

const TestOptions = struct { flags: hir.Flags = .{}, unicode: bool = false, v: bool = false, possessive: bool = false };

fn expectLowered(pattern: []const u8, options: TestOptions, expected: []const u8) !void {
    const a = std.testing.allocator;
    var lexer = Lexer.init(pattern);
    lexer.unicode_mode = options.unicode or options.v;
    lexer.v_mode = options.v;
    lexer.code_units = !(options.unicode or options.v);
    lexer.possessive = options.possessive;
    var parser = try Parser.init(a, &lexer);
    defer parser.deinit();
    const root = try parser.parse();
    defer root.deinit();
    var names: std.ArrayListUnmanaged(GroupName) = .empty;
    defer names.deinit(a);
    for (parser.group_names.items) |g| try names.append(a, .{ .name = g.name, .index = g.index });

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const h = try lower(arena_state.allocator(), root, options.flags, names.items, .{ .unicode = options.unicode, .v = options.v, .possessive = options.possessive });
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try hir.dump(h, &out.writer, 0);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "lower: literals merge across sequences and non-capturing groups" {
    try expectLowered("a(?:bc)d", .{},
        \\scope
        \\  literal 'a' 'b' 'c' 'd'
        \\
    );
    try expectLowered("\u{E9}\\u{1F600}x", .{ .unicode = true },
        \\scope
        \\  literal U+00E9 U+1F600 'x'
        \\
    );
    // A lone invalid UTF-8 byte stays a raw byte.
    try expectLowered("a\xFFb", .{},
        \\scope
        \\  literal 'a' byte:FF 'b'
        \\
    );
    try expectLowered("(?:)", .{},
        \\scope
        \\  empty
        \\
    );
}

test "lower: every quantifier keeps its syntax form" {
    try expectLowered("a*b+?c?d{2,3}e{2,}?f{0,1}", .{},
        \\scope
        \\  seq
        \\    repeat star greedy 0,inf
        \\      literal 'a'
        \\    repeat plus lazy 1,inf
        \\      literal 'b'
        \\    repeat question greedy 0,1
        \\      literal 'c'
        \\    repeat counted greedy 2,3
        \\      literal 'd'
        \\    repeat counted lazy 2,inf
        \\      literal 'e'
        \\    repeat counted greedy 0,1
        \\      literal 'f'
        \\
    );
    try expectLowered("a*+b++c?+", .{ .possessive = true },
        \\scope
        \\  seq
        \\    repeat star possessive 0,inf
        \\      literal 'a'
        \\    repeat plus possessive 1,inf
        \\      literal 'b'
        \\    repeat question possessive 0,1
        \\      literal 'c'
        \\
    );
}

test "lower: alternation is n-ary, groups, backrefs, asserts, lookarounds" {
    try expectLowered("^a|b|(?<n>c)\\1$", .{},
        \\scope
        \\  alt
        \\    seq
        \\      assert caret
        \\      literal 'a'
        \\    literal 'b'
        \\    seq
        \\      capture 1 n
        \\        literal 'c'
        \\      backref 1
        \\      assert dollar
        \\
    );
    try expectLowered("(?=a)(?!b)(?<=c)(?<!d)\\b\\B", .{},
        \\scope
        \\  seq
        \\    look ahead
        \\      literal 'a'
        \\    look ahead negated
        \\      literal 'b'
        \\    look behind
        \\      literal 'c'
        \\    look behind negated
        \\      literal 'd'
        \\    assert word_boundary
        \\    assert not_word_boundary
        \\
    );
}

test "lower: classes keep their pre-F2c encoding and folding path" {
    // A lone member is itself.
    try expectLowered("[a]", .{},
        \\scope
        \\  literal 'a'
        \\
    );
    try expectLowered("[a-c]\\d\\D", .{},
        \\scope
        \\  seq
        \\    char_set byte_range ranges=1 61-63
        \\    char_set byte_range ranges=1 30-39
        \\    char_set byte_range inv ranges=2 0-2F 3A-10FFFF
        \\
    );
    // ASCII bitmap: under `i`, literals and ranges fold.
    try expectLowered("[ab-c]", .{ .flags = .{ .ignore_case = true } },
        \\scope i
        \\  char_set bitmap ranges=2 41-43 61-63
        \\
    );
    // CHAR_SET path: literals and ranges fold (F5b).
    try expectLowered("[a-z\u{E9}]", .{ .flags = .{ .ignore_case = true } },
        \\scope i
        \\  char_set set ranges=4 41-5A 61-7A C9-C9 E9-E9
        \\
    );
    // With `u`, [a-z] also gains the long s and the Kelvin sign: past 255,
    // so a CHAR_SET instead of the bitmap.
    try expectLowered("[a-z]", .{ .flags = .{ .ignore_case = true }, .unicode = true },
        \\scope i
        \\  char_set set ranges=4 41-5A 61-7A 17F-17F 212A-212A
        \\
    );
    // A literal whose class isn't its ASCII pair is a set: with `u`, `k`;
    // a non-ASCII one always (a singleton if it only matches itself).
    try expectLowered("ak\u{DF}", .{ .flags = .{ .ignore_case = true }, .unicode = true },
        \\scope i
        \\  seq
        \\    literal 'a'
        \\    char_set set ranges=3 4B-4B 6B-6B 212A-212A
        \\    char_set set ranges=2 DF-DF 1E9E-1E9E
        \\
    );
    try expectLowered("ak\u{DF}", .{ .flags = .{ .ignore_case = true } },
        \\scope i
        \\  seq
        \\    literal 'a' 'k'
        \\    char_set set ranges=1 DF-DF
        \\
    );
    // \W under `iu` is the complement of the extended WordCharacters (no
    // long s, no Kelvin sign), in a class too.
    try expectLowered("[\\W]", .{ .flags = .{ .ignore_case = true }, .unicode = true },
        \\scope i
        \\  char_set set ranges=7 0-2F 3A-40 5B-5E 60-60 ...
        \\
    );
    // Under `v` too since F7c-0: the `iu` folding (the long s and the Kelvin sign).
    try expectLowered("[a-z\u{E9}]", .{ .flags = .{ .ignore_case = true }, .v = true },
        \\scope i
        \\  char_set set ranges=6 41-5A 61-7A C9-C9 E9-E9 ...
        \\
    );
    try expectLowered("[]", .{},
        \\scope
        \\  char_set set ranges=0
        \\
    );
    try expectLowered("[^]", .{},
        \\scope
        \\  char_set bitmap inv ranges=1 0-10FFFF
        \\
    );
    try expectLowered("\\p{Lu}", .{ .unicode = true },
        \\scope
        \\  char_set property +property ranges=655 41-5A C0-D6 D8-DE 100-100 ...
        \\
    );
    // A standalone \P: its set is the complement (applied once).
    try expectLowered("\\P{ASCII}", .{ .unicode = true },
        \\scope
        \\  char_set property inv +property ranges=1 80-10FFFF
        \\
    );
    // A \P member inside a class, under the class's own [^...].
    try expectLowered("[^\\P{ASCII}]", .{ .unicode = true },
        \\scope
        \\  char_set set inv +property ranges=1 0-7F
        \\
    );
    try expectLowered("[\\p{L}--[a-z]]", .{ .v = true },
        \\scope
        \\  char_set set +property +set_op ranges=683 41-5A AA-AA B5-B5 BA-BA ...
        \\
    );
}

test "lower: analysis_origin records property members and set operations" {
    // Its set is ASCII-only, but a property still needs the Unicode tables.
    try expectLowered("[\\p{ASCII}]", .{ .unicode = true },
        \\scope
        \\  char_set set +property ranges=1 0-7F
        \\
    );
    try expectLowered("[[a-c]--[b]]", .{ .v = true },
        \\scope
        \\  char_set set +set_op ranges=2 61-61 63-63
        \\
    );
    try expectLowered("[a\u{E9}]", .{ .unicode = true },
        \\scope
        \\  char_set set ranges=2 61-61 E9-E9
        \\
    );
}

test "lower: the dot's set follows `s`" {
    try expectLowered(".", .{},
        \\scope
        \\  char_set dot ranges=4 0-9 B-C E-2027 202A-10FFFF
        \\
    );
    try expectLowered(".", .{ .flags = .{ .dot_all = true } },
        \\scope s
        \\  char_set dot ranges=1 0-10FFFF
        \\
    );
}
