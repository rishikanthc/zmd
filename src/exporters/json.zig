//! JSON exporter: the resolved document as data, for tools that render or
//! inspect it outside Zig (a web front end, an agent, another exporter).
//!
//!   { "meta": {…frontmatter merged over config…},
//!     "toc": [{"kind": "entry|sub|sub2|part", "id", "num", "text", "pos"?}],
//!       ("pos": the source offset of the block it points at, UTF-8 bytes)
//!     "labels": {"s1": "Section 01", "fig2": "Figure 2", …},
//!     "body": {"kind": "document", "children": [ node, … ]} }
//!
//! A node: {"kind", "children"?} plus, where they apply: "pos" (blocks: the
//! source range [start, end) in UTF-8 bytes, markup included), "text" (text, code
//! and html leaves, code/math lines joined by "\n"), "level", "id", "num",
//! "attrs" (raw `{…}`, images too), "name" (container), "info" (code), "dest" (links),
//! "label" (xrefs), "target" and "text" (wiki links), "role" (caption), "align" (cells), "html" (rendered math).
//! Top level also: "citation_style" (numeric|author-year), "notes" [{num,
//! label}] (footnotes by number; definitions are footnote_def nodes with the
//! same "num") and "references" [{num, key, authors, short, year, title,
//! container, publisher, url, note}] (cited entries, in list order). An xref
//! that cites carries "cites" [{key, text, locator}] instead of "id".
//! Lists carry "ordered", "start", "tight"; list items "task" (open|checked);
//! callouts "callout" (note|tip|…) and "title"; footnotes "label"; math
//! "display". Tables carry "table_attrs" (attribute line and caption attributes); rows a
//! "group" (grp-start / grp-cont); cells "rowspan", "colspan", "hidden" with
//! the `^` / `<` merge markers resolved.
//! Iterative — nesting depth costs heap, not stack.

const std = @import("std");
const node = @import("../node.zig");
const yaml = @import("../yaml.zig");
const Doc = @import("../doc/root.zig").Doc;
const core = @import("core.zig");

const Allocator = std.mem.Allocator;
const none = node.none;

pub const Options = struct {
    /// Adds rendered math as "html" beside the TeX (KaTeX at build time).
    math: ?core.MathRenderer = null,
};

/// Export `d`'s contents alone, `{"toc": [...]}`: for a live editor that
/// lists them as the text changes (no body to build).
pub fn renderToc(arena: Allocator, d: *const Doc) ![]const u8 {
    var j: J = .{ .a = arena };
    try j.raw("{\"toc\":");
    try j.toc(d);
    try j.raw("}");
    return j.out.items;
}

/// Export `d` as JSON.
pub const Output = core.Output;

pub fn render(arena: Allocator, d: *const Doc, opts: Options) !Output {
    var sink: core.Sink = .{ .a = arena };
    var j: J = .{ .a = arena };
    if (opts.math != null) j.math = try core.renderMath(&sink, d, opts.math);
    try j.raw("{\"meta\":");
    try j.value(d.meta);
    try j.raw(",\"toc\":");
    try j.toc(d);
    try j.raw(",\"labels\":{");
    var it = d.labels.iterator();
    var first = true;
    while (it.next()) |kv| {
        if (!first) try j.raw(",");
        first = false;
        try j.str(kv.key_ptr.*);
        try j.raw(":");
        try j.str(kv.value_ptr.*);
    }
    try j.raw("},\"citation_style\":");
    try j.str(if (d.cite_style == .numeric) "numeric" else "author-year");
    try j.raw(",\"notes\":[");
    for (d.notes.items, 0..) |note, k| {
        if (k > 0) try j.raw(",");
        try j.out.print(j.a, "{{\"num\":{d},\"label\":", .{note.num});
        try j.str(note.label);
        try j.raw("}");
    }
    try j.raw("],\"references\":[");
    for (d.refs.items, 0..) |r, k| {
        if (k > 0) try j.raw(",");
        try j.out.print(j.a, "{{\"num\":{d}", .{r.num});
        try j.field("key", r.key);
        inline for (.{ "authors", "short", "year", "title", "container", "publisher", "url", "note" }) |f| {
            if (@field(r, f).len > 0) try j.field(f, @field(r, f));
        }
        try j.raw("}");
    }
    try j.raw("],\"body\":");
    try j.tree(d);
    try j.raw("}\n");
    sink.buf = j.out;
    return sink.output(d);
}

