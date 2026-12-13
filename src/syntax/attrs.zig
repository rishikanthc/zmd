//! Attribute blocks: `{#id .class key=value key="quoted value" -}`.
//!
//! The parser only *locates* attribute blocks (a byte range, braces
//! included) and stores the range in a node's `aux`; consumers read the
//! tokens with `Iterator`. Validation is strict so ordinary text that happens
//! to end in braces ("the set {a, b}") is left alone.

const std = @import("std");
const scan = @import("scan.zig");

/// Longest attribute block recognised. Bounds the backward search for `{`.
pub const max_len = 1024;

pub const Attr = struct {
    kind: enum { id, class, pair, flag },
    /// id / class name, pair key, or the flag (`-`).
    key: []const u8,
    /// pair value with quotes removed (may be empty).
    value: []const u8 = "",
};

fn isNameChar(c: u8) bool {
    return scan.isAlnum(c) or c == '-' or c == '_' or c == ':' or c >= 0x80;
}

/// Iterate the tokens of `s` (braces optional).
pub const Iterator = struct {
    s: []const u8,
    i: usize = 0,

    pub fn init(block: []const u8) Iterator {
        var s = block;
        if (s.len >= 2 and s[0] == '{' and s[s.len - 1] == '}') s = s[1 .. s.len - 1];
        return .{ .s = s };
    }

    /// Next token, or null at the end. `error.Invalid` on malformed input.
    pub fn next(it: *Iterator) error{Invalid}!?Attr {
        const s = it.s;
        while (it.i < s.len and scan.isWs(s[it.i])) it.i += 1;
        if (it.i >= s.len) return null;
        const c = s[it.i];
        if (c == '#' or c == '.') {
            const st = it.i + 1;
            var k = st;
            while (k < s.len and isNameChar(s[k])) k += 1;
            if (k == st or (k < s.len and !scan.isWs(s[k]))) return error.Invalid;
            it.i = k;
            return .{ .kind = if (c == '#') .id else .class, .key = s[st..k] };
        }
        if (c == '-' and (it.i + 1 >= s.len or scan.isWs(s[it.i + 1]))) {
            it.i += 1;
            return .{ .kind = .flag, .key = "-" };
        }
        // key=value
        const ks = it.i;
        var k = ks;
        while (k < s.len and (scan.isAlnum(s[k]) or s[k] == '-' or s[k] == '_')) k += 1;
        if (k == ks or k >= s.len or s[k] != '=') return error.Invalid;
        const key = s[ks..k];
        k += 1;
        if (k < s.len and (s[k] == '"' or s[k] == '\'')) {
            const q = s[k];
            const vs = k + 1;
            const ve = std.mem.indexOfScalarPos(u8, s, vs, q) orelse return error.Invalid;
            it.i = ve + 1;
            if (it.i < s.len and !scan.isWs(s[it.i])) return error.Invalid;
            return .{ .kind = .pair, .key = key, .value = s[vs..ve] };
        }
        const vs = k;
        while (k < s.len and !scan.isWs(s[k]) and s[k] != '"' and s[k] != '\'' and s[k] != '{' and s[k] != '}') k += 1;
        if (k < s.len and !scan.isWs(s[k])) return error.Invalid;
        it.i = k;
        return .{ .kind = .pair, .key = key, .value = s[vs..k] };
    }

    /// The value of the first `key=…` pair, if any.
    pub fn get(block: []const u8, key: []const u8) ?[]const u8 {
        var it = Iterator.init(block);
        while (it.next() catch return null) |a| {
            if (a.kind == .pair and std.mem.eql(u8, a.key, key)) return a.value;
        }
        return null;
    }

    pub fn has(block: []const u8, kind: @FieldType(Attr, "kind"), key: []const u8) bool {
        var it = Iterator.init(block);
        while (it.next() catch return false) |a| {
            if (a.kind == kind and std.mem.eql(u8, a.key, key)) return true;
        }
        return false;
    }
};

/// Is `s` (braces included) a well-formed attribute block?
pub fn isValid(s: []const u8) bool {
    if (s.len < 2 or s.len > max_len or s[0] != '{' or s[s.len - 1] != '}') return false;
    if (std.mem.indexOfAny(u8, s, "\n\r") != null) return false;
    // The iterator rejects braces outside quoted values.
    var it = Iterator.init(s);
    while (it.next() catch return false) |_| {}
    return true;
}

/// If `src[start..end]` ends (after trailing spaces) in a valid attribute
/// block that starts the range or follows whitespace, return the block's
/// range. The text before it is `src[start..trimEnd(block.start)]`.
pub fn trailing(src: []const u8, start: usize, end: usize) ?struct { start: usize, end: usize } {
    const te = scan.trimEnd(src, start, end);
    if (te <= start or src[te - 1] != '}') return null;
    var b = te - 1;
    const floor = if (te - start > max_len) te - max_len else start;
    while (b > floor and src[b] != '{') b -= 1;
    if (src[b] != '{') return null;
    if (b > start and !scan.isSpace(src[b - 1])) return null;
    if (!isValid(src[b..te])) return null;
    return .{ .start = b, .end = te };
}

test "attribute blocks" {
    try std.testing.expect(isValid("{}"));
    try std.testing.expect(isValid("{#s1 .appendix}"));
    try std.testing.expect(isValid("{-}"));
    try std.testing.expect(isValid("{cols=\". key key\" toc=\"Short label\"}"));
    try std.testing.expect(isValid("{.tone-blue colspan=2}"));
    try std.testing.expect(!isValid("{a, b}"));
    try std.testing.expect(!isValid("{,}"));
    try std.testing.expect(!isValid("{x}"));
    const src = "Law {.tone-blue}";
    const t = trailing(src, 0, src.len).?;
    try std.testing.expectEqualStrings("{.tone-blue}", src[t.start..t.end]);
    try std.testing.expect(trailing("set{.a}", 0, 7) == null);
    try std.testing.expect(trailing("the set {a, b}", 0, 14) == null);
    try std.testing.expectEqualStrings("Short label", Iterator.get("{toc=\"Short label\"}", "toc").?);
    try std.testing.expect(Iterator.has("{.appendix #x}", .class, "appendix"));
}
