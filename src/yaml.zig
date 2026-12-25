//! The YAML subset zmd reads (document configuration and frontmatter):
//!
//!   key: plain or "quoted" or 'quoted' scalar     # comments
//!                      ("…": \" \\ \n \t \xNN \uNNNN … ; '…': '' is a quote)
//!   key: >             folded block  (lines joined with spaces)
//!   key: |             literal block (lines kept)
//!   key:               nested block map or block list (indented)
//!   - item             block list items: scalars, flow lists, flow maps
//!   [a, "b", [c, d]]   flow lists, nestable
//!   { k: v, k2: v2 }   flow maps
//!
//! Anything else is an error with a line number. Values are strings, lists
//! and maps; maps keep their keys in order. All memory comes from the arena
//! passed in.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = union(enum) {
    str: []const u8,
    list: []const Value,
    map: []const Pair,

    pub const Pair = struct { key: []const u8, value: Value };

    pub fn get(v: Value, key: []const u8) ?Value {
        if (v != .map) return null;
        // Last wins, so merged maps (page over series) can just be appended.
        var i = v.map.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, v.map[i].key, key)) return v.map[i].value;
        }
        return null;
    }

    pub fn getStr(v: Value, key: []const u8) ?[]const u8 {
        const x = v.get(key) orelse return null;
        return if (x == .str) x.str else null;
    }

    pub fn items(v: ?Value) []const Value {
        const x = v orelse return &.{};
        return if (x == .list) x.list else &.{};
    }

    /// `over`'s keys replace `base`'s (shallow).
    pub fn merge(arena: Allocator, base: Value, over: Value) !Value {
        if (base != .map) return over;
        if (over != .map) return base;
        // A key in `over` replaces the same key in `base`, in base's position.
        var out: std.ArrayList(Pair) = .empty;
        try out.appendSlice(arena, base.map);
        outer: for (over.map) |p| {
            for (out.items) |*q| if (std.mem.eql(u8, q.key, p.key)) {
                q.value = p.value;
                continue :outer;
            };
            try out.append(arena, p);
        }
        return .{ .map = out.items };
    }
};

pub const Error = error{ YamlSyntax, OutOfMemory };

/// Append `v` as JSON. Parsed values nest at most `max_depth` deep.
pub fn writeJson(a: Allocator, out: *std.ArrayList(u8), v: Value) Allocator.Error!void {
    switch (v) {
        .str => |s| try jsonString(a, out, s),
        .list => |l| {
            try out.append(a, '[');
            for (l, 0..) |x, k| {
                if (k > 0) try out.append(a, ',');
                try writeJson(a, out, x);
            }
            try out.append(a, ']');
        },
        .map => |m| {
            try out.append(a, '{');
            for (m, 0..) |p, k| {
                if (k > 0) try out.append(a, ',');
                try jsonString(a, out, p.key);
                try out.append(a, ':');
                try writeJson(a, out, p.value);
            }
            try out.append(a, '}');
        },
    }
}

/// Scalars that look like JSON numbers/booleans/null are written bare, so
/// `{nodes: 3, on: true}` arrives typed in a widget.
fn jsonString(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false") or std.mem.eql(u8, s, "null") or isNumber(s)) {
        return out.appendSlice(a, s);
    }
    try out.append(a, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        '<' => try out.appendSlice(a, "\\u003c"), // safe inside <script>
        0...8, 11, 12, 14...0x1f => try out.print(a, "\\u{x:0>4}", .{c}),
        else => try out.append(a, c),
    };
    try out.append(a, '"');
}

fn isNumber(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    _ = std.fmt.parseFloat(f64, s) catch return false;
    // JSON numbers: no leading +, no leading zeros, no "inf"/"nan", no trailing dot.
    const body = if (s[0] == '-') s[1..] else s;
    if (body.len == 0 or !std.ascii.isDigit(body[0]) or !std.ascii.isDigit(body[body.len - 1])) return false;
    if (body.len > 1 and body[0] == '0' and body[1] != '.') return false;
    for (body) |c| if (!(std.ascii.isDigit(c) or c == '.' or c == 'e' or c == 'E' or c == '-' or c == '+')) return false;
    return true;
}

pub const Diagnostic = struct { line: usize = 0, msg: []const u8 = "" };

const Line = struct { indent: usize, text: []const u8, no: usize };

