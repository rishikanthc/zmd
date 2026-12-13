//! HTML → XHTML (the XML serialization), for formats that must parse their
//! pages as XML (EPUB). The exporter's own HTML is nearly XML already; raw
//! HTML written in a document may not be. This makes either well-formed
//! where it can without a full HTML parser:
//!   - void elements (`<br>`, `<img …>`, `<hr>`, …) are self-closed;
//!   - attribute values are quoted, a bare attribute gets its own name
//!     (`checked` → `checked="checked"`), duplicates are dropped;
//!   - named entities XML lacks become numeric, a stray `&` or `<` is escaped;
//!   - `<script>` is dropped (reading systems don't run them), comments kept;
//!   - an element closed out of order closes the ones opened inside it, a
//!     close tag with no open element is dropped, and whatever is still open
//!     at the end is closed.
//! Inside `<svg>` and `<math>` names keep their case.

const std = @import("std");
const Allocator = std.mem.Allocator;

const void_elements = [_][]const u8{ "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr" };

pub fn fromHtml(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var open: std.ArrayList([]const u8) = .empty; // the elements open, innermost last
    var k: usize = 0;
    while (k < s.len) {
        const c = s[k];
        if (c == '&') {
            k = try entity(a, &out, s, k);
            continue;
        }
        if (c != '<') {
            switch (c) {
                '>' => try out.appendSlice(a, "&gt;"),
                // Control characters XML 1.0 doesn't allow.
                0...8, 11, 12, 14...31 => {},
                else => try out.append(a, c),
            }
            k += 1;
            continue;
        }
        if (std.mem.startsWith(u8, s[k..], "<!--")) {
            const end = if (std.mem.indexOfPos(u8, s, k + 4, "-->")) |e| e + 3 else s.len;
            try out.appendSlice(a, s[k..end]);
            k = end;
            continue;
        }
        if (std.mem.startsWith(u8, s[k..], "<![CDATA[")) {
            const end = if (std.mem.indexOfPos(u8, s, k, "]]>")) |e| e + 3 else s.len;
            try out.appendSlice(a, s[k..end]);
            k = end;
            continue;
        }
        if (k + 1 < s.len and (s[k + 1] == '!' or s[k + 1] == '?')) { // a doctype or declaration: dropped
            k = if (std.mem.indexOfScalarPos(u8, s, k, '>')) |e| e + 1 else s.len;
            continue;
        }
        const closing = k + 1 < s.len and s[k + 1] == '/';
        const name_at = k + 1 + @intFromBool(closing);
        if (name_at >= s.len or !std.ascii.isAlphabetic(s[name_at])) {
            try out.appendSlice(a, "&lt;");
            k += 1;
            continue;
        }
        var e = name_at;
        while (e < s.len and (std.ascii.isAlphanumeric(s[e]) or s[e] == '-' or s[e] == ':' or s[e] == '_')) e += 1;
        const foreign = inForeign(open.items) or std.ascii.eqlIgnoreCase(s[name_at..e], "svg") or std.ascii.eqlIgnoreCase(s[name_at..e], "math");
        const name = if (foreign) s[name_at..e] else try std.ascii.allocLowerString(a, s[name_at..e]);

        if (closing) {
            k = if (std.mem.indexOfScalarPos(u8, s, e, '>')) |g| g + 1 else s.len;
            if (isVoid(name)) continue;
            // close up to the matching element; none open → drop the stray close tag
            var depth = open.items.len;
            while (depth > 0) : (depth -= 1) if (std.ascii.eqlIgnoreCase(open.items[depth - 1], name)) break;
            if (depth == 0) continue;
            while (open.items.len >= depth) {
                const top = open.pop().?;
                try out.print(a, "</{s}>", .{top});
            }
            continue;
        }

        if (std.mem.eql(u8, name, "script")) {
            const end = std.mem.indexOfPos(u8, s, e, "</script>") orelse std.mem.indexOfPos(u8, s, e, "</SCRIPT>");
            k = if (end) |x| x + 9 else s.len;
            continue;
        }

        try out.append(a, '<');
        try out.appendSlice(a, name);
        var seen: std.ArrayList([]const u8) = .empty;
        var self_closed = false;
        k = e;
        while (k < s.len) {
            while (k < s.len and std.ascii.isWhitespace(s[k])) k += 1;
            if (k >= s.len) break;
            if (s[k] == '>') {
                k += 1;
                break;
            }
            if (s[k] == '/') {
                if (k + 1 < s.len and s[k + 1] == '>') {
                    self_closed = true;
                    k += 2;
                    break;
                }
                k += 1;
                continue;
            }
            const an_at = k;
            while (k < s.len and !std.ascii.isWhitespace(s[k]) and s[k] != '=' and s[k] != '>' and s[k] != '/') k += 1;
            if (k == an_at) {
                k += 1;
                continue;
            }
            const an = if (foreign) s[an_at..k] else try std.ascii.allocLowerString(a, s[an_at..k]);
            var value: ?[]const u8 = null;
            var j = k;
            while (j < s.len and std.ascii.isWhitespace(s[j])) j += 1;
            if (j < s.len and s[j] == '=') {
                j += 1;
                while (j < s.len and std.ascii.isWhitespace(s[j])) j += 1;
                if (j < s.len and (s[j] == '"' or s[j] == '\'')) {
                    const q = s[j];
                    const end = std.mem.indexOfScalarPos(u8, s, j + 1, q) orelse s.len;
                    value = s[j + 1 .. end];
                    k = @min(end + 1, s.len);
                } else {
                    const v_at = j;
                    while (j < s.len and !std.ascii.isWhitespace(s[j]) and s[j] != '>') j += 1;
                    value = s[v_at..j];
                    k = j;
                }
            }
            var dup = false;
            for (seen.items) |x| dup = dup or std.mem.eql(u8, x, an);
            if (dup or !validName(an)) continue;
            try seen.append(a, an);
            try out.append(a, ' ');
            try out.appendSlice(a, an);
            try out.appendSlice(a, "=\"");
            try attrValue(a, &out, value orelse an);
            try out.append(a, '"');
        }
        if (self_closed or isVoid(name)) {
            try out.appendSlice(a, "/>");
        } else {
            try out.append(a, '>');
            try open.append(a, name);
        }
    }
    while (open.pop()) |top| try out.print(a, "</{s}>", .{top});
    return out.items;
}

