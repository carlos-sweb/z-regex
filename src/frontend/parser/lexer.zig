//! Lexer for regex patterns
//!
//! This module tokenizes regex patterns into a stream of tokens
//! for consumption by the parser.

const std = @import("std");
const properties = @import("unicode").properties;
const Allocator = std.mem.Allocator;

/// Token types in regex syntax
pub const TokenType = enum {
    // Literals
    char, // Regular character
    escaped_char, // \n, \t, \x41, \cA, \0, ...
    multibyte_char, // a \u{H+}/\uHHHH escape, or a literal input character, whose code point needs multiple UTF-8 bytes

    // Character classes
    dot, // .
    digit, // \d
    not_digit, // \D
    word, // \w
    not_word, // \W
    whitespace, // \s
    not_whitespace, // \S
    unicode_prop, // \p{Name}
    not_unicode_prop, // \P{Name}

    // Anchors
    line_start, // ^
    line_end, // $
    word_boundary, // \b
    not_word_boundary, // \B

    // Backreferences
    back_ref, // \1, \2, ..., \9
    named_back_ref, // \k<name>

    // Quantifiers (greedy)
    star, // *
    plus, // +
    question, // ?
    repeat, // {n,m}

    // Lazy quantifiers
    lazy_star, // *?
    lazy_plus, // +?
    lazy_question, // ??

    // Possessive quantifiers (eager/atomic)
    possessive_star, // *+
    possessive_plus, // ++
    possessive_question, // ?+

    // Groups and alternation
    lparen, // (
    rparen, // )
    pipe, // |

    // Lookahead assertions
    lookahead_start, // (?=
    negative_lookahead_start, // (?!

    // Lookbehind assertions
    lookbehind_start, // (?<=
    negative_lookbehind_start, // (?<!

    // Non-capturing groups
    non_capturing_group_start, // (?:
    modifiers_group_start, // (?ims-ims:

    // Named capturing groups
    named_group_start, // (?<name>

    // Character sets
    lbracket, // [
    rbracket, // ]
    caret, // ^ (inside brackets)
    hyphen, // - (inside brackets)
    // `v` mode (Unicode Sets) class set operators, only tokenized as such
    // inside a class -- see `nextInClass`.
    class_minus_minus, // -- (class set difference)
    class_and_and, // && (class set intersection)
    class_string_open, // \q{ (ClassStringDisjunction; the parser reads the rest)

    // Special
    eof,
};

/// Token with type and associated data
pub const Token = struct {
    type: TokenType,
    position: usize,

    /// Character value (for char, escaped_char)
    char_value: u32 = 0,

    /// Repeat counts (for repeat token)
    repeat_min: u32 = 0,
    repeat_max: u32 = 0,

    /// Backreference group number (for back_ref token)
    backref_group: u16 = 0,

    /// UTF-8 byte sequence (for multibyte_char token, e.g. a \u{...} escape
    /// whose code point doesn't fit in a single byte)
    byte_seq: [4]u8 = undefined,
    byte_seq_len: u3 = 0,

    /// Byte range of a group name in the original pattern (for
    /// named_group_start and named_back_ref tokens)
    name_start: usize = 0,
    name_end: usize = 0,

    /// RegExp modifier flags for `modifiers_group_start` (bit 0 = i, bit 1 = m, bit 2 = s)
    mod_add: u3 = 0,
    mod_remove: u3 = 0,

    /// Create a simple token
    pub fn simple(token_type: TokenType, pos: usize) Token {
        return .{ .type = token_type, .position = pos };
    }

    /// Create a character token
    pub fn char_token(c: u32, pos: usize) Token {
        return .{ .type = .char, .position = pos, .char_value = c };
    }

    /// Create an escaped character token
    pub fn escaped(c: u32, pos: usize) Token {
        return .{ .type = .escaped_char, .position = pos, .char_value = c };
    }

    /// Create an escaped multi-byte token (UTF-8 encoded code point)
    pub fn multibyteChar(bytes: [4]u8, len: u3, pos: usize) Token {
        return .{ .type = .multibyte_char, .position = pos, .byte_seq = bytes, .byte_seq_len = len };
    }

    /// Create a named-group-start token `(?<name>`
    pub fn namedGroupStart(name_start: usize, name_end: usize, pos: usize) Token {
        return .{ .type = .named_group_start, .position = pos, .name_start = name_start, .name_end = name_end };
    }

    /// Create a modifiers-group-start token `(?ims-ims:`
    pub fn modifiersGroupStart(add: u3, remove: u3, pos: usize) Token {
        return .{ .type = .modifiers_group_start, .position = pos, .mod_add = add, .mod_remove = remove };
    }

    /// Create a named-backreference token `\k<name>`
    pub fn namedBackRef(name_start: usize, name_end: usize, pos: usize) Token {
        return .{ .type = .named_back_ref, .position = pos, .name_start = name_start, .name_end = name_end };
    }

    /// Create a Unicode property token `\p{Name}` / `\P{Name}`
    pub fn unicodeProp(negated: bool, name_start: usize, name_end: usize, pos: usize) Token {
        return .{
            .type = if (negated) .not_unicode_prop else .unicode_prop,
            .position = pos,
            .name_start = name_start,
            .name_end = name_end,
        };
    }

    /// Create a repeat token
    pub fn repeat_token(min: u32, max: u32, pos: usize) Token {
        return .{
            .type = .repeat,
            .position = pos,
            .repeat_min = min,
            .repeat_max = max,
        };
    }

    /// Create a backreference token
    pub fn backref_token(group: u16, pos: usize) Token {
        return .{
            .type = .back_ref,
            .position = pos,
            .backref_group = group,
        };
    }
};

/// Lexer for tokenizing regex patterns
/// A `{...}` quantifier the lexer accepts with a meaning ECMA-262 doesn't
/// give it (docs/REGEX_TIERS_PLAN.md §2.3). Recorded, not corrected. D1
/// (`{,5}` read as `{0,5}`) was one until F1b; it is now literal text
/// (Annex B) or a SyntaxError (`u`).
pub const QuantifierDeviation = enum {
    /// D10: minimum above `MAX_REPEAT_UNROLL`, silently clamped (F5).
    min_clamped,
};

