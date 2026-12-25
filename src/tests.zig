//! Behavioural tests plus the structural invariants every parse must satisfy.

const std = @import("std");
const zmd = @import("root.zig");
const t = std.testing;

const Node = zmd.Node;
const none = zmd.none;

/// Invariants of the node array, checked on every test parse (and by the
/// fuzzer): pre-order, consistent links, ranges inside the source.
pub fn checkTree(src: []const u8, nodes: []const Node) !void {
    try zmd.validate(src, nodes);
    try t.expect(nodes.len > 0);
    try t.expectEqual(zmd.Kind.document, nodes[0].kind);
    try t.expectEqual(none, nodes[0].parent);
    for (nodes, 0..) |n, i| {
        try t.expect(n.off + n.len <= src.len);
        try t.expect(n.outer_off + n.outer_len <= src.len);
        if (n.aux_len > 0 and n.kind != .list) try t.expect(n.aux_off + n.aux_len <= src.len);
        if (i > 0) {
            try t.expect(n.parent < i); // pre-order: parent precedes child
            // The previous node is either the parent or a descendant of it.
            var a: u32 = @intCast(i - 1);
            while (a != n.parent) {
                try t.expect(a != none and a > n.parent);
                a = nodes[a].parent;
            }
        }
        if (n.next != none) {
            try t.expect(n.next > i);
            try t.expectEqual(n.parent, nodes[n.next].parent);
        }
    }
}

fn parse(src: []const u8, opts: zmd.Options) !std.ArrayList(Node) {
    var p = zmd.Parser.init(t.allocator);
    defer p.deinit();
    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(t.allocator);
    try p.parse(src, opts, &nodes);
    try checkTree(src, nodes.items);
    return nodes;
}

fn expectHtml(src: []const u8, opts: zmd.Options, want: []const u8) !void {
    var nodes = try parse(src, opts);
    defer nodes.deinit(t.allocator);
    const got = try zmd.toHtml(t.allocator, src, opts);
    defer t.allocator.free(got);
    try t.expectEqualStrings(want, got);
}

test "blocks" {
    try expectHtml("# Hi\n\npara *em* **st**\n", .gfm, "<h1>Hi</h1>\n<p>para <em>em</em> <strong>st</strong></p>\n");
    try expectHtml("- a\n- b\n", .gfm, "<ul>\n<li>a</li>\n<li>b</li>\n</ul>\n");
    try expectHtml("- a\n\n- b\n", .gfm, "<ul>\n<li>\n<p>a</p>\n</li>\n<li>\n<p>b</p>\n</li>\n</ul>\n");
    try expectHtml("> q\nlazy\n", .gfm, "<blockquote>\n<p>q\nlazy</p>\n</blockquote>\n");
    try expectHtml("```zig\nx\n```\n", .gfm, "<pre><code class=\"language-zig\">x\n</code></pre>\n");
    try expectHtml("    a\n\n    b\n", .gfm, "<pre><code>a\n\nb\n</code></pre>\n");
    try expectHtml("Title\n---\n", .gfm, "<h2>Title</h2>\n");
}

test "inlines" {
    try expectHtml("[a](http://x \"t\") `c` <http://y>\n", .gfm, "<p><a href=\"http://x\" title=\"t\">a</a> <code>c</code> <a href=\"http://y\">http://y</a></p>\n");
    try expectHtml("[r]\n\n[r]: /u\n", .gfm, "<p><a href=\"/u\">r</a></p>\n");
    try expectHtml("*a **b** c*\n", .gfm, "<p><em>a <strong>b</strong> c</em></p>\n");
    try expectHtml("~~gone~~ &amp; \\*\n", .gfm, "<p><del>gone</del> &amp; *</p>\n");
}

test "gfm table and tasks" {
    try expectHtml("| a | b |\n|:--|--:|\n| 1 | 2 |\n", .gfm, "<table>\n<thead>\n<tr>\n<th align=\"left\">a</th>\n<th align=\"right\">b</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td align=\"left\">1</td>\n<td align=\"right\">2</td>\n</tr>\n</tbody>\n</table>\n");
    var nodes = try parse("- [x] done\n- [ ] todo\n", .gfm);
    defer nodes.deinit(t.allocator);
    var tasks: usize = 0;
    for (nodes.items) |n| {
        if (n.kind == .list_item and (n.flags & zmd.node.item_task) != 0) tasks += 1;
    }
    try t.expectEqual(@as(usize, 2), tasks);
}