pub fn parse(arena: Allocator, src: []const u8, diag: *Diagnostic) Error!Value {
    var lines: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    var no: usize = 0;
    while (it.next()) |raw| {
        no += 1;
        const l = std.mem.trimEnd(u8, raw, " \t\r");
        var ind: usize = 0;
        while (ind < l.len and l[ind] == ' ') ind += 1;
        try lines.append(arena, .{ .indent = ind, .text = l[ind..], .no = no });
    }
    var p: Parser = .{ .arena = arena, .lines = lines.items, .diag = diag };
    p.skipBlank();
    if (p.i >= p.lines.len) return .{ .map = &.{} };
    return p.block(p.lines[p.i].indent);
}

/// Deepest nesting of block and flow collections. Frontmatter comes from the
/// document, so recursion must stay bounded.
pub const max_depth = 128;

const Parser = struct {
    arena: Allocator,
    lines: []Line,
    i: usize = 0,
    diag: *Diagnostic,
    depth: usize = 0,

    fn enter(p: *Parser) Error!void {
        if (p.depth == max_depth) return p.fail("nested too deeply");
        p.depth += 1;
    }

    fn fail(p: *Parser, msg: []const u8) Error {
        p.diag.* = .{ .line = if (p.i < p.lines.len) p.lines[p.i].no else 0, .msg = msg };
        return error.YamlSyntax;
    }

    fn isBlank(l: Line) bool {
        return l.text.len == 0 or l.text[0] == '#';
    }

    fn skipBlank(p: *Parser) void {
        while (p.i < p.lines.len and isBlank(p.lines[p.i])) p.i += 1;
    }

    /// A block map or list whose lines are indented exactly `ind`.
    fn block(p: *Parser, ind: usize) Error!Value {
        try p.enter();
        defer p.depth -= 1;
        p.skipBlank();
        if (p.i >= p.lines.len) return .{ .str = "" };
        if (std.mem.startsWith(u8, p.lines[p.i].text, "- ") or std.mem.eql(u8, p.lines[p.i].text, "-")) return p.blockList(ind);
        return p.blockMap(ind);
    }

    fn blockList(p: *Parser, ind: usize) Error!Value {
        var out: std.ArrayList(Value) = .empty;
        while (true) {
            p.skipBlank();
            if (p.i >= p.lines.len) break;
            const l = p.lines[p.i];
            if (l.indent < ind) break;
            if (l.indent > ind) return p.fail("unexpected indentation in list");
            if (!(std.mem.startsWith(u8, l.text, "- ") or std.mem.eql(u8, l.text, "-"))) break;
            const rest = std.mem.trim(u8, l.text[1..], " ");
            // `- key: value` starts a map item; its other keys are indented
            // to line up with `key`. Re-read this line as the map's first.
            if (rest.len > 0 and std.mem.indexOfScalar(u8, "[{\"'", rest[0]) == null and keyColon(rest) != null) {
                p.lines[p.i] = .{ .indent = l.indent + (l.text.len - rest.len), .text = rest, .no = l.no };
                try p.enter();
                defer p.depth -= 1;
                try out.append(p.arena, try p.blockMap(p.lines[p.i].indent));
                continue;
            }
            p.i += 1;
            if (rest.len == 0) {
                p.skipBlank();
                if (p.i < p.lines.len and p.lines[p.i].indent > ind) {
                    try out.append(p.arena, try p.block(p.lines[p.i].indent));
                } else try out.append(p.arena, .{ .str = "" });
            } else try out.append(p.arena, try p.inlineValue(rest));
        }
        return .{ .list = out.items };
    }

    fn blockMap(p: *Parser, ind: usize) Error!Value {
        var out: std.ArrayList(Value.Pair) = .empty;
        while (true) {
            p.skipBlank();
            if (p.i >= p.lines.len) break;
            const l = p.lines[p.i];
            if (l.indent < ind) break;
            if (l.indent > ind) return p.fail("unexpected indentation");
            const colon = keyColon(l.text) orelse return p.fail("expected `key: value`");
            const key = try unquote(p.arena, std.mem.trim(u8, l.text[0..colon], " "));
            const rest = stripComment(std.mem.trim(u8, l.text[colon + 1 ..], " "));
            p.i += 1;
            var value: Value = undefined;
            if (rest.len == 0) {
                p.skipBlank();
                if (p.i < p.lines.len and (p.lines[p.i].indent > ind or
                    (p.lines[p.i].indent == ind and std.mem.startsWith(u8, p.lines[p.i].text, "- "))))
                {
                    value = try p.block(p.lines[p.i].indent);
                } else value = .{ .str = "" };
            } else if (rest[0] == '>' or rest[0] == '|') {
                value = .{ .str = try p.blockScalar(ind, rest[0] == '>') };
            } else value = try p.inlineValue(rest);
            try out.append(p.arena, .{ .key = key, .value = value });
        }
        return .{ .map = out.items };
    }

    /// Lines indented deeper than `ind`, folded or literal.
    fn blockScalar(p: *Parser, ind: usize, folded: bool) Error![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        var body_ind: ?usize = null;
        while (p.i < p.lines.len) {
            const l = p.lines[p.i];
            if (l.text.len > 0 and l.indent <= ind) break;
            p.i += 1;
            if (l.text.len == 0) {
                try buf.append(p.arena, '\n');
                continue;
            }
            const bi = body_ind orelse blk: {
                body_ind = l.indent;
                break :blk l.indent;
            };
            if (buf.items.len > 0 and buf.items[buf.items.len - 1] != '\n') try buf.append(p.arena, if (folded) ' ' else '\n');
            try buf.appendNTimes(p.arena, ' ', l.indent -| bi);
            try buf.appendSlice(p.arena, l.text);
        }
        return std.mem.trim(u8, buf.items, "\n");
    }

    fn inlineValue(p: *Parser, s_in: []const u8) Error!Value {
        const s = stripComment(s_in);
        if (s.len > 0 and (s[0] == '[' or s[0] == '{')) {
            var f: Flow = .{ .p = p, .s = s };
            const v = try f.value();
            f.ws();
            if (f.i != s.len) return p.fail("trailing characters after flow value");
            return v;
        }
        return .{ .str = try unquote(p.arena, s) };
    }
};