pub const Lexer = struct {
    pattern: []const u8,
    pos: usize,
    /// Set by the parser while inside `[...]`. Most regex metacharacters
    /// (`. * + ? ( ) | ^ $ { }`) are literal characters there, unlike
    /// everywhere else in the pattern -- see `nextInClass`. The parser is
    /// responsible for toggling this (it already consumes `[` and an
    /// optional leading `^` negation marker itself before any class-body
    /// tokens are requested, and `]`/`eof` end class-body tokenization).
    in_char_class: bool = false,

    /// Set by `compiler.zig::compile()` from `CompileOptions.unicode` before
    /// parsing starts (same "public field the owner toggles externally"
    /// pattern as `in_char_class`, since `Lexer.init` takes no options).
    /// When true, `parseEscape`/`parseClassEscape` reject an unrecognized
    /// escaped character (`error.InvalidEscape`) instead of the
    /// Annex-B-style literal-character fallback used everywhere else in
    /// this lexer -- see `isStrictIdentityEscape`.
    unicode_mode: bool = false,

    /// Set by `compiler.zig::compile()` from `CompileOptions.v` before
    /// parsing starts (same pattern as `unicode_mode`). When true,
    /// `nextInClass` recognizes `--`/`&&` (class set difference/
    /// intersection) and `[` (nested class) as their own tokens instead of
    /// literal characters -- see `parser.zig::parseCharClass`'s handling of
    /// `.class_minus_minus`/`.class_and_and`.
    v_mode: bool = false,

    /// Set by `lower.Frontend` for a pattern without `u` or `v` (F3d): a
    /// pattern character above U+FFFF is two UTF-16 code units there, so it
    /// is returned as two tokens, its lead and its trail surrogate. The
    /// point between them is `pos` = `b+2` of the 4-byte sequence at `b`
    /// (the `subject` module's convention), so `rewindTo` needs no extra
    /// state. Separate from `unicode_mode`, which the parser switches off
    /// for its lookahead after `[` and a nested `]`.
    code_units: bool = false,

    /// The trail half still to return after a `\u{...}` escape above U+FFFF
    /// in `code_units` mode (0: none). Cleared by `rewindTo`.
    pending_trail: u16 = 0,

    /// First quantifier this lexer accepted whose current meaning is known
    /// to deviate from ECMA-262 (see `QuantifierDeviation`), and where it
    /// starts. Pure instrumentation for `analysis/classify.zig`: tokenization
    /// is unaffected. Cleared by `rewindTo` when the parser discards a
    /// speculatively fetched token, so a `{,5}` that is really class content
    /// (`[{,5}]`) isn't reported.
    deviation: ?QuantifierDeviation = null,
    deviation_pos: usize = 0,

    /// ECMA-262's `[N]` grammar parameter: set by the parser (from
    /// `scanGroups`) when `unicode_mode` is on or the pattern has any named
    /// group. Under it `\k` must be a well-formed `\k<GroupName>`
    /// (SyntaxError otherwise); without it `\k` is an Annex B identity
    /// escape.
    named_groups: bool = false,

    /// Opt-in extension (D8, F1b): read `*+`, `++`, `?+` as possessive
    /// quantifiers. Off by default, as in ECMA-262, where `a*+` is a
    /// SyntaxError (the `+` has nothing to repeat). Set by `compile()` from
    /// `CompileOptions.possessive`.
    possessive: bool = false,

    /// Total number of capturing groups in the whole pattern (from
    /// `scanGroups`, so it counts groups that appear after a reference).
    /// Under `unicode_mode` a `\N` with N greater than this is a SyntaxError.
    group_total: u32 = 0,

    const Self = @This();

    pub const GroupScan = struct { count: u32 = 0, has_named: bool = false };

    /// Pre-scan the pattern for its capturing groups, as ECMA-262 does
    /// before parsing (it needs the total count for `\N` and whether any
    /// group is named for `\k`). Skips escapes and class contents (nested
    /// classes under `v_mode`). Purely lexical: a malformed pattern still
    /// scans, and the parser reports the error.
    pub fn scanGroups(pattern: []const u8, v_mode: bool) GroupScan {
        var out: GroupScan = .{};
        var class_depth: usize = 0;
        var i: usize = 0;
        while (i < pattern.len) : (i += 1) {
            const c = pattern[i];
            if (c == '\\') {
                i += 1; // skip the escaped byte
                continue;
            }
            if (class_depth > 0) {
                if (c == ']') {
                    class_depth -= 1;
                } else if (c == '[' and v_mode) {
                    class_depth += 1;
                }
                continue;
            }
            switch (c) {
                '[' => class_depth = 1,
                '(' => {
                    if (i + 1 < pattern.len and pattern[i + 1] == '?') {
                        // `(?<name>` captures; `(?<=`/`(?<!`, `(?:`, `(?=`,
                        // `(?!` don't.
                        if (i + 2 < pattern.len and pattern[i + 2] == '<' and
                            i + 3 < pattern.len and pattern[i + 3] != '=' and pattern[i + 3] != '!')
                        {
                            out.count +|= 1;
                            out.has_named = true;
                        }
                    } else {
                        out.count +|= 1;
                    }
                },
                else => {},
            }
        }
        return out;
    }

    /// Initialize a new lexer
    pub fn init(pattern: []const u8) Self {
        return .{
            .pattern = pattern,
            .pos = 0,
        };
    }

    /// Move back to `pos` to re-tokenize from there (the parser's
    /// speculative-lookahead rewind), forgetting any deviation recorded at
    /// or after it -- it belonged to a token that is being discarded.
    pub fn rewindTo(self: *Self, pos: usize) void {
        self.pos = pos;
        self.pending_trail = 0;
        if (self.deviation != null and self.deviation_pos >= pos) self.deviation = null;
    }

    fn noteDeviation(self: *Self, kind: QuantifierDeviation, pos: usize) void {
        if (self.deviation == null) {
            self.deviation = kind;
            self.deviation_pos = pos;
        }
    }

    /// Get the next token
    pub fn next(self: *Self) !Token {
        if (self.pending_trail != 0) return self.takePendingTrail();
        if (self.in_char_class) {
            return self.nextInClass();
        }

        if (self.pos >= self.pattern.len) {
            return Token.simple(.eof, self.pos);
        }

        const c = self.pattern[self.pos];
        const start_pos = self.pos;

        switch (c) {
            '.' => {
                self.pos += 1;
                return Token.simple(.dot, start_pos);
            },
            '^' => {
                self.pos += 1;
                return Token.simple(.line_start, start_pos);
            },
            '$' => {
                self.pos += 1;
                return Token.simple(.line_end, start_pos);
            },
            '*' => {
                self.pos += 1;
                // Check for modifiers
                if (self.pos < self.pattern.len) {
                    const next_char = self.pattern[self.pos];
                    if (next_char == '?') {
                        self.pos += 1;
                        return Token.simple(.lazy_star, start_pos);
                    } else if (next_char == '+' and self.possessive) {
                        self.pos += 1;
                        return Token.simple(.possessive_star, start_pos);
                    }
                }
                return Token.simple(.star, start_pos);
            },
            '+' => {
                self.pos += 1;
                // Check for modifiers
                if (self.pos < self.pattern.len) {
                    const next_char = self.pattern[self.pos];
                    if (next_char == '?') {
                        self.pos += 1;
                        return Token.simple(.lazy_plus, start_pos);
                    } else if (next_char == '+' and self.possessive) {
                        self.pos += 1;
                        return Token.simple(.possessive_plus, start_pos);
                    }
                }
                return Token.simple(.plus, start_pos);
            },
            '?' => {
                self.pos += 1;
                // Check for modifiers
                if (self.pos < self.pattern.len) {
                    const next_char = self.pattern[self.pos];
                    if (next_char == '?') {
                        self.pos += 1;
                        return Token.simple(.lazy_question, start_pos);
                    } else if (next_char == '+' and self.possessive) {
                        self.pos += 1;
                        return Token.simple(.possessive_question, start_pos);
                    }
                }
                return Token.simple(.question, start_pos);
            },
            '|' => {
                self.pos += 1;
                return Token.simple(.pipe, start_pos);
            },
            '(' => {
                self.pos += 1;
                // Check for special groups: (?= or (?! or (?<= or (?<! or (?:
                if (self.pos < self.pattern.len and self.pattern[self.pos] == '?') {
                    // Peek ahead to see what kind of assertion/group
                    if (self.pos + 1 < self.pattern.len) {
                        const next_char = self.pattern[self.pos + 1];
                        if (next_char == '=') {
                            // Positive lookahead (?=
                            self.pos += 2; // consume '?='
                            return Token.simple(.lookahead_start, start_pos);
                        } else if (next_char == '!') {
                            // Negative lookahead (?!
                            self.pos += 2; // consume '?!'
                            return Token.simple(.negative_lookahead_start, start_pos);
                        } else if (next_char == '<') {
                            // Lookbehind: (?<= or (?<!
                            if (self.pos + 2 < self.pattern.len) {
                                const third_char = self.pattern[self.pos + 2];
                                if (third_char == '=') {
                                    // Positive lookbehind (?<=
                                    self.pos += 3; // consume '?<='
                                    return Token.simple(.lookbehind_start, start_pos);
                                } else if (third_char == '!') {
                                    // Negative lookbehind (?<!
                                    self.pos += 3; // consume '?<!'
                                    return Token.simple(.negative_lookbehind_start, start_pos);
                                }
                            }
                            // Not a lookbehind: named capturing group (?<name>
                            self.pos += 2; // consume '?<'
                            const name = try self.parseGroupName();
                            return Token.namedGroupStart(name.start, name.end, start_pos);
                        } else if (next_char == ':') {
                            // Non-capturing group (?:
                            self.pos += 2; // consume '?:'
                            return Token.simple(.non_capturing_group_start, start_pos);
                        } else if (self.parseModifiersGroup(self.pos + 1, start_pos)) |tok| {
                            // `(?i:`, `(?-m:`, `(?i-s:`: ES2025 RegExp modifiers
                            return tok;
                        }
                    }
                    // If not recognized, treat as error or regular group
                    // For now, just consume as lparen and let parser handle it
                }
                return Token.simple(.lparen, start_pos);
            },
            ')' => {
                self.pos += 1;
                return Token.simple(.rparen, start_pos);
            },
            '[' => {
                self.pos += 1;
                return Token.simple(.lbracket, start_pos);
            },
            // A `]` or `}` outside a class, and a `{` that doesn't start a
            // braced quantifier, are Annex B ExtendedPatternCharacters
            // (literal text, D2); under `u` they are SyntaxErrors.
            ']' => {
                self.pos += 1;
                if (self.unicode_mode) return error.UnmatchedBracket;
                return Token.char_token(']', start_pos);
            },
            '}' => {
                self.pos += 1;
                if (self.unicode_mode) return error.InvalidRepeat;
                return Token.char_token('}', start_pos);
            },
            '-' => {
                self.pos += 1;
                return Token.simple(.hyphen, start_pos);
            },
            '{' => {
                self.pos += 1;
                return self.parseRepeat(start_pos) catch |err| {
                    if (self.unicode_mode) return err;
                    self.pos = start_pos + 1;
                    return Token.char_token('{', start_pos);
                };
            },
            '\\' => {
                self.pos += 1;
                return try self.parseEscape(start_pos);
            },
            else => {
                if (c < 0x80) {
                    self.pos += 1;
                    return Token.char_token(c, start_pos);
                }
                // Possible lead byte of a multi-byte UTF-8 sequence: consume
                // the whole sequence as one atomic unit (so e.g. `é+` repeats
                // the whole 2-byte character, not just its last byte). Falls
                // back to a single raw byte if it isn't valid UTF-8.
                return self.literalMultibyteToken(c, start_pos);
            },
        }
    }

    /// Consume the full WTF-8 sequence starting at the current position
    /// (lead byte `c`, already known to be >= 0x80) and return it as one
    /// token, or fall back to a single-byte literal if it isn't valid WTF-8.
    /// A lone surrogate (3 bytes, `ED A0..BF xx`) is one character since F3c:
    /// before, it fell back to three raw bytes, which only a WTF-8 subject
    /// can match.
    fn literalMultibyteToken(self: *Self, c: u8, start_pos: usize) Token {
        if (self.code_units) {
            // The trail half of an astral character whose lead was the
            // previous token (see `code_units`).
            if (self.pos >= 2 and c & 0xC0 == 0x80) if (self.astralAt(self.pos - 2)) |cp| {
                self.pos += 2;
                return surrogateToken(0xDC00 + ((cp - 0x10000) & 0x3FF), start_pos);
            };
            if (self.astralAt(self.pos)) |cp| {
                self.pos += 2;
                return surrogateToken(0xD800 + ((cp - 0x10000) >> 10), start_pos);
            }
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(c) catch {
            self.pos += 1;
            return Token.char_token(c, start_pos);
        };
        if (self.pos + seq_len > self.pattern.len) {
            self.pos += 1;
            return Token.char_token(c, start_pos);
        }
        const bytes = self.pattern[self.pos..][0..seq_len];
        if (std.unicode.wtf8Decode(bytes)) |_| {
            self.pos += seq_len;
            var buf: [4]u8 = undefined;
            @memcpy(buf[0..seq_len], bytes);
            return Token.multibyteChar(buf, seq_len, start_pos);
        } else |_| {
            self.pos += 1;
            return Token.char_token(c, start_pos);
        }
    }

    /// The astral character whose 4-byte sequence starts at `i`, if any.
    fn astralAt(self: *const Self, i: usize) ?u21 {
        if (i + 4 > self.pattern.len) return null;
        const bytes = self.pattern[i..][0..4];
        if ((std.unicode.utf8ByteSequenceLength(bytes[0]) catch 0) != 4) return null;
        return std.unicode.utf8Decode(bytes) catch null;
    }

    /// A lone surrogate as a character token (its 3-byte WTF-8 form).
    fn surrogateToken(unit: u21, start_pos: usize) Token {
        var buf: [4]u8 = undefined;
        const n = std.unicode.wtf8Encode(unit, &buf) catch unreachable;
        return Token.multibyteChar(buf, @intCast(n), start_pos);
    }

    /// Tokenize while inside `[...]`: most metacharacters are literal here.
    /// Only `]` (end of class), `-` (range separator), and `\` (escape
    /// introducer) keep special meaning; `^` was already handled by the
    /// parser before entering class mode (it's only a negation marker at
    /// the very start of the class).
    fn nextInClass(self: *Self) !Token {
        if (self.pending_trail != 0) return self.takePendingTrail();
        if (self.pos >= self.pattern.len) {
            return Token.simple(.eof, self.pos);
        }

        const c = self.pattern[self.pos];
        const start_pos = self.pos;

        switch (c) {
            ']' => {
                self.pos += 1;
                return Token.simple(.rbracket, start_pos);
            },
            '-' => {
                // `--` (class set difference) only under `v_mode` -- outside
                // it, `-` is always a single range hyphen, even when
                // followed by another `-` (e.g. the (rare) literal range
                // `[+---]` from `+` to `-`), preserving existing behavior.
                if (self.v_mode and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] == '-') {
                    self.pos += 2;
                    return Token.simple(.class_minus_minus, start_pos);
                }
                self.pos += 1;
                return Token.simple(.hyphen, start_pos);
            },
            '&' => {
                // `&&` (class set intersection) only under `v_mode` --
                // outside it, `&` has no special class meaning and falls
                // through to a literal character below.
                if (self.v_mode and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] == '&') {
                    self.pos += 2;
                    return Token.simple(.class_and_and, start_pos);
                }
                self.pos += 1;
                return Token.char_token('&', start_pos);
            },
            '[' => {
                // A nested class (`v` mode set-operation operand, e.g.
                // `[[a-z]&&[^x]]`) only under `v_mode` -- outside it, `[`
                // has no special class meaning and falls through to a
                // literal character below.
                if (self.v_mode) {
                    self.pos += 1;
                    return Token.simple(.lbracket, start_pos);
                }
                self.pos += 1;
                return Token.char_token('[', start_pos);
            },
            '\\' => {
                self.pos += 1;
                return try self.parseClassEscape(start_pos);
            },
            else => {
                if (c < 0x80) {
                    // Under `v` a ClassSetCharacter is neither a
                    // ClassSetSyntaxCharacter (`( ) { } / |` here; `[`, `]`,
                    // `-` and `\` have their own branches) nor the start of a
                    // ClassSetReservedDoublePunctuator (`!!`, `##`, ... `^^`;
                    // `&&` is the intersection operator above). The `^` of a
                    // negation never gets here: the parser takes it first.
                    if (self.v_mode and (isClassSetSyntaxChar(c) or
                        (isClassSetDoublePunctuator(c) and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] == c)))
                        return error.InvalidClassSetOperand;
                    self.pos += 1;
                    return Token.char_token(c, start_pos);
                }
                return self.literalMultibyteToken(c, start_pos);
            },
        }
    }

    /// ECMA-262's ClassSetSyntaxCharacter, but for the ones `nextInClass`
    /// already tokenizes (`[`, `]`, `-`, `\`).
    fn isClassSetSyntaxChar(c: u8) bool {
        return switch (c) {
            '(', ')', '{', '}', '/', '|' => true,
            else => false,
        };
    }

    /// The characters of ECMA-262's ClassSetReservedDoublePunctuator but `&`
    /// (`&&` is the intersection operator).
    fn isClassSetDoublePunctuator(c: u8) bool {
        return switch (c) {
            '!', '#', '$', '%', '*', '+', ',', '.', ':', ';', '<', '=', '>', '?', '@', '^', '`', '~' => true,
            else => false,
        };
    }

    /// ECMA-262's ClassSetReservedPunctuator: under `v`, `\` + one of these is
    /// the character itself (`-` is already a class identity escape).
    fn isClassSetReservedPunctuator(c: u8) bool {
        return switch (c) {
            '&', '!', '#', '%', ',', ':', ';', '<', '=', '>', '@', '`', '~' => true,
            else => false,
        };
    }

    /// Parse an escape sequence inside `[...]`. Mostly the same as
    /// `parseEscape`, except: `\b` means backspace (0x08) here, not a word
    /// boundary (which is meaningless inside a class); `\B` and backref
    /// digits have no class meaning and fall back to their literal
    /// character; shorthand classes (`\d`, `\D`, `\w`, `\W`, `\s`, `\S`)
    /// are returned as their own tokens so the parser can splice their
    /// members into the enclosing class (see `parser.zig::parseCharClass`).
    /// Parse a RegExp modifiers group header starting after `(?`:
    /// `[ims]*(-[ims]*)?:` with at least one flag and none repeated across
    /// the add and remove sets. On match, advances `self.pos` past `:` and
    /// returns the token (bit 0 = i, bit 1 = m, bit 2 = s). Invalid shapes
    /// (`(?-:`, `(?ii:`, `(?i-i:`, `(?x:`, `(?i)`) return null so the parser
    /// reports a SyntaxError.
    fn parseModifiersGroup(self: *Self, at: usize, start_pos: usize) ?Token {
        var add: u3 = 0;
        var remove: u3 = 0;
        var dash = false;
        var i = at;
        while (i < self.pattern.len) : (i += 1) {
            const c = self.pattern[i];
            const bit: u3 = switch (c) {
                'i' => 1,
                'm' => 2,
                's' => 4,
                '-' => {
                    if (dash) return null;
                    dash = true;
                    continue;
                },
                ':' => {
                    if ((add | remove) == 0) return null;
                    self.pos = i + 1;
                    return Token.modifiersGroupStart(add, remove, start_pos);
                },
                else => return null,
            };
            if (((add | remove) & bit) != 0) return null;
            if (dash) remove |= bit else add |= bit;
        }
        return null;
    }

    fn parseClassEscape(self: *Self, start_pos: usize) !Token {
        if (self.pos >= self.pattern.len) {
            return error.InvalidEscape;
        }

        const c = self.pattern[self.pos];
        self.pos += 1;

        switch (c) {
            'd' => return Token.simple(.digit, start_pos),
            'D' => return Token.simple(.not_digit, start_pos),
            'w' => return Token.simple(.word, start_pos),
            'W' => return Token.simple(.not_word, start_pos),
            's' => return Token.simple(.whitespace, start_pos),
            'S' => return Token.simple(.not_whitespace, start_pos),
            // \p{...}/\P{...} as a class member (e.g. `[\p{L}\d]`) -- same
            // token-producing logic as the non-class case (`parseEscape`
            // below), so the parser's `parseCharClass` can splice a
            // property/script/script-extensions node into the class the
            // same way it already splices `\d`/`\w`/`\s` shorthand members.
            'p' => return try self.parseUnicodeProperty(false, start_pos),
            'P' => return try self.parseUnicodeProperty(true, start_pos),
            'b' => return Token.escaped(0x08, start_pos), // backspace inside a class
            'n' => return Token.escaped('\n', start_pos),
            'r' => return Token.escaped('\r', start_pos),
            't' => return Token.escaped('\t', start_pos),
            'v' => return Token.escaped(0x0B, start_pos),
            'f' => return Token.escaped(0x0C, start_pos),
            'x' => return try self.parseHexEscape(start_pos),
            'u' => return try self.parseUnicodeEscape(start_pos),
            'c' => return try self.parseControlEscape(start_pos, true),
            // `\q{` (ClassStringDisjunction) only under `v`: the parser reads
            // its strings up to the `}` (`parseClassStrings`). `\q`
            // otherwise follows the identity escape rules below.
            'q' => {
                if (self.v_mode and self.pos < self.pattern.len and self.pattern[self.pos] == '{') {
                    self.pos += 1;
                    return Token.simple(.class_string_open, start_pos);
                }
                if (self.unicode_mode) return error.InvalidEscape;
                return Token.escaped('q', start_pos);
            },
            '0' => {
                if (self.pos < self.pattern.len and isAsciiDigit(self.pattern[self.pos])) {
                    // Legacy Annex B octal (`\01`), never valid under `u`.
                    if (self.unicode_mode) return error.InvalidEscape;
                    return self.legacyOctal('0', start_pos);
                }
                return Token.escaped(0, start_pos);
            },
            // Annex B: in a class a decimal escape is never a backreference;
            // `\1`-`\7` are legacy octal, `\8`/`\9` identity escapes. Both
            // are SyntaxErrors under `u`.
            '1'...'7' => {
                if (self.unicode_mode) return error.InvalidEscape;
                return self.legacyOctal(c, start_pos);
            },
            // \], \\, \-, \^, \B, backref digits, and anything else: no
            // special class meaning, fall back to the literal character --
            // unless `unicode_mode` is set and `c` isn't a recognized class
            // identity-escape character, in which case it's a SyntaxError
            // (see `isStrictIdentityEscape`). Under `v`, a
            // ClassSetReservedPunctuator escaped is the character itself.
            else => {
                if (self.unicode_mode and !isStrictIdentityEscape(c, true) and
                    !(self.v_mode and isClassSetReservedPunctuator(c)))
                {
                    return error.InvalidEscape;
                }
                // `\` before a non-ASCII character escapes the whole
                // character (F3c), not its first byte.
                if (c >= 0x80) {
                    self.pos -= 1;
                    return self.literalMultibyteToken(c, start_pos);
                }
                return Token.escaped(c, start_pos);
            },
        }
    }

    /// Implementation limit on how far a `{n,m}` quantifier is unrolled.
    /// ECMA-262 permits arbitrarily large DecimalDigits counts (up to
    /// 2**53-1), but the code generator lowers the *required* `min`
    /// repetitions by emitting one copy of the atom apiece, so an
    /// astronomical count (e.g. `b{9007199254740991}`) would overflow the
    /// u32 counter (a safety-check panic) or exhaust memory. So we bound it:
    ///   * a `max` above the limit becomes unbounded (`∞`) -- always correct,
    ///     since no input can hold more repetitions than its own length; and
    ///   * a `min` above the limit is clamped to the limit -- the sole lossy
    ///     step, observable only for a subject that actually contains
    ///     >= MAX_REPEAT_UNROLL repetitions (a >=64K-char adversarial input).
    /// This is the same class of bounded-repeat limit engines like RE2 use.
    /// A fully faithful fix would be a runtime counted loop (a new opcode;
    /// the old unused `LOOP` value, 0x16, is reserved since F7c-2).
    pub const MAX_REPEAT_UNROLL: u32 = 1 << 16;

    /// Accumulate a decimal digit into a quantifier count, saturating once it
    /// passes the unroll limit so no arithmetic can overflow no matter how
    /// long the digit run is (the count is clamped at the return site).
    fn accumCount(v: u64, digit: u8) u64 {
        if (v > MAX_REPEAT_UNROLL) return v;
        return v * 10 + digit;
    }

    /// Record D1/D10 for a quantifier `parseRepeat` is about to accept.
    fn noteRepeatDeviation(self: *Self, min: u64, start_pos: usize) void {
        if (min > MAX_REPEAT_UNROLL) self.noteDeviation(.min_clamped, start_pos);
    }

    /// Parse repeat quantifier {n,m}
    fn parseRepeat(self: *Self, start_pos: usize) !Token {
        const unbounded = std.math.maxInt(u32);
        var min: u64 = 0;
        var max: u64 = 0;
        var has_comma = false;

        // A braced quantifier needs its minimum: `{}`, `{,}` and `{,5}` are
        // not quantifiers (D1).
        if (self.pos >= self.pattern.len or !isAsciiDigit(self.pattern[self.pos])) return error.InvalidRepeat;

        // Parse min
        while (self.pos < self.pattern.len) {
            const c = self.pattern[self.pos];
            if (c >= '0' and c <= '9') {
                min = accumCount(min, c - '0');
                self.pos += 1;
            } else if (c == ',') {
                has_comma = true;
                self.pos += 1;
                break;
            } else if (c == '}') {
                // {n} form: exactly n. A count past the limit degrades to
                // "clamped min, unbounded max" (see MAX_REPEAT_UNROLL).
                self.pos += 1;
                self.noteRepeatDeviation(min, start_pos);
                const n: u32 = @intCast(@min(min, MAX_REPEAT_UNROLL));
                const m: u32 = if (min > MAX_REPEAT_UNROLL) unbounded else n;
                return Token.repeat_token(n, m, start_pos);
            } else {
                return error.InvalidRepeat;
            }
        }

        if (!has_comma) return error.InvalidRepeat;

        // Parse max
        while (self.pos < self.pattern.len) {
            const c = self.pattern[self.pos];
            if (c >= '0' and c <= '9') {
                max = accumCount(max, c - '0');
                self.pos += 1;
            } else if (c == '}') {
                self.pos += 1;
                self.noteRepeatDeviation(min, start_pos);
                const n: u32 = @intCast(@min(min, MAX_REPEAT_UNROLL));
                // {n,} (no max digits) is unlimited; a max past the limit is
                // treated as unlimited too -- correct for any real input.
                const is_open = (max == 0 and self.pattern[self.pos - 2] == ',');
                const m: u32 = if (is_open or max > MAX_REPEAT_UNROLL)
                    unbounded
                else
                    @intCast(max);
                return Token.repeat_token(n, m, start_pos);
            } else {
                return error.InvalidRepeat;
            }
        }

        return error.UnterminatedRepeat;
    }

    /// Parse escape sequence
    fn parseEscape(self: *Self, start_pos: usize) !Token {
        if (self.pos >= self.pattern.len) {
            return error.InvalidEscape;
        }

        const c = self.pattern[self.pos];
        self.pos += 1;

        switch (c) {
            'd' => return Token.simple(.digit, start_pos),
            'D' => return Token.simple(.not_digit, start_pos),
            'w' => return Token.simple(.word, start_pos),
            'W' => return Token.simple(.not_word, start_pos),
            's' => return Token.simple(.whitespace, start_pos),
            'S' => return Token.simple(.not_whitespace, start_pos),
            'p' => return try self.parseUnicodeProperty(false, start_pos),
            'P' => return try self.parseUnicodeProperty(true, start_pos),
            'b' => return Token.simple(.word_boundary, start_pos),
            'B' => return Token.simple(.not_word_boundary, start_pos),
            'n' => return Token.escaped('\n', start_pos),
            'r' => return Token.escaped('\r', start_pos),
            't' => return Token.escaped('\t', start_pos),
            'v' => return Token.escaped(0x0B, start_pos),
            'f' => return Token.escaped(0x0C, start_pos),
            'x' => return try self.parseHexEscape(start_pos),
            'u' => return try self.parseUnicodeEscape(start_pos),
            'c' => return try self.parseControlEscape(start_pos, false),
            // \k<name> named backreference. With `named_groups` ([N]: `u`
            // mode, or the pattern has a named group) it must be a
            // well-formed `\k<GroupName>`; otherwise it falls back to a
            // literal 'k' (Annex B identity escape).
            'k' => {
                // Without [N], `\k` is an Annex B identity escape: `\k<a>` is
                // the text "k<a>", even when the name is well formed.
                if (!self.named_groups) return Token.escaped('k', start_pos);
                if (self.pos < self.pattern.len and self.pattern[self.pos] == '<') {
                    const saved_pos = self.pos;
                    self.pos += 1; // consume '<'
                    if (self.parseGroupName()) |name| {
                        return Token.namedBackRef(name.start, name.end, start_pos);
                    } else |err| {
                        if (self.named_groups) return err;
                        self.pos = saved_pos;
                    }
                }
                return error.InvalidGroupName;
            },
            // \0 is NUL, but only when not followed by another digit;
            // \0<digit> is Annex B legacy octal, never valid under `u`.
            '0' => {
                if (self.pos < self.pattern.len and isAsciiDigit(self.pattern[self.pos])) {
                    if (self.unicode_mode) return error.InvalidEscape;
                    return self.legacyOctal('0', start_pos);
                }
                return Token.escaped(0, start_pos);
            },
            // DecimalEscape: all the digits form N. N up to the pattern's
            // capturing-group count (from `scanGroups`, so groups after the
            // reference count) is a backreference. Past it, `u` makes it a
            // SyntaxError; Annex B reads `\8`/`\9` as identity escapes and
            // anything else as a legacy octal escape.
            '1'...'9' => {
                var n: u64 = c - '0';
                var end = self.pos;
                while (end < self.pattern.len and isAsciiDigit(self.pattern[end])) : (end += 1) {
                    n = @min(n * 10 + (self.pattern[end] - '0'), std.math.maxInt(u32));
                }
                if (n <= self.group_total) {
                    // `group_total` is capped by the parser's u16 counter
                    // (TooManyCaptures), so a valid reference fits.
                    if (n > std.math.maxInt(u16)) return error.InvalidEscape;
                    self.pos = end;
                    return Token.backref_token(@intCast(n), start_pos);
                }
                if (self.unicode_mode) return error.InvalidEscape;
                if (c >= '8') return Token.escaped(c, start_pos);
                return self.legacyOctal(c, start_pos);
            },
            '\\', '.', '*', '+', '?', '|', '(', ')', '[', ']', '{', '}', '^', '$' => {
                return Token.escaped(c, start_pos);
            },
            // Any other escaped character (`\q`, `\!`, `\ `, ...): no special
            // meaning, fall back to the literal character -- unless
            // `unicode_mode` is set, where an unrecognized IdentityEscape is
            // a SyntaxError (see `isStrictIdentityEscape`).
            else => {
                if (self.unicode_mode and !isStrictIdentityEscape(c, false)) {
                    return error.InvalidEscape;
                }
                // `\` before a non-ASCII character escapes the whole
                // character (F3c), not its first byte.
                if (c >= 0x80) {
                    self.pos -= 1;
                    return self.literalMultibyteToken(c, start_pos);
                }
                return Token.escaped(c, start_pos);
            },
        }
    }

    fn isAsciiDigit(c: u8) bool {
        return c >= '0' and c <= '9';
    }

    /// Whether `c` is a valid `IdentityEscape` character under `u`-mode's
    /// strict grammar -- i.e. `\c` is legal even though `c` isn't part of
    /// any recognized escape sequence (`d`/`w`/`s`/`p`/`x`/`u`/`c`/`k`/
    /// digits/...). Outside a class this is `SyntaxCharacter` (`^ $ \ . *
    /// + ? ( ) [ ] { } |`) plus `/`; inside a class, `-` is valid too (it's
    /// meaningful there). Both `parseEscape` and `parseClassEscape` only
    /// consult this from their `else` arm, which -- for the non-class case
    /// -- is only ever reached by characters *not* already handled by that
    /// switch's explicit `SyntaxCharacter` branch, so in practice only `/`
    /// matters there; the class case has no such explicit branch, so this
    /// is what actually distinguishes `\-`/`\/` (valid) from `\B`/`\5`/`\q`
    /// (SyntaxError under `u`, Annex-B-leniency literal otherwise).
    fn isStrictIdentityEscape(c: u8, in_class: bool) bool {
        return switch (c) {
            '^', '$', '\\', '.', '*', '+', '?', '(', ')', '[', ']', '{', '}', '|', '/' => true,
            '-' => in_class,
            else => false,
        };
    }

    /// Parse a group name for `(?<name>` / `\k<name>`. Called with `self.pos`
    /// positioned right after the opening `<`. On success, consumes through
    /// the closing `>` and returns the name's raw byte range in the pattern
    /// (escapes not decoded; see `decodeGroupName`). The name is a
    /// RegExpIdentifierName (F1c): an ID_Start code point, `$` or `_`, then
    /// ID_Continue, `$`, ZWNJ or ZWJ; any of them may be written as a
    /// `\uXXXX`, `\u{...}` or `\uLead\uTrail` escape, with or without `u`.
    fn parseGroupName(self: *Self) !struct { start: usize, end: usize } {
        const name_start = self.pos;
        var first = true;
        while (true) {
            if (self.pos >= self.pattern.len) return error.InvalidGroupName;
            if (self.pattern[self.pos] == '>') break;
            const cp = try nextNameCodePoint(self.pattern, &self.pos);
            if (!(if (first) isIdentifierStart(cp) else isIdentifierPart(cp))) return error.InvalidGroupName;
            first = false;
        }
        if (first) return error.InvalidGroupName; // empty name
        const name_end = self.pos;
        self.pos += 1; // consume '>'
        return .{ .start = name_start, .end = name_end };
    }

    fn isIdentifierStart(cp: u21) bool {
        return cp == '$' or cp == '_' or properties.isInCategory(cp, .ID_Start);
    }

    fn isIdentifierPart(cp: u21) bool {
        return cp == '$' or cp == 0x200C or cp == 0x200D or properties.isInCategory(cp, .ID_Continue);
    }

    /// Decode one code point of a group name at `pos.*`, advancing past it:
    /// a `\u` escape (a `\uLead\uTrail` pair is one code point), a literal
    /// UTF-8/WTF-8 sequence, or a WTF-8 lead surrogate followed by a trail
    /// (one code point, as `UnicodeLeadSurrogate UnicodeTrailSurrogate`).
    fn nextNameCodePoint(pattern: []const u8, pos: *usize) error{InvalidGroupName}!u21 {
        const p = pos.*;
        if (pattern[p] == '\\') {
            if (p + 1 >= pattern.len or pattern[p + 1] != 'u') return error.InvalidGroupName;
            var q = p + 2;
            if (q < pattern.len and pattern[q] == '{') {
                q += 1;
                var value: u32 = 0;
                const digits_start = q;
                while (q < pattern.len and isHexDigit(pattern[q])) : (q += 1) {
                    value = value * 16 + hexValue(pattern[q]);
                    if (value > 0x10FFFF) return error.InvalidGroupName;
                }
                if (q == digits_start or q >= pattern.len or pattern[q] != '}') return error.InvalidGroupName;
                pos.* = q + 1;
                return @intCast(value);
            }
            const lead = hex4At(pattern, q) orelse return error.InvalidGroupName;
            q += 4;
            if (lead >= 0xD800 and lead <= 0xDBFF and q + 1 < pattern.len and pattern[q] == '\\' and pattern[q + 1] == 'u') {
                if (hex4At(pattern, q + 2)) |trail| {
                    if (trail >= 0xDC00 and trail <= 0xDFFF) {
                        pos.* = q + 6;
                        return @intCast(0x10000 + ((lead - 0xD800) << 10) + (trail - 0xDC00));
                    }
                }
            }
            pos.* = q;
            return @intCast(lead);
        }
        const len = std.unicode.utf8ByteSequenceLength(pattern[p]) catch return error.InvalidGroupName;
        if (p + len > pattern.len) return error.InvalidGroupName;
        const cp = std.unicode.wtf8Decode(pattern[p..][0..len]) catch return error.InvalidGroupName;
        pos.* = p + len;
        if (cp >= 0xD800 and cp <= 0xDBFF and pos.* + 3 <= pattern.len) {
            if (std.unicode.wtf8Decode(pattern[pos.*..][0..3])) |trail| {
                if (trail >= 0xDC00 and trail <= 0xDFFF) {
                    pos.* += 3;
                    return 0x10000 + ((cp - 0xD800) << 10) + (trail - 0xDC00);
                }
            } else |_| {}
        }
        return cp;
    }

    fn hex4At(pattern: []const u8, pos: usize) ?u32 {
        if (pos + 4 > pattern.len) return null;
        var value: u32 = 0;
        for (pattern[pos..][0..4]) |h| {
            if (!isHexDigit(h)) return null;
            value = value * 16 + hexValue(h);
        }
        return value;
    }

    /// The group name in `raw` (a range `parseGroupName` accepted) with its
    /// escapes decoded, as UTF-8 owned by the caller: `\u{03C0}` and `π`
    /// are the same name.
    pub fn decodeGroupName(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        var pos: usize = 0;
        while (pos < raw.len) {
            const cp = nextNameCodePoint(raw, &pos) catch unreachable; // validated
            var buf: [4]u8 = undefined;
            const n = std.unicode.wtf8Encode(cp, &buf) catch unreachable;
            try out.appendSlice(allocator, buf[0..n]);
        }
        return out.toOwnedSlice(allocator);
    }

    /// Parse `\p{Name}` / `\P{Name}` (Unicode property escape). Called with
    /// `self.pos` positioned right after `p`/`P`. Falls back to a literal
    /// `p`/`P` if not followed by a validly-formed `{Name}` (Annex-B-style
    /// leniency, same as `\x`/`\u`/`\c`/`\k` when malformed) -- except
    /// under `unicode_mode`, where a malformed property escape is a
    /// SyntaxError. This function
    /// only extracts the name span -- it doesn't know whether the name is a
    /// property this engine actually implements; the parser resolves that
    /// and surfaces a clear error for an unknown property (see
    /// `parser.zig::parseAtom`) rather than silently ignoring it.
    fn parseUnicodeProperty(self: *Self, negated: bool, start_pos: usize) error{InvalidEscape}!Token {
        const saved_pos = self.pos;
        const fallback_char: u32 = if (negated) 'P' else 'p';
        // Without `u`/`v`, `\p` is Annex B's IdentityEscape even before a
        // well-formed `{Name}`: `/\p{L}/` is the text "p{L}", and `{L}` is
        // read as literal text by the caller. `code_units` is the pattern's
        // own "no `u`/`v`" (set once by `lower.Frontend`); `unicode_mode`
        // isn't: the parser clears it for its lookahead after `[`, and `v`
        // doesn't set it.
        if (self.code_units) return Token.escaped(fallback_char, start_pos);

        if (self.pos >= self.pattern.len or self.pattern[self.pos] != '{') {
            if (self.unicode_mode) return error.InvalidEscape;
            return Token.escaped(fallback_char, start_pos);
        }
        self.pos += 1; // consume '{'
        const name_start = self.pos;
        while (self.pos < self.pattern.len and isPropertyNameChar(self.pattern[self.pos])) {
            self.pos += 1;
        }
        const name_end = self.pos;
        if (name_end == name_start or self.pos >= self.pattern.len or self.pattern[self.pos] != '}') {
            if (self.unicode_mode) return error.InvalidEscape;
            self.pos = saved_pos;
            return Token.escaped(fallback_char, start_pos);
        }
        self.pos += 1; // consume '}'
        return Token.unicodeProp(negated, name_start, name_end, start_pos);
    }

    /// Valid inside a `\p{...}` name/value: ASCII letters/digits, `_`
    /// (e.g. `Uppercase_Letter`), and `=` (e.g. `General_Category=Lu`).
    fn isPropertyNameChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c == '=';
    }

    fn isHexDigit(c: u8) bool {
        return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
    }

    fn hexValue(c: u8) u8 {
        return switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => unreachable,
        };
    }

    /// Parse \xHH (exactly 2 hex digits). If not followed by 2 hex digits,
    /// falls back to a literal 'x' (Annex-B-style leniency; a SyntaxError
    /// under `unicode_mode`).
    fn parseHexEscape(self: *Self, start_pos: usize) error{InvalidEscape}!Token {
        if (self.pos + 1 < self.pattern.len and
            isHexDigit(self.pattern[self.pos]) and isHexDigit(self.pattern[self.pos + 1]))
        {
            const value = @as(u32, hexValue(self.pattern[self.pos])) * 16 + hexValue(self.pattern[self.pos + 1]);
            self.pos += 2;
            // `\xHH` is the code point U+00HH (like `\u00HH`), not the raw
            // byte: above 0x7F it must become its UTF-8 sequence to match
            // text (`/\xFF/` matches "ÿ", C3 BF).
            return codepointToken(value, start_pos);
        }
        if (self.unicode_mode) return error.InvalidEscape;
        return Token.escaped('x', start_pos);
    }

    /// Parse \cX control character escape (X an ASCII letter: X % 32). In
    /// Annex B, inside a class a digit or `_` works too (ClassControlLetter);
    /// otherwise the `\` is a literal backslash and lexing resumes at the
    /// `c` (`\c0` is the text "\c0"). A SyntaxError under `unicode_mode`.
    fn parseControlEscape(self: *Self, start_pos: usize, in_class: bool) error{InvalidEscape}!Token {
        if (self.pos < self.pattern.len) {
            const c = self.pattern[self.pos];
            const letter = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
            const class_extra = in_class and !self.unicode_mode and (isAsciiDigit(c) or c == '_');
            if (letter or class_extra) {
                self.pos += 1;
                return Token.escaped(c % 32, start_pos);
            }
        }
        if (self.unicode_mode) return error.InvalidEscape;
        self.pos = start_pos + 1; // resume at the `c`
        return Token.escaped('\\', start_pos);
    }

    /// Annex B LegacyOctalEscapeSequence starting with digit `first` (already
    /// consumed): up to three octal digits, as long as the value stays
    /// within \377. The value is a code point (`\377` is U+00FF).
    fn legacyOctal(self: *Self, first: u8, start_pos: usize) Token {
        var value: u32 = first - '0';
        var digits: usize = 1;
        while (digits < 3 and self.pos < self.pattern.len) : (digits += 1) {
            const d = self.pattern[self.pos];
            if (d < '0' or d > '7' or value * 8 + (d - '0') > 0o377) break;
            value = value * 8 + (d - '0');
            self.pos += 1;
        }
        return codepointToken(value, start_pos);
    }

    /// Parse \uHHHH or \u{H+}. Falls back to a literal 'u' if malformed
    /// (Annex-B-style leniency; a SyntaxError under `unicode_mode`, which
    /// includes a `\u{...}` above U+10FFFF).
    fn parseUnicodeEscape(self: *Self, start_pos: usize) error{InvalidEscape}!Token {
        // `\u{...}` is a code point escape only with `u`/`v`. Without them
        // (`code_units`, as for `\p` above) Annex B reads `\u` as the
        // identity escape `u`, and the `{...}` after it is left to the
        // parser: a quantifier when it forms one (`/\u{2}/` is `uu`), text
        // otherwise (`/\u{1F600}/` matches "u{1F600}").
        if (self.code_units and self.pos < self.pattern.len and self.pattern[self.pos] == '{') {
            return Token.escaped('u', start_pos);
        }
        if (self.pos < self.pattern.len and self.pattern[self.pos] == '{') {
            const brace_start = self.pos;
            self.pos += 1;
            var value: u32 = 0;
            var digit_count: usize = 0;
            while (self.pos < self.pattern.len and isHexDigit(self.pattern[self.pos]) and value <= 0x10FFFF) {
                value = value * 16 + hexValue(self.pattern[self.pos]);
                self.pos += 1;
                digit_count += 1;
            }
            if (digit_count > 0 and value <= 0x10FFFF and
                self.pos < self.pattern.len and self.pattern[self.pos] == '}')
            {
                self.pos += 1;
                return self.escapeValueToken(value, start_pos);
            }
            if (self.unicode_mode) return error.InvalidEscape;
            self.pos = brace_start;
            return Token.escaped('u', start_pos);
        }

        if (self.pos + 3 < self.pattern.len and
            isHexDigit(self.pattern[self.pos]) and isHexDigit(self.pattern[self.pos + 1]) and
            isHexDigit(self.pattern[self.pos + 2]) and isHexDigit(self.pattern[self.pos + 3]))
        {
            var value: u32 = 0;
            for (0..4) |i| value = value * 16 + hexValue(self.pattern[self.pos + i]);
            self.pos += 4;
            // Under `u`, `\uLead\uTrail` is one code point
            // (RegExpUnicodeEscapeSequence), inside a class too.
            if (self.unicode_mode and value >= 0xD800 and value <= 0xDBFF) {
                if (self.trailSurrogateEscapeAt(self.pos)) |trail| {
                    self.pos += 6;
                    return codepointToken(0x10000 + ((value - 0xD800) << 10) + (trail - 0xDC00), start_pos);
                }
            }
            return codepointToken(value, start_pos);
        }

        if (self.unicode_mode) return error.InvalidEscape;
        return Token.escaped('u', start_pos);
    }

    /// The value of a `\uHHHH` trail surrogate escape (U+DC00-U+DFFF)
    /// starting at `pos`, or null.
    fn trailSurrogateEscapeAt(self: *const Self, pos: usize) ?u32 {
        if (pos + 6 > self.pattern.len) return null;
        if (self.pattern[pos] != '\\' or self.pattern[pos + 1] != 'u') return null;
        var value: u32 = 0;
        for (self.pattern[pos + 2 .. pos + 6]) |h| {
            if (!isHexDigit(h)) return null;
            value = value * 16 + hexValue(h);
        }
        return if (value >= 0xDC00 and value <= 0xDFFF) value else null;
    }

    /// Turn a decoded Unicode code point into a token: a single-byte
    /// escaped_char for ASCII, or a UTF-8-encoded multibyte_char sequence
    /// otherwise (the engine matches bytes, so non-ASCII code points must be
    /// expressed as their UTF-8 byte sequence to match real input text).
    fn codepointToken(value: u32, start_pos: usize) Token {
        if (value <= 0x7F) {
            return Token.escaped(value, start_pos);
        }
        // WTF-8, so a lone surrogate half (U+D800-U+DFFF) becomes the same
        // 3-byte sequence the ecosystem uses for it in subjects (see the
        // `subject` module's WTF-8 decoding).
        var buf: [4]u8 = undefined;
        const len = std.unicode.wtf8Encode(@intCast(value), &buf) catch unreachable; // value <= 0x10FFFF
        return Token.multibyteChar(buf, len, start_pos);
    }

    /// Peek at the next token without consuming it
    pub fn peek(self: *Self) !Token {
        const saved_pos = self.pos;
        const saved_trail = self.pending_trail;
        const token = try self.next();
        self.pos = saved_pos;
        self.pending_trail = saved_trail;
        return token;
    }

    fn takePendingTrail(self: *Self) Token {
        const unit = self.pending_trail;
        self.pending_trail = 0;
        return surrogateToken(unit, self.pos);
    }

    /// `codepointToken` for an escape's value; in `code_units` mode a value
    /// above U+FFFF is its lead half now and its trail half as the next
    /// token (F3d).
    fn escapeValueToken(self: *Self, value: u32, start_pos: usize) Token {
        if (self.code_units and value > 0xFFFF) {
            self.pending_trail = @intCast(0xDC00 + ((value - 0x10000) & 0x3FF));
            return surrogateToken(@intCast(0xD800 + ((value - 0x10000) >> 10)), start_pos);
        }
        return codepointToken(value, start_pos);
    }

    /// Check if we're at end of pattern
    pub fn isAtEnd(self: Self) bool {
        return self.pos >= self.pattern.len;
    }
};