test "outer ranges cover markers" {
    const src = "## Hi **b**\n";
    var nodes = try parse(src, .gfm);
    defer nodes.deinit(t.allocator);
    for (nodes.items) |n| switch (n.kind) {
        .heading => {
            try t.expectEqualStrings("Hi **b**", n.content(src));
            try t.expectEqualStrings("## Hi **b**", n.outer(src));
        },
        .strong => {
            try t.expectEqualStrings("b", n.content(src));
            try t.expectEqualStrings("**b**", n.outer(src));
        },
        else => {},
    };
}

test "extensions" {
    try expectHtml("$x^2$ and [[Note|label]]\n", .all, "<p><x-equation>x^2</x-equation> and <x-wikilink data-target=\"Note\">label</x-wikilink></p>\n");
    try expectHtml("see ![[Diagram]]\n", .all, "<p>see !<x-wikilink data-target=\"Diagram\">Diagram</x-wikilink></p>\n");
    try expectHtml("![alt](x.png)\n", .all, "<p><img src=\"x.png\" alt=\"alt\" /></p>\n");
    try expectHtml("---\ntitle: x\n---\n# H\n", .all, "<h1>H</h1>\n");
    try expectHtml("costs $5 and $10\n", .all, "<p>costs $5 and $10</p>\n");
}

test "pathological inputs stay well-formed" {
    const gpa = t.allocator;
    const cases = [_]struct { unit: []const u8, n: usize }{
        .{ .unit = "*a ", .n = 20000 },
        .{ .unit = "[", .n = 20000 },
        .{ .unit = "[a](", .n = 5000 },
        .{ .unit = ">", .n = 20000 },
        .{ .unit = "|a", .n = 5000 },
        .{ .unit = "`a``", .n = 5000 },
        .{ .unit = "- ", .n = 5000 },
        .{ .unit = "$a $", .n = 5000 },
    };
    for (cases) |c| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        for (0..c.n) |_| try buf.appendSlice(gpa, c.unit);
        try buf.append(gpa, '\n');
        var nodes = try parse(buf.items, .all);
        nodes.deinit(gpa);
    }
}

test "document edit" {
    const d = try zmd.Document.create(t.allocator, "hello\n", .gfm);
    defer d.destroy();
    _ = try d.edit(0, 0, "# ");
    try t.expectEqual(zmd.Kind.heading, d.nodes.items[1].kind);
}

const EditCase = struct { off: usize, del: usize, ins: []const u8 };

/// Apply `edits` in turn; after each, the document must match a full parse
/// and its change report must hold (incremental.check).
fn expectEdits(initial: []const u8, opts: zmd.Options, edits: []const EditCase) !void {
    const gpa = t.allocator;
    const d = try zmd.Document.create(gpa, initial, opts);
    defer d.destroy();
    var p = zmd.Parser.init(gpa);
    defer p.deinit();
    var fresh: std.ArrayList(zmd.Node) = .empty;
    defer fresh.deinit(gpa);
    for (edits) |e| {
        const old = try gpa.dupe(zmd.Node, d.nodes.items);
        defer gpa.free(old);
        const old_len = d.src.items.len;
        const off = @min(e.off, old_len);
        const del = @min(e.del, old_len - off);
        const change = try d.edit(e.off, e.del, e.ins);
        try t.expectEqual(change, d.last_change);
        try p.parse(d.src.items, opts, &fresh);
        const edit: zmd.incremental.Edit = .{ .off = @intCast(off), .del = @intCast(del), .ins = @intCast(e.ins.len) };
        if (zmd.incremental.check(old, old_len, d.nodes.items, d.src.items.len, fresh.items, edit, change)) |m| {
            std.debug.print("edit {any}: {s} at node {d}\n", .{ e, m.what, m.index });
            return error.TestUnexpectedResult;
        }
    }
}

