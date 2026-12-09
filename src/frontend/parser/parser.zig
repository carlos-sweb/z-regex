//! Recursive descent parser for regex patterns
//!
//! This module implements a parser that converts tokens from the lexer
//! into an Abstract Syntax Tree (AST).
//!
//! Grammar (precedence from lowest to highest):
//!   pattern      ::= alternation
//!   alternation  ::= sequence ('|' sequence)*
//!   sequence     ::= term*
//!   term         ::= atom quantifier?
//!   quantifier   ::= '*' | '+' | '?' | '{' n (',' m?)? '}'
//!   atom         ::= char | '.' | group | charclass | anchor | escape
//!   group        ::= '(' pattern ')'
//!   charclass    ::= '[' '^'? charclass_item+ ']'
//!   charclass_item ::= char | char '-' char
//!   anchor       ::= '^' | '$' | '\b' | '\B'

const std = @import("std");
const Allocator = std.mem.Allocator;
const lexer_mod = @import("lexer.zig");
const ast_mod = @import("ast.zig");
const properties = @import("unicode").properties;
const build_options = @import("build_options");

const Lexer = lexer_mod.Lexer;
const Token = lexer_mod.Token;
const TokenType = lexer_mod.TokenType;
const Node = ast_mod.Node;
const NodeType = ast_mod.NodeType;

/// Code point ranges (inclusive, sorted) making up the shorthand character
/// classes. Shared between standalone usage (e.g. bare `\d`) and splicing a
/// shorthand into an enclosing `[...]` (e.g. `[a-c\d]`), so both stay
/// consistent with each other.
const DIGIT_RANGES = [_][2]u32{.{ '0', '9' }};
const WORD_RANGES = [_][2]u32{ .{ '0', '9' }, .{ 'A', 'Z' }, .{ '_', '_' }, .{ 'a', 'z' } };
/// `\s` is WhiteSpace + LineTerminator, with or without `u` (ECMA-262
/// CharacterClassEscape): TAB..CR (0x09-0x0D, which includes LF, VT, FF,
/// CR), SPACE, NBSP, every other Zs (U+1680, U+2000-U+200A, U+202F,
/// U+205F, U+3000), LS/PS (U+2028-U+2029) and ZWNBSP (U+FEFF).
const WHITESPACE_RANGES = [_][2]u32{
    .{ 0x09, 0x0D },     .{ 0x20, 0x20 },     .{ 0xA0, 0xA0 },     .{ 0x1680, 0x1680 },
    .{ 0x2000, 0x200A }, .{ 0x2028, 0x2029 }, .{ 0x202F, 0x202F }, .{ 0x205F, 0x205F },
    .{ 0x3000, 0x3000 }, .{ 0xFEFF, 0xFEFF },
};

/// Complement over all code points (0..U+10FFFF) of a sorted,
/// non-overlapping list of inclusive ranges. `out` must have at least
/// `ranges.len + 1` slots.
fn complementRanges(ranges: []const [2]u32, out: [][2]u32) [][2]u32 {
    var count: usize = 0;
    var next: u32 = 0;
    for (ranges) |r| {
        if (r[0] > next) {
            out[count] = .{ next, r[0] - 1 };
            count += 1;
        }
        next = @max(next, r[1] + 1);
    }
    if (next <= 0x10FFFF) {
        out[count] = .{ next, 0x10FFFF };
        count += 1;
    }
    return out[0..count];
}

/// Parse error with position information
pub const ParseError = error{
    UnexpectedToken,
    UnexpectedEOF,
    UnmatchedParen,
    UnmatchedBracket,
    InvalidCharRange,
    InvalidQuantifier,
    EmptyGroup,
    EmptyAlternation,
    OutOfMemory,
    // Named capture groups
    DuplicateGroupName,
    UnknownGroupName,
    // Lexer errors
    InvalidEscape,
    InvalidRepeat,
    UnterminatedRepeat,
    InvalidGroupName,
    // Unicode property escapes (\p{...}/\P{...})
    UnknownUnicodeProperty,
    // `v`-mode (Unicode Sets) class set operations (`[A--B]` / `[A&&B]`)
    InvalidClassSetOperand,
    // `[A--B&&C]`: `--` and `&&` mixed in one class (a SyntaxError)
    MixedClassSetOperators,
    // Valid syntax zregex doesn't implement (some lookbehinds, see compile.zig,
    // `\q{...}`, chained or bare-character class set operands, properties
    // of strings, RegExp modifiers): never a wrong result, always this.
    UnsupportedFeature,
    // Parser nesting limit (see MAX_NESTING_DEPTH)
    NestingTooDeep,
    // More than 65535 capturing groups (group indices are u16, D9/D16)
    TooManyCaptures,
};

/// A named capturing group's name and numeric group index, in the order the
/// names were encountered while parsing.
/// Maximum nesting of constructs the parser recurses into: capturing and
/// non-capturing groups, lookarounds and character classes (each counts one
/// level; quantifiers don't nest on their own -- `(?:(?:a)*)*` nests through
/// its groups). Exceeding it is `error.NestingTooDeep`, independent of the
/// build mode. It bounds the native stack that `compile()` (parse, codegen and
/// the recursive AST `deinit`) needs: measured in F0d at ~1.2 KB per level in
/// ReleaseSafe, so 256 levels take ~318 KB, within half of a 1 MiB stack. In
/// Debug a level costs ~15.5 KB, so 256 levels need ~4 MiB of stack and a
/// smaller stack crashes before the limit is reached (docs/REGEX_TIERS_PLAN.md
/// F0d/F2). Since F1c this is the only nesting limit: the branch tracking for
/// duplicate named groups is heap-allocated, so it adds no cap of its own and
/// no stack per level.
pub const MAX_NESTING_DEPTH: u32 = 256;

pub const PendingNamedRef = struct { node: *Node, name: []const u8 };

pub const GroupNameEntry = struct {
    name: []const u8,
    index: u16,
    /// Snapshot of `Parser.branch_stack` at the moment this named group was
    /// created, outermost-first; owned by the parser (freed in `deinit`).
    /// Used only to decide whether a *later* same-named group is allowed
    /// (JS permits duplicate names when every occurrence is in a mutually
    /// exclusive alternation branch).
    branch_path: []const BranchStep = &.{},
};

/// One step of a named group's position relative to the alternation
/// (`|`) nodes enclosing it: `alt_id` identifies a specific `parseAlternation`
/// call (every call gets a fresh id, whether or not it turns out to contain a
/// real `|`), and `branch_index` is which branch (0-based, left-to-right)
/// of that call's disjunction the group is inside. See
/// `branchPathsMutuallyExclusive` for how two groups' full paths are compared.
pub const BranchStep = struct { alt_id: u32, branch_index: u32 };

/// Whether two named groups' branch paths prove they can never both
/// participate in the same match -- i.e. JS's exception to "duplicate group
/// names are a SyntaxError": allowed when every duplicate occurs in a
/// different branch of some shared enclosing alternation. Walks both paths
/// outermost-first; the first point where they name the *same* alternation
/// (`alt_id`) but a *different* branch is a shared disjunction the two
/// groups take different arms of, which is sufficient on its own (whatever
/// either path does afterward is irrelevant, since that ancestor split
/// already guarantees only one side ever executes). If the paths never
/// diverge that way -- one is a prefix of the other, or they're identical,
/// or they diverge at *different* `alt_id`s (which, given how `branch_stack`
/// is built, means there's no shared alternation ancestor at all) -- the two
/// groups can coexist, so it's a conflict.
fn branchPathsMutuallyExclusive(a: []const BranchStep, b: []const BranchStep) bool {
    const min_len = @min(a.len, b.len);
    var i: usize = 0;
    while (i < min_len) : (i += 1) {
        if (a[i].alt_id != b[i].alt_id) return false;
        if (a[i].branch_index != b[i].branch_index) return true;
    }
    return false;
}