// =============================================================================
// Tests
// =============================================================================

test "Lexer: simple characters" {
    var lexer = Lexer.init("abc");

    const t1 = try lexer.next();
    try std.testing.expectEqual(TokenType.char, t1.type);
    try std.testing.expectEqual(@as(u32, 'a'), t1.char_value);

    const t2 = try lexer.next();
    try std.testing.expectEqual(TokenType.char, t2.type);
    try std.testing.expectEqual(@as(u32, 'b'), t2.char_value);

    const t3 = try lexer.next();
    try std.testing.expectEqual(TokenType.char, t3.type);
    try std.testing.expectEqual(@as(u32, 'c'), t3.char_value);

    const eof = try lexer.next();
    try std.testing.expectEqual(TokenType.eof, eof.type);
}

test "Lexer: special characters" {
    var lexer = Lexer.init(".*|()+[]?");

    try std.testing.expectEqual(TokenType.dot, (try lexer.next()).type);
    try std.testing.expectEqual(TokenType.star, (try lexer.next()).type);
    try std.testing.expectEqual(TokenType.pipe, (try lexer.next()).type);
    try std.testing.expectEqual(TokenType.lparen, (try lexer.next()).type);
    try std.testing.expectEqual(TokenType.rparen, (try lexer.next()).type);
    try std.testing.expectEqual(TokenType.plus, (try lexer.next()).type);
    try std.testing.expectEqual(TokenType.lbracket, (try lexer.next()).type);
    // Outside a class `]` is literal text (Annex B, D2); the parser reads a
    // class body in class mode, where it closes the class.
    try std.testing.expectEqual(TokenType.char, (try lexer.next()).type);
    try std.testing.expectEqual(TokenType.question, (try lexer.next()).type);
}

