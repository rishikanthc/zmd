//! AST → HTML, cmark-compatible output (GFM/md4c conventions for extensions).
//!
//! One loop over the pre-order node array. A node's children follow it, so
//! "leave" events fall out of a small explicit stack: before entering node i,
//! close every open node that isn't i's parent. No recursion anywhere.

const std = @import("std");
const node = @import("node.zig");
const link = @import("syntax/link.zig");
const entities = @import("syntax/entities.zig");
const scan = @import("syntax/scan.zig");
const attrs = @import("syntax/attrs.zig");

const Node = node.Node;
const Kind = node.Kind;
const none = node.none;
const Allocator = std.mem.Allocator;

const Open = struct { idx: u32, hidden: bool, alt: bool };

pub fn render(gpa: Allocator, out: *std.ArrayList(u8), src: []const u8, nodes: []const Node) !void {
    try out.ensureUnusedCapacity(gpa, src.len + src.len / 4 + 64);
    var r: Renderer = .{ .gpa = gpa, .out = out, .src = src, .nodes = nodes };
    defer r.stack.deinit(gpa);
    if (nodes.len == 0) return;
    try r.stack.append(gpa, .{ .idx = 0, .hidden = false, .alt = false });
    for (nodes[1..], 1..) |n, i| {
        while (r.stack.items[r.stack.items.len - 1].idx != n.parent) try r.leave(r.stack.pop().?);
        const parent = r.stack.items[r.stack.items.len - 1];
        const hidden = parent.hidden or n.kind == .frontmatter or n.kind == .link_def or n.kind == .attributes;
        const alt = parent.alt or n.kind == .image;
        const o: Open = .{ .idx = @intCast(i), .hidden = hidden, .alt = parent.alt };
        if (!hidden) try r.enter(o);
        try r.stack.append(gpa, .{ .idx = o.idx, .hidden = hidden, .alt = alt });
    }
    while (r.stack.items.len > 1) try r.leave(r.stack.pop().?);
}