/// Parser for regex patterns
pub const Parser = struct {
    allocator: Allocator,
    lexer: *Lexer,
    current_token: Token,
    group_counter: u16,
    /// Current nesting of groups/lookarounds/classes (see MAX_NESTING_DEPTH).
    nesting_depth: u32 = 0,
    /// Nesting limit; a field so tests can lower it.
    max_nesting_depth: u32 = MAX_NESTING_DEPTH,
    /// > 0 while parsing a `v`-mode nested class operand (`parseNestedOperand`):
    /// the token after its `]` is only a lookahead the caller re-reads in
    /// class mode (see `consumeClassClose`).
    nested_class_depth: u32 = 0,
    /// Names are decoded (escapes resolved, UTF-8) and owned by the parser
    /// (freed in `deinit`); callers that need them to outlive the parser
    /// copy them (see `src/compile.zig`). In source order.
    group_names: std.ArrayListUnmanaged(GroupNameEntry) = .empty,
    /// `\k<name>` references waiting for `finish` (F1c): a reference may come
    /// before its group, or inside it. `node` is borrowed (owned by the AST);
    /// `name` is decoded and owned here.
    pending_named_refs: std.ArrayListUnmanaged(PendingNamedRef) = .empty,
    /// Live stack of the alternation branches currently being parsed --
    /// pushed/popped by `parseAlternation`, snapshotted into a
    /// `GroupNameEntry.branch_path` whenever a named group is created. See
    /// `BranchStep`/`branchPathsMutuallyExclusive`. Heap-allocated (F1c), so
    /// it neither caps the nesting nor grows the parser's stack frames.
    branch_stack: std.ArrayListUnmanaged(BranchStep) = .empty,
    /// Next fresh id to hand out to a `parseAlternation` call (see
    /// `BranchStep`). Every call gets one, whether or not it turns out to
    /// contain a real `|` -- see `branchPathsMutuallyExclusive`'s doc
    /// comment for why that's actually required for correctness, not just
    /// simplicity: two groups that share no real alternation ancestor must
    /// always disagree on `alt_id` the first time their paths diverge, and
    /// giving every call a globally unique id is what guarantees that.
    next_alt_id: u32 = 0,

    const Self = @This();

    /// Initialize a new parser
    pub fn init(allocator: Allocator, lexer: *Lexer) !Self {
        var self = Self{
            .allocator = allocator,
            .lexer = lexer,
            .current_token = undefined,
            .group_counter = 0,
        };
        // ECMA-262 parses with [N] (named groups on) under `u` or when the
        // pattern has any named group, and resolves `\N` against the total
        // group count -- both need the whole pattern, so scan it first.
        const scan = Lexer.scanGroups(lexer.pattern, lexer.v_mode);
        lexer.named_groups = lexer.unicode_mode or scan.has_named;
        lexer.group_total = scan.count;
        // Prime the parser with the first token
        try self.advance();
        return self;
    }

    /// Free internal bookkeeping state (not the AST, which has its own
    /// `deinit`, and not the pattern-borrowed name strings).
    pub fn deinit(self: *Self) void {
        for (self.group_names.items) |entry| {
            self.allocator.free(entry.branch_path);
            self.allocator.free(entry.name);
        }
        self.group_names.deinit(self.allocator);
        for (self.pending_named_refs.items) |ref| self.allocator.free(ref.name);
        self.pending_named_refs.deinit(self.allocator);
        self.branch_stack.deinit(self.allocator);
    }

    /// Parse a complete regex pattern
    pub fn parse(self: *Self) !*Node {
        const root = try self.parseAlternation();
        errdefer root.deinit();

        // Ensure we consumed all tokens
        if (self.current_token.type != .eof) return error.UnexpectedToken;

        try self.finish();
        return root;
    }

    /// Resolve every `\k<name>` against the complete list of named groups
    /// (F1c: one recursive pass, references resolved at the end), so a
    /// reference before its group or inside it works. An unknown name is
    /// `error.UnknownGroupName`. With duplicate names (mutually exclusive
    /// branches) the reference takes the first group of that name.
    fn finish(self: *Self) ParseError!void {
        for (self.pending_named_refs.items) |ref| {
            const entry = for (self.group_names.items) |e| {
                if (std.mem.eql(u8, e.name, ref.name)) break e;
            } else return error.UnknownGroupName;
            ref.node.group_index = entry.index;
        }
    }

    /// Advance to the next token
    fn advance(self: *Self) !void {
        self.current_token = try self.lexer.next();
    }

    /// Check if current token matches expected type
    fn check(self: *const Self, token_type: TokenType) bool {
        return self.current_token.type == token_type;
    }

    /// Consume token if it matches, otherwise error
    fn consume(self: *Self, token_type: TokenType) !Token {
        if (!self.check(token_type)) {
            return error.UnexpectedToken;
        }
        const token = self.current_token;
        try self.advance();
        return token;
    }

    /// Match and consume if token matches
    fn match(self: *Self, token_type: TokenType) !bool {
        if (self.check(token_type)) {
            try self.advance();
            return true;
        }
        return false;
    }

    // =========================================================================
    // Grammar Rules (Top-Down by Precedence)
    // =========================================================================

    /// Parse alternation: sequence ('|' sequence)*
    ///
    /// Every call reserves a fresh `alt_id` and pushes `(alt_id,
    /// branch_index)` onto `self.branch_stack` for the duration of parsing
    /// each branch (`left`, `right`, and each subsequent `next` in the
    /// `a|b|c|...` loop, 0-based left-to-right) -- whether or not a `|`
    /// actually follows, since a named group needs the id reserved even for
    /// a single-branch "alternation" to correctly conflict with a
    /// same-named group elsewhere that has no shared alternation ancestor
    /// at all (see `branchPathsMutuallyExclusive`). A named group created
    /// while a branch is being parsed snapshots the live stack at that
    /// moment into its `GroupNameEntry.branch_path`.
    fn parseAlternation(self: *Self) ParseError!*Node {
        // The root disjunction is level 0; each group/lookaround body adds one.
        try self.enterNesting();
        defer self.nesting_depth -= 1;

        const alt_id = self.next_alt_id;
        self.next_alt_id += 1;

        try self.pushBranch(alt_id, 0);
        const left = try self.parseSequence();
        self.popBranch();

        // `result` owns everything parsed so far: `left` alone, then the
        // left-nested alternation `((a|b)|c)...`, so a failure at any point
        // frees exactly what was built (no node owned twice or by nobody).
        var result = left;
        errdefer result.deinit();

        // Handle alternations: a|b|c -> ((a|b)|c)
        var branch_index: u32 = 1;
        while (self.check(.pipe)) {
            try self.advance(); // consume '|'

            try self.pushBranch(alt_id, branch_index);
            const next = try self.parseSequence();
            self.popBranch();
            errdefer next.deinit();
            branch_index += 1;

            result = try Node.createAlternation(self.allocator, result, next);
        }

        return result;
    }

    /// Enter one more nesting level (the caller undoes it with
    /// `self.nesting_depth -= 1`). The root disjunction enters level 1 and
    /// isn't counted, so `max_nesting_depth` counts nested constructs.
    fn enterNesting(self: *Self) error{NestingTooDeep}!void {
        if (self.nesting_depth > self.max_nesting_depth) return error.NestingTooDeep;
        self.nesting_depth += 1;
    }

    /// Push one `BranchStep` onto `self.branch_stack`. See `parseAlternation`.
    fn pushBranch(self: *Self, alt_id: u32, branch_index: u32) !void {
        try self.branch_stack.append(self.allocator, .{ .alt_id = alt_id, .branch_index = branch_index });
    }

    /// Pop the top of `self.branch_stack`. See `parseAlternation`.
    fn popBranch(self: *Self) void {
        _ = self.branch_stack.pop();
    }

    /// The next capturing group's index (1-based). Indices are u16 (D9);
    /// past 65535 groups the pattern is rejected instead of wrapping (D16).
    fn nextGroupIndex(self: *Self) error{TooManyCaptures}!u16 {
        if (self.group_counter == std.math.maxInt(u16)) return error.TooManyCaptures;
        self.group_counter += 1;
        return self.group_counter;
    }

    /// Parse sequence: term*
    fn parseSequence(self: *Self) ParseError!*Node {
        var seq = try Node.createSequence(self.allocator);
        errdefer seq.deinit();

        while (true) {
            // Check for sequence terminators
            if (self.check(.pipe) or self.check(.rparen) or self.check(.eof)) {
                break;
            }

            const term = try self.parseTerm();
            errdefer term.deinit();

            try seq.appendChild(term);
        }

        // If sequence has only one child, return the child directly
        if (seq.children.items.len == 1) {
            const child = seq.children.items[0];
            seq.children.clearRetainingCapacity();
            seq.deinit();
            return child;
        }

        // Empty sequence is valid (matches empty string)
        return seq;
    }

    /// Parse term: atom quantifier?
    ///
    /// On the recursive path (`parseAlternation` -> `parseSequence` ->
    /// `parseTerm` -> `parseAtom` -> group -> `parseAlternation`), so it
    /// stays thin: the quantifier work lives in `parseQuantifierSuffix`,
    /// whose frame is only on the stack while it runs (F2a).
    fn parseTerm(self: *Self) ParseError!*Node {
        const atom = try self.parseAtom();
        return self.parseQuantifierSuffix(atom);
    }

    /// Wrap `atom` in the quantifier that follows it, if any. Owns `atom`:
    /// on error it is freed.
    noinline fn parseQuantifierSuffix(self: *Self, atom: *Node) ParseError!*Node {
        errdefer atom.deinit();

        // A lookbehind is never quantifiable; a lookahead only in Annex B
        // (non-`u`) patterns (QuantifiableAssertion).
        const quantifiable = switch (atom.type) {
            .lookbehind, .negative_lookbehind => false,
            .lookahead, .negative_lookahead => !self.lexer.unicode_mode,
            else => true,
        };
        if (!quantifiable and self.isQuantifierToken()) return error.InvalidQuantifier;

        // Check for quantifier (greedy)
        if (self.check(.star)) {
            try self.advance();
            return Node.createQuantifier(self.allocator, .star, atom);
        } else if (self.check(.plus)) {
            try self.advance();
            return Node.createQuantifier(self.allocator, .plus, atom);
        } else if (self.check(.question)) {
            try self.advance();
            return Node.createQuantifier(self.allocator, .question, atom);
        } else if (self.check(.repeat)) {
            const token = self.current_token;
            if (token.repeat_min > token.repeat_max) {
                return error.InvalidQuantifier;
            }
            try self.advance();
            // Check if followed by '?' for lazy quantifier
            if (self.check(.question)) {
                try self.advance();
                return Node.createLazyRepeat(self.allocator, atom, token.repeat_min, token.repeat_max);
            }
            return Node.createRepeat(self.allocator, atom, token.repeat_min, token.repeat_max);
        }
        // Check for lazy quantifiers
        else if (self.check(.lazy_star)) {
            try self.advance();
            return Node.createQuantifier(self.allocator, .lazy_star, atom);
        } else if (self.check(.lazy_plus)) {
            try self.advance();
            return Node.createQuantifier(self.allocator, .lazy_plus, atom);
        } else if (self.check(.lazy_question)) {
            try self.advance();
            return Node.createQuantifier(self.allocator, .lazy_question, atom);
        }
        // Check for possessive quantifiers
        else if (self.check(.possessive_star)) {
            try self.advance();
            return Node.createQuantifier(self.allocator, .possessive_star, atom);
        } else if (self.check(.possessive_plus)) {
            try self.advance();
            return Node.createQuantifier(self.allocator, .possessive_plus, atom);
        } else if (self.check(.possessive_question)) {
            try self.advance();
            return Node.createQuantifier(self.allocator, .possessive_question, atom);
        }

        return atom;
    }

    fn isQuantifierToken(self: *const Self) bool {
        return switch (self.current_token.type) {
            .star, .plus, .question, .repeat, .lazy_star, .lazy_plus, .lazy_question, .possessive_star, .possessive_plus, .possessive_question => true,
            else => false,
        };
    }

    /// Parse atom: char | '.' | group | charclass | anchor | escape
    ///
    /// Only dispatches (F2a). In Debug every branch's locals get their own
    /// stack slot, so a single switch holding both the recursive branches
    /// (groups, lookarounds) and the leaf ones (escapes, properties, names)
    /// put the whole switch's frame on the stack once per nesting level.
    /// Leaf tokens go to `parseLeafAtom` (`noinline`, off the recursive
    /// path); groups to `parseGroupAtom`, which keeps a small frame.
    fn parseAtom(self: *Self) ParseError!*Node {
        return switch (self.current_token.type) {
            .lparen,
            .named_group_start,
            .lookahead_start,
            .negative_lookahead_start,
            .non_capturing_group_start,
            .modifiers_group_start,
            .lookbehind_start,
            .negative_lookbehind_start,
            => self.parseGroupAtom(),
            .lbracket => self.parseCharClass(),
            else => self.parseLeafAtom(),
        };
    }

    /// Parse a group or lookaround: the opening token, its body (a nested
    /// disjunction) and the `)`. On the recursive path, so the per-kind
    /// work that isn't recursion (a named group's registration) lives in
    /// `noinline` helpers.
    fn parseGroupAtom(self: *Self) ParseError!*Node {
        const kind = self.current_token.type;
        const mod_add = self.current_token.mod_add;
        const mod_remove = self.current_token.mod_remove;
        const group_index: u16 = switch (kind) {
            .lparen => try self.nextGroupIndex(),
            .named_group_start => try self.registerNamedGroup(),
            else => 0,
        };
        // Named groups advanced past their opening token already
        // (`registerNamedGroup`).
        if (kind != .named_group_start) try self.advance();

        const inner = try self.parseAlternation();
        errdefer inner.deinit();

        _ = try self.consume(.rparen);

        return switch (kind) {
            .lparen, .named_group_start => Node.createGroup(self.allocator, inner, group_index),
            // Non-capturing groups don't take a group index.
            .non_capturing_group_start => Node.createNonCapturingGroup(self.allocator, inner),
            .modifiers_group_start => Node.createModifierGroup(self.allocator, inner, mod_add, mod_remove),
            .lookahead_start => Node.createLookahead(self.allocator, inner, false),
            .negative_lookahead_start => Node.createLookahead(self.allocator, inner, true),
            .lookbehind_start => Node.createLookbehind(self.allocator, inner, false),
            .negative_lookbehind_start => Node.createLookbehind(self.allocator, inner, true),
            else => unreachable,
        };
    }

    /// Consume a `(?<name>` token and register the name, returning the
    /// group's index. Registered before its body, in source order.
    noinline fn registerNamedGroup(self: *Self) ParseError!u16 {
        const raw = self.lexer.pattern[self.current_token.name_start..self.current_token.name_end];
        const name = try Lexer.decodeGroupName(self.allocator, raw);
        var name_owned = true; // until `group_names` takes it
        errdefer if (name_owned) self.allocator.free(name);
        try self.advance(); // consume '(?<name>'

        // A duplicate name is only a SyntaxError if the two groups
        // *aren't* provably mutually exclusive (different branches of a
        // shared enclosing alternation) -- see
        // `branchPathsMutuallyExclusive`. `self.branch_stack.items` right
        // now *is* this group's branch path (its own content hasn't been
        // parsed yet, so nothing from inside it has pushed anything onto
        // the stack).
        const current_path = self.branch_stack.items;
        for (self.group_names.items) |entry| {
            if (std.mem.eql(u8, entry.name, name) and
                !branchPathsMutuallyExclusive(entry.branch_path, current_path))
            {
                return error.DuplicateGroupName;
            }
        }
        const path_copy = try self.allocator.dupe(BranchStep, current_path);
        var path_owned = true; // until `group_names` takes it
        errdefer if (path_owned) self.allocator.free(path_copy);

        const group_index = try self.nextGroupIndex();

        try self.group_names.append(self.allocator, .{ .name = name, .index = group_index, .branch_path = path_copy });
        name_owned = false;
        path_owned = false;
        return group_index;
    }

    /// Parse an atom that doesn't recurse: characters, escapes, class
    /// shorthands, properties, anchors, backreferences. `noinline` keeps
    /// its frame off the recursive path (see `parseAtom`).
    noinline fn parseLeafAtom(self: *Self) ParseError!*Node {
        switch (self.current_token.type) {
            // Simple character
            .char => {
                const c = self.current_token.char_value;
                try self.advance();
                return Node.createChar(self.allocator, c);
            },

            // Escaped character
            .escaped_char => {
                const c = self.current_token.char_value;
                try self.advance();
                return Node.createChar(self.allocator, c);
            },

            // Escaped multi-byte code point (e.g. \u{1F600}): a sequence of
            // literal byte nodes, so the whole code point is quantified as a
            // single atomic unit (e.g. `\u{1F600}+` repeats all 4 bytes together).
            // `seq.char_value` is also set to the decoded code point -- an
            // ordinary multi-atom sequence (`"ab"`) never sets `char_value`
            // (it keeps the zero default), so `generateSequence` uses this as
            // an unambiguous "this sequence is one atomic multi-byte
            // character" marker, e.g. to look up its case-fold pair for
            // `case_insensitive` matching (see `generator.zig`).
            .multibyte_char => {
                const bytes = self.current_token.byte_seq;
                const len = self.current_token.byte_seq_len;
                try self.advance();
                if (len == 1) {
                    return Node.createChar(self.allocator, bytes[0]);
                }
                const seq = try Node.createSequence(self.allocator);
                errdefer seq.deinit();
                for (bytes[0..len]) |b| {
                    try seq.appendChild(try Node.createChar(self.allocator, b));
                }
                // The lexer only ever produces multibyte_char tokens after
                // successfully decoding them (WTF-8: a lone surrogate from a
                // `\uD800` escape included), so this can't fail here.
                seq.char_value = std.unicode.wtf8Decode(bytes[0..len]) catch unreachable;
                return seq;
            },

            // Dot (any character)
            .dot => {
                try self.advance();
                return Node.createDot(self.allocator);
            },

            // Character classes
            .digit => {
                try self.advance();
                // \d is equivalent to [0-9]
                return Node.createCharRange(self.allocator, DIGIT_RANGES[0][0], DIGIT_RANGES[0][1]);
            },

            .word => {
                try self.advance();
                // \w is [a-zA-Z0-9_]
                return self.createRangesClassNode(&WORD_RANGES, false);
            },

            .whitespace => {
                try self.advance();
                // \s is WhiteSpace + LineTerminator (see WHITESPACE_RANGES)
                return self.createRangesClassNode(&WHITESPACE_RANGES, false);
            },

            // Negated character classes
            .not_digit => {
                try self.advance();
                // \D is equivalent to [^0-9]
                const node = try Node.createCharRange(self.allocator, DIGIT_RANGES[0][0], DIGIT_RANGES[0][1]);
                node.inverted = true;
                return node;
            },

            .not_word => {
                try self.advance();
                // \W is [^a-zA-Z0-9_]
                return self.createRangesClassNode(&WORD_RANGES, true);
            },

            .not_whitespace => {
                try self.advance();
                // \S is the complement of \s
                return self.createRangesClassNode(&WHITESPACE_RANGES, true);
            },

            // Unicode property escapes \p{Name} / \P{Name}
            .unicode_prop, .not_unicode_prop => {
                const name = self.lexer.pattern[self.current_token.name_start..self.current_token.name_end];
                const negated = self.current_token.type == .not_unicode_prop;
                try self.advance();
                return self.resolveUnicodePropertyNode(name, negated);
            },

            // Anchors
            .line_start => {
                try self.advance();
                return Node.createAnchor(self.allocator, .anchor_start);
            },

            .line_end => {
                try self.advance();
                return Node.createAnchor(self.allocator, .anchor_end);
            },

            .word_boundary => {
                try self.advance();
                return Node.createAnchor(self.allocator, .word_boundary);
            },

            .not_word_boundary => {
                try self.advance();
                return Node.createAnchor(self.allocator, .not_word_boundary);
            },

            // Literal '-'. The lexer always tokenizes '-' as .hyphen (it has
            // no notion of "inside a character class"); parseCharClass
            // handles it specially there, and outside a class it's just a
            // literal hyphen character.
            .hyphen => {
                try self.advance();
                return Node.createChar(self.allocator, '-');
            },

            // Backreference
            .back_ref => {
                const group = self.current_token.backref_group;
                try self.advance();
                return Node.createBackRef(self.allocator, group);
            },

            // Named backreference \k<name>
            .named_back_ref => {
                const raw = self.lexer.pattern[self.current_token.name_start..self.current_token.name_end];
                const name = try Lexer.decodeGroupName(self.allocator, raw);
                errdefer self.allocator.free(name);
                try self.advance();

                // Resolved in `finish`, once every group is known.
                const node = try Node.createBackRef(self.allocator, 0);
                errdefer node.deinit();
                node.backref_named = true;
                try self.pending_named_refs.append(self.allocator, .{ .node = node, .name = name });
                return node;
            },

            else => {
                return error.UnexpectedToken;
            },
        }
    }

    /// Resolve a `\p{Name}`/`\P{Name}` escape's already-extracted `name` span
    /// to the right node type -- Script_Extensions (`Script_Extensions=`/
    /// `scx=` prefix), Script (`Script=`/`sc=` prefix), or General_Category /
    /// binary property (no recognized prefix, or a bare name). Shared by
    /// `parseAtom` (standalone `\p{...}`) and `parseCharClass` (`\p{...}` as
    /// a class member, e.g. `[\p{L}\d]`) so both stay in sync.
    fn resolveUnicodePropertyNode(self: *Self, name: []const u8, negated: bool) ParseError!*Node {
        if (properties.stripScriptExtensionsPrefix(name)) |script_name| {
            const idx = properties.resolveScript(script_name) orelse return error.UnknownUnicodeProperty;
            return Node.createUnicodeScriptExtensions(self.allocator, idx, negated);
        }

        if (properties.stripScriptPrefix(name)) |script_name| {
            const idx = properties.resolveScript(script_name) orelse return error.UnknownUnicodeProperty;
            return Node.createUnicodeScript(self.allocator, idx, negated);
        }

        const category = properties.resolveUnicodeProperty(name) orelse {
            // A property of strings is valid only under `v`, not negated;
            // elsewhere it is a SyntaxError. A build without them
            // (`-Dproperties_of_strings=false`) keeps Emoji_Keycap_Sequence
            // and makes the other six UnsupportedFeature.
            if (self.lexer.v_mode and !negated) {
                if (properties.resolveStringProperty(name)) |prop| {
                    if (!build_options.properties_of_strings and prop != .Emoji_Keycap_Sequence) return error.UnsupportedFeature;
                    return Node.createStringProperty(self.allocator, @backingInt(prop));
                }
            }
            return error.UnknownUnicodeProperty;
        };
        return Node.createUnicodeProperty(self.allocator, @backingInt(category), negated);
    }

    /// Parse character class: '[' '^'? charclass_item+ ']'
    ///
    /// The lexer has no built-in notion of "inside a class"; toggling
    /// `self.lexer.in_char_class` is entirely this function's
    /// responsibility. The token immediately following `[` is fetched by
    /// `consume(.lbracket)` while still in normal mode, so `^` is recognized
    /// as the negation marker (which `nextInClass` doesn't special-case). If
    /// that first token turns out not to be `^`, it was tokenized in the
    /// wrong mode (e.g. `*` would have come back as `.star` instead of a
    /// literal char) and must be re-fetched: rewind the lexer to that
    /// token's start position, switch modes, then advance again.
    ///
    /// Under `v`, `--` and `&&` at one level of a class are a SyntaxError
    /// whatever the operands: a class whose parse stops at something not
    /// implemented (`\q{…}`, a property of strings) is
    /// `MixedClassSetOperators` when it mixes them (F7c-4b), not
    /// `UnsupportedFeature`.
    ///
    /// Under `v`, a negated class whose contents may contain strings
    /// (MayContainStrings: `[^\q{ab}]`, `[^\p{Emoji_Keycap_Sequence}]`) is
    /// a SyntaxError, `InvalidClassSetOperand`.
    fn parseCharClass(self: *Self) ParseError!*Node {
        const body = self.current_token.position + 1; // after the `[`
        const class = self.parseCharClassBody() catch |err| {
            if (err == error.UnsupportedFeature and self.lexer.v_mode and
                classMixesSetOperators(self.lexer.pattern, body))
                return error.MixedClassSetOperators;
            return err;
        };
        if (class.inverted and contentsMayContainStrings(class)) {
            class.deinit();
            return error.InvalidClassSetOperand;
        }
        return class;
    }

    /// ECMA-262's MayContainStrings of a class's contents, its own `^`
    /// aside: a syntactic rule, not the strings the class ends up with. A
    /// union may when any member may; an intersection when every operand
    /// may; a difference when its first operand may. A `\q{...}` may when
    /// one of its strings isn't one character, and a property of strings
    /// always may. Only `v` builds the nodes that may.
    fn contentsMayContainStrings(n: *const Node) bool {
        return switch (n.type) {
            .char_class => for (n.children.items) |child| {
                if (mayContainStrings(child)) break true;
            } else false,
            .class_set_op => switch (@as(ast_mod.ClassSetOp, @fromBackingInt(@intCast(n.char_value)))) {
                .difference => mayContainStrings(n.children.items[0]),
                .intersection => for (n.children.items) |child| {
                    if (!mayContainStrings(child)) break false;
                } else true,
            },
            else => mayContainStrings(n),
        };
    }

    fn mayContainStrings(n: *const Node) bool {
        return switch (n.type) {
            .class_string, .string_property => true,
            // `[^...]` never contains strings (or is an error already).
            .char_class, .class_set_op => !n.inverted and contentsMayContainStrings(n),
            else => false,
        };
    }

    fn parseCharClassBody(self: *Self) ParseError!*Node {
        try self.enterNesting();
        defer self.nesting_depth -= 1;

        // The token immediately after `[` is fetched by `consume(.lbracket)`
        // while still in normal (non-class) mode, purely to check whether
        // it's `^` -- if not, it's discarded and re-fetched in class mode
        // below (see the doc comment above). That speculative fetch must
        // not trip strict `unicode_mode` escape validation: some characters
        // (e.g. `-`) are a valid class-mode identity-escape but not a valid
        // normal-mode one, and an error here would abort before the
        // rewind-and-retry ever runs. The real, authoritative tokenization
        // happens after the rewind, with `unicode_mode` restored, so this
        // doesn't mask a genuinely invalid escape inside the class.
        const saved_unicode_mode = self.lexer.unicode_mode;
        self.lexer.unicode_mode = false;
        _ = try self.consume(.lbracket);
        self.lexer.unicode_mode = saved_unicode_mode;

        // Check for negation (^ at the start of character class)
        // Note: lexer tokenizes ^ as line_start, so we check for that
        var inverted = false;
        if (self.check(.line_start)) {
            inverted = true;
            self.lexer.in_char_class = true;
            try self.advance();
        } else {
            self.lexer.rewindTo(self.current_token.position);
            self.lexer.in_char_class = true;
            try self.advance();
        }

        const class = try Node.createCharClass(self.allocator);
        // `class_owned` gates this errdefer off once ownership transfers to
        // `finishClassSetOp` below (which has its own `errdefer` for
        // whatever `left` it's given) -- otherwise both would fire on a
        // later failure there, double-freeing `class`.
        var class_owned = true;
        errdefer if (class_owned) class.deinit();
        class.inverted = inverted;

        // What the pattern wrote, one per loop turn (a shorthand is one
        // even when it splices several children), and whether one was a
        // range: an operand of `--`/`&&` is a single character, `\p{…}`,
        // shorthand or nested class, never a list or a range (F7c-4b).
        var items: usize = 0;
        var has_range = false;
        while (!self.check(.rbracket) and !self.check(.eof) and
            !self.check(.class_minus_minus) and !self.check(.class_and_and))
        {
            items += 1;
            if (self.isShorthandClassToken()) {
                // A shorthand class as a class member (e.g. `[a-c\d]`):
                // splice its members directly into the enclosing class. This
                // is correct under negation too, since JS defines a
                // character class as "union of ClassAtom sets, then apply
                // the outer negation" -- so a negated shorthand member
                // (`\D`/`\W`/`\S`) contributes its own complement, not a
                // second negation of the whole enclosing class.
                try self.appendShorthandToClass(class, self.current_token.type);
                try self.advance();
                try self.rejectClassEscapeRange();
            } else if (self.check(.unicode_prop) or self.check(.not_unicode_prop)) {
                // \p{...}/\P{...} as a class member (e.g. `[\p{L}\d]`). Like
                // a negated shorthand (`\D`/`\W`/`\S`), a `\P{...}` member's
                // negation is its own -- it contributes the property's
                // complement to the union, not a second negation of the
                // whole enclosing class (that's `class.inverted`, applied
                // once, by the lowering -- see `lower.zig`'s `lowerClass`).
                const name = self.lexer.pattern[self.current_token.name_start..self.current_token.name_end];
                const negated = self.current_token.type == .not_unicode_prop;
                try self.advance();
                {
                    const prop_node = try self.resolveUnicodePropertyNode(name, negated);
                    errdefer prop_node.deinit();
                    try class.appendChild(prop_node);
                }
                // Outside the block above: `class` owns `prop_node` now.
                try self.rejectClassEscapeRange();
            } else if (self.isClassCharToken()) {
                const first_char = self.classCharValue();
                try self.advance();

                // Check for range
                if (self.check(.hyphen)) {
                    try self.advance(); // consume '-'

                    if (self.isClassCharToken() or (!self.lexer.v_mode and self.check(.hyphen))) {
                        const last_char: u32 = if (self.check(.hyphen)) '-' else self.classCharValue();
                        try self.advance();

                        if (last_char < first_char) {
                            return error.InvalidCharRange;
                        }

                        const range = try Node.createCharRange(self.allocator, first_char, last_char);
                        errdefer range.deinit();
                        try class.appendChild(range);
                        has_range = true;
                    } else {
                        // Hyphen before ']' (or, in Annex B, before a class
                        // escape like `\d`): literal. Under `u` a class escape
                        // can't be a range endpoint. Under `v` `-` is a
                        // ClassSetSyntaxCharacter, never a literal: `[a-]`.
                        if (self.lexer.unicode_mode and !self.check(.rbracket)) return error.InvalidCharRange;
                        if (self.lexer.v_mode) return error.InvalidClassSetOperand;
                        try self.appendClassChar(class, first_char);
                        try self.appendClassChar(class, '-');
                    }
                } else {
                    // Single character
                    const char_node = try Node.createChar(self.allocator, first_char);
                    errdefer char_node.deinit();
                    try class.appendChild(char_node);
                }
            } else if (self.check(.hyphen)) {
                // A hyphen where a ClassAtom is expected is the atom `-`
                // itself: `[-a]`, or the start of a range such as `[--0]`.
                // Not under `v`, where `-` is a ClassSetSyntaxCharacter:
                // `[-]`, `[-a]`, `[a-z-]` are SyntaxErrors.
                if (self.lexer.v_mode) return error.InvalidClassSetOperand;
                try self.advance();
                if (self.check(.hyphen)) {
                    try self.advance(); // the range operator
                    if (self.isClassCharToken() or self.check(.hyphen)) {
                        const last_char: u32 = if (self.check(.hyphen)) '-' else self.classCharValue();
                        try self.advance();
                        if (last_char < '-') return error.InvalidCharRange;
                        const range = try Node.createCharRange(self.allocator, '-', last_char);
                        errdefer range.deinit();
                        try class.appendChild(range);
                        has_range = true;
                        continue;
                    }
                    if (self.lexer.unicode_mode and !self.check(.rbracket)) return error.InvalidCharRange;
                    try self.appendClassChar(class, '-');
                }
                try self.appendClassChar(class, '-');
            } else if (self.check(.class_string_open)) {
                // `\q{...}` (`v` only): its strings are members of the union.
                try self.parseClassStrings(class);
            } else if (self.lexer.v_mode and self.check(.lbracket)) {
                // A nested class (`v` only: elsewhere `[` is a literal here)
                // is a member of the union, `[[a]b]`, `[a[b]]`, `[[a][b]]`,
                // or the left operand of `--`/`&&` when it is the only one.
                const nested = try self.parseNestedOperand();
                errdefer nested.deinit();
                try class.appendChild(nested);
            } else {
                return error.UnexpectedToken;
            }
        }

        if (self.check(.class_minus_minus) or self.check(.class_and_and)) {
            // `[--a]`: an operator with no left operand is a SyntaxError
            // (the class's own errdefer frees it), and so is a list or a
            // range as the left operand (`[ab&&[c]]`, `[a-z--b]`): V8 and
            // ECMA-262 take a range as an operand only nested, `[[a-z]--b]`.
            if (items != 1 or has_range) return error.InvalidClassSetOperand;
            // A nested operand1 (`[[a-z]--b]`) stays the one child of
            // `class`, with its own `^`: the lowering takes a class's nested
            // member as its own set.
            //
            // `class.inverted` was set to the *outer* `^` above (correct
            // for an ordinary class), but a flat operand1 (as opposed to a
            // nested `[...]` operand1 with its own independent `^`) is
            // never itself negated -- that outer negation belongs solely to
            // the set-op result (`outer_negated`, passed separately below).
            // Leaving it set here would double-count it: once via
            // `lower.zig`'s `classSetOperand` reading this flag as operand1's own
            // negation, and again via `outer_negated`.
            class.inverted = false;
            class_owned = false;
            return try self.finishClassSetOp(class, inverted);
        }

        try self.consumeClassClose();

        // An empty class is valid ECMA-262 (D3): `[]` never matches and
        // `[^]` matches any character. The codegen handles both.
        return class;
    }

    /// Parse a nested `[...]` inside a `v`-mode class: a member of a union
    /// or an operand of `--`/`&&`. The nested `parseCharClass` is entered
    /// with `in_char_class` reset, so that its own `^`-negation lookahead
    /// fetches the token after `[` in normal mode (`nextInClass` doesn't
    /// special-case `^`, and a nested `[^...]` would lose its negation).
    /// Its `]` fetches the next token in normal mode too (it can't know it
    /// is still inside an outer class), so that token is rewound and
    /// re-read in class mode: `--`, `&&` and `]` tokenize as such, not as
    /// literal characters. The only place a nested class is parsed.
    fn parseNestedOperand(self: *Self) ParseError!*Node {
        self.lexer.in_char_class = false;
        const nested = blk: {
            self.nested_class_depth += 1;
            defer self.nested_class_depth -= 1;
            break :blk try self.parseCharClass();
        };
        self.lexer.rewindTo(self.current_token.position);
        self.lexer.in_char_class = true;
        // A lexer error on the token after the nested class must free it
        // (the caller owns it only once it is returned).
        self.advance() catch |err| {
            nested.deinit();
            return err;
        };
        return nested;
    }

    /// Consume a class's closing `]`, fetching the next token in normal
    /// (outside-a-class) mode. For a nested class that token is only a
    /// lookahead: the caller rewinds and re-reads it in class mode. It is
    /// fetched with `unicode_mode` off, since it is often the outer class's
    /// own `]`, which under `u` is a SyntaxError outside a class (D2) and
    /// would fail before the rewind (same reasoning as the `[` in
    /// `parseCharClass`). A top-level class's next token is authoritative,
    /// so there `unicode_mode` stays as it is (`[a]]` is still an error).
    fn consumeClassClose(self: *Self) ParseError!void {
        self.lexer.in_char_class = false;
        if (self.nested_class_depth == 0) {
            _ = try self.consume(.rbracket);
            return;
        }
        const saved_unicode_mode = self.lexer.unicode_mode;
        self.lexer.unicode_mode = false;
        defer self.lexer.unicode_mode = saved_unicode_mode;
        _ = try self.consume(.rbracket);
    }

    /// Finish parsing a `v`-mode class set operation (`[A--B--C]` /
    /// `[A&&B&&C]`) once operand1 (`left`) and its enclosing class's own
    /// negation (`outer_negated`, from a leading `^` on the *outermost*
    /// bracket -- distinct from either operand's own negation, if it's a
    /// `[^...]` nested class) are already parsed and `self.current_token` is
    /// the operator (`.class_minus_minus`/`.class_and_and`). Only ever called
    /// from `parseCharClass`, which already checked one of those two token
    /// types is current before calling this.
    ///
    /// ClassSubtraction and ClassIntersection are left-recursive in
    /// ECMA-262: a chain of one operator applies it from left to right. The
    /// node is n-ary (one operator, every operand a child), so a long chain
    /// costs no recursion depth in the parser, the lowering or `deinit`.
    fn finishClassSetOp(self: *Self, left: *Node, outer_negated: bool) ParseError!*Node {
        // `left_owned` gates the errdefer off once `left` is a child of
        // `node` (whose own errdefer would otherwise also free it).
        var left_owned = true;
        errdefer if (left_owned) left.deinit();
        const op: ast_mod.ClassSetOp = if (self.check(.class_minus_minus)) .difference else .intersection;
        const node = try Node.createClassSetOp(self.allocator, op, outer_negated);
        errdefer node.deinit();
        try node.appendChild(left);
        left_owned = false;

        while (true) {
            try self.advance(); // consume '--' or '&&'
            // `&&` is followed by [lookahead ≠ &]: `[a&&&b]` is a
            // SyntaxError, `[a&&\&]` isn't.
            if (op == .intersection and self.check(.char) and self.current_token.char_value == '&')
                return error.InvalidClassSetOperand;
            {
                const right = try self.parseClassSetOperand();
                errdefer right.deinit();
                try node.appendChild(right);
            }
            if (self.check(.class_minus_minus) or self.check(.class_and_and)) {
                // `--` and `&&` in one class is a SyntaxError.
                if (self.check(.class_minus_minus) != (op == .difference)) return error.MixedClassSetOperators;
                continue;
            }
            // An operand is one item: `[a--b-c]`, `[a--[b]c]` are
            // SyntaxErrors. The end of the pattern is the missing `]`.
            if (!self.check(.rbracket) and !self.check(.eof)) return error.InvalidClassSetOperand;
            break;
        }

        try self.consumeClassClose();
        return node;
    }

    /// Parse an operand of `--`/`&&` after the operator: a nested `[...]`
    /// class (which may itself be `[^...]`-negated), a `\p{...}`/`\P{...}`
    /// atom, a shorthand (`[\w--\d]`) or a single character
    /// (`[\p{L}--a]`). A character or a shorthand is a one-member class,
    /// the same shape a flat operand1 has.
    fn parseClassSetOperand(self: *Self) ParseError!*Node {
        if (self.check(.lbracket)) return self.parseNestedOperand();
        if (self.check(.unicode_prop) or self.check(.not_unicode_prop)) {
            const name = self.lexer.pattern[self.current_token.name_start..self.current_token.name_end];
            const negated = self.current_token.type == .not_unicode_prop;
            try self.advance();
            return self.resolveUnicodePropertyNode(name, negated);
        }
        if (self.isClassCharToken() or self.isShorthandClassToken() or self.check(.class_string_open)) {
            const class = try Node.createCharClass(self.allocator);
            errdefer class.deinit();
            if (self.check(.class_string_open)) {
                try self.parseClassStrings(class);
                return class;
            }
            if (self.isShorthandClassToken())
                try self.appendShorthandToClass(class, self.current_token.type)
            else
                try self.appendClassChar(class, self.classCharValue());
            try self.advance();
            return class;
        }
        // `]`, an operator, the end: a missing operand.
        return error.InvalidClassSetOperand;
    }

    /// `\q{...}` (ClassStringDisjunction, `v` only), entered on its `\q{`
    /// token: its `|`-separated strings, each a list of ClassSetCharacters
    /// (none for the empty string), appended to `class`. A string of one
    /// character is that character (`[\q{a}]` is `[a]`, so `[^\q{a}]` is
    /// valid); the others are `class_string` nodes. The `|` and the `}` are
    /// read from the pattern here (inside a class the lexer rejects them);
    /// every character through the lexer, with the class's rules
    /// (`[\q{(}]`, `[\q{a-b}]`, `[\q{\d}]` are SyntaxErrors). Leaves the
    /// token after the `}` current.
    fn parseClassStrings(self: *Self, class: *Node) ParseError!void {
        const pattern = self.lexer.pattern;
        var string = try Node.createClassString(self.allocator);
        var string_owned = true;
        errdefer if (string_owned) string.deinit();
        while (true) {
            if (self.lexer.pos >= pattern.len) return error.UnmatchedBracket;
            const c = pattern[self.lexer.pos];
            if (c == '|' or c == '}') {
                self.lexer.pos += 1;
                string_owned = false;
                if (string.children.items.len == 1) {
                    const char = string.children.pop().?;
                    string.deinit();
                    errdefer char.deinit();
                    try class.appendChild(char);
                } else {
                    errdefer string.deinit();
                    try class.appendChild(string);
                }
                if (c == '}') break;
                string = try Node.createClassString(self.allocator);
                string_owned = true;
                continue;
            }
            try self.advance();
            if (!self.isClassCharToken()) return error.InvalidClassSetOperand;
            try self.appendClassChar(string, self.classCharValue());
        }
        try self.advance();
    }

    /// Whether the current token can appear as a character-class member or
    /// range endpoint: a plain char, an escaped char (`\x41`, `\n`, ...), or
    /// a multi-byte Unicode code point (`\u{1F600}`, or a literal non-ASCII
    /// character in the pattern).
    /// Under `u`, a class escape (`\d`, `\p{..}`, ...) just parsed as a class
    /// member can't start a range: `[\d-a]` is a SyntaxError (Annex B reads
    /// the `-` as a literal). A `-` right before `]` is still a literal
    /// (but not under `v`: the loop's next turn rejects it, `[\d-]`).
    fn rejectClassEscapeRange(self: *Self) ParseError!void {
        if (!self.lexer.unicode_mode or !self.check(.hyphen)) return;
        const saved = self.lexer.pos;
        const after = try self.lexer.next();
        self.lexer.rewindTo(saved);
        if (after.type != .rbracket) return error.InvalidCharRange;
    }

    /// Append a single-character member to `class`. Its own scope for the
    /// errdefer: once appended, `class` owns the node, so a later failure in
    /// the caller must not free it a second time.
    fn appendClassChar(self: *Self, class: *Node, cp: u32) !void {
        const node = try Node.createChar(self.allocator, cp);
        errdefer node.deinit();
        try class.appendChild(node);
    }

    fn isClassCharToken(self: *Self) bool {
        return self.check(.char) or self.check(.escaped_char) or self.check(.multibyte_char);
    }

    /// Whether the current token is a shorthand class (`\d`, `\D`, `\w`,
    /// `\W`, `\s`, `\S`) appearing as a member of an enclosing `[...]`.
    fn isShorthandClassToken(self: *Self) bool {
        return self.check(.digit) or self.check(.not_digit) or
            self.check(.word) or self.check(.not_word) or
            self.check(.whitespace) or self.check(.not_whitespace);
    }

    /// Append a shorthand class's members to an enclosing character class.
    /// Negated shorthands (`\D`/`\W`/`\S`) contribute their complement over
    /// all code points, not a `class.inverted` flip -- see `parseCharClass`.
    fn appendShorthandToClass(self: *Self, class: *Node, token_type: TokenType) !void {
        switch (token_type) {
            .digit => try self.appendRangesToClass(class, &DIGIT_RANGES),
            .word => try self.appendRangesToClass(class, &WORD_RANGES),
            .whitespace => try self.appendRangesToClass(class, &WHITESPACE_RANGES),
            .not_digit => {
                var buf: [DIGIT_RANGES.len + 1][2]u32 = undefined;
                try self.appendRangesToClass(class, complementRanges(&DIGIT_RANGES, &buf));
            },
            .not_word => {
                var buf: [WORD_RANGES.len + 1][2]u32 = undefined;
                const first = class.children.items.len;
                try self.appendRangesToClass(class, complementRanges(&WORD_RANGES, &buf));
                for (class.children.items[first..]) |range| range.not_word = true;
            },
            .not_whitespace => {
                var buf: [WHITESPACE_RANGES.len + 1][2]u32 = undefined;
                try self.appendRangesToClass(class, complementRanges(&WHITESPACE_RANGES, &buf));
            },
            else => unreachable,
        }
    }

    /// Append each code point range as a `char_range` child node.
    fn appendRangesToClass(self: *Self, class: *Node, ranges: []const [2]u32) !void {
        for (ranges) |r| {
            const range = try Node.createCharRange(self.allocator, r[0], r[1]);
            errdefer range.deinit();
            try class.appendChild(range);
        }
    }

    /// Build a standalone `char_class` node (optionally negated) from a list
    /// of byte ranges -- used for the standalone `\w`/`\W`/`\s`/`\S` atoms.
    fn createRangesClassNode(self: *Self, ranges: []const [2]u32, inverted: bool) !*Node {
        const class = try Node.createCharClass(self.allocator);
        errdefer class.deinit();
        class.inverted = inverted;
        try self.appendRangesToClass(class, ranges);
        return class;
    }

    /// Get the code point value of the current token (must satisfy
    /// isClassCharToken).
    fn classCharValue(self: *Self) u32 {
        if (self.current_token.type == .multibyte_char) {
            const bytes = self.current_token.byte_seq[0..self.current_token.byte_seq_len];
            // The lexer only ever produces multibyte_char tokens after
            // successfully decoding them (WTF-8, see `parseAtom`), so this
            // can't fail here.
            return std.unicode.wtf8Decode(bytes) catch unreachable;
        }
        return self.current_token.char_value;
    }
};

