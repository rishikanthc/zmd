//! Helpers shared by the tokenizer and parser — port of src/parser-utils.ts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");

fn isFlag(c: u8) bool {
    return switch (c) {
        'g', 'i', 'm', 's', 'u', 'y' => true,
        else => false,
    };
}

/// Result of `parseRegexPattern`: `/body/flags`.
pub const RegexPattern = struct { pattern: []const u8, flags: []const u8 };

/// `/^\/(.+)\/([gimsuy]*)$/` — the only candidate split is the last slash.
pub fn parseRegexPattern(s: []const u8) ?RegexPattern {
    if (s.len < 3 or s[0] != '/') return null;
    const k = std.mem.lastIndexOfScalar(u8, s, '/') orelse return null;
    if (k < 2) return null;
    const flags = s[k + 1 ..];
    for (flags) |c| if (!isFlag(c)) return null;
    const body = s[1..k];
    // `.` does not match line terminators.
    var i: usize = 0;
    while (i < body.len) {
        const d = js.decodeAt(body, i);
        switch (d.cp) {
            '\n', '\r', 0x2028, 0x2029 => return null,
            else => {},
        }
        i += d.len;
    }
    return .{ .pattern = body, .flags = flags };
}

pub fn isRegexPattern(s: []const u8) bool {
    return parseRegexPattern(s) != null;
}

/// `s.replace(/\\([\\"'])/g, '$1')`
pub fn unescapeRegexQuotes(arena: Allocator, s: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len and (s[i + 1] == '\\' or s[i + 1] == '"' or s[i + 1] == '\'')) {
            try out.append(arena, s[i + 1]);
            i += 2;
        } else {
            try out.append(arena, s[i]);
            i += 1;
        }
    }
    return out.items;
}

// ---------------------------------------------------------------------------
// Filter parameter helpers (port of the rest of src/parser-utils.ts)
// ---------------------------------------------------------------------------

const value_mod = @import("value.zig");
const Value = value_mod.Value;

/// `(a, b)` → `a, b` when the parentheses wrap the whole list.
pub fn unwrapParamList(value: []const u8) []const u8 {
    const trimmed = js.trim(value);
    if (trimmed.len < 2 or trimmed[0] != '(' or trimmed[trimmed.len - 1] != ')') return trimmed;

    var quote: u8 = 0;
    var escaped = false;
    var depth: i32 = 0;
    for (trimmed, 0..) |c, i| {
        if (escaped) {
            escaped = false;
        } else if (c == '\\') {
            escaped = true;
        } else if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '(') {
            depth += 1;
        } else if (c == ')') {
            depth -= 1;
            if (depth == 0 and i != trimmed.len - 1) return trimmed;
        }
    }
    return if (depth == 0) js.trim(trimmed[1 .. trimmed.len - 1]) else trimmed;
}

/// Trim, then strip one pair of matching outer quotes.
pub fn unquoteParamToken(value: []const u8) []const u8 {
    const t = js.trim(value);
    if (t.len >= 2 and (t[0] == '"' or t[0] == '\'') and t[t.len - 1] == t[0]) return t[1 .. t.len - 1];
    return t;
}

/// The character after a backslash in a string literal.
pub fn decodeStringEscape(c: u8) u8 {
    return switch (c) {
        'n' => '\n',
        't' => '\t',
        'r' => '\r',
        else => c,
    };
}

/// `value.replace(/\\([\\,:|"'])/g, '$1')`
pub fn decodeParamEscapes(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, value, '\\') == null) return value;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < value.len) {
        if (value[i] == '\\' and i + 1 < value.len) {
            switch (value[i + 1]) {
                '\\', ',', ':', '|', '"', '\'' => {
                    try out.append(arena, value[i + 1]);
                    i += 2;
                    continue;
                },
                else => {},
            }
        }
        try out.append(arena, value[i]);
        i += 1;
    }
    return out.items;
}

pub fn cleanParamToken(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    return decodeParamEscapes(arena, unquoteParamToken(value));
}

pub fn unquoteScalarParam(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    if (v.len != 0 and js.trim(v).len == 0) return v;
    return unquoteParamToken(unwrapParamList(v));
}

pub fn cleanScalarParam(arena: Allocator, value: ?[]const u8) Allocator.Error!?[]const u8 {
    const u = unquoteScalarParam(value) orelse return null;
    return try decodeParamEscapes(arena, u);
}

/// Split on top-level commas, keeping quoted/nested commas. Parts are trimmed.
pub fn splitParams(arena: Allocator, value: []const u8) Allocator.Error![][]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    var quote: u8 = 0;
    var escaped = false;
    var paren: i32 = 0;
    var curly: i32 = 0;
    var bracket: i32 = 0;
    for (value, 0..) |c, i| {
        if (escaped) {
            escaped = false;
        } else if (c == '\\') {
            escaped = true;
        } else if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '(') {
            paren += 1;
        } else if (c == ')') {
            paren -= 1;
        } else if (c == '{') {
            curly += 1;
        } else if (c == '}') {
            curly -= 1;
        } else if (c == '[') {
            bracket += 1;
        } else if (c == ']') {
            bracket -= 1;
        } else if (c == ',' and paren == 0 and curly == 0 and bracket == 0) {
            try parts.append(arena, js.trim(value[start..i]));
            start = i + 1;
        }
    }
    try parts.append(arena, js.trim(value[start..]));
    return parts.items;
}