const Renderer = struct {
    gpa: Allocator,
    out: *std.ArrayList(u8),
    src: []const u8,
    nodes: []const Node,
    stack: std.ArrayList(Open) = .empty,
    in_tbody: bool = false,

    fn raw(r: *Renderer, s: []const u8) !void {
        try r.out.appendSlice(r.gpa, s);
    }

    fn cr(r: *Renderer) !void {
        const items = r.out.items;
        if (items.len > 0 and items[items.len - 1] != '\n') try r.out.append(r.gpa, '\n');
    }

    fn print(r: *Renderer, comptime fmt: []const u8, args: anytype) !void {
        try r.out.print(r.gpa, fmt, args);
    }

    /// HTML-escape, copying runs of safe bytes in one go.
    fn esc(r: *Renderer, s: []const u8) !void {
        var start: usize = 0;
        while (true) {
            const i = scan.findEscape(s, start);
            try r.raw(s[start..i]);
            if (i >= s.len) return;
            try r.raw(switch (s[i]) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                else => "\u{FFFD}",
            });
            start = i + 1;
        }
    }

    /// Text with backslash escapes and entity references resolved (link
    /// destinations, titles, info strings), then HTML-escaped.
    fn escUnescaped(r: *Renderer, s: []const u8, href: bool) !void {
        var i: usize = 0;
        var buf: [8]u8 = undefined;
        while (i < s.len) {
            const c = s[i];
            if (c == '\\' and i + 1 < s.len and isPunct(s[i + 1])) {
                try r.escByte(s[i + 1], href);
                i += 2;
            } else if (c == '&') {
                if (decodeEntity(s[i..], &buf)) |d| {
                    for (buf[0..d.len]) |b| try r.escByte(b, href);
                    i += d.consumed;
                } else {
                    try r.escByte(c, href);
                    i += 1;
                }
            } else {
                try r.escByte(c, href);
                i += 1;
            }
        }
    }

    fn escByte(r: *Renderer, c: u8, href: bool) !void {
        if (href) {
            const safe = std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-_.+!*(),%#@?=;:/$~", c) != null;
            if (safe) return r.out.append(r.gpa, c);
            if (c == '&') return r.raw("&amp;");
            if (c == '\'') return r.raw("&#x27;");
            return r.print("%{X:0>2}", .{c});
        }
        switch (c) {
            '&' => try r.raw("&amp;"),
            '<' => try r.raw("&lt;"),
            '>' => try r.raw("&gt;"),
            '"' => try r.raw("&quot;"),
            0 => try r.raw("\u{FFFD}"),
            else => try r.out.append(r.gpa, c),
        }
    }

    /// ` id="…" class="…" key="…"` from an attribute block (braces included).
    /// `extra_class` is prepended to the classes.
    fn attrList(r: *Renderer, block: []const u8, extra_class: []const u8) !void {
        var it = attrs.Iterator.init(block);
        var classes = extra_class.len > 0;
        // ids and pairs first, then one merged class attribute.
        while (it.next() catch null) |a| switch (a.kind) {
            .id => {
                try r.raw(" id=\"");
                try r.esc(a.key);
                try r.raw("\"");
            },
            .pair => {
                try r.raw(" ");
                try r.esc(a.key);
                try r.raw("=\"");
                try r.esc(a.value);
                try r.raw("\"");
            },
            .class => classes = true,
            .flag => {},
        };
        if (!classes) return;
        try r.raw(" class=\"");
        try r.esc(extra_class);
        var first = extra_class.len == 0;
        it = attrs.Iterator.init(block);
        while (it.next() catch null) |a| if (a.kind == .class) {
            if (!first) try r.raw(" ");
            first = false;
            try r.esc(a.key);
        };
        try r.raw("\"");
    }

    fn content(r: *Renderer, n: Node) []const u8 {
        return n.content(r.src);
    }

    fn isTightPara(r: *Renderer, n: Node) bool {
        if (n.parent == none) return false;
        const item = r.nodes[n.parent];
        if (item.kind != .list_item) return false;
        return (r.nodes[item.parent].flags & node.list_tight) != 0;
    }

    fn title(r: *Renderer, n: Node) ?[]const u8 {
        const dest_end = n.aux_off + n.aux_len;
        const inline_link = n.aux_off >= n.outer_off and dest_end <= n.outer_off + n.outer_len;
        const limit = if (inline_link) n.outer_off + n.outer_len else @min(r.src.len, dest_end + 1024);
        return link.titleAfter(r.src, dest_end, limit);
    }

    fn enter(r: *Renderer, o: Open) !void {
        const n = r.nodes[o.idx];
        if (o.alt) return r.altText(o.idx, n);
        switch (n.kind) {
            .paragraph => if (!r.isTightPara(n)) {
                try r.cr();
                try r.raw("<p");
                try r.attrList(n.aux(r.src), "");
                try r.raw(">");
            },
            .heading => {
                try r.cr();
                try r.print("<h{d}", .{n.flags & 7});
                try r.attrList(n.aux(r.src), "");
                try r.raw(">");
            },
            .div => {
                try r.cr();
                const info = n.aux(r.src);
                const w = std.mem.indexOfAny(u8, info, " \t{") orelse info.len;
                try r.raw("<div");
                try r.attrList(std.mem.trim(u8, info[w..], " \t"), info[0..w]);
                try r.raw(">\n");
            },
            .caption => {
                try r.cr();
                try r.raw("<p");
                try r.attrList(n.aux(r.src), "caption");
                try r.raw(">");
            },
            .def_list => {
                try r.cr();
                try r.raw("<dl>\n");
            },
            .def_term => {
                try r.cr();
                try r.raw("<dt");
                try r.attrList(n.aux(r.src), "");
                try r.raw(">");
            },
            .def_desc => {
                try r.cr();
                try r.raw("<dd>");
            },
            .span => {
                try r.raw("<span");
                try r.attrList(n.aux(r.src), "");
                try r.raw(">");
            },
            .xref => {
                try r.raw("<a href=\"#");
                try r.esc(n.aux(r.src));
                try r.raw("\">");
                try r.esc(n.aux(r.src));
                try r.raw("</a>");
            },
            .block_quote => {
                try r.cr();
                if (n.flags == 0) return r.raw("<blockquote>\n");
                const c: node.Callout = @fromBackingInt(@intCast(n.flags));
                try r.print("<div class=\"callout callout-{s}\">\n<p class=\"callout-title\">", .{@tagName(c)});
                if (n.aux_len > 0) try r.esc(n.aux(r.src)) else try r.raw(@tagName(c));
                try r.raw("</p>\n");
            },
            .list => {
                try r.cr();
                if ((n.flags & node.list_ordered) == 0) return r.raw("<ul>\n");
                if (n.aux_off != 1) return r.print("<ol start=\"{d}\">\n", .{n.aux_off});
                try r.raw("<ol>\n");
            },
            .list_item => {
                try r.cr();
                if ((n.flags & node.item_task) == 0) return r.raw("<li>");
                try r.raw("<li class=\"task-list-item\"><input type=\"checkbox\" class=\"task-list-item-checkbox\" disabled");
                try r.raw(if ((n.flags & node.item_checked) != 0) " checked>" else ">");
            },
            .code_block => {
                try r.cr();
                try r.raw("<pre><code");
                if (n.aux_len > 0) {
                    const info = n.aux(r.src);
                    const w = std.mem.indexOfAny(u8, info, " \t") orelse info.len;
                    try r.raw(" class=\"language-");
                    try r.escUnescaped(info[0..w], false);
                    try r.raw("\"");
                }
                try r.raw(">");
            },
            .math_block => {
                try r.cr();
                try r.raw("<p><x-equation type=\"display\">");
            },
            .thematic_break => {
                try r.cr();
                try r.raw("<hr />\n");
            },
            .html_block => try r.cr(),
            .table => {
                try r.cr();
                try r.raw("<table>\n");
                r.in_tbody = false;
            },
            .table_row => {
                if ((n.flags & node.row_header) != 0) {
                    try r.raw("<thead>\n");
                } else if (!r.in_tbody) {
                    try r.raw("<tbody>\n");
                    r.in_tbody = true;
                }
                try r.raw("<tr");
                try r.attrList(n.aux(r.src), "");
                try r.raw(">\n");
            },
            .table_cell => {
                const header = (r.nodes[n.parent].flags & node.row_header) != 0;
                try r.raw(if (header) "<th" else "<td");
                const a: node.Align = @fromBackingInt(@intCast(n.flags));
                if (a != .none) try r.print(" align=\"{s}\"", .{@tagName(a)});
                try r.attrList(n.aux(r.src), "");
                try r.raw(">");
            },
            .footnote_def => {
                try r.cr();
                try r.raw("<div class=\"footnote\" id=\"fn-");
                try r.esc(n.aux(r.src));
                try r.raw("\">\n");
            },
            .text => try r.textNode(o.idx, n),
            .soft_break => try r.raw("\n"),
            .hard_break => try r.raw("<br />\n"),
            .emph => try r.raw("<em>"),
            .strong => try r.raw("<strong>"),
            .strikethrough => try r.raw("<del>"),
            .code_span => try r.raw("<code>"),
            .math_span => try r.raw(if ((n.flags & node.math_display) != 0) "<x-equation type=\"display\">" else "<x-equation>"),
            .link => {
                try r.raw("<a href=\"");
                try r.escUnescaped(n.aux(r.src), true);
                try r.raw("\"");
                if (r.title(n)) |t| {
                    try r.raw(" title=\"");
                    try r.escUnescaped(t, false);
                    try r.raw("\"");
                }
                try r.raw(">");
            },
            .image => {
                try r.raw("<img src=\"");
                try r.escUnescaped(n.aux(r.src), true);
                try r.raw("\" alt=\"");
            },
            .autolink => {
                try r.raw("<a href=\"");
                if ((n.flags & node.autolink_email) != 0) try r.raw("mailto:");
                if ((n.flags & node.autolink_www) != 0) try r.raw("http://");
                for (n.aux(r.src)) |c| try r.escByte(c, true);
                try r.raw("\">");
                try r.esc(r.content(n));
                try r.raw("</a>");
            },
            .wikilink => {
                try r.raw("<x-wikilink data-target=\"");
                try r.esc(n.aux(r.src));
                try r.raw("\">");
                try r.esc(r.content(n));
                try r.raw("</x-wikilink>");
            },
            .footnote_ref => {
                try r.raw("<sup class=\"footnote-ref\"><a href=\"#fn-");
                try r.esc(n.aux(r.src));
                try r.raw("\">");
                try r.esc(n.aux(r.src));
                try r.raw("</a></sup>");
            },
            .entity => try r.entityNode(n),
            else => {},
        }
    }

    fn leave(r: *Renderer, o: Open) !void {
        if (o.hidden) return;
        const n = r.nodes[o.idx];
        if (o.alt) {
            if (n.kind == .image and !r.stack.items[r.stack.items.len - 1].alt) {
                try r.raw("\"");
                if (r.title(n)) |t| {
                    try r.raw(" title=\"");
                    try r.escUnescaped(t, false);
                    try r.raw("\"");
                }
                try r.raw(" />");
            }
            return;
        }
        switch (n.kind) {
            .paragraph => if (!r.isTightPara(n)) try r.raw("</p>\n"),
            .heading => try r.print("</h{d}>\n", .{n.flags & 7}),
            .div => {
                try r.cr();
                try r.raw("</div>\n");
            },
            .caption => try r.raw("</p>\n"),
            .def_list => {
                try r.cr();
                try r.raw("</dl>\n");
            },
            .def_term => try r.raw("</dt>\n"),
            .def_desc => {
                try r.cr();
                try r.raw("</dd>\n");
            },
            .span => try r.raw("</span>"),
            .block_quote => {
                try r.cr();
                try r.raw(if (n.flags == 0) "</blockquote>\n" else "</div>\n");
            },
            .list => {
                try r.cr();
                try r.raw(if ((n.flags & node.list_ordered) != 0) "</ol>\n" else "</ul>\n");
            },
            .list_item => try r.raw("</li>\n"),
            .code_block => try r.raw("</code></pre>\n"),
            .math_block => try r.raw("</x-equation></p>\n"),
            .table => {
                if (r.in_tbody) try r.raw("</tbody>\n");
                try r.raw("</table>\n");
            },
            .table_row => {
                try r.raw("</tr>\n");
                if ((n.flags & node.row_header) != 0) try r.raw("</thead>\n");
            },
            .table_cell => try r.raw(if ((r.nodes[n.parent].flags & node.row_header) != 0) "</th>\n" else "</td>\n"),
            .footnote_def => {
                try r.cr();
                try r.raw("</div>\n");
            },
            .emph => try r.raw("</em>"),
            .strong => try r.raw("</strong>"),
            .strikethrough => try r.raw("</del>"),
            .code_span => try r.raw("</code>"),
            .math_span => try r.raw("</x-equation>"),
            .link => try r.raw("</a>"),
            else => {},
        }
    }

    fn textNode(r: *Renderer, idx: u32, n: Node) !void {
        const parent = r.nodes[n.parent];
        switch (parent.kind) {
            .code_block, .math_block, .frontmatter => {
                try r.out.appendNTimes(r.gpa, ' ', n.flags);
                try r.esc(r.content(n));
                try r.raw("\n");
            },
            .code_span, .math_span => {
                if (idx != n.parent + 1) try r.raw(" ");
                try r.esc(r.content(n));
            },
            .html_block => {
                try r.out.appendNTimes(r.gpa, ' ', n.flags);
                try r.raw(r.content(n));
                try r.raw("\n");
            },
            .html_inline => {
                if (idx != n.parent + 1) try r.raw("\n");
                try r.raw(r.content(n));
            },
            else => try r.esc(r.content(n)),
        }
    }

    fn entityNode(r: *Renderer, n: Node) !void {
        var buf: [8]u8 = undefined;
        if (decodeEntity(r.content(n), &buf)) |d| {
            try r.esc(buf[0..d.len]);
        } else try r.esc(r.content(n));
    }

    /// Inside an image: only the plain text of descendants (the alt text).
    fn altText(r: *Renderer, idx: u32, n: Node) !void {
        switch (n.kind) {
            .text => try r.textNode(idx, n),
            .soft_break, .hard_break => try r.raw("\n"),
            .entity => try r.entityNode(n),
            .autolink, .wikilink => try r.esc(r.content(n)),
            else => {},
        }
    }
};