// =============================================================================
// Tests
// =============================================================================

test "Parser: simple character" {
    const pattern = "a";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.char, root.type);
    try std.testing.expectEqual(@as(u32, 'a'), root.char_value);
}

test "Parser: sequence" {
    const pattern = "abc";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.sequence, root.type);
    try std.testing.expectEqual(@as(usize, 3), root.children.items.len);
    try std.testing.expectEqual(@as(u32, 'a'), root.children.items[0].char_value);
    try std.testing.expectEqual(@as(u32, 'b'), root.children.items[1].char_value);
    try std.testing.expectEqual(@as(u32, 'c'), root.children.items[2].char_value);
}

test "Parser: alternation" {
    const pattern = "a|b";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.alternation, root.type);
    try std.testing.expectEqual(@as(usize, 2), root.children.items.len);
    try std.testing.expectEqual(NodeType.char, root.children.items[0].type);
    try std.testing.expectEqual(NodeType.char, root.children.items[1].type);
}

test "Parser: star quantifier" {
    const pattern = "a*";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.star, root.type);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);
    try std.testing.expectEqual(NodeType.char, root.children.items[0].type);
}

test "Parser: plus quantifier" {
    const pattern = "a+";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.plus, root.type);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);
}

test "Parser: question quantifier" {
    const pattern = "a?";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.question, root.type);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);
}

