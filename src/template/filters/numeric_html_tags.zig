//! strip_tags, remove_tags, replace_tags, remove_attr, strip_attr — the
//! regex-based HTML-ish filters of the reference, ported without a DOM.
//!
//! The reference's regexes use JavaScript classes (`\w`, `\s`, `\b`, `\d` are
//! ASCII-only except `\s`, which is the JS whitespace set). PCRE2 here runs in
//! UCP mode, so patterns spell those classes out explicitly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const js = @import("../js.zig");
const regex = @import("../regex.zig");
const parser_utils = @import("../parser_utils.zig");
const errors = @import("../errors.zig");
const filter = @import("../filter.zig");
const Value = @import("../value.zig").Value;
const datetime = @import("../datetime.zig");

const WS = datetime.ws_class;
/// JS `\b` for ASCII word characters.
const WB = "(?:(?<=[A-Za-z0-9_])(?![A-Za-z0-9_])|(?<![A-Za-z0-9_])(?=[A-Za-z0-9_]))";

fn compile(ctx: *filter.Ctx, pattern: []const u8, flags: regex.Flags) errors.Err!regex.Regex {
    return switch (try regex.compile(ctx.arena, pattern, flags)) {
        .ok => |r| r,
        .err => |m| ctx.failFmt("invalid pattern: {s}", .{m}),
    };
}

/// Remove every match of `re` from `s`.
fn removeAll(arena: Allocator, re: *regex.Regex, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    var last: usize = 0;
    while (pos <= s.len) {
        const m = re.exec(s, pos) orelse break;
        try out.appendSlice(arena, s[last..m.start()]);
        last = m.end();
        pos = if (m.end() == m.start()) m.end() + 1 else m.end();
    }
    if (last < s.len) try out.appendSlice(arena, s[last..]);
    return out.items;
}

fn replaceLiteral(arena: Allocator, s: []const u8, needle: []const u8, repl: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, s, needle) == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, needle)) |at| {
        try out.appendSlice(arena, s[i..at]);
        try out.appendSlice(arena, repl);
        i = at + needle.len;
    }
    try out.appendSlice(arena, s[i..]);
    return out.items;
}

fn nonEmptyList(arena: Allocator, list: []const []const u8) Allocator.Error![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (list) |t| if (t.len > 0) try out.append(arena, t);
    return out.items;
}

fn escapedAlternation(arena: Allocator, tags: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (tags, 0..) |t, i| {
        if (i > 0) try out.append(arena, '|');
        try out.appendSlice(arena, try regex.escape(arena, t));
    }
    return out.items;
}

// ---- strip_tags ----

fn appendCodeUnit(arena: Allocator, out: *std.ArrayList(u8), unit: u16) Allocator.Error!void {
    // A low surrogate right after a high one forms one code point, as in UTF-16.
    if (unit >= 0xDC00 and unit <= 0xDFFF and out.items.len >= 3) {
        const n = out.items.len;
        const b = out.items[n - 3 ..];
        if (b[0] == 0xED and b[1] >= 0xA0 and b[1] <= 0xAF) {
            const hi: u32 = 0xD000 | (@as(u32, b[1] & 0x3F) << 6) | (b[2] & 0x3F);
            const cp: u32 = 0x10000 + ((hi - 0xD800) << 10) + (unit - 0xDC00);
            out.items.len = n - 3;
            return js.appendCodePoint(arena, out, @intCast(cp));
        }
    }
    try js.appendCodePoint(arena, out, unit);
}