test "edits match a full parse" {
    try expectEdits("para\n", .all, &.{
        .{ .off = 4, .del = 0, .ins = "\n---" }, // setext: the line above becomes a heading
        .{ .off = 0, .del = 0, .ins = "```\n" }, // unclosed fence swallows the rest
        .{ .off = 1000, .del = 0, .ins = "\n```\n" }, // ...until it closes
        .{ .off = 0, .del = 4, .ins = "" },
        .{ .off = 0, .del = 1000, .ins = "" }, // everything
        .{ .off = 0, .del = 0, .ins = "a [x] b\n\n[x]: /u\n" }, // a reference link before its definition
        .{ .off = 0, .del = 0, .ins = "- a\n- b\n\n" },
        .{ .off = 4, .del = 0, .ins = "\n" }, // loose list
        .{ .off = 1, .del = 1, .ins = "\r\n" },
    });
    try expectEdits("---\ntitle: x\n---\n# h {#a}\n\n::: note\nbody\n:::\n", .all, &.{
        .{ .off = 0, .del = 1, .ins = "" }, // breaks the frontmatter
        .{ .off = 0, .del = 0, .ins = "-" },
        .{ .off = 30, .del = 3, .ins = "" }, // unclosed div
    });
}

test "edits within frontmatter" {
    const src = "---\ntitle: x\ntags: [a]\n---\n# h {#a}\n\n[r]: /u\n\n- a [r]\n- b\n\n> q\n> r\n";
    try expectEdits(src, .all, &.{
        .{ .off = 10, .del = 0, .ins = "y" }, // typing in a value
        .{ .off = 11, .del = 1, .ins = "" },
        .{ .off = 12, .del = 0, .ins = "\nauthor: z" }, // a new line
        .{ .off = 4, .del = 9, .ins = "" }, // a line out
        .{ .off = 4, .del = 0, .ins = "---\n" }, // closes early
        .{ .off = 0, .del = 0, .ins = "x" }, // no longer opens
        .{ .off = 0, .del = 1, .ins = "" },
        .{ .off = 23, .del = 3, .ins = "..." }, // the closer, rewritten
        .{ .off = 23, .del = 0, .ins = "x" }, // the closer broken
        .{ .off = 23, .del = 1, .ins = "" },
        .{ .off = 26, .del = 0, .ins = "\r" }, // its line break
        .{ .off = 12, .del = 0, .ins = "\n\n" }, // blank lines
        .{ .off = 4, .del = 0, .ins = "a: 1\r\n" },
    });
    try expectEdits("---\n---\nbody\n", .all, &.{
        .{ .off = 4, .del = 0, .ins = "k: v\n" },
        .{ .off = 4, .del = 5, .ins = "" },
    });
    try expectEdits("---\na: 1\n---", .all, &.{
        .{ .off = 7, .del = 0, .ins = "2" },
    });

    const d = try zmd.Document.create(t.allocator, src, .all);
    defer d.destroy();
    const c = try d.edit(10, 0, "y");
    try t.expectEqual(@as(u32, 0), c.full);
    try t.expectEqual(@as(u32, 1), c.node_start);
    try t.expectEqual(@as(u32, 0), c.byte_start);
}

test "typing in a paragraph re-parses only that paragraph" {
    const d = try zmd.Document.create(t.allocator, "# Title\n\nPara one.\n\nPara two.\n\nPara three.\n", .all);
    defer d.destroy();
    const c = try d.edit(22, 0, "x");
    try t.expectEqual(@as(u32, 0), c.full);
    try t.expectEqual(@as(u32, 20), c.byte_start);
    try t.expectEqual(@as(u32, 31), c.old_byte_end);
    try t.expectEqual(@as(u32, 32), c.new_byte_end);
    try t.expectEqual(@as(u32, 2), c.new_node_end - c.node_start); // paragraph + text
    // An unclosed fence re-parses to the end; closing it rejoins.
    const f = try d.edit(20, 0, "```\n");
    try t.expectEqual(@as(u32, 0), f.full);
    try t.expectEqual(@as(u32, @intCast(d.src.items.len)), f.new_byte_end);
}

test "edits beside reference links stay incremental" {
    const src = "see [a] and [b]\n\nedit here\n\nmore\n\n[a]: /u \"t\"\n[b]: /v\n";
    const d = try zmd.Document.create(t.allocator, src, .gfm);
    defer d.destroy();
    for (0..5) |_| {
        const c = try d.edit(20, 0, "xyz");
        try t.expectEqual(@as(u32, 0), c.full);
    }
    // Editing a definition takes a full parse.
    const def = std.mem.indexOf(u8, d.src.items, "/u").?;
    try t.expectEqual(@as(u32, 1), (try d.edit(def + 1, 0, "w")).full);
}