test "Parser: repeat quantifier" {
    const pattern = "a{2,5}";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.repeat, root.type);
    try std.testing.expectEqual(@as(u32, 2), root.repeat_min);
    try std.testing.expectEqual(@as(u32, 5), root.repeat_max);
}

test "Parser: dot" {
    const pattern = ".";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.dot, root.type);
}

test "Parser: anchors" {
    {
        const pattern = "^a";
        var lexer = Lexer.init(pattern);
        var parser = try Parser.init(std.testing.allocator, &lexer);
        defer parser.deinit();
        const root = try parser.parse();
        defer root.deinit();

        try std.testing.expectEqual(NodeType.sequence, root.type);
        try std.testing.expectEqual(NodeType.anchor_start, root.children.items[0].type);
    }

    {
        const pattern = "a$";
        var lexer = Lexer.init(pattern);
        var parser = try Parser.init(std.testing.allocator, &lexer);
        defer parser.deinit();
        const root = try parser.parse();
        defer root.deinit();

        try std.testing.expectEqual(NodeType.sequence, root.type);
        try std.testing.expectEqual(NodeType.anchor_end, root.children.items[1].type);
    }
}

test "Parser: group" {
    const pattern = "(ab)";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.group, root.type);
    try std.testing.expectEqual(@as(u8, 1), root.group_index);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);

    const inner = root.children.items[0];
    try std.testing.expectEqual(NodeType.sequence, inner.type);
}