/// `&#(\d+);` / `&#x([0-9A-Fa-f]+);` → `String.fromCharCode(n)` (n taken modulo 2^16).
fn numericEntities(arena: Allocator, s: []const u8, hex: bool) Allocator.Error![]const u8 {
    if (std.mem.indexOf(u8, s, "&#") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&' and i + 2 < s.len and s[i + 1] == '#') {
            var j = i + 2;
            if (hex) {
                if (s[j] != 'x') {
                    try out.append(arena, s[i]);
                    i += 1;
                    continue;
                }
                j += 1;
            }
            const ds = j;
            while (j < s.len and (if (hex) std.ascii.isHex(s[j]) else std.ascii.isDigit(s[j]))) j += 1;
            if (j > ds and j < s.len and s[j] == ';') {
                // value modulo 65536, computed exactly on the digit string
                var v: u32 = 0;
                const base: u32 = if (hex) 16 else 10;
                for (s[ds..j]) |c| {
                    const d: u32 = std.fmt.charToDigit(c, 16) catch 0;
                    v = (v * base + d) % 65536;
                }
                // JS Number(dec) loses precision beyond 2^53; only matters for absurd inputs.
                try appendCodeUnit(arena, &out, @intCast(v));
                i = j + 1;
                continue;
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

pub fn strip_tags(ctx: *filter.Ctx, html: []const u8, keep: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    const keep_list = try nonEmptyList(arena, try parser_utils.normalizeParamList(arena, keep orelse ""));
    var result: []const u8 = undefined;
    if (keep_list.len == 0) {
        var re = try compile(ctx, "<\\/?[^>]+(?:>|\\z)", .{});
        defer re.deinit();
        result = try removeAll(arena, &re, html);
    } else {
        const pat = try std.fmt.allocPrint(arena, "<(?!\\/?(?:{s}){s})[^>]+>", .{ try escapedAlternation(arena, keep_list), WB });
        var re = try compile(ctx, pat, .{ .ignore_case = true });
        defer re.deinit();
        result = try removeAll(arena, &re, html);
    }
    const pairs = [_][2][]const u8{
        .{ "&nbsp;", " " },          .{ "&amp;", "&" },   .{ "&lt;", "<" },           .{ "&gt;", ">" },
        .{ "&quot;", "\"" },         .{ "&#39;", "'" },   .{ "&ldquo;", "\"" },       .{ "&rdquo;", "\"" },
        .{ "&lsquo;", "'" },         .{ "&rsquo;", "'" }, .{ "&mdash;", "\u{2014}" }, .{ "&ndash;", "\u{2013}" },
        .{ "&hellip;", "\u{2026}" },
    };
    for (pairs) |p| result = try replaceLiteral(arena, result, p[0], p[1]);
    result = try numericEntities(arena, result, false);
    result = try numericEntities(arena, result, true);
    // \n{3,} -> \n\n
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < result.len) {
        if (result[i] == '\n') {
            var j = i;
            while (j < result.len and result[j] == '\n') j += 1;
            try out.appendSlice(arena, if (j - i >= 3) "\n\n" else result[i..j]);
            i = j;
        } else {
            try out.append(arena, result[i]);
            i += 1;
        }
    }
    return .{ .string = js.trim(out.items) };
}

// ---- remove_tags ----

pub fn remove_tags(ctx: *filter.Ctx, html: []const u8, tags: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    const p = tags orelse return .{ .string = html };
    if (p.len == 0) return .{ .string = html };
    const list = try nonEmptyList(arena, try parser_utils.normalizeParamList(arena, p));
    if (list.len == 0) return .{ .string = html };
    const pat = try std.fmt.allocPrint(arena, "<\\/?(?:{s}){s}[^>]*>", .{ try escapedAlternation(arena, list), WB });
    var re = try compile(ctx, pat, .{ .ignore_case = true });
    defer re.deinit();
    return .{ .string = try removeAll(arena, &re, html) };
}

// ---- replace_tags ----

/// `value.replace(/\\(.)/g, '$1')` — `.` excludes line terminators.
fn unescapeDot(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len) {
            const d = js.decodeAt(s, i + 1);
            if (d.cp != '\n' and d.cp != '\r' and d.cp != 0x2028 and d.cp != 0x2029) {
                try out.appendSlice(arena, s[i + 1 .. i + 1 + d.len]);
                i += 1 + d.len;
                continue;
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    return out.items;
}

fn cleanTag(arena: Allocator, v: []const u8) Allocator.Error![]const u8 {
    return unescapeDot(arena, parser_utils.unquoteParamToken(v));
}

/// `/^[a-z][\w:-]*$/i` over ASCII.
fn isTagName(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == ':' or c == '-')) return false;
    }
    return true;
}

