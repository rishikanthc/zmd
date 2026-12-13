//! Translate a JavaScript (non-unicode-mode) regular expression into PCRE2 syntax
//! with the same meaning where the two engines differ by default:
//!
//!   * `\w \d \s \b` and their negations are ASCII-only / use the JS whitespace set
//!     (the shared regex module compiles PCRE2 with UCP, which makes them Unicode-wide);
//!   * `.` does not match `\n \r U+2028 U+2029` (PCRE: only `\n`);
//!   * `^`/`$` with the `m` flag recognise the same four line terminators;
//!   * `$` without `m` matches only at the very end (PCRE also before a final `\n`);
//!   * `[]` matches nothing and `[^]` anything; `\uHHHH` escapes; `\v`;
//!   * escapes JavaScript treats as identity (`\A \h \R \e ...`) are literal letters;
//!   * PCRE-only syntax that JavaScript rejects (`(?i)`, `(?>`, `(*VERB)`, possessive
//!     quantifiers) is reported with V8's wording.

const std = @import("std");
const Allocator = std.mem.Allocator;
const regex = @import("../regex.zig");

const word = "A-Za-z0-9_";
const ws_inner = "\\t\\n\\x0B\\x0C\\r \\x{A0}\\x{1680}\\x{2000}-\\x{200A}\\x{2028}\\x{2029}\\x{202F}\\x{205F}\\x{3000}\\x{FEFF}";
const lt_inner = "\\n\\r\\x{2028}\\x{2029}";

pub const Result = union(enum) {
    ok: []const u8,
    /// V8's message for an invalid pattern.
    err: []const u8,
};

fn isNameStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_' or c == '$' or c >= 0x80;
}

pub fn translate(arena: Allocator, pattern: []const u8, flags: regex.Flags) Allocator.Error!Result {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var in_class = false;
    // 1 right after a quantifier, 2 after its lazy `?`, otherwise 0.
    var qs: u2 = 0;
    while (i < pattern.len) {
        const c = pattern[i];
        const prev_q = qs;
        qs = 0;
        if (c == '\\' and i + 1 < pattern.len) {
            const n = pattern[i + 1];
            if (n == 'u') {
                if (hex4(pattern, i + 2)) |h| {
                    try out.appendSlice(arena, "\\x{");
                    try out.appendSlice(arena, h);
                    try out.append(arena, '}');
                    i += 6;
                    continue;
                }
            }
            if (in_class) {
                switch (n) {
                    'w' => try out.appendSlice(arena, word),
                    'd' => try out.appendSlice(arena, "0-9"),
                    's' => try out.appendSlice(arena, ws_inner),
                    'v' => try out.appendSlice(arena, "\\x0B"),
                    else => try appendEscape(arena, &out, pattern, i),
                }
            } else {
                switch (n) {
                    'w' => try out.appendSlice(arena, "[" ++ word ++ "]"),
                    'W' => try out.appendSlice(arena, "[^" ++ word ++ "]"),
                    'd' => try out.appendSlice(arena, "[0-9]"),
                    'D' => try out.appendSlice(arena, "[^0-9]"),
                    's' => try out.appendSlice(arena, "[" ++ ws_inner ++ "]"),
                    'S' => try out.appendSlice(arena, "[^" ++ ws_inner ++ "]"),
                    'v' => try out.appendSlice(arena, "\\x0B"),
                    'b' => try out.appendSlice(arena, "(?:(?<=[" ++ word ++ "])(?![" ++ word ++ "])|(?<![" ++ word ++ "])(?=[" ++ word ++ "]))"),
                    'B' => try out.appendSlice(arena, "(?:(?<=[" ++ word ++ "])(?=[" ++ word ++ "])|(?<![" ++ word ++ "])(?![" ++ word ++ "]))"),
                    else => try appendEscape(arena, &out, pattern, i),
                }
            }
            i += 2;
            continue;
        }
        if (in_class) {
            switch (c) {
                ']' => {
                    in_class = false;
                    try out.append(arena, ']');
                },
                '[' => try out.appendSlice(arena, "\\["),
                else => try out.append(arena, c),
            }
            i += 1;
            continue;
        }
        switch (c) {
            '[' => {
                if (i + 1 < pattern.len and pattern[i + 1] == ']') {
                    try out.appendSlice(arena, "(?!)");
                    i += 2;
                    continue;
                }
                if (i + 2 < pattern.len and pattern[i + 1] == '^' and pattern[i + 2] == ']') {
                    try out.appendSlice(arena, "(?s:.)");
                    i += 3;
                    continue;
                }
                in_class = true;
                try out.append(arena, '[');
                if (i + 1 < pattern.len and pattern[i + 1] == '^') {
                    try out.append(arena, '^');
                    i += 1;
                }
            },
            '(' => {
                if (i + 1 < pattern.len and pattern[i + 1] == '*') return .{ .err = "Nothing to repeat" };
                if (i + 1 < pattern.len and pattern[i + 1] == '?') {
                    const k: u8 = if (i + 2 < pattern.len) pattern[i + 2] else 0;
                    const ok = switch (k) {
                        ':', '=', '!' => true,
                        '<' => i + 3 < pattern.len and (pattern[i + 3] == '=' or pattern[i + 3] == '!' or isNameStart(pattern[i + 3])),
                        else => false,
                    };
                    if (!ok) return .{ .err = if (k == '<') "Invalid capture group name" else "Invalid group" };
                }
                try out.append(arena, '(');
            },
            '.' => try out.appendSlice(arena, if (flags.dot_all) "." else "[^" ++ lt_inner ++ "]"),
            '^' => try out.appendSlice(arena, if (flags.multiline) "(?<![^" ++ lt_inner ++ "])" else "^"),
            '$' => try out.appendSlice(arena, if (flags.multiline) "(?![^" ++ lt_inner ++ "])" else "\\z"),
            '+' => {
                // `a++` is possessive in PCRE but "Nothing to repeat" in JavaScript.
                if (prev_q != 0) return .{ .err = "Nothing to repeat" };
                try out.append(arena, '+');
                qs = 1;
            },
            '*' => {
                try out.append(arena, c);
                qs = 1;
            },
            '?' => {
                try out.append(arena, c);
                qs = if (prev_q == 1) 2 else 1; // `a+?` is lazy
            },
            '}' => {
                try out.append(arena, '}');
                qs = if (isQuantifierBrace(pattern, i)) 1 else 0;
            },
            else => try out.append(arena, c),
        }
        i += 1;
    }
    return .{ .ok = out.items };
}

