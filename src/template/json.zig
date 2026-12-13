//! `JSON.parse` and `JSON.stringify` with JavaScript semantics.

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("js.zig");
const value_mod = @import("value.zig");
const Value = value_mod.Value;
const Object = value_mod.Object;

pub const ParseError = Allocator.Error || error{InvalidJson};

const max_depth = 1024;

pub fn parse(arena: Allocator, text: []const u8) ParseError!Value {
    var p: Parser = .{ .arena = arena, .s = text };
    p.skipWs();
    const v = try p.value(0);
    p.skipWs();
    if (p.i != p.s.len) return error.InvalidJson;
    return v;
}

const Parser = struct {
    arena: Allocator,
    s: []const u8,
    i: usize = 0,

    fn skipWs(p: *Parser) void {
        while (p.i < p.s.len) : (p.i += 1) {
            switch (p.s[p.i]) {
                ' ', '\t', '\n', '\r' => {},
                else => return,
            }
        }
    }

    fn lit(p: *Parser, word: []const u8) ParseError!void {
        if (!std.mem.startsWith(u8, p.s[p.i..], word)) return error.InvalidJson;
        p.i += word.len;
    }

    fn value(p: *Parser, depth: u32) ParseError!Value {
        if (depth > max_depth) return error.InvalidJson;
        if (p.i >= p.s.len) return error.InvalidJson;
        switch (p.s[p.i]) {
            'n' => {
                try p.lit("null");
                return .null;
            },
            't' => {
                try p.lit("true");
                return .{ .bool = true };
            },
            'f' => {
                try p.lit("false");
                return .{ .bool = false };
            },
            '"' => return .{ .string = try p.string() },
            '[' => {
                p.i += 1;
                var items: std.ArrayList(Value) = .empty;
                p.skipWs();
                if (p.i < p.s.len and p.s[p.i] == ']') {
                    p.i += 1;
                    return .{ .array = &.{} };
                }
                while (true) {
                    p.skipWs();
                    try items.append(p.arena, try p.value(depth + 1));
                    p.skipWs();
                    if (p.i >= p.s.len) return error.InvalidJson;
                    if (p.s[p.i] == ',') {
                        p.i += 1;
                    } else if (p.s[p.i] == ']') {
                        p.i += 1;
                        return .{ .array = items.items };
                    } else return error.InvalidJson;
                }
            },
            '{' => {
                p.i += 1;
                const o = try Object.create(p.arena);
                p.skipWs();
                if (p.i < p.s.len and p.s[p.i] == '}') {
                    p.i += 1;
                    return .{ .object = o };
                }
                while (true) {
                    p.skipWs();
                    if (p.i >= p.s.len or p.s[p.i] != '"') return error.InvalidJson;
                    const k = try p.string();
                    p.skipWs();
                    if (p.i >= p.s.len or p.s[p.i] != ':') return error.InvalidJson;
                    p.i += 1;
                    p.skipWs();
                    const v = try p.value(depth + 1);
                    try o.set(p.arena, k, v);
                    p.skipWs();
                    if (p.i >= p.s.len) return error.InvalidJson;
                    if (p.s[p.i] == ',') {
                        p.i += 1;
                    } else if (p.s[p.i] == '}') {
                        p.i += 1;
                        return .{ .object = o };
                    } else return error.InvalidJson;
                }
            },
            '-', '0'...'9' => return .{ .number = try p.number() },
            else => return error.InvalidJson,
        }
    }

    fn number(p: *Parser) ParseError!f64 {
        const start = p.i;
        if (p.s[p.i] == '-') p.i += 1;
        if (p.i >= p.s.len) return error.InvalidJson;
        if (p.s[p.i] == '0') {
            p.i += 1;
        } else if (p.s[p.i] >= '1' and p.s[p.i] <= '9') {
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
        } else return error.InvalidJson;
        if (p.i < p.s.len and p.s[p.i] == '.') {
            p.i += 1;
            const d = p.i;
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
            if (p.i == d) return error.InvalidJson;
        }
        if (p.i < p.s.len and (p.s[p.i] == 'e' or p.s[p.i] == 'E')) {
            p.i += 1;
            if (p.i < p.s.len and (p.s[p.i] == '+' or p.s[p.i] == '-')) p.i += 1;
            const d = p.i;
            while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) p.i += 1;
            if (p.i == d) return error.InvalidJson;
        }
        return std.fmt.parseFloat(f64, p.s[start..p.i]) catch error.InvalidJson;
    }

    fn hex4(p: *Parser) ParseError!u21 {
        if (p.i + 4 > p.s.len) return error.InvalidJson;
        const v = std.fmt.parseInt(u21, p.s[p.i .. p.i + 4], 16) catch return error.InvalidJson;
        for (p.s[p.i .. p.i + 4]) |c| if (!std.ascii.isHex(c)) return error.InvalidJson;
        p.i += 4;
        return v;
    }

    fn string(p: *Parser) ParseError![]const u8 {
        p.i += 1; // opening quote
        // Fast path: no escapes → slice of the source.
        const start = p.i;
        while (p.i < p.s.len) : (p.i += 1) {
            const c = p.s[p.i];
            if (c == '"') {
                const out = p.s[start..p.i];
                p.i += 1;
                return out;
            }
            if (c == '\\') break;
            if (c < 0x20) return error.InvalidJson;
        }
        if (p.i >= p.s.len) return error.InvalidJson;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(p.arena, p.s[start..p.i]);
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (c == '"') {
                p.i += 1;
                return out.items;
            }
            if (c < 0x20) return error.InvalidJson;
            if (c != '\\') {
                try out.append(p.arena, c);
                p.i += 1;
                continue;
            }
            p.i += 1;
            if (p.i >= p.s.len) return error.InvalidJson;
            const e = p.s[p.i];
            p.i += 1;
            switch (e) {
                '"' => try out.append(p.arena, '"'),
                '\\' => try out.append(p.arena, '\\'),
                '/' => try out.append(p.arena, '/'),
                'b' => try out.append(p.arena, 8),
                'f' => try out.append(p.arena, 12),
                'n' => try out.append(p.arena, '\n'),
                'r' => try out.append(p.arena, '\r'),
                't' => try out.append(p.arena, '\t'),
                'u' => {
                    var cp = try p.hex4();
                    if (cp >= 0xD800 and cp <= 0xDBFF and p.i + 6 <= p.s.len and p.s[p.i] == '\\' and p.s[p.i + 1] == 'u') {
                        const save = p.i;
                        p.i += 2;
                        const lo = try p.hex4();
                        if (lo >= 0xDC00 and lo <= 0xDFFF) {
                            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                        } else p.i = save;
                    }
                    try js.appendCodePoint(p.arena, &out, cp);
                },
                else => return error.InvalidJson,
            }
        }
        return error.InvalidJson;
    }
};