pub fn replace_tags(ctx: *filter.Ctx, html: []const u8, params: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    const tokens = try nonEmptyList(arena, try parser_utils.splitParamList(arena, params orelse ""));
    const Pair = struct { source: []const u8, target: []const u8 };
    var transforms: std.ArrayList(Pair) = .empty;
    for (tokens) |tok| {
        const pair = parser_utils.splitParamPair(tok);
        try transforms.append(arena, .{
            .source = try cleanTag(arena, pair[0]),
            .target = if (pair[1]) |t| try cleanTag(arena, t) else "",
        });
    }
    for (transforms.items) |t| {
        if (!isTagName(t.source) or (t.target.len != 0 and !isTagName(t.target)))
            return ctx.raise(.INVALID_FILTER_ARGUMENTS, "replace_tags requires tag names");
    }
    var result = html;
    for (transforms.items) |t| {
        result = try replaceTag(arena, result, t.source, t.target);
    }
    return .{ .string = result };
}

fn replaceTag(arena: Allocator, s: []const u8, source: []const u8, target: []const u8) Allocator.Error![]const u8 {
    // Opening tags: `<source(\s+[^>]*?)?>`
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '<' and std.mem.startsWith(u8, s[i + 1 ..], source)) {
            var j = i + 1 + source.len;
            var attrs_end: ?usize = null;
            if (j < s.len and s[j] == '>') {
                attrs_end = j;
            } else {
                const ws_start = j;
                while (j < s.len) {
                    const d = js.decodeAt(s, j);
                    if (!js.isJsSpace(d.cp)) break;
                    j += d.len;
                }
                if (j > ws_start) {
                    if (std.mem.indexOfScalarPos(u8, s, j, '>')) |gt| attrs_end = gt;
                }
            }
            if (attrs_end) |ae| {
                if (target.len != 0) {
                    try out.append(arena, '<');
                    try out.appendSlice(arena, target);
                    try out.appendSlice(arena, s[i + 1 + source.len .. ae]);
                    try out.append(arena, '>');
                }
                i = ae + 1;
                continue;
            }
        }
        try out.append(arena, s[i]);
        i += 1;
    }
    const opened = out.items;
    // Closing tags: `</source>`
    const closing = try std.fmt.allocPrint(arena, "</{s}>", .{source});
    const repl = if (target.len != 0) try std.fmt.allocPrint(arena, "</{s}>", .{target}) else "";
    return replaceLiteral(arena, opened, closing, repl);
}

// ---- remove_attr / strip_attr ----

const tag_open_pattern = "<([A-Za-z0-9_]+)[" ++ WS ++ "]+([^>]*?)>";

const attr_pattern = "([a-zA-Z0-9_:-]+(?:[" ++ WS ++ "]*=[" ++ WS ++ "]*(?:\"(?:[^\"\\\\]|\\\\[^\\n\\r\\x{2028}\\x{2029}])*\"|'(?:[^'\\\\]|\\\\[^\\n\\r\\x{2028}\\x{2029}])*'|[^'\"" ++ WS ++ ">]+))?)|([" ++ WS ++ "]*\\/?[" ++ WS ++ "]*\\z)";