test "typing inside a long list re-parses an item or two" {
    const gpa = t.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    try src.appendSlice(gpa, "# Notes\n\n");
    for (0..60) |i| try src.print(gpa, "- item {d} with **bold**\n  - child {d}\n", .{ i, i });
    try src.appendSlice(gpa, "\nAfter.\n");
    const d = try zmd.Document.create(gpa, src.items, .all);
    defer d.destroy();
    const at = std.mem.indexOf(u8, d.src.items, "item 30").? + 4;
    const c = try d.edit(at, 0, "x");
    try t.expectEqual(@as(u32, 0), c.full);
    try t.expect(c.container != zmd.none and d.nodes.items[c.container].kind == .list);
    try t.expect(c.new_byte_end - c.byte_start < 120); // the item before, this one
    // A blank line between items makes the whole list loose: still exact.
    const list = c.container;
    try t.expect(d.nodes.items[list].flags & zmd.node.list_tight != 0);
    _ = try d.edit(at, 0, "\n\n- new");
    try t.expect(d.nodes.items[list].flags & zmd.node.list_tight == 0);
    // An item's marker removed: it joins the item before.
    const m = std.mem.indexOf(u8, d.src.items, "- item 40").?;
    _ = try d.edit(m, 2, "");
    // The list ends early: an item turned into a paragraph after a blank.
    const n = std.mem.indexOf(u8, d.src.items, "- item 50").?;
    _ = try d.edit(n, 2, "\nPlain ");
}

test "typing inside long quotes, divs and footnotes" {
    try expectEdits("> [!NOTE] Title\n> one\n>\n> two\n>\n> three\n>\n> four\n\nafter\n", .all, &.{
        .{ .off = 31, .del = 0, .ins = "x" },
        .{ .off = 31, .del = 0, .ins = "\n\nout" }, // the quote ends early
        .{ .off = 33, .del = 0, .ins = "> " }, // and goes on again
    });
    try expectEdits("::: note\npara\n\npara two\n\n- a\n- b\n\npara three\n:::\n\nafter\n", .all, &.{
        .{ .off = 20, .del = 0, .ins = "x" },
        .{ .off = 38, .del = 0, .ins = ":::\n" }, // closes the div early
        .{ .off = 38, .del = 4, .ins = "" },
    });
    try expectEdits("text[^1]\n\n[^1]: note\n\n    more\n\n    and more\n\nafter\n", .all, &.{
        .{ .off = 30, .del = 0, .ins = "x" },
        .{ .off = 24, .del = 4, .ins = "" },
    });
}

test "change check: shifts and lies" {
    const gpa = t.allocator;
    var a = try parse("a\n\nb\n", .gfm);
    defer a.deinit(gpa);
    var b = try parse("a\n\nxb\n", .gfm);
    defer b.deinit(gpa);
    const edit: zmd.incremental.Edit = .{ .off = 3, .del = 0, .ins = 1 };
    // Honest: only the second paragraph was re-parsed.
    const ok: zmd.Change = .{ .node_start = 3, .old_node_end = 5, .new_node_end = 5, .byte_start = 3, .old_byte_end = 5, .new_byte_end = 6, .full = 0 };
    try t.expectEqual(null, zmd.incremental.check(a.items, 5, b.items, 6, b.items, edit, ok));
    // Claims the edit fell outside what it re-parsed.
    const short: zmd.Change = .{ .node_start = 1, .old_node_end = 3, .new_node_end = 3, .byte_start = 0, .old_byte_end = 3, .new_byte_end = 3, .full = 0 };
    try t.expect(zmd.incremental.check(a.items, 5, b.items, 6, b.items, edit, short) != null);
    // Claims the second paragraph merely moved.
    const lie: zmd.Change = .{ .node_start = 1, .old_node_end = 3, .new_node_end = 3, .byte_start = 0, .old_byte_end = 4, .new_byte_end = 5, .full = 0 };
    try t.expect(zmd.incremental.check(a.items, 5, b.items, 6, b.items, edit, lie) != null);
}

test "shift moves offsets by where they point" {
    const s: zmd.incremental.Shift = .{ .byte_end = 10, .bytes = 3, .node_end = 4, .nodes = -1 };
    const list: zmd.Node = .{ .kind = .list, .parent = 0, .next = 7, .off = 12, .len = 1, .outer_off = 12, .outer_len = 1, .aux_off = 50 };
    const l = s.apply(list);
    try t.expectEqual(@as(u32, 15), l.off);
    try t.expectEqual(@as(u32, 6), l.next);
    try t.expectEqual(@as(u32, 50), l.aux_off); // a start number, not an offset
    // A reference link before the edit whose definition is after it.
    const ref: zmd.Node = .{ .kind = .link, .parent = 2, .next = zmd.none, .off = 3, .len = 1, .outer_off = 2, .outer_len = 3, .aux_off = 40, .aux_len = 2 };
    const r = s.apply(ref);
    try t.expectEqual(@as(u32, 3), r.off);
    try t.expectEqual(@as(u32, 43), r.aux_off);
    try t.expectEqual(zmd.none, r.next);
}