/// Split a comma-separated list, including legacy whole-list quoting.
pub fn splitParamList(arena: Allocator, value: []const u8) Allocator.Error![][]const u8 {
    const unwrapped = unwrapParamList(value);
    const tokens = try splitParams(arena, unwrapped);
    const unquoted: []const u8 = if (tokens.len == 1) unquoteParamToken(tokens[0]) else "";
    const quoted_list = !std.mem.eql(u8, unquoted, js.trim(tokens[0])) and std.mem.indexOfScalar(u8, unquoted, ',') != null;
    return if (quoted_list) splitParams(arena, unquoted) else tokens;
}

/// `splitParamList` with outer quotes and `\"` / `\'` escapes removed.
pub fn normalizeParamList(arena: Allocator, value: []const u8) Allocator.Error![][]const u8 {
    const tokens = try splitParamList(arena, value);
    const out = try arena.alloc([]const u8, tokens.len);
    for (tokens, 0..) |tok, i| {
        const u = unquoteParamToken(tok);
        var buf: std.ArrayList(u8) = .empty;
        var j: usize = 0;
        while (j < u.len) {
            if (u[j] == '\\' and j + 1 < u.len and (u[j + 1] == '"' or u[j + 1] == '\'')) {
                try buf.append(arena, u[j + 1]);
                j += 2;
            } else {
                try buf.append(arena, u[j]);
                j += 1;
            }
        }
        out[i] = buf.items;
    }
    return out;
}

/// Split once on a top-level colon: `[before, after]`; `after` is null when absent.
pub fn splitParamPair(value: []const u8) struct { []const u8, ?[]const u8 } {
    var quote: u8 = 0;
    var escaped = false;
    var paren: i32 = 0;
    var curly: i32 = 0;
    var bracket: i32 = 0;
    for (value, 0..) |c, i| {
        if (escaped) {
            escaped = false;
        } else if (c == '\\') {
            escaped = true;
        } else if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '(') {
            paren += 1;
        } else if (c == ')') {
            paren -= 1;
        } else if (c == '{') {
            curly += 1;
        } else if (c == '}') {
            curly -= 1;
        } else if (c == '[') {
            bracket += 1;
        } else if (c == ']') {
            bracket -= 1;
        } else if (c == ':' and paren == 0 and curly == 0 and bracket == 0) {
            return .{ js.trim(value[0..i]), js.trim(value[i + 1 ..]) };
        }
    }
    return .{ js.trim(value), null };
}

/// `/^-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?$/`
fn isJsonNumber(s: []const u8) bool {
    var i: usize = 0;
    if (i < s.len and s[i] == '-') i += 1;
    if (i >= s.len) return false;
    if (s[i] == '0') {
        i += 1;
    } else if (s[i] >= '1' and s[i] <= '9') {
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    } else return false;
    if (i < s.len and s[i] == '.') {
        i += 1;
        const d = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == d) return false;
    }
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const d = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == d) return false;
    }
    return i == s.len;
}

fn parseTypedParamToken(arena: Allocator, value: []const u8) Allocator.Error!Value {
    const token = js.trim(value);
    if (splitParamPair(token)[1] != null) return .{ .string = token };
    if (token.len >= 2 and (token[0] == '"' or token[0] == '\'') and token[token.len - 1] == token[0]) {
        const inner = token[1 .. token.len - 1];
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) {
            if (inner[i] == '\\' and i + 1 < inner.len) {
                const d = js.decodeAt(inner, i + 1);
                if (d.len == 1) {
                    try out.append(arena, decodeStringEscape(inner[i + 1]));
                } else try out.appendSlice(arena, inner[i + 1 .. i + 1 + d.len]);
                i += 1 + d.len;
            } else {
                try out.append(arena, inner[i]);
                i += 1;
            }
        }
        return .{ .string = out.items };
    }
    if (std.mem.eql(u8, token, "true")) return .{ .bool = true };
    if (std.mem.eql(u8, token, "false")) return .{ .bool = false };
    if (std.mem.eql(u8, token, "null")) return .null;
    if (isJsonNumber(token)) {
        const n = js.stringToNumber(token);
        if (std.math.isFinite(n)) return .{ .number = n };
    }
    return .{ .string = token };
}

/// Typed view of a parameter string (strings, numbers, booleans, null).
pub fn parseTypedParams(arena: Allocator, value: ?[]const u8) Allocator.Error!?[]Value {
    const v = value orelse return null;
    if (v.len == 0) return null;
    const parts = try splitParams(arena, unwrapParamList(v));
    const out = try arena.alloc(Value, parts.len);
    for (parts, 0..) |p, i| out[i] = try parseTypedParamToken(arena, p);
    return out;
}