test "Lexer: escape sequences" {
    var lexer = Lexer.init("\\d\\w\\s\\n\\.");

    try std.testing.expectEqual(TokenType.digit, (try lexer.next()).type);
    try std.testing.expectEqual(TokenType.word, (try lexer.next()).type);
    try std.testing.expectEqual(TokenType.whitespace, (try lexer.next()).type);

    const newline = try lexer.next();
    try std.testing.expectEqual(TokenType.escaped_char, newline.type);
    try std.testing.expectEqual(@as(u32, '\n'), newline.char_value);

    const dot = try lexer.next();
    try std.testing.expectEqual(TokenType.escaped_char, dot.type);
    try std.testing.expectEqual(@as(u32, '.'), dot.char_value);
}

test "Lexer: repeat quantifier" {
    var lexer = Lexer.init("a{3}b{2,5}c{1,}");

    _ = try lexer.next(); // 'a'
    const r1 = try lexer.next();
    try std.testing.expectEqual(TokenType.repeat, r1.type);
    try std.testing.expectEqual(@as(u32, 3), r1.repeat_min);
    try std.testing.expectEqual(@as(u32, 3), r1.repeat_max);

    _ = try lexer.next(); // 'b'
    const r2 = try lexer.next();
    try std.testing.expectEqual(TokenType.repeat, r2.type);
    try std.testing.expectEqual(@as(u32, 2), r2.repeat_min);
    try std.testing.expectEqual(@as(u32, 5), r2.repeat_max);

    _ = try lexer.next(); // 'c'
    const r3 = try lexer.next();
    try std.testing.expectEqual(TokenType.repeat, r3.type);
    try std.testing.expectEqual(@as(u32, 1), r3.repeat_min);
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), r3.repeat_max);
}