fn isVoid(name: []const u8) bool {
    for (void_elements) |v| if (std.mem.eql(u8, v, name)) return true;
    return false;
}

fn inForeign(open: []const []const u8) bool {
    for (open) |o| if (std.mem.eql(u8, o, "svg") or std.mem.eql(u8, o, "math")) return true;
    return false;
}

fn validName(n: []const u8) bool {
    if (n.len == 0 or !(std.ascii.isAlphabetic(n[0]) or n[0] == '_')) return false;
    for (n) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == ':' or c == '.')) return false;
    return true;
}

/// An attribute's value with `&`, `<` and `"` escaped (entities kept).
fn attrValue(a: Allocator, out: *std.ArrayList(u8), v: []const u8) !void {
    var k: usize = 0;
    while (k < v.len) {
        switch (v[k]) {
            '&' => {
                k = try entity(a, out, v, k);
                continue;
            },
            '<' => try out.appendSlice(a, "&lt;"),
            '"' => try out.appendSlice(a, "&quot;"),
            else => try out.append(a, v[k]),
        }
        k += 1;
    }
}

const named = [_]struct { []const u8, u21 }{
    .{ "nbsp", 0xA0 },    .{ "middot", 0xB7 },  .{ "mdash", 0x2014 }, .{ "ndash", 0x2013 }, .{ "hellip", 0x2026 },
    .{ "lsquo", 0x2018 }, .{ "rsquo", 0x2019 }, .{ "ldquo", 0x201C }, .{ "rdquo", 0x201D }, .{ "laquo", 0xAB },
    .{ "raquo", 0xBB },   .{ "times", 0xD7 },   .{ "divide", 0xF7 },  .{ "copy", 0xA9 },    .{ "reg", 0xAE },
    .{ "trade", 0x2122 }, .{ "deg", 0xB0 },     .{ "plusmn", 0xB1 },  .{ "rarr", 0x2192 },  .{ "larr", 0x2190 },
    .{ "harr", 0x2194 },  .{ "uarr", 0x2191 },  .{ "darr", 0x2193 },  .{ "rArr", 0x21D2 },  .{ "le", 0x2264 },
    .{ "ge", 0x2265 },    .{ "ne", 0x2260 },    .{ "asymp", 0x2248 }, .{ "minus", 0x2212 }, .{ "thinsp", 0x2009 },
    .{ "ensp", 0x2002 },  .{ "emsp", 0x2003 },  .{ "zwj", 0x200D },   .{ "zwnj", 0x200C },  .{ "shy", 0xAD },
    .{ "sect", 0xA7 },    .{ "para", 0xB6 },    .{ "bull", 0x2022 },  .{ "prime", 0x2032 }, .{ "dagger", 0x2020 },
    .{ "euro", 0x20AC },  .{ "pound", 0xA3 },   .{ "cent", 0xA2 },    .{ "yen", 0xA5 },     .{ "frac12", 0xBD },
    .{ "check", 0x2713 }, .{ "infin", 0x221E }, .{ "sum", 0x2211 },   .{ "alpha", 0x3B1 },  .{ "beta", 0x3B2 },
    .{ "lambda", 0x3BB }, .{ "mu", 0x3BC },     .{ "pi", 0x3C0 },     .{ "sigma", 0x3C3 },  .{ "Delta", 0x394 },
};