const J = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    math: core.MathMap = .empty,

    fn raw(j: *J, s: []const u8) !void {
        try j.out.appendSlice(j.a, s);
    }

    /// The contents: `[{"kind", "id", "num", "text", "pos"?}, …]`.
    fn toc(j: *J, d: *const Doc) !void {
        try j.raw("[");
        for (d.toc.items, 0..) |e, k| {
            if (k > 0) try j.raw(",");
            try j.raw("{\"kind\":");
            try j.str(@tagName(e.kind));
            try j.raw(",\"id\":");
            try j.str(e.id);
            try j.raw(",\"num\":");
            try j.str(e.num);
            try j.raw(",\"text\":");
            try j.str(e.text);
            if (e.node != none and !d.frag) try j.out.print(j.a, ",\"pos\":{d}", .{d.nodes[e.node].outer_off});
            try j.raw("}");
        }
        try j.raw("]");
    }

    fn str(j: *J, s: []const u8) !void {
        try j.out.append(j.a, '"');
        for (s) |c| switch (c) {
            '"' => try j.raw("\\\""),
            '\\' => try j.raw("\\\\"),
            '\n' => try j.raw("\\n"),
            '\r' => try j.raw("\\r"),
            '\t' => try j.raw("\\t"),
            0...8, 11, 12, 14...0x1f => try j.out.print(j.a, "\\u{x:0>4}", .{c}),
            else => try j.out.append(j.a, c),
        };
        try j.out.append(j.a, '"');
    }

    fn field(j: *J, key: []const u8, val: []const u8) !void {
        try j.raw(",\"");
        try j.raw(key);
        try j.raw("\":");
        try j.str(val);
    }

    fn value(j: *J, v: yaml.Value) !void {
        return yaml.writeJson(j.a, &j.out, v);
    }

    /// A ```` ```yaml ```` block inside `::: widget`: the widget's data,
    /// as JSON text in a "data" field (what the HTML puts in its JSON island).
    /// A ```` ```json ```` block needs no help: its text is the data.
    fn widgetData(j: *J, d: *const Doc, i: u32) !void {
        const n = d.nodes[i];
        if (n.parent == none or !d.isDiv(n.parent, "widget")) return;
        if (!std.mem.eql(u8, std.mem.trim(u8, d.aux(i), " \t"), "yaml")) return;
        var buf: std.ArrayList(u8) = .empty;
        var c = d.child(i);
        while (c) |x| : (c = d.next(x)) {
            try buf.appendNTimes(j.a, ' ', d.nodes[x].flags);
            try buf.appendSlice(j.a, d.content(x));
            try buf.append(j.a, '\n');
        }
        var diag: yaml.Diagnostic = .{};
        const v = yaml.parse(j.a, buf.items, &diag) catch return;
        // as JSON text, so the reader keeps the keys in their written order
        var text: std.ArrayList(u8) = .empty;
        try yaml.writeJson(j.a, &text, v);
        try j.field("data", text.items);
    }

    /// Leaves whose children are line/piece `text` nodes: their text is a field.
    fn textual(k: node.Kind) bool {
        return switch (k) {
            .code_block, .math_block, .html_block, .frontmatter, .code_span, .math_span, .html_inline => true,
            else => false,
        };
    }

    fn tree(j: *J, d: *const Doc) !void {
        var stack: std.ArrayList(u32) = .empty;
        // Resolved table grids: merge markers become spans, rows get groups.
        var cells: std.AutoHashMapUnmanaged(u32, Doc.Cell) = .empty;
        var groups: std.AutoHashMapUnmanaged(u32, []const u8) = .empty;
        var i: u32 = 0;
        while (i < d.nodes.len) {
            const n = d.nodes[i];
            if (i > 0) {
                while (stack.items.len > 0 and stack.items[stack.items.len - 1] != n.parent) {
                    _ = stack.pop();
                    try j.raw("]}");
                }
                if (d.child(n.parent) != i) try j.raw(",");
            }
            try j.raw("{\"kind\":");
            try j.str(@tagName(n.kind));
            if (n.kind.isBlock() and !d.frag) try j.out.print(j.a, ",\"pos\":[{d},{d}]", .{ n.outer_off, n.outer_off + n.outer_len });
            const inf = d.info[i];
            if (inf.id.len > 0) try j.field("id", inf.id);
            if (inf.num.len > 0) try j.field("num", inf.num);
            if (inf.role != .none) try j.field("role", @tagName(inf.role));
            switch (n.kind) {
                .heading => try j.out.print(j.a, ",\"level\":{d}", .{n.flags & 7}),
                .table => {
                    const g = try d.grid(i);
                    for (g.rows, 0..) |row, ri| {
                        for (row) |cell| if (cell.node != none) try cells.put(j.a, cell.node, cell);
                        const grp = g.rowGroup(d, ri);
                        if (grp.len > 0 and row.len > 0 and row[0].node != none) try groups.put(j.a, d.nodes[row[0].node].parent, grp);
                    }
                    const ba = d.blockAttrs(i);
                    if (ba.len > 0) try j.field("table_attrs", ba);
                },
                .table_row => if (groups.get(i)) |grp| try j.field("group", grp),
                .table_cell => {
                    if (n.flags != 0) try j.field("align", @tagName(@as(node.Align, @fromBackingInt(@intCast(n.flags)))));
                    if (cells.get(i)) |cell| {
                        if (cell.hidden) try j.raw(",\"hidden\":true");
                        if (cell.rowspan > 1) try j.out.print(j.a, ",\"rowspan\":{d}", .{cell.rowspan});
                        if (cell.colspan > 1) try j.out.print(j.a, ",\"colspan\":{d}", .{cell.colspan});
                    }
                },
                .div => {
                    try j.field("name", d.divName(i));
                    if (d.divAttrs(i).len > 0) try j.field("attrs", d.divAttrs(i));
                },
                .code_block => {
                    if (n.aux_len > 0) try j.field("info", d.aux(i));
                    try j.widgetData(d, i);
                },
                .list => {
                    if (n.flags & node.list_ordered != 0) try j.out.print(j.a, ",\"ordered\":true,\"start\":{d}", .{n.aux_off});
                    if (n.flags & node.list_tight != 0) try j.raw(",\"tight\":true");
                },
                .list_item => if (n.flags & node.item_task != 0) {
                    try j.raw(if (n.flags & node.item_checked != 0) ",\"task\":\"checked\"" else ",\"task\":\"open\"");
                },
                .block_quote => if (n.flags != 0) {
                    try j.field("callout", @tagName(@as(node.Callout, @fromBackingInt(@intCast(n.flags)))));
                    if (n.aux_len > 0) try j.field("title", d.aux(i));
                },
                .footnote_def, .footnote_ref => if (n.aux_len > 0) try j.field("label", d.aux(i)),
                .math_span, .math_block => if (n.flags & node.math_display != 0) try j.raw(",\"display\":true"),
                .link, .autolink => try j.field("dest", d.aux(i)),
                .image => {
                    try j.field("dest", d.aux(i));
                    // `![alt](src){width=480 .wide}`
                    const ia = d.imageAttrs(i);
                    if (ia.len > 0) try j.field("attrs", ia);
                },
                .wikilink => {
                    try j.field("target", d.aux(i));
                    try j.field("text", d.content(i)); // the label: `[[target|label]]`, else the target
                },
                .xref => if (d.citesOf(i)) |cites| {
                    try j.raw(",\"cites\":[");
                    for (cites, 0..) |c, k| {
                        if (k > 0) try j.raw(",");
                        try j.raw("{\"key\":");
                        try j.str(c.key);
                        try j.field("text", c.text);
                        if (c.locator.len > 0) try j.field("locator", c.locator);
                        try j.raw("}");
                    }
                    try j.raw("]");
                } else {
                    try j.field("id", d.aux(i));
                    if (d.labels.get(d.aux(i))) |l| try j.field("label", l);
                },
                .text, .entity => try j.field("text", d.content(i)),
                else => {},
            }
            switch (n.kind) {
                .heading, .paragraph, .caption, .def_term, .table_row, .table_cell, .span => if (n.aux_len > 0) try j.field("attrs", d.aux(i)),
                else => {},
            }
            const lattrs = d.lineAttrs(i);
            if (lattrs.len > 0) try j.field("line_attrs", lattrs);
            if (textual(n.kind)) {
                const text = if (n.kind == .math_span or n.kind == .math_block) try d.mathTex(i) else try joined(d, i);
                try j.field("text", text);
                if (j.math.get(i)) |h| try j.field("html", h);
                try j.raw("}");
                i = d.subtreeEnd(i);
                continue;
            }
            if (d.child(i) != null) {
                try j.raw(",\"children\":[");
                try stack.append(j.a, i);
            } else try j.raw("}");
            i += 1;
        }
        while (stack.pop()) |_| try j.raw("]}");
    }

    fn joined(d: *const Doc, i: u32) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        var c = d.child(i);
        const sep: []const u8 = switch (d.nodes[i].kind) {
            .code_span => " ",
            else => "\n",
        };
        while (c) |x| : (c = d.next(x)) {
            if (buf.items.len > 0) try buf.appendSlice(d.a, sep);
            try buf.appendNTimes(d.a, ' ', if (d.nodes[i].kind.isBlock()) d.nodes[x].flags else 0);
            try buf.appendSlice(d.a, d.content(x));
        }
        return buf.items;
    }
};