/// `JSON.stringify(v, null, indent)`. Returns null where JavaScript returns
/// `undefined` (a top-level undefined value). `indent` is the literal indent
/// unit ("" for compact output).
pub fn stringify(arena: Allocator, v: Value, indent: []const u8) Allocator.Error!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    if (!try write(arena, &out, v, indent, 0)) return null;
    return out.items;
}

fn write(arena: Allocator, out: *std.ArrayList(u8), v: Value, indent: []const u8, depth: usize) Allocator.Error!bool {
    switch (v) {
        .undefined => return false,
        .null => try out.appendSlice(arena, "null"),
        .bool => |b| try out.appendSlice(arena, if (b) "true" else "false"),
        .number => |n| {
            if (std.math.isNan(n) or std.math.isInf(n)) {
                try out.appendSlice(arena, "null");
            } else try out.appendSlice(arena, try js.numberToString(arena, n));
        },
        .string => |s| try writeString(arena, out, s),
        .array => |items| {
            if (items.len == 0) {
                try out.appendSlice(arena, "[]");
                return true;
            }
            try out.append(arena, '[');
            for (items, 0..) |item, i| {
                if (i > 0) try out.append(arena, ',');
                try newline(arena, out, indent, depth + 1);
                if (!try write(arena, out, item, indent, depth + 1)) try out.appendSlice(arena, "null");
            }
            try newline(arena, out, indent, depth);
            try out.append(arena, ']');
        },
        .object => |o| {
            var first = true;
            try out.append(arena, '{');
            for (o.keys.items, o.vals.items) |k, val| {
                if (val == .undefined) continue;
                if (!first) try out.append(arena, ',');
                first = false;
                try newline(arena, out, indent, depth + 1);
                try writeString(arena, out, k);
                try out.append(arena, ':');
                if (indent.len > 0) try out.append(arena, ' ');
                _ = try write(arena, out, val, indent, depth + 1);
            }
            if (!first) try newline(arena, out, indent, depth);
            try out.append(arena, '}');
        },
    }
    return true;
}

fn newline(arena: Allocator, out: *std.ArrayList(u8), indent: []const u8, depth: usize) Allocator.Error!void {
    if (indent.len == 0) return;
    try out.append(arena, '\n');
    for (0..depth) |_| try out.appendSlice(arena, indent);
}

/// Well-formed JSON.stringify string quoting.
pub fn writeString(arena: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(arena, '"');
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        switch (c) {
            '"' => try out.appendSlice(arena, "\\\""),
            '\\' => try out.appendSlice(arena, "\\\\"),
            8 => try out.appendSlice(arena, "\\b"),
            12 => try out.appendSlice(arena, "\\f"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            0...7, 11, 14...31 => {
                var b: [6]u8 = undefined;
                try out.appendSlice(arena, std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch unreachable);
            },
            else => {
                if (c >= 0x80) {
                    const d = js.decodeAt(s, i);
                    if (d.cp >= 0xD800 and d.cp <= 0xDFFF and d.len == 3) {
                        var b: [6]u8 = undefined;
                        try out.appendSlice(arena, std.fmt.bufPrint(&b, "\\u{x:0>4}", .{d.cp}) catch unreachable);
                    } else try out.appendSlice(arena, s[i .. i + d.len]);
                    i += d.len;
                    continue;
                }
                try out.append(arena, c);
            },
        }
        i += 1;
    }
    try out.append(arena, '"');
}

test "json roundtrip" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const src =
        \\{"b":[1,2.5,{"x":null}],"10":true,"a":"q\"\n\u00e9\ud83d\ude00","2":-0}
    ;
    const v = try parse(a, src);
    const out = (try stringify(a, v, "")).?;
    try t.expectEqualStrings(
        \\{"2":0,"10":true,"b":[1,2.5,{"x":null}],"a":"q\"\né😀"}
    , out);
    try t.expectError(error.InvalidJson, parse(a, "{\"a\":}"));
    try t.expectError(error.InvalidJson, parse(a, "[1,]"));
    try t.expectError(error.InvalidJson, parse(a, "01"));
    const lone = try parse(a, "\"\\ud83d\"");
    try t.expectEqualStrings("\"\\ud83d\"", (try stringify(a, lone, "")).?);
    const pretty = (try stringify(a, try parse(a, "{\"a\":[1,{}],\"b\":[]}"), "  ")).?;
    try t.expectEqualStrings("{\n  \"a\": [\n    1,\n    {}\n  ],\n  \"b\": []\n}", pretty);
}