/// Flow collections: `[a, b]`, `{k: v}`, nested.
const Flow = struct {
    p: *Parser,
    s: []const u8,
    i: usize = 0,

    fn ws(f: *Flow) void {
        while (f.i < f.s.len and f.s[f.i] == ' ') f.i += 1;
    }

    fn value(f: *Flow) Error!Value {
        try f.p.enter();
        defer f.p.depth -= 1;
        f.ws();
        if (f.i >= f.s.len) return f.p.fail("unexpected end of flow value");
        switch (f.s[f.i]) {
            '[' => {
                f.i += 1;
                var out: std.ArrayList(Value) = .empty;
                f.ws();
                if (f.i < f.s.len and f.s[f.i] == ']') {
                    f.i += 1;
                    return .{ .list = out.items };
                }
                while (true) {
                    try out.append(f.p.arena, try f.value());
                    f.ws();
                    if (f.i >= f.s.len) return f.p.fail("unclosed `[`");
                    if (f.s[f.i] == ',') {
                        f.i += 1;
                        continue;
                    }
                    if (f.s[f.i] == ']') {
                        f.i += 1;
                        return .{ .list = out.items };
                    }
                    return f.p.fail("expected `,` or `]`");
                }
            },
            '{' => {
                f.i += 1;
                var out: std.ArrayList(Value.Pair) = .empty;
                while (true) {
                    f.ws();
                    if (f.i < f.s.len and f.s[f.i] == '}') {
                        f.i += 1;
                        return .{ .map = out.items };
                    }
                    const k = try f.scalar(":");
                    f.ws();
                    if (f.i >= f.s.len or f.s[f.i] != ':') return f.p.fail("expected `:` in flow map");
                    f.i += 1;
                    const v = try f.value();
                    try out.append(f.p.arena, .{ .key = k, .value = v });
                    f.ws();
                    if (f.i < f.s.len and f.s[f.i] == ',') f.i += 1;
                }
            },
            else => return .{ .str = try f.scalar(",]}") },
        }
    }

    /// A quoted scalar, or a plain one ending at any of `stops`.
    fn scalar(f: *Flow, stops: []const u8) Error![]const u8 {
        f.ws();
        if (f.i < f.s.len and (f.s[f.i] == '"' or f.s[f.i] == '\'')) {
            const q = f.s[f.i];
            const e = closingQuote(f.s, f.i) orelse return f.p.fail("unclosed quote");
            const out = try unescape(f.p.arena, f.s[f.i + 1 .. e], q);
            f.i = e + 1;
            return out;
        }
        const st = f.i;
        while (f.i < f.s.len and std.mem.indexOfScalar(u8, stops, f.s[f.i]) == null) f.i += 1;
        return std.mem.trim(u8, f.s[st..f.i], " ");
    }
};