/// The entity at `s[k]` (`&`), written the XML way; returns where it ends.
fn entity(a: Allocator, out: *std.ArrayList(u8), s: []const u8, k: usize) !usize {
    var e = k + 1;
    while (e < s.len and e - k < 32 and (std.ascii.isAlphanumeric(s[e]) or s[e] == '#')) e += 1;
    if (e < s.len and s[e] == ';' and e > k + 1) {
        const body = s[k + 1 .. e];
        const xml = [_][]const u8{ "amp", "lt", "gt", "quot", "apos" };
        for (xml) |x| if (std.mem.eql(u8, x, body)) {
            try out.appendSlice(a, s[k .. e + 1]);
            return e + 1;
        };
        if (body[0] == '#') {
            try out.appendSlice(a, s[k .. e + 1]);
            return e + 1;
        }
        for (named) |n| if (std.mem.eql(u8, n[0], body)) {
            try out.print(a, "&#{d};", .{n[1]});
            return e + 1;
        };
    }
    try out.appendSlice(a, "&amp;");
    return k + 1;
}

test "xhtml: voids closed, attributes quoted, entities numeric, stray tags handled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try fromHtml(a,
        \\<P CLASS=x>a<br>b &nbsp; &amp; & c<img src=u.png alt="q"></p>
        \\<input type="checkbox" checked disabled> <script>x()</script></span>
        \\<div><em>open</div><svg viewBox="0 0 1 1"><path d="M0"/></svg>
        \\<ul><li>unclosed
    );
    try std.testing.expectEqualStrings(
        \\<p class="x">a<br/>b &#160; &amp; &amp; c<img src="u.png" alt="q"/></p>
        \\<input type="checkbox" checked="checked" disabled="disabled"/> 
        \\<div><em>open</em></div><svg viewBox="0 0 1 1"><path d="M0"/></svg>
        \\<ul><li>unclosed</li></ul>
    , got);
}
