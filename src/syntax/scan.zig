//! Byte-level helpers shared by the block and inline parsers.

const std = @import("std");

pub inline fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Whitespace for flanking/link rules (line endings appear at segment edges).
pub inline fn isWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

pub inline fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

pub inline fn isAlpha(c: u8) bool {
    return (c | 0x20) >= 'a' and (c | 0x20) <= 'z';
}

pub inline fn isAlnum(c: u8) bool {
    return isAlpha(c) or isDigit(c);
}

/// ASCII punctuation per CommonMark.
pub inline fn isPunct(c: u8) bool {
    return switch (c) {
        '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
        else => false,
    };
}

/// Offset of the first `\n` or `\r` at or after `pos`, or `src.len`.
/// 16 bytes per step — lines are where the block parser spends its scanning.
pub fn lineEnd(src: []const u8, pos: usize) usize {
    const V = @Vector(16, u8);
    var i = pos;
    while (i + 16 <= src.len) : (i += 16) {
        const v: V = src[i..][0..16].*;
        const hits: u16 = @as(u16, @bitCast(v == @as(V, @splat('\n')))) | @as(u16, @bitCast(v == @as(V, @splat('\r'))));
        if (hits != 0) return i + @ctz(hits);
    }
    while (i < src.len and src[i] != '\n' and src[i] != '\r') : (i += 1) {}
    return i;
}

pub const Class = enum { space, punct, other };

/// Unicode whitespace / punctuation classes for emphasis flanking rules.
/// Punctuation covers the P* and S* categories in the ranges that occur in
/// practice (Latin-1, general punctuation, currency, arrows, math, CJK).
pub fn classify(cp: u21) Class {
    if (cp < 0x80) {
        const c: u8 = @intCast(cp);
        if (isWs(c)) return .space;
        return if (isPunct(c)) .punct else .other;
    }
    return switch (cp) {
        0xA0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => .space,
        0xA1...0xA9,
        0xAB,
        0xAC,
        0xAE...0xB1,
        0xB4,
        0xB6...0xB8,
        0xBB,
        0xBF,
        0xD7,
        0xF7,
        0x2010...0x2027,
        0x2030...0x205E,
        0x20A0...0x20C0,
        0x2100...0x214F,
        0x2190...0x23FF,
        0x2500...0x27BF,
        0x2E00...0x2E7F,
        0x3001...0x303F,
        0xFE10...0xFE6F,
        0xFF01...0xFF0F,
        0xFF1A...0xFF20,
        0xFF3B...0xFF40,
        0xFF5B...0xFF65,
        => .punct,
        else => .other,
    };
}

/// Decode exactly one UTF-8 sequence occupying all of `bytes`, or null if
/// the bytes aren't one valid sequence. Never asserts on bad input.
pub fn decodeUtf8(bytes: []const u8) ?u21 {
    if (bytes.len == 0) return null;
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return null;
    if (n != bytes.len) return null;
    return switch (n) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch null,
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch null,
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch null,
        else => null,
    };
}

/// Class of the character ending just before `i` (start of line = space).
pub fn classBefore(src: []const u8, line_start: usize, i: usize) Class {
    if (i <= line_start) return .space;
    if (src[i - 1] < 0x80) return classify(src[i - 1]);
    var s = i - 1;
    while (s > line_start and i - s < 4 and (src[s] & 0xC0) == 0x80) s -= 1;
    return classify(decodeUtf8(src[s..i]) orelse return .other);
}

/// Class of the character starting at `i` (end of line = space).
pub fn classAfter(src: []const u8, i: usize, line_end: usize) Class {
    if (i >= line_end) return .space;
    if (src[i] < 0x80) return classify(src[i]);
    const n = std.unicode.utf8ByteSequenceLength(src[i]) catch return .other;
    if (i + n > line_end) return .other;
    return classify(decodeUtf8(src[i..][0..n]) orelse return .other);
}

const V16 = @Vector(16, u8);

inline fn splat(c: u8) V16 {
    return @splat(c);
}

inline fn bits(b: @Vector(16, bool)) u16 {
    return @bitCast(b);
}

/// Skip bytes that can never start markup — ASCII letters, digits, space,
/// and anything >= 0x80 — 16 at a time. Returns the first other byte, or a
/// position within 16 bytes of `end` (the caller finishes byte-wise).
pub fn skipPlain(src: []const u8, i: usize, end: usize) usize {
    var j = i;
    while (j + 16 <= end) : (j += 16) {
        const v: V16 = src[j..][0..16].*;
        const alpha = (v | splat(0x20)) -% splat('a') < splat(26);
        const digit = v -% splat('0') < splat(10);
        const plain = bits(alpha) | bits(digit) | bits(v == splat(' ')) | bits(v >= splat(0x80));
        if (plain != 0xFFFF) return j + @ctz(~plain);
    }
    return j;
}

/// First byte needing HTML escaping (`& < > "` or NUL) at or after `i`.
pub fn findEscape(s: []const u8, i: usize) usize {
    var j = i;
    while (j + 16 <= s.len) : (j += 16) {
        const v: V16 = s[j..][0..16].*;
        const m = bits(v == splat('&')) | bits(v == splat('<')) | bits(v == splat('>')) | bits(v == splat('"')) | bits(v == splat(0));
        if (m != 0) return j + @ctz(m);
    }
    while (j < s.len) : (j += 1) {
        switch (s[j]) {
            '&', '<', '>', '"', 0 => return j,
            else => {},
        }
    }
    return s.len;
}

/// Offset just past the line ending at `end` (handles \n, \r\n, \r).
pub fn nextLine(src: []const u8, end: usize) usize {
    var i = end;
    if (i < src.len and src[i] == '\r') i += 1;
    if (i < src.len and src[i] == '\n' and (i == end or src[i - 1] == '\r')) i += 1;
    return i;
}

pub fn skipSpaces(src: []const u8, i: usize, end: usize) usize {
    var j = i;
    while (j < end and isSpace(src[j])) : (j += 1) {}
    return j;
}

pub fn trimEnd(src: []const u8, start: usize, end: usize) usize {
    var e = end;
    while (e > start and isSpace(src[e - 1])) : (e -= 1) {}
    return e;
}

pub fn isBlank(src: []const u8, i: usize, end: usize) bool {
    return skipSpaces(src, i, end) == end;
}

pub fn runLen(src: []const u8, i: usize, end: usize, c: u8) usize {
    var j = i;
    while (j < end and src[j] == c) : (j += 1) {}
    return j - i;
}

test "lineEnd and nextLine" {
    const t = std.testing;
    const s = "ab\ncd\r\nef\rgh" ++ "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" ++ "\n";
    try t.expectEqual(@as(usize, 2), lineEnd(s, 0));
    try t.expectEqual(@as(usize, 3), nextLine(s, 2));
    try t.expectEqual(@as(usize, 5), lineEnd(s, 3));
    try t.expectEqual(@as(usize, 7), nextLine(s, 5));
    try t.expectEqual(@as(usize, 9), lineEnd(s, 7));
    try t.expectEqual(@as(usize, 10), nextLine(s, 9));
    try t.expectEqual(s.len - 1, lineEnd(s, 10));
}