/// Offset of the `:` that ends a mapping key (followed by space or EOL).
fn keyColon(s: []const u8) ?usize {
    var i: usize = 0;
    if (s.len > 0 and (s[0] == '"' or s[0] == '\'')) {
        i = (closingQuote(s, 0) orelse return null) + 1;
    }
    while (i < s.len) : (i += 1) {
        if (s[i] == ':' and (i + 1 == s.len or s[i + 1] == ' ')) return i;
    }
    return null;
}

/// Drop a ` # comment` outside quotes and flow brackets' strings.
fn stripComment(s: []const u8) []const u8 {
    var q: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (q != 0) {
            if (q == '"' and c == '\\') {
                i += 1; // an escaped character can't close the string
            } else if (c == q) q = 0;
        } else if (c == '"' or c == '\'') {
            if (i == 0 or s[i - 1] == ' ' or s[i - 1] == '[' or s[i - 1] == '{' or s[i - 1] == ',') q = c;
        } else if (c == '#' and (i == 0 or s[i - 1] == ' ')) return std.mem.trimEnd(u8, s[0..i], " ");
    }
    return s;
}

/// A whole quoted scalar's value; anything else as it is.
fn unquote(a: Allocator, s: []const u8) Error![]const u8 {
    if (s.len >= 2 and (s[0] == '"' or s[0] == '\'') and closingQuote(s, 0) == s.len - 1) return unescape(a, s[1 .. s.len - 1], s[0]);
    return s;
}

/// The index of the quote closing the quoted scalar that opens at `s[start]`:
/// in "…" a backslash escapes the next character; in '…' `''` is a quote.
fn closingQuote(s: []const u8, start: usize) ?usize {
    const q = s[start];
    var i = start + 1;
    while (i < s.len) : (i += 1) {
        if (q == '"' and s[i] == '\\') {
            i += 1;
        } else if (s[i] == q) {
            if (q == '\'' and i + 1 < s.len and s[i + 1] == '\'') {
                i += 1;
            } else return i;
        }
    }
    return null;
}

/// The value of a quoted scalar's body (between its quotes). In '…' a
/// doubled quote is one quote. In "…" YAML's escapes are resolved; an
/// escape YAML doesn't define is kept as written (a backslash and the
/// character), so "\$" stays `\$` for the Markdown it is passed to.
fn unescape(a: Allocator, body: []const u8, q: u8) Error![]const u8 {
    if (q == '\'') {
        if (std.mem.indexOf(u8, body, "''") == null) return body;
        return std.mem.replaceOwned(u8, a, body, "''", "'");
    }
    if (std.mem.indexOfScalar(u8, body, '\\') == null) return body;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, body.len);
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        const c = body[i];
        if (c != '\\' or i + 1 == body.len) {
            try out.append(a, c);
            continue;
        }
        i += 1;
        const e = body[i];
        switch (e) {
            '\\', '"', '/' => try out.append(a, e),
            ' ' => try out.append(a, ' '),
            'n' => try out.append(a, '\n'),
            't', '\t' => try out.append(a, '\t'),
            'r' => try out.append(a, '\r'),
            '0' => try out.append(a, 0),
            'a' => try out.append(a, 0x07),
            'b' => try out.append(a, 0x08),
            'e' => try out.append(a, 0x1b),
            'f' => try out.append(a, 0x0c),
            'v' => try out.append(a, 0x0b),
            'N' => try out.appendSlice(a, "\u{85}"),
            '_' => try out.appendSlice(a, "\u{a0}"),
            'L' => try out.appendSlice(a, "\u{2028}"),
            'P' => try out.appendSlice(a, "\u{2029}"),
            'x', 'u', 'U' => {
                const n: usize = switch (e) {
                    'x' => 2,
                    'u' => 4,
                    else => 8,
                };
                const cp = if (i + 1 + n <= body.len and allHex(body[i + 1 .. i + 1 + n]))
                    std.fmt.parseInt(u21, body[i + 1 .. i + 1 + n], 16) catch null
                else
                    null;
                var buf: [4]u8 = undefined;
                const len = if (cp) |v| std.unicode.utf8Encode(v, &buf) catch null else null;
                if (len) |l| {
                    try out.appendSlice(a, buf[0..l]);
                    i += n;
                } else {
                    try out.append(a, '\\');
                    try out.append(a, e);
                }
            },
            else => {
                try out.append(a, '\\');
                try out.append(a, e);
            },
        }
    }
    return out.items;
}