test "Parser: character class simple" {
    const pattern = "[abc]";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.char_class, root.type);
    try std.testing.expectEqual(@as(usize, 3), root.children.items.len);
}

test "Parser: character class range" {
    const pattern = "[a-z]";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.char_class, root.type);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);

    const range = root.children.items[0];
    try std.testing.expectEqual(NodeType.char_range, range.type);
    try std.testing.expectEqual(@as(u32, 'a'), range.range_start);
    try std.testing.expectEqual(@as(u32, 'z'), range.range_end);
}

test "Parser: complex pattern" {
    // Pattern: (a|b)+
    const pattern = "(a|b)+";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.plus, root.type);

    const group = root.children.items[0];
    try std.testing.expectEqual(NodeType.group, group.type);

    const alt = group.children.items[0];
    try std.testing.expectEqual(NodeType.alternation, alt.type);
}

test "Parser: escaped characters" {
    const pattern = "\\n\\t\\.";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.sequence, root.type);
    try std.testing.expectEqual(@as(usize, 3), root.children.items.len);
}

test "Parser: digit class" {
    const pattern = "\\d";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.char_range, root.type);
    try std.testing.expectEqual(@as(u32, '0'), root.range_start);
    try std.testing.expectEqual(@as(u32, '9'), root.range_end);
}

