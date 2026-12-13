//! JavaScript semantics the template language depends on: Number→string,
//! string→Number, whitespace, and UTF-16 views of WTF-8 strings.
//!
//! Strings are stored as WTF-8: UTF-8 that may also contain encoded lone
//! surrogates (ED A0..BF xx), so every JavaScript string round-trips.

const std = @import("std");

/// ECMAScript `Number::toString(x)` (radix 10).
pub fn numberToString(arena: std.mem.Allocator, x: f64) std.mem.Allocator.Error![]u8 {
    if (std.math.isNan(x)) return arena.dupe(u8, "NaN");
    if (x == 0) return arena.dupe(u8, "0");
    if (std.math.isInf(x)) return arena.dupe(u8, if (x < 0) "-Infinity" else "Infinity");

    var tmp: [40]u8 = undefined;
    // `{e}` yields the shortest round-tripping digits: "d[.ddd]e<exp>".
    const sci = std.fmt.bufPrint(&tmp, "{e}", .{@abs(x)}) catch unreachable;
    const e_pos = std.mem.indexOfScalar(u8, sci, 'e').?;
    const exp10 = std.fmt.parseInt(i32, sci[e_pos + 1 ..], 10) catch unreachable;
    var digits_buf: [24]u8 = undefined;
    var k: usize = 0;
    for (sci[0..e_pos]) |c| {
        if (c == '.') continue;
        digits_buf[k] = c;
        k += 1;
    }
    const digits = digits_buf[0..k];
    const n: i32 = exp10 + 1; // value = 0.DIGITS × 10^n
    const ki: i32 = @intCast(k);

    var out: std.ArrayList(u8) = .empty;
    if (x < 0) try out.append(arena, '-');
    if (ki <= n and n <= 21) {
        try out.appendSlice(arena, digits);
        try out.appendNTimes(arena, '0', @intCast(n - ki));
    } else if (0 < n and n <= 21) {
        try out.appendSlice(arena, digits[0..@intCast(n)]);
        try out.append(arena, '.');
        try out.appendSlice(arena, digits[@intCast(n)..]);
    } else if (-6 < n and n <= 0) {
        try out.appendSlice(arena, "0.");
        try out.appendNTimes(arena, '0', @intCast(-n));
        try out.appendSlice(arena, digits);
    } else {
        const e = n - 1;
        try out.append(arena, digits[0]);
        if (k > 1) {
            try out.append(arena, '.');
            try out.appendSlice(arena, digits[1..]);
        }
        try out.append(arena, 'e');
        try out.append(arena, if (e < 0) '-' else '+');
        var eb: [12]u8 = undefined;
        const es = std.fmt.bufPrint(&eb, "{d}", .{@abs(e)}) catch unreachable;
        try out.appendSlice(arena, es);
    }
    return out.items;
}

/// True for the characters `String.prototype.trim` strips (WhiteSpace + LineTerminator).
pub fn isJsSpace(cp: u21) bool {
    return switch (cp) {
        0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF => true,
        else => false,
    };
}

/// Decode one WTF-8 code point at `s[i]`. Returns the code point (a lone
/// surrogate yields 0xD800..0xDFFF) and its byte length. Invalid bytes decode
/// as themselves with length 1.
pub fn decodeAt(s: []const u8, i: usize) struct { cp: u21, len: u3 } {
    const b0 = s[i];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const need: u3 = if (b0 >= 0xF0 and b0 < 0xF8) 4 else if (b0 >= 0xE0) 3 else if (b0 >= 0xC2) 2 else 1;
    if (need == 1 or b0 >= 0xF8 or i + need > s.len) return .{ .cp = b0, .len = 1 };
    var cp: u32 = switch (need) {
        2 => b0 & 0x1F,
        3 => b0 & 0x0F,
        else => b0 & 0x07,
    };
    for (s[i + 1 .. i + need]) |c| {
        if (c & 0xC0 != 0x80) return .{ .cp = b0, .len = 1 };
        cp = (cp << 6) | (c & 0x3F);
    }
    if (cp > 0x10FFFF) return .{ .cp = b0, .len = 1 };
    return .{ .cp = @intCast(cp), .len = need };
}

/// Append `cp` as WTF-8 (surrogates allowed).
pub fn appendCodePoint(arena: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) std.mem.Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const n: usize = if (cp < 0x80) blk: {
        buf[0] = @intCast(cp);
        break :blk 1;
    } else if (cp < 0x800) blk: {
        buf[0] = @intCast(0xC0 | (cp >> 6));
        buf[1] = @intCast(0x80 | (cp & 0x3F));
        break :blk 2;
    } else if (cp < 0x10000) blk: {
        buf[0] = @intCast(0xE0 | (cp >> 12));
        buf[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        buf[2] = @intCast(0x80 | (cp & 0x3F));
        break :blk 3;
    } else blk: {
        buf[0] = @intCast(0xF0 | (cp >> 18));
        buf[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        buf[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        buf[3] = @intCast(0x80 | (cp & 0x3F));
        break :blk 4;
    };
    try out.appendSlice(arena, buf[0..n]);
}

/// Number of UTF-16 code units in a WTF-8 string (JavaScript `.length`).
pub fn utf16Len(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if (b & 0xC0 == 0x80) continue; // continuation byte
        n += if (b >= 0xF0) 2 else 1;
    }
    return n;
}

/// Byte offset of UTF-16 index `unit` (clamped to the string length). If the
/// index falls inside a surrogate pair, the offset is that pair's start.
pub fn byteOffsetOfUnit(s: []const u8, unit: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = decodeAt(s, i);
        const w: usize = if (d.cp >= 0x10000) 2 else 1;
        if (n + w > unit) return i;
        n += w;
        i += d.len;
    }
    return s.len;
}