fn asciiLower(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

pub fn remove_attr(ctx: *filter.Ctx, html: []const u8, attrs: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    const p = attrs orelse return .{ .string = html };
    if (p.len == 0) return .{ .string = html };
    const raw = try parser_utils.normalizeParamList(arena, p);
    var list: std.ArrayList([]const u8) = .empty;
    for (raw) |a| {
        const l = try asciiLower(arena, a);
        if (l.len > 0) try list.append(arena, l);
    }
    if (list.items.len == 0) return .{ .string = html };

    var outer = try compile(ctx, tag_open_pattern, .{});
    defer outer.deinit();
    var inner = try compile(ctx, attr_pattern, .{});
    defer inner.deinit();

    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    var last: usize = 0;
    while (pos <= html.len) {
        const m = outer.exec(html, pos) orelse break;
        const tag = m.group(1).?;
        const attr_str = m.group(2).?;
        try out.appendSlice(arena, html[last..m.start()]);

        var keep: std.ArrayList([]const u8) = .empty;
        var ip: usize = 0;
        while (ip <= attr_str.len) {
            const im = inner.exec(attr_str, ip) orelse break;
            const full = im.whole();
            if (im.group(1)) |part| {
                if (part.len > 0) {
                    var n: usize = 0;
                    while (n < part.len and (std.ascii.isAlphanumeric(part[n]) or part[n] == '_' or part[n] == ':' or part[n] == '-')) n += 1;
                    const name = try asciiLower(arena, part[0..n]);
                    var remove = false;
                    for (list.items) |r| if (std.mem.eql(u8, r, name)) {
                        remove = true;
                        break;
                    };
                    if (!remove) try keep.append(arena, part);
                }
            } else if (im.group(2)) |slash| {
                _ = slash;
                if (full.len > 0 and std.mem.indexOfScalar(u8, full, '/') != null) try keep.append(arena, js.trim(full));
            }
            if (im.end() == im.start()) {
                if (im.start() >= attr_str.len) break;
                ip = im.start() + js.decodeAt(attr_str, im.start()).len;
            } else ip = im.end();
        }
        const joined = try std.mem.join(arena, " ", keep.items);
        const cleaned = js.trim(joined);
        try out.append(arena, '<');
        try out.appendSlice(arena, tag);
        if (cleaned.len > 0) {
            try out.append(arena, ' ');
            try out.appendSlice(arena, cleaned);
        }
        try out.append(arena, '>');
        last = m.end();
        pos = if (m.end() == m.start()) m.end() + 1 else m.end();
    }
    if (last < html.len) try out.appendSlice(arena, html[last..]);
    return .{ .string = out.items };
}

pub fn strip_attr(ctx: *filter.Ctx, html: []const u8, keep_attrs: ?[]const u8) errors.Err!Value {
    const arena = ctx.arena;
    const list = try nonEmptyList(arena, try parser_utils.normalizeParamList(arena, keep_attrs orelse ""));

    var outer = try compile(ctx, "<([A-Za-z0-9_]+)[" ++ WS ++ "]+(?:[^>]*?)>", .{});
    defer outer.deinit();
    const res = try arena.alloc(regex.Regex, list.len);
    var made: usize = 0;
    defer for (res[0..made]) |*r| r.deinit();
    for (list) |a| {
        const pat = try std.mem.concat(arena, u8, &.{ "[" ++ WS ++ "]", try regex.escape(arena, a), "[" ++ WS ++ "]*=[" ++ WS ++ "]*(\"[^\"]*\"|'[^']*')" });
        res[made] = try compile(ctx, pat, .{ .ignore_case = true });
        made += 1;
    }

    var out: std.ArrayList(u8) = .empty;
    var pos: usize = 0;
    var last: usize = 0;
    while (pos <= html.len) {
        const m = outer.exec(html, pos) orelse break;
        const tag = m.group(1).?;
        const whole = m.whole();
        try out.appendSlice(arena, html[last..m.start()]);
        try out.append(arena, '<');
        try out.appendSlice(arena, tag);
        if (list.len > 0) {
            var kept: std.ArrayList(u8) = .empty;
            for (res[0..made]) |*r| {
                if (r.exec(whole, 0)) |am| {
                    const t = js.trim(am.whole());
                    if (t.len > 0) {
                        if (kept.items.len > 0) try kept.append(arena, ' ');
                        try kept.appendSlice(arena, t);
                    }
                }
            }
            if (kept.items.len > 0) {
                try out.append(arena, ' ');
                try out.appendSlice(arena, kept.items);
            }
        }
        try out.append(arena, '>');
        last = m.end();
        pos = m.end();
    }
    if (last < html.len) try out.appendSlice(arena, html[last..]);
    return .{ .string = out.items };
}
