//! Raw HTML recognition (CommonMark 0.31): inline tags/comments/etc. and the
//! seven HTML-block start conditions. zmd never interprets HTML — it only
//! marks its extent, so renderers can pass it through or escape it.

const std = @import("std");
const scan = @import("scan.zig");
const link = @import("link.zig");

const Cursor = link.Cursor;

const block_tags = [_][]const u8{
    "address",  "article",  "aside",    "base",       "basefont", "blockquote", "body",   "caption",
    "center",   "col",      "colgroup", "dd",         "details",  "dialog",     "dir",    "div",
    "dl",       "dt",       "fieldset", "figcaption", "figure",   "footer",     "form",   "frame",
    "frameset", "h1",       "h2",       "h3",         "h4",       "h5",         "h6",     "head",
    "header",   "hr",       "html",     "iframe",     "legend",   "li",         "link",   "main",
    "menu",     "menuitem", "nav",      "noframes",   "ol",       "optgroup",   "option", "p",
    "param",    "search",   "section",  "summary",    "table",    "tbody",      "td",     "tfoot",
    "th",       "thead",    "title",    "tr",         "track",    "ul",
};

const raw_tags = [_][]const u8{ "pre", "script", "style", "textarea" };

fn isTagChar(c: u8) bool {
    return scan.isAlnum(c) or c == '-';
}

fn isAttrStart(c: u8) bool {
    return scan.isAlpha(c) or c == '_' or c == ':';
}

fn isAttrChar(c: u8) bool {
    return scan.isAlnum(c) or c == '_' or c == '.' or c == ':' or c == '-';
}

fn skipWsAll(c: *Cursor) bool {
    return c.skipWs(std.math.maxInt(usize));
}

/// An open or closing tag at the cursor (on `<`). On success the cursor is
/// just past `>`.
pub fn tag(c: *Cursor) bool {
    var k = c.*;
    k.advance(); // '<'
    const closing = k.peek() == '/';
    if (closing) k.advance();
    const first = k.peek() orelse return false;
    if (!scan.isAlpha(first)) return false;
    while (k.peek()) |ch| {
        if (!isTagChar(ch)) break;
        k.advance();
    }
    if (closing) {
        _ = skipWsAll(&k);
        if (k.peek() != '>') return false;
        k.advance();
        c.* = k;
        return true;
    }
    while (true) {
        const had_ws = skipWsAll(&k);
        const ch = k.peek() orelse return false;
        if (ch == '>') {
            k.advance();
            c.* = k;
            return true;
        }
        if (ch == '/') {
            k.advance();
            if (k.peek() != '>') return false;
            k.advance();
            c.* = k;
            return true;
        }
        if (!had_ws or !isAttrStart(ch)) return false;
        while (k.peek()) |a| {
            if (!isAttrChar(a)) break;
            k.advance();
        }
        // Optional value.
        var v = k;
        _ = skipWsAll(&v);
        if (v.peek() != '=') continue;
        v.advance();
        _ = skipWsAll(&v);
        const q = v.peek() orelse return false;
        if (q == '"' or q == '\'') {
            v.advance();
            while (true) {
                const x = v.peek() orelse return false;
                v.advance();
                if (x == q) break;
            }
        } else {
            var n: usize = 0;
            while (v.peek()) |x| : (n += 1) {
                if (scan.isWs(x) or x == '"' or x == '\'' or x == '=' or x == '<' or x == '>' or x == '`') break;
                v.advance();
            }
            if (n == 0) return false;
        }
        k = v;
    }
}

/// Monotone finders for the closers of comments, PIs, declarations, CDATA,
/// so repeated unclosed openers cost O(n) in total.
pub const Finders = struct {
    comment: Finder = .{ .needle = "-->" },
    pi: Finder = .{ .needle = "?>" },
    decl: Finder = .{ .needle = ">" },
    cdata: Finder = .{ .needle = "]]>" },
};

pub const Finder = struct {
    needle: []const u8,
    found: usize = 0,
    valid: bool = false,

    pub fn find(f: *Finder, src: []const u8, from: usize, limit: usize) ?usize {
        if (!f.valid or f.found < from) {
            f.found = std.mem.indexOfPos(u8, src[0..limit], from, f.needle) orelse limit;
            f.valid = true;
        }
        return if (f.found < limit) f.found else null;
    }
};