test "list of block maps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const v = try parse(arena.allocator(), "refs:\n  - id: a\n    title: T\n    author: [X, Y]\n  - id: b\n  - plain\n", &diag);
    const items = Value.items(v.get("refs"));
    try std.testing.expectEqual(@as(usize, 3), items.len);
    try std.testing.expectEqualStrings("T", items[0].getStr("title").?);
    try std.testing.expectEqual(@as(usize, 2), Value.items(items[0].get("author")).len);
    try std.testing.expectEqualStrings("b", items[1].getStr("id").?);
    try std.testing.expectEqualStrings("plain", items[2].str);
}

test "yaml to json" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{};
    const v = try parse(a, "n: 3\nok: true\nname: a \"b\"\nlist: [1, x, 007]\n", &d);
    var out: std.ArrayList(u8) = .empty;
    try writeJson(a, &out, v);
    try std.testing.expectEqualStrings("{\"n\":3,\"ok\":true,\"name\":\"a \\\"b\\\"\",\"list\":[1,\"x\",\"007\"]}", out.items);
}

test "yaml subset" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{};
    const v = try parse(a,
        \\theme: paper   # comment
        \\kicker: rip · technical note
        \\breadcrumb:
        \\  - [Home, ../]
        \\  - [Rune, "../#rune"]
        \\pages:
        \\  - { slug: a, title: The A, group: Overview }
        \\numbering:
        \\  sections: "01"
        \\subtitle: >
        \\  How an export
        \\  becomes documents.
        \\tiles:
        \\  - [Procedures, "3,879", 1955 to 2026]
    , &d);
    try std.testing.expectEqualStrings("paper", v.getStr("theme").?);
    try std.testing.expectEqualStrings("../#rune", Value.items(v.get("breadcrumb"))[1].list[1].str);
    try std.testing.expectEqualStrings("Overview", Value.items(v.get("pages"))[0].getStr("group").?);
    try std.testing.expectEqualStrings("01", v.get("numbering").?.getStr("sections").?);
    try std.testing.expectEqualStrings("How an export becomes documents.", v.getStr("subtitle").?);
    try std.testing.expectEqualStrings("3,879", Value.items(v.get("tiles"))[0].list[1].str);
}

test "quoted scalars: escapes in double quotes, doubled single quotes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{};
    const v = try parse(a,
        \\cost: "\\$0.32"
        \\said: "a \"b\" c"   # comment
        \\lines: "one\ntwo\tx"
        \\uni: "caf\u00e9 \x41 \U0001F600"
        \\keep: "\$ and \q"
        \\single: 'it''s \n raw'
        \\"quoted \" key": yes
        \\tiles:
        \\  - ["Cost", "\\$0.32", 'o''k', "x, \"y\""]
    , &d);
    try std.testing.expectEqualStrings("\\$0.32", v.getStr("cost").?);
    try std.testing.expectEqualStrings("a \"b\" c", v.getStr("said").?);
    try std.testing.expectEqualStrings("one\ntwo\tx", v.getStr("lines").?);
    try std.testing.expectEqualStrings("caf\u{e9} A \u{1F600}", v.getStr("uni").?);
    try std.testing.expectEqualStrings("\\$ and \\q", v.getStr("keep").?);
    try std.testing.expectEqualStrings("it's \\n raw", v.getStr("single").?);
    try std.testing.expectEqualStrings("yes", v.getStr("quoted \" key").?);
    const t = Value.items(v.get("tiles"))[0].list;
    try std.testing.expectEqualStrings("\\$0.32", t[1].str);
    try std.testing.expectEqualStrings("o'k", t[2].str);
    try std.testing.expectEqualStrings("x, \"y\"", t[3].str);
}

/// parseInt also takes a sign and `_` separators; an escape is hex digits only.
fn allHex(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

test "yaml nesting is bounded" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{};
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendSlice(a, "k: ");
    try deep.appendNTimes(a, '[', 100_000);
    try std.testing.expectError(error.YamlSyntax, parse(a, deep.items, &d));
    var ok: std.ArrayList(u8) = .empty;
    try ok.appendSlice(a, "k: ");
    try ok.appendNTimes(a, '[', 100);
    try ok.appendNTimes(a, ']', 100);
    _ = try parse(a, ok.items, &d);
}

test "yaml escapes take hex digits only" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var d: Diagnostic = .{};
    const v = try parse(a, "a: \"\\x41\"\nb: \"\\x+4\"\nc: \"\\u0_41\"\n", &d);
    try std.testing.expectEqualStrings("A", v.getStr("a").?);
    try std.testing.expectEqualStrings("\\x+4", v.getStr("b").?);
    try std.testing.expectEqualStrings("\\u0_41", v.getStr("c").?);
}