test "Lexer: peek" {
    var lexer = Lexer.init("ab");

    const peeked = try lexer.peek();
    try std.testing.expectEqual(TokenType.char, peeked.type);
    try std.testing.expectEqual(@as(u32, 'a'), peeked.char_value);

    // Position should not have changed
    const actual = try lexer.next();
    try std.testing.expectEqual(TokenType.char, actual.type);
    try std.testing.expectEqual(@as(u32, 'a'), actual.char_value);
}

test "Lexer: anchors" {
    var lexer = Lexer.init("^hello$");

    try std.testing.expectEqual(TokenType.line_start, (try lexer.next()).type);
    _ = try lexer.next(); // 'h'
    _ = try lexer.next(); // 'e'
    _ = try lexer.next(); // 'l'
    _ = try lexer.next(); // 'l'
    _ = try lexer.next(); // 'o'
    try std.testing.expectEqual(TokenType.line_end, (try lexer.next()).type);
}

test "Lexer: word boundaries" {
    var lexer = Lexer.init("\\bword\\B");

    try std.testing.expectEqual(TokenType.word_boundary, (try lexer.next()).type);
    _ = try lexer.next(); // 'w'
    _ = try lexer.next(); // 'o'
    _ = try lexer.next(); // 'r'
    _ = try lexer.next(); // 'd'
    try std.testing.expectEqual(TokenType.not_word_boundary, (try lexer.next()).type);
}