test "json export" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const d = try @import("../doc/root.zig").build(arena.allocator(), "---\ntitle: T\n---\n## A {.x}\n\nSee [@s1] and `c`.\n", .{});
    const out = (try render(arena.allocator(), &d, .{})).bytes;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), out, .{});
    try std.testing.expectEqualStrings("T", parsed.object.get("meta").?.object.get("title").?.string);
    const body = parsed.object.get("body").?.object.get("children").?.array.items;
    try std.testing.expectEqualStrings("heading", body[1].object.get("kind").?.string);
    try std.testing.expectEqualStrings("s1", body[1].object.get("id").?.string);
    try std.testing.expectEqualStrings("{.x}", body[1].object.get("attrs").?.string);
    // Blocks carry their source range.
    const pos = body[1].object.get("pos").?.array.items;
    try std.testing.expectEqual(@as(i64, 17), pos[0].integer);
    try std.testing.expectEqual(@as(i64, 26), pos[1].integer);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"label\":\"Section 01\"") != null);
}

test "json export: widget data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const d = try @import("../doc/root.zig").build(arena.allocator(), "::: widget {name=g}\n```yaml\nnodes:\n  - {id: a, n: 2}\n```\n:::\n", .{});
    const out = (try render(arena.allocator(), &d, .{})).bytes;
    try std.testing.expect(std.mem.indexOf(u8, out, "\"data\":\"{\\\"nodes\\\":[{\\\"id\\\":\\\"a\\\",\\\"n\\\":2}]}\"") != null);
}

test "json contents: entries point at their blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src = "## A\n\nText[^1].\n\n### A.1\n\n[^1]: A note.\n";
    const d = try @import("../doc/root.zig").build(arena.allocator(), src, .{});
    const out = try renderToc(arena.allocator(), &d);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), out, .{});
    const toc = parsed.object.get("toc").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), toc.len);
    try std.testing.expectEqualStrings("01", toc[0].object.get("num").?.string);
    try std.testing.expectEqual(@as(i64, 0), toc[0].object.get("pos").?.integer);
    try std.testing.expectEqualStrings("1.1", toc[1].object.get("num").?.string);
    try std.testing.expectEqual(@as(i64, @intCast(std.mem.indexOf(u8, src, "### A.1").?)), toc[1].object.get("pos").?.integer);
    try std.testing.expectEqualStrings("notes", toc[2].object.get("id").?.string);
    try std.testing.expectEqual(@as(i64, @intCast(std.mem.indexOf(u8, src, "[^1]:").?)), toc[2].object.get("pos").?.integer);
    // the whole export lists the same contents
    const full = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), (try render(arena.allocator(), &d, .{})).bytes, .{});
    try std.testing.expectEqual(@as(usize, 3), full.object.get("toc").?.array.items.len);
}