fn isPunct(c: u8) bool {
    return switch (c) {
        '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
        else => false,
    };
}

const Decoded = struct { len: usize, consumed: usize };

/// Decode an entity reference at the start of `s` into UTF-8.
fn decodeEntity(s: []const u8, buf: *[8]u8) ?Decoded {
    if (s.len < 3 or s[0] != '&') return null;
    const semi = std.mem.indexOfScalar(u8, s[0..@min(s.len, 40)], ';') orelse return null;
    const body = s[1..semi];
    var cps: [2]u21 = .{ 0, 0 };
    if (body.len > 1 and body[0] == '#') {
        const hex = body[1] == 'x' or body[1] == 'X';
        const digits = body[(if (hex) @as(usize, 2) else 1)..];
        if (digits.len == 0 or digits.len > (if (hex) @as(usize, 6) else 7)) return null;
        // parseInt also takes a sign and `_` separators; a reference is digits only.
        for (digits) |c| if (!(if (hex) std.ascii.isHex(c) else std.ascii.isDigit(c))) return null;
        const v = std.fmt.parseInt(u32, digits, if (hex) 16 else 10) catch return null;
        cps[0] = if (v == 0 or v > 0x10FFFF or (v >= 0xD800 and v <= 0xDFFF)) 0xFFFD else @intCast(v);
    } else {
        cps = entities.lookup(body) orelse return null;
    }
    var n: usize = 0;
    for (cps) |cp| {
        if (cp == 0) continue;
        n += std.unicode.utf8Encode(cp, buf[n..]) catch return null;
    }
    return .{ .len = n, .consumed = semi + 1 };
}

test "numeric references in destinations are digits only" {
    const gpa = std.testing.allocator;
    const src = "[a](/u&#6_5;b \"t&#+65;\")\n";
    var p = @import("parser.zig").Parser.init(gpa);
    defer p.deinit();
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(gpa);
    try p.parse(src, .commonmark, &nodes);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try render(gpa, &out, src, nodes.items);
    try std.testing.expectEqualStrings("<p><a href=\"/u&amp;#6_5;b\" title=\"t&amp;#+65;\">a</a></p>\n", out.items);
}