test "Parser: multiple alternations" {
    const pattern = "a|b|c";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    // Should create nested alternations
    try std.testing.expectEqual(NodeType.alternation, root.type);
}

test "Parser: empty pattern" {
    const pattern = "";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    // Empty pattern creates empty sequence
    try std.testing.expectEqual(NodeType.sequence, root.type);
    try std.testing.expectEqual(@as(usize, 0), root.children.items.len);
}

test "Parser: unmatched paren error" {
    const pattern = "(abc";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    try std.testing.expectError(error.UnexpectedToken, parser.parse());
}

test "Parser: invalid char range" {
    const pattern = "[z-a]";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    try std.testing.expectError(error.InvalidCharRange, parser.parse());
}

test "Parser: hyphen as range endpoint outside v mode" {
    // [a--z]: range 'a'..'-' (0x61 > 0x2D) is out of order -> InvalidCharRange.
    for ([_]bool{ false, true }) |u| {
        var lexer = Lexer.init("[a--z]");
        lexer.unicode_mode = u;
        var parser = try Parser.init(std.testing.allocator, &lexer);
        defer parser.deinit();
        try std.testing.expectError(error.InvalidCharRange, parser.parse());
    }
    // [!--z]: valid range '!'..'-' followed by literal 'z'.
    for ([_]bool{ false, true }) |u| {
        var lexer = Lexer.init("[!--z]");
        lexer.unicode_mode = u;
        var parser = try Parser.init(std.testing.allocator, &lexer);
        defer parser.deinit();
        const root = try parser.parse();
        defer root.deinit();
        try std.testing.expectEqual(@as(usize, 2), root.children.items.len);
        try std.testing.expectEqual(NodeType.char_range, root.children.items[0].type);
        try std.testing.expectEqual(@as(u32, '!'), root.children.items[0].range_start);
        try std.testing.expectEqual(@as(u32, '-'), root.children.items[0].range_end);
        try std.testing.expectEqual(NodeType.char, root.children.items[1].type);
        try std.testing.expectEqual(@as(u32, 'z'), root.children.items[1].char_value);
    }
    // [---]: valid range '-'..'-'.
    for ([_]bool{ false, true }) |u| {
        var lexer = Lexer.init("[---]");
        lexer.unicode_mode = u;
        var parser = try Parser.init(std.testing.allocator, &lexer);
        defer parser.deinit();
        const root = try parser.parse();
        defer root.deinit();
        try std.testing.expectEqual(@as(usize, 1), root.children.items.len);
        try std.testing.expectEqual(NodeType.char_range, root.children.items[0].type);
        try std.testing.expectEqual(@as(u32, '-'), root.children.items[0].range_start);
        try std.testing.expectEqual(@as(u32, '-'), root.children.items[0].range_end);
    }
}