test "all extensions includes every public option" {
    const options: u32 = @bitCast(zmd.Options.all);
    try t.expectEqual(@as(u32, 0x1FFF), options);
    try expectHtml("## Title {#title}\n\n[[page]]\n", .all, "<h2 id=\"title\">Title</h2>\n<p><x-wikilink data-target=\"page\">page</x-wikilink></p>\n");
}

test "structural extensions" {
    const o: zmd.Options = .all;
    // Attributes: headings, paragraphs, standalone lines, spans.
    try expectHtml("## Title {#s1 .appendix}\n", o, "<h2 id=\"s1\" class=\"appendix\">Title</h2>\n");
    try expectHtml("Para {.lead}\n", o, "<p class=\"lead\">Para</p>\n");
    try expectHtml("the set {a, b}\n", o, "<p>the set {a, b}</p>\n");
    try expectHtml("{.x}\n\npara\n", o, "<p>para</p>\n");
    try expectHtml("a [b *c*]{.k} d\n", o, "<p>a <span class=\"k\">b <em>c</em></span> d</p>\n");
    try expectHtml("[x](u){.k}\n", o, "<p><a href=\"u\">x</a>{.k}</p>\n");
    try expectHtml("see [@fig1].\n", o, "<p>see <a href=\"#fig1\">fig1</a>.</p>\n");
    // Fenced divs nest; a bare fence closes the innermost.
    try expectHtml(":::: figure {.wide}\n::: legend\n- a\n:::\ntext\n::::\n", o, "<div class=\"figure wide\">\n<div class=\"legend\">\n<ul>\n<li>a</li>\n</ul>\n</div>\n<p>text</p>\n</div>\n");
    try expectHtml(":::\n", o, "<p>:::</p>\n");
    try expectHtml("```\n:::\n```\n", o, "<pre><code>:::\n</code></pre>\n");
    // Captions and definition lists.
    try expectHtml("| a |\n|---|\n| b |\n\n: Cap\n  more {.c}\n", o, "<table>\n<thead>\n<tr>\n<th>a</th>\n</tr>\n</thead>\n<tbody>\n<tr>\n<td>b</td>\n</tr>\n</tbody>\n</table>\n<p class=\"caption c\">Cap\nmore</p>\n");
    try expectHtml("Term {.t}\n: Def\n\nTwo\n: D2\n\nafter\n", o, "<dl>\n<dt class=\"t\">Term</dt>\n<dd>\n<p>Def</p>\n</dd>\n<dt>Two</dt>\n<dd>\n<p>D2</p>\n</dd>\n</dl>\n<p>after</p>\n");
    // Cell and row attributes.
    try expectHtml("| a {.w} | b |\n|---|---|\n| c {} | d | {.tint}\n", o, "<table>\n<thead>\n<tr>\n<th class=\"w\">a</th>\n<th>b</th>\n</tr>\n</thead>\n<tbody>\n<tr class=\"tint\">\n<td>c</td>\n<td>d</td>\n</tr>\n</tbody>\n</table>\n");
    // Off by default: plain GFM is unchanged.
    try expectHtml("## T {#x}\n", .gfm, "<h2>T {#x}</h2>\n");
    try expectHtml("Term\n: def\n", .gfm, "<p>Term\n: def</p>\n");
}

test "structural extensions stay well-formed on hostile input" {
    const cases = [_][]const u8{
        ":::: a\n::: b\n::: c\n- x\n  ::::\n:::\n",
        "Term\n: d\n:::\n: e\n> q\n: f\n",
        "- Term\n  : def\n\n  : two\n",
        "{.a}\n{.b}\n# h {#\n[x]{.y\n[@]\n[@a b]\n",
        "a\n: b\n    : c\n: d\n| x |\n|---|\n: cap\n",
    };
    for (cases) |c| {
        var nodes = try parse(c, .all);
        nodes.deinit(t.allocator);
    }
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(t.allocator);
    for (0..2000) |_| try big.appendSlice(t.allocator, "::: d\nT\n: x {.a}\n");
    var nodes = try parse(big.items, .all);
    nodes.deinit(t.allocator);
}