test "Lexer: isAtEnd" {
    var lexer = Lexer.init("a");

    try std.testing.expect(!lexer.isAtEnd());
    _ = try lexer.next();
    try std.testing.expect(lexer.isAtEnd());
}

test "Lexer: a brace that isn't a quantifier is literal, or an error under u" {
    var lexer = Lexer.init("{abc}");
    const t = try lexer.next();
    try std.testing.expectEqual(TokenType.char, t.type);
    try std.testing.expectEqual(@as(u32, '{'), t.char_value);
    try std.testing.expectEqual(@as(usize, 1), lexer.pos);

    var strict = Lexer.init("{abc}");
    strict.unicode_mode = true;
    try std.testing.expectError(error.InvalidRepeat, strict.next());
}

test "Lexer: position tracking" {
    var lexer = Lexer.init("abc");

    const t1 = try lexer.next();
    try std.testing.expectEqual(@as(usize, 0), t1.position);

    const t2 = try lexer.next();
    try std.testing.expectEqual(@as(usize, 1), t2.position);

    const t3 = try lexer.next();
    try std.testing.expectEqual(@as(usize, 2), t3.position);
}

test "Lexer: lazy quantifiers" {
    var lexer = Lexer.init("a*?b+?c??");

    _ = try lexer.next(); // 'a'
    try std.testing.expectEqual(TokenType.lazy_star, (try lexer.next()).type);
    _ = try lexer.next(); // 'b'
    try std.testing.expectEqual(TokenType.lazy_plus, (try lexer.next()).type);
    _ = try lexer.next(); // 'c'
    try std.testing.expectEqual(TokenType.lazy_question, (try lexer.next()).type);
}