test "Parser: lazy star quantifier" {
    const pattern = "a*?";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.lazy_star, root.type);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);
    try std.testing.expectEqual(NodeType.char, root.children.items[0].type);
}

test "Parser: lazy plus quantifier" {
    const pattern = "a+?";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.lazy_plus, root.type);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);
}

test "Parser: lazy question quantifier" {
    const pattern = "a??";
    var lexer = Lexer.init(pattern);
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.lazy_question, root.type);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);
}

test "Parser: possessive star quantifier" {
    const pattern = "a*+";
    var lexer = Lexer.init(pattern);
    lexer.possessive = true; // opt-in extension (D8)
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.possessive_star, root.type);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);
    try std.testing.expectEqual(NodeType.char, root.children.items[0].type);
}

test "Parser: possessive plus quantifier" {
    const pattern = "a++";
    var lexer = Lexer.init(pattern);
    lexer.possessive = true; // opt-in extension (D8)
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.possessive_plus, root.type);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);
}

test "Parser: possessive question quantifier" {
    const pattern = "a?+";
    var lexer = Lexer.init(pattern);
    lexer.possessive = true; // opt-in extension (D8)
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();

    const root = try parser.parse();
    defer root.deinit();

    try std.testing.expectEqual(NodeType.possessive_question, root.type);
    try std.testing.expectEqual(@as(usize, 1), root.children.items.len);
}