/// Whether the `}` at `at` closes a `{n}`, `{n,}` or `{n,m}` quantifier.
fn isQuantifierBrace(s: []const u8, at: usize) bool {
    var j = at;
    while (j > 0) {
        j -= 1;
        const ch = s[j];
        if (ch == '{') return j + 1 < at and std.ascii.isDigit(s[j + 1]);
        if (!std.ascii.isDigit(ch) and ch != ',') return false;
    }
    return false;
}

/// Copy the escape at `s[i..i+2]`: JavaScript-defined escapes unchanged; other
/// letters (identity escapes in JavaScript, special in PCRE) as the plain letter.
fn appendEscape(arena: Allocator, out: *std.ArrayList(u8), s: []const u8, i: usize) Allocator.Error!void {
    const n = s[i + 1];
    if (std.ascii.isAlphabetic(n)) {
        switch (n) {
            'n', 'r', 't', 'f', 'c', 'x', 'k', 'u' => try out.appendSlice(arena, s[i .. i + 2]),
            else => try out.append(arena, n),
        }
        return;
    }
    try out.appendSlice(arena, s[i .. i + 2]);
}

fn hex4(s: []const u8, at: usize) ?[]const u8 {
    if (at + 4 > s.len) return null;
    for (s[at .. at + 4]) |ch| if (!std.ascii.isHex(ch)) return null;
    return s[at .. at + 4];
}

test "translate" {
    const t = std.testing;
    var as = std.heap.ArenaAllocator.init(t.allocator);
    defer as.deinit();
    const a = as.allocator();
    try t.expectEqualStrings("[A-Za-z0-9_]+\\z", (try translate(a, "\\w+$", .{})).ok);
    try t.expectEqualStrings("[A-Za-z0-9_\\t]", (try translate(a, "[\\w\\t]", .{})).ok);
    try t.expectEqualStrings("(?!)", (try translate(a, "[]", .{})).ok);
    try t.expectEqualStrings("Invalid group", (try translate(a, "(?i)a", .{})).err);
    try t.expectEqualStrings("Nothing to repeat", (try translate(a, "a++", .{})).err);
    try t.expectEqualStrings("a+?", (try translate(a, "a+?", .{})).ok);
    try t.expectEqualStrings("a{2}?", (try translate(a, "a{2}?", .{})).ok);
    try t.expectEqualStrings("Nothing to repeat", (try translate(a, "a{2}+", .{})).err);
    try t.expectEqualStrings("A", (try translate(a, "\\A", .{})).ok);
}