/// JavaScript `String(x).trim()` over WTF-8.
pub fn trim(s: []const u8) []const u8 {
    return trimEnd(trimStart(s));
}

pub fn trimStart(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len) {
        const d = decodeAt(s, i);
        if (!isJsSpace(d.cp)) break;
        i += d.len;
    }
    return s[i..];
}

pub fn trimEnd(s: []const u8) []const u8 {
    var end = s.len;
    while (end > 0) {
        var st = end - 1;
        while (st > 0 and s[st] & 0xC0 == 0x80 and end - st < 4) st -= 1;
        const d = decodeAt(s, st);
        if (st + d.len != end or !isJsSpace(d.cp)) break;
        end = st;
    }
    return s[0..end];
}

/// JavaScript `Number(string)`: trims, "" → 0, 0x/0o/0b prefixes, Infinity,
/// otherwise a StrDecimalLiteral; anything else is NaN.
pub fn stringToNumber(str: []const u8) f64 {
    const s = trim(str);
    if (s.len == 0) return 0;
    if (s.len > 2 and s[0] == '0') {
        const base: ?u8 = switch (s[1]) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => null,
        };
        if (base) |b| {
            var v: f64 = 0;
            for (s[2..]) |c| {
                const dgt = std.fmt.charToDigit(c, b) catch return std.math.nan(f64);
                v = v * @as(f64, @floatFromInt(b)) + @as(f64, @floatFromInt(dgt));
            }
            return v;
        }
    }
    var body = s;
    var neg = false;
    if (body[0] == '+' or body[0] == '-') {
        neg = body[0] == '-';
        body = body[1..];
    }
    if (std.mem.eql(u8, body, "Infinity")) return if (neg) -std.math.inf(f64) else std.math.inf(f64);
    // StrDecimalLiteral: digits [. digits] [e[+-]digits] with at least one digit in the mantissa.
    var i: usize = 0;
    var mant: usize = 0;
    while (i < body.len and std.ascii.isDigit(body[i])) : (i += 1) mant += 1;
    if (i < body.len and body[i] == '.') {
        i += 1;
        while (i < body.len and std.ascii.isDigit(body[i])) : (i += 1) mant += 1;
    }
    if (mant == 0) return std.math.nan(f64);
    if (i < body.len and (body[i] == 'e' or body[i] == 'E')) {
        i += 1;
        if (i < body.len and (body[i] == '+' or body[i] == '-')) i += 1;
        var ed: usize = 0;
        while (i < body.len and std.ascii.isDigit(body[i])) : (i += 1) ed += 1;
        if (ed == 0) return std.math.nan(f64);
    }
    if (i != body.len) return std.math.nan(f64);
    const v = std.fmt.parseFloat(f64, body) catch return std.math.nan(f64);
    return if (neg) -v else v;
}

test "numberToString matches ECMAScript" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cases = [_]struct { x: f64, s: []const u8 }{
        .{ .x = 1, .s = "1" },
        .{ .x = -1.5, .s = "-1.5" },
        .{ .x = 0.1, .s = "0.1" },
        .{ .x = 100, .s = "100" },
        .{ .x = 1e21, .s = "1e+21" },
        .{ .x = 1e20, .s = "100000000000000000000" },
        .{ .x = 1.5e-7, .s = "1.5e-7" },
        .{ .x = 0.000001, .s = "0.000001" },
        .{ .x = 5e-324, .s = "5e-324" },
        .{ .x = 1.2345678901234568e20, .s = "123456789012345680000" },
        .{ .x = 1.7976931348623157e308, .s = "1.7976931348623157e+308" },
        .{ .x = -0.0, .s = "0" },
        .{ .x = 0.30000000000000004, .s = "0.30000000000000004" },
    };
    for (cases) |c| try t.expectEqualStrings(c.s, try numberToString(a, c.x));
    try t.expectEqualStrings("NaN", try numberToString(a, std.math.nan(f64)));
    try t.expectEqualStrings("-Infinity", try numberToString(a, -std.math.inf(f64)));
}

test "stringToNumber" {
    const t = std.testing;
    try t.expectEqual(@as(f64, 0), stringToNumber("  "));
    try t.expectEqual(@as(f64, 255), stringToNumber("0xff"));
    try t.expectEqual(@as(f64, -1.5), stringToNumber(" -1.5 "));
    try t.expect(std.math.isNan(stringToNumber("1,5")));
    try t.expect(std.math.isNan(stringToNumber("abc")));
    try t.expectEqual(@as(f64, 0.5), stringToNumber(".5"));
    try t.expectEqual(@as(f64, 5), stringToNumber("5."));
    try t.expect(std.math.isNan(stringToNumber(".")));
    try t.expect(std.math.isNan(stringToNumber("1_000")));
}

test "utf16 helpers" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 4), utf16Len("a😀b"));
    try t.expectEqual(@as(usize, 1), byteOffsetOfUnit("a😀b", 1));
    try t.expectEqual(@as(usize, 5), byteOffsetOfUnit("a😀b", 3));
    try t.expectEqualStrings("x", trim(" \u{a0}\u{feff}x\u{2028}"));
}