// =============================================================================
// Nesting limit (MAX_NESTING_DEPTH, docs/REGEX_TIERS_PLAN.md F0d)
// =============================================================================

/// `depth` nested `open ... )` around `a`, parsed with `limit` on a thread
/// with `stack_size` bytes of stack. Returns the parse error, if any.
fn parseNestedOnStack(open: []const u8, depth: usize, limit: u32, stack_size: usize) !?anyerror {
    const Ctx = struct {
        pattern: []const u8,
        limit: u32,
        result: ?anyerror = null,
        setup_error: ?anyerror = null,

        fn run(ctx: *@This()) void {
            var lexer = Lexer.init(ctx.pattern);
            var parser = Parser.init(std.testing.allocator, &lexer) catch |e| {
                ctx.result = e;
                return;
            };
            defer parser.deinit();
            parser.max_nesting_depth = ctx.limit;
            const root = parser.parse() catch |e| {
                ctx.result = e;
                return;
            };
            root.deinit();
        }
    };
    var pattern: std.ArrayList(u8) = .empty;
    defer pattern.deinit(std.testing.allocator);
    for (0..depth) |_| try pattern.appendSlice(std.testing.allocator, open);
    try pattern.append(std.testing.allocator, 'a');
    for (0..depth) |_| try pattern.append(std.testing.allocator, ')');

    var ctx = Ctx{ .pattern = pattern.items, .limit = limit };
    const t = try std.Thread.spawn(.{ .stack_size = stack_size }, Ctx.run, .{&ctx});
    t.join();
    return ctx.result;
}

/// Whether the class whose body starts at `body` (the byte after its `[`)
/// has both `--` and `&&` at its own level, read as the `v` lexer reads
/// them (`nextInClass`): a pair takes 2 bytes, `\` escapes the next
/// character, `\p{…}`/`\P{…}`/`\q{…}`/`\u{…}` are skipped whole, and a
/// nested `[…]` is another level. Only asked when the class's parse already
/// failed, so the pattern is not required to be well formed.
fn classMixesSetOperators(pattern: []const u8, body: usize) bool {
    var minus = false;
    var and_and = false;
    var depth: usize = 0;
    var i = body;
    while (i < pattern.len) {
        switch (pattern[i]) {
            '\\' => {
                i += 2;
                if (i < pattern.len and pattern[i] == '{' and
                    std.mem.indexOfScalar(u8, "pPqu", pattern[i - 1]) != null)
                {
                    i = if (std.mem.indexOfScalarPos(u8, pattern, i, '}')) |end| end + 1 else pattern.len;
                }
                continue;
            },
            '[' => depth += 1,
            ']' => {
                if (depth == 0) break;
                depth -= 1;
            },
            '-', '&' => |c| if (i + 1 < pattern.len and pattern[i + 1] == c) {
                if (depth == 0) {
                    if (c == '-') minus = true else and_and = true;
                }
                i += 2;
                continue;
            },
            else => {},
        }
        i += 1;
    }
    return minus and and_and;
}

test "classMixesSetOperators reads one level of a v class (F7c-4b)" {
    const T = struct {
        fn mixes(class: []const u8) bool {
            return classMixesSetOperators(class, 1);
        }
    };
    try std.testing.expect(T.mixes("[a--b&&c]"));
    try std.testing.expect(T.mixes("[a&&b--c]"));
    try std.testing.expect(T.mixes("[\\w&&\\d--x]"));
    try std.testing.expect(T.mixes("[[a]--[b]--[c]&&[d]]"));
    try std.testing.expect(!T.mixes("[a--b--c]"));
    try std.testing.expect(!T.mixes("[[a]&&[b]]"));
    // Another level, or escaped, is not this class's operator.
    try std.testing.expect(!T.mixes("[[a--b]&&c]"));
    try std.testing.expect(!T.mixes("[a\\-\\-b&&c]"));
    try std.testing.expect(!T.mixes("[\\p{L}&&\\q{a--b}]"));
    // The class ends at its `]`: what follows is outside it.
    try std.testing.expect(!T.mixes("[a--b][c&&d]"));
    // A pattern cut short doesn't read past its end.
    try std.testing.expect(!T.mixes("[a--b\\"));
    try std.testing.expect(!T.mixes("[a&&\\p{"));
}

test "Parser: nesting limit is enforced for groups and lookarounds (any build mode)" {
    // 30 levels (~487 KB of stack in Debug, ~41 KB in ReleaseSafe) fit on a
    // 1 MiB thread in every build mode, so the limit is lowered to 30 here to
    // exercise it in Debug too.
    const opens = [_][]const u8{ "(", "(?:", "(?=", "(?<=" };
    for (opens) |open| {
        try std.testing.expectEqual(@as(?anyerror, null), try parseNestedOnStack(open, 30, 30, 1 << 20));
        try std.testing.expectEqual(@as(?anyerror, error.NestingTooDeep), try parseNestedOnStack(open, 31, 30, 1 << 20));
    }
}

test "Parser: a character class counts as a nesting level" {
    var lexer = Lexer.init("((([a])))");
    var parser = try Parser.init(std.testing.allocator, &lexer);
    defer parser.deinit();
    parser.max_nesting_depth = 3;
    try std.testing.expectError(error.NestingTooDeep, parser.parse());
}

test "Parser: MAX_NESTING_DEPTH levels fit in a 1 MiB stack" {
    // Reachable since F1c, when the branch tracking left the stack. Since
    // F2a a level takes ~1.7 KiB in Debug and ~0.5 KiB in ReleaseSafe
    // (~440 / ~125 KiB for 256 levels), so this runs in every mode.
    try std.testing.expectEqual(@as(?anyerror, null), try parseNestedOnStack("(", MAX_NESTING_DEPTH, MAX_NESTING_DEPTH, 1 << 20));
    try std.testing.expectEqual(@as(?anyerror, error.NestingTooDeep), try parseNestedOnStack("(", MAX_NESTING_DEPTH + 1, MAX_NESTING_DEPTH, 1 << 20));
    try std.testing.expectEqual(@as(?anyerror, null), try parseNestedOnStack("(?:", MAX_NESTING_DEPTH, MAX_NESTING_DEPTH, 1 << 20));
    try std.testing.expectEqual(@as(?anyerror, null), try parseNestedOnStack("(?<=", MAX_NESTING_DEPTH, MAX_NESTING_DEPTH, 1 << 20));
}