test "Lexer: distinguish greedy from lazy" {
    {
        var lexer = Lexer.init("a*");
        _ = try lexer.next(); // 'a'
        try std.testing.expectEqual(TokenType.star, (try lexer.next()).type);
    }
    {
        var lexer = Lexer.init("a*?");
        _ = try lexer.next(); // 'a'
        try std.testing.expectEqual(TokenType.lazy_star, (try lexer.next()).type);
    }
}

test "Lexer: possessive quantifiers" {
    var lexer = Lexer.init("a*+b++c?+");
    lexer.possessive = true; // opt-in extension (D8)

    _ = try lexer.next(); // 'a'
    try std.testing.expectEqual(TokenType.possessive_star, (try lexer.next()).type);
    _ = try lexer.next(); // 'b'
    try std.testing.expectEqual(TokenType.possessive_plus, (try lexer.next()).type);
    _ = try lexer.next(); // 'c'
    try std.testing.expectEqual(TokenType.possessive_question, (try lexer.next()).type);
}

test "Lexer: distinguish greedy/lazy/possessive" {
    // Star
    {
        var lexer = Lexer.init("a*");
        _ = try lexer.next();
        try std.testing.expectEqual(TokenType.star, (try lexer.next()).type);
    }
    {
        var lexer = Lexer.init("a*?");
        _ = try lexer.next();
        try std.testing.expectEqual(TokenType.lazy_star, (try lexer.next()).type);
    }
    {
        var lexer = Lexer.init("a*+");
        lexer.possessive = true;
        _ = try lexer.next();
        try std.testing.expectEqual(TokenType.possessive_star, (try lexer.next()).type);
    }
    // Without the opt-in (the default, as in ECMA-262) `*+` is `*` then `+`.
    {
        var lexer = Lexer.init("a*+");
        _ = try lexer.next();
        try std.testing.expectEqual(TokenType.star, (try lexer.next()).type);
        try std.testing.expectEqual(TokenType.plus, (try lexer.next()).type);
    }
}