/// Inline raw HTML at `i` (on `<`). Returns the offset just past it.
pub fn inlineHtml(src: []const u8, segs: []const link.Seg, si: usize, i: usize, limit: usize, f: *Finders) ?usize {
    const end = segs[si].end;
    if (i + 1 >= end) return null;
    const n = src[i + 1];
    if (n == '!') {
        if (std.mem.startsWith(u8, src[i..end], "<!-->")) return i + 5;
        if (std.mem.startsWith(u8, src[i..end], "<!--->")) return i + 6;
        if (std.mem.startsWith(u8, src[i..end], "<!--")) {
            const at = f.comment.find(src, i + 4, limit) orelse return null;
            return at + 3;
        }
        if (std.mem.startsWith(u8, src[i..end], "<![CDATA[")) {
            const at = f.cdata.find(src, i + 9, limit) orelse return null;
            return at + 3;
        }
        if (i + 2 < end and scan.isAlpha(src[i + 2])) {
            const at = f.decl.find(src, i + 2, limit) orelse return null;
            return at + 1;
        }
        return null;
    }
    if (n == '?') {
        const at = f.pi.find(src, i + 2, limit) orelse return null;
        return at + 2;
    }
    var c = Cursor.at(src, segs, si, i);
    if (tag(&c)) return c.pos;
    return null;
}

/// HTML block start condition (1–7) for a line whose content starts at `at`,
/// or null. Condition 7 can't interrupt a paragraph.
pub fn blockStart(src: []const u8, at: usize, end: usize, in_paragraph: bool) ?u8 {
    if (at + 1 >= end or src[at] != '<') return null;
    const line = src[at..end];
    const rest = line[1..];
    if (startsWithTag(rest, &raw_tags)) |len| {
        const after = 1 + len;
        if (after == line.len or line[after] == ' ' or line[after] == '\t' or line[after] == '>') return 1;
    }
    if (std.mem.startsWith(u8, line, "<!--")) return 2;
    if (std.mem.startsWith(u8, line, "<?")) return 3;
    if (std.mem.startsWith(u8, line, "<![CDATA[")) return 5;
    if (line.len > 2 and line[1] == '!' and scan.isAlpha(line[2])) return 4;
    const name_at: usize = if (rest[0] == '/') 2 else 1;
    if (startsWithTag(line[name_at..], &block_tags)) |len| {
        const after = name_at + len;
        if (after == line.len or line[after] == ' ' or line[after] == '\t' or line[after] == '>' or
            (line[after] == '/' and after + 1 < line.len and line[after + 1] == '>')) return 6;
    }
    if (in_paragraph) return null;
    // 7: a complete open/closing tag alone on the line.
    const segs = [_]link.Seg{.{ .start = @intCast(at), .end = @intCast(end) }};
    var c = Cursor.at(src, &segs, 0, at);
    if (!tag(&c)) return null;
    if (startsWithTag(rest, &raw_tags) != null and rest[0] != '/') return null;
    if (!scan.isBlank(src, c.pos, end)) return null;
    return 7;
}

/// Does `line` (from `start`) satisfy the end condition for `cond` (1–5)?
pub fn blockEnds(cond: u8, line: []const u8) bool {
    return switch (cond) {
        1 => containsIgnoreCase(line, "</pre>") or containsIgnoreCase(line, "</script>") or
            containsIgnoreCase(line, "</style>") or containsIgnoreCase(line, "</textarea>"),
        2 => std.mem.indexOf(u8, line, "-->") != null,
        3 => std.mem.indexOf(u8, line, "?>") != null,
        4 => std.mem.indexOfScalar(u8, line, '>') != null,
        5 => std.mem.indexOf(u8, line, "]]>") != null,
        else => false,
    };
}

fn startsWithTag(s: []const u8, names: []const []const u8) ?usize {
    for (names) |n| {
        if (s.len >= n.len and std.ascii.eqlIgnoreCase(s[0..n.len], n) and
            (s.len == n.len or !isTagChar(s[n.len]))) return n.len;
    }
    return null;
}

fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    }
    return false;
}
