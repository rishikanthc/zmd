//! The resolved document: a parse plus everything a renderer needs that is
//! not markup — the format-neutral middle of zmd's pipeline.
//!
//!   source ──parse──▶ nodes ──doc.build──▶ Doc ──exporter──▶ html / latex / json
//!
//! `Doc.build` parses with the all-extensions preset, merges the frontmatter over the
//! series config (`meta`), then analyses the tree once:
//!   - links `{…}` attribute lines and `: captions` to their blocks;
//!   - numbers parts (I, II), sections (01), subsections (2.1), appendices
//!     (A), figures and captioned tables (3, or A1 inside an appendix), and
//!     assigns ids (part1, s1, s2-1, appA, fig3, tab7, abstract);
//!   - builds the contents (`toc`) and the cross-reference labels;
//!   - numbers footnotes and resolves citations against the bibliography.
//! Exporters read `info[i]` beside `nodes[i]` and never re-derive any of it.
//! Pure and format-neutral: no I/O, no output syntax (math stays TeX;
//! exporters that can't take TeX render it, see exporters/core.zig).

const std = @import("std");
const node = @import("../node.zig");
const attrs = @import("../syntax/attrs.zig");
const yaml = @import("../yaml.zig");
const Parser = @import("../root.zig").Parser;
const numbering = @import("numbering.zig");
const notes = @import("notes.zig");
const citations = @import("citations.zig");
pub const grid_mod = @import("grid.zig");

pub const Cite = citations.Cite;
pub const Ref = citations.Ref;
pub const CiteStyle = citations.CiteStyle;
pub const Note = notes.Note;
pub const toRoman = numbering.toRoman;

const Node = node.Node;
const Kind = node.Kind;
const none = node.none;
const Allocator = std.mem.Allocator;
const Value = yaml.Value;

pub const Options = struct {
    /// Series config; the page frontmatter is merged over it.
    config: Value = .{ .map = &.{} },
    parse: node.Options = .all,
};

/// Parse and resolve `src`. All memory comes from `arena`.
pub fn build(arena: Allocator, src: []const u8, opts: Options) !Doc {
    var parser = Parser.init(arena);
    var nodes: std.ArrayList(Node) = .empty;
    try parser.parse(src, opts.parse, &nodes);
    return resolve(arena, src, nodes.items, opts);
}

/// Resolve an existing parse of `src` (made with `opts.parse`), such as a
/// live `Document`'s: nothing is parsed again. `nodes` is borrowed, not
/// copied, and must outlive the Doc; everything else comes from `arena`.
pub fn resolve(arena: Allocator, src: []const u8, nodes: []const Node, opts: Options) !Doc {
    var d: Doc = .{ .a = arena, .src = src, .nodes = nodes, .opts = opts };
    try d.init();
    // The passes, in order: each reads what the ones before it resolved.
    try numbering.run(&d);
    try notes.run(&d);
    try citations.run(&d);
    return d;
}

pub const Role = enum { none, table_caption, figure_caption, eq_caption, consumed };

pub const Info = struct {
    id: []const u8 = "",
    /// Display number: "01", "2.1", "I", "A", "3", "A1".
    num: []const u8 = "",
    /// caption node attached to this block.
    caption: u32 = none,
    /// `{attrs}` line before this block.
    attrs_line: u32 = none,
    role: Role = .none,
};

/// A contents entry. `node`: the block it points at (a heading, the
/// abstract, the first footnote definition), or none (the references).
pub const TocEntry = struct { kind: enum { entry, sub, sub2, part }, id: []const u8 = "", num: []const u8 = "", text: []const u8, node: u32 = none };

pub const Doc = struct {
    a: Allocator,
    src: []const u8,
    nodes: []const Node,
    /// Series config with the page frontmatter merged over it.
    meta: Value = .{ .map = &.{} },
    opts: Options = .{},
    warnings: std.ArrayList([]const u8) = .empty,
    info: []Info = &.{},
    labels: std.StringHashMapUnmanaged([]const u8) = .empty,
    toc: std.ArrayList(TocEntry) = .empty,
    has_math: bool = false,
    /// Some ```` ```mermaid ```` block: the page draws diagrams.
    has_diagrams: bool = false,
    /// Rendering a YAML-string fragment: node indices aren't the page's.
    frag: bool = false,
    /// Citations by xref node: `[@a; @b]` that name bibliography entries.
    cites: std.AutoHashMapUnmanaged(u32, []const Cite) = .empty,
    /// The reference list: cited entries, in list order.
    refs: std.ArrayList(Ref) = .empty,
    cite_style: CiteStyle = .numeric,
    /// Footnotes in number order (first reference first).
    notes: std.ArrayList(Note) = .empty,

    pub const Cell = grid_mod.Cell;
    pub const Grid = grid_mod.Grid;

    /// A table's cells as a rows × columns grid (see grid.zig).
    pub fn grid(d: *const Doc, i: u32) !Grid {
        return grid_mod.of(d, i);
    }

    pub fn warn(d: *Doc, comptime fmt: []const u8, args: anytype) !void {
        try d.warnings.append(d.a, try std.fmt.allocPrint(d.a, fmt, args));
    }

    // ------------------------------------------------------------ tree access

    pub fn child(d: *const Doc, i: u32) ?u32 {
        const j = i + 1;
        return if (j < d.nodes.len and d.nodes[j].parent == i) j else null;
    }

    pub fn next(d: *const Doc, i: u32) ?u32 {
        const n = d.nodes[i].next;
        return if (n == none) null else n;
    }

    pub fn content(d: *const Doc, i: u32) []const u8 {
        return d.nodes[i].content(d.src);
    }

    pub fn aux(d: *const Doc, i: u32) []const u8 {
        return d.nodes[i].aux(d.src);
    }

    pub fn countChildren(d: *const Doc, i: u32) usize {
        var n: usize = 0;
        var c = d.child(i);
        while (c) |x| : (c = d.next(x)) n += 1;
        return n;
    }

    /// `figure`, `{#x .wide}` from a div's info string `figure {#x .wide}`.
    pub fn divName(d: *const Doc, i: u32) []const u8 {
        const info = d.aux(i);
        const w = std.mem.indexOfAny(u8, info, " \t{") orelse info.len;
        return info[0..w];
    }

    pub fn divAttrs(d: *const Doc, i: u32) []const u8 {
        const info = d.aux(i);
        const w = std.mem.indexOfAny(u8, info, " \t{") orelse info.len;
        return std.mem.trim(u8, info[w..], " \t");
    }

    pub fn isDiv(d: *const Doc, i: u32, name: []const u8) bool {
        return d.nodes[i].kind == .div and std.mem.eql(u8, d.divName(i), name);
    }

    /// `{…}` written right after an image: `![alt](src){width=480 .wide}`.
    pub fn imageAttrs(d: *const Doc, i: u32) []const u8 {
        const o = d.nodes[i].outer(d.src);
        if (o.len < 2 or o[o.len - 1] != '}') return "";
        const k = std.mem.lastIndexOfScalar(u8, o, '{') orelse return "";
        if (k == 0 or (o[k - 1] != ')' and o[k - 1] != ']')) return "";
        return if (attrs.isValid(o[k..])) o[k..] else "";
    }

    /// The image a paragraph holds and nothing else (an implicit figure's
    /// body), if that's what it is.
    pub fn loneImage(d: *const Doc, i: u32) ?u32 {
        if (d.nodes[i].kind != .paragraph) return null;
        var img: ?u32 = null;
        var c = d.child(i);
        while (c) |x| : (c = d.next(x)) switch (d.nodes[x].kind) {
            .image => {
                if (img != null) return null;
                img = x;
            },
            .soft_break, .hard_break => {},
            .text => if (std.mem.trim(u8, d.nodes[x].content(d.src), " \t").len > 0) return null,
            else => return null,
        };
        return img;
    }

    /// The lines of a code, math or HTML block, each with its indent and a
    /// newline, allocated in the document's arena.
    pub fn codeText(d: *const Doc, i: u32) ![]const u8 {
        return d.codeTextAlloc(d.a, i);
    }

    /// `codeText`, allocated with `a` (an exporter's arena).
    pub fn codeTextAlloc(d: *const Doc, a: Allocator, i: u32) ![]const u8 {
        var len: usize = 0;
        var c = d.child(i);
        while (c) |x| : (c = d.next(x)) len += d.nodes[x].flags + d.nodes[x].len + 1;
        const buf = try a.alloc(u8, len);
        var k: usize = 0;
        c = d.child(i);
        while (c) |x| : (c = d.next(x)) {
            const indent = d.nodes[x].flags;
            @memset(buf[k..][0..indent], ' ');
            k += indent;
            const line = d.content(x);
            @memcpy(buf[k..][0..line.len], line);
            k += line.len;
            buf[k] = '\n';
            k += 1;
        }
        return buf;
    }

    /// A fenced block's language: the info string's first word.
    pub fn codeLang(d: *const Doc, i: u32) []const u8 {
        const info = std.mem.trim(u8, d.aux(i), " \t");
        return info[0 .. std.mem.indexOfAny(u8, info, " \t{") orelse info.len];
    }

    /// The `{…}` after a fenced block's language (```` ```mermaid {.wide} ````).
    pub fn codeAttrs(d: *const Doc, i: u32) []const u8 {
        const info = std.mem.trim(u8, d.aux(i), " \t");
        const k = std.mem.indexOfScalar(u8, info, '{') orelse return "";
        if (k == 0 or info[info.len - 1] != '}') return "";
        return if (attrs.isValid(info[k..])) info[k..] else "";
    }

    /// A diagram's attribute texts: its `{…}` line, the fence's `{…}` and the
    /// caption's trailing `{…}` (later ids win).
    pub fn diagramAttrs(d: *const Doc, i: u32) [3][]const u8 {
        const cap = d.info[i].caption;
        return .{ d.lineAttrs(i), d.codeAttrs(i), if (cap != none) d.aux(cap) else "" };
    }

    /// A ```` ```mermaid ```` block: a diagram, drawn from its source (in the
    /// page, by Mermaid). A `: caption` after it makes it a numbered figure.
    pub fn isDiagram(d: *const Doc, i: u32) bool {
        return d.nodes[i].kind == .code_block and std.mem.eql(u8, d.codeLang(i), "mermaid");
    }

    /// A paragraph that is an implicit figure: a lone image with a caption.
    pub fn isImplicitFigure(d: *const Doc, i: u32) bool {
        return d.nodes[i].kind == .paragraph and d.info[i].caption != none;
    }

    /// Plain text of a node's inline descendants (for the contents, titles).
    pub fn plainText(d: *const Doc, i: u32) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        const end = d.subtreeEnd(i);
        var j = i + 1;
        while (j < end) : (j += 1) {
            const n = d.nodes[j];
            switch (n.kind) {
                .text => try buf.appendSlice(d.a, n.content(d.src)),
                .soft_break => try buf.append(d.a, ' '),
                .entity => try buf.appendSlice(d.a, n.content(d.src)),
                else => {},
            }
        }
        return buf.items;
    }

    pub fn subtreeEnd(d: *const Doc, i: u32) u32 {
        var j = i + 1;
        while (j < d.nodes.len) : (j += 1) {
            var p = d.nodes[j].parent;
            while (p != none and p > i) p = d.nodes[p].parent;
            if (p != i) break;
        }
        return @intCast(j);
    }

    // -------------------------------------------------------------- analysis

    fn init(d: *Doc) !void {
        d.info = try d.a.alloc(Info, d.nodes.len);
        @memset(d.info, .{});
        var fm_val: Value = .{ .map = &.{} };
        if (d.nodes.len > 1 and d.nodes[1].kind == .frontmatter) {
            var diag: yaml.Diagnostic = .{};
            const fm = d.src[d.nodes[1].off..][0..d.nodes[1].len];
            fm_val = yaml.parse(d.a, fm, &diag) catch |e| {
                try d.warn("frontmatter line {d}: {s}", .{ diag.line, diag.msg });
                return e;
            };
        }
        d.meta = try Value.merge(d.a, d.opts.config, fm_val);
    }

    // ------------------------------------------------- footnotes, citations

    /// The cited works an xref names, or null for a cross-reference.
    pub fn citesOf(d: *const Doc, i: u32) ?[]const Cite {
        return d.cites.get(i);
    }

    /// Attribute text that applies to a block: its `{…}` line, plus a table
    /// caption's trailing attributes. Joined with a space.
    pub fn blockAttrs(d: *const Doc, i: u32) []const u8 {
        const al = d.info[i].attrs_line;
        const cap = d.info[i].caption;
        const line = if (al != none) d.content(al) else "";
        const capa = if (cap != none and d.nodes[i].kind == .table) d.aux(cap) else "";
        if (capa.len == 0) return line;
        if (line.len == 0) return capa;
        return std.mem.concat(d.a, u8, &.{ line, " ", capa }) catch line;
    }

    /// Attribute text for an implicit figure: its `{…}` line, the image's
    /// own `{…}` and the caption's trailing `{…}`, joined with a space.
    pub fn figureAttrs(d: *const Doc, i: u32) []const u8 {
        const al = d.info[i].attrs_line;
        const cap = d.info[i].caption;
        const img = d.loneImage(i) orelse return "";
        const parts = [_][]const u8{
            if (al != none) d.content(al) else "",
            d.imageAttrs(img),
            if (cap != none) d.aux(cap) else "",
        };
        var buf: std.ArrayList(u8) = .empty;
        for (parts) |p| if (p.len > 0) {
            if (buf.items.len > 0) buf.append(d.a, ' ') catch {};
            buf.appendSlice(d.a, p) catch {};
        };
        return buf.items;
    }

    // ------------------------------------------------------------------ math

    pub fn mathTex(d: *const Doc, i: u32) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        var c = d.child(i);
        const sep: u8 = if (d.nodes[i].kind == .math_block) '\n' else ' ';
        while (c) |x| : (c = d.next(x)) {
            if (buf.items.len > 0) try buf.append(d.a, sep);
            try buf.appendNTimes(d.a, ' ', if (d.nodes[i].kind == .math_block) d.nodes[x].flags else 0);
            try buf.appendSlice(d.a, d.content(x));
        }
        return buf.items;
    }

    /// Attribute text from the `{…}` line before a block, if any.
    pub fn lineAttrs(d: *const Doc, i: u32) []const u8 {
        if (d.frag) return "";
        const al = d.info[i].attrs_line;
        return if (al != none) d.content(al) else "";
    }

    pub fn str(d: *const Doc, key: []const u8) []const u8 {
        return d.meta.getStr(key) orelse "";
    }

    /// Parse a snippet of inline Markdown (a YAML field: byline, title …) as
    /// a document that shares this one's metadata and cross-reference labels.
    pub fn fragment(d: *const Doc, text: []const u8) !Doc {
        const src = try inlineOnly(d.a, text);
        var p = Parser.init(d.a);
        var nodes: std.ArrayList(Node) = .empty;
        try p.parse(src, d.opts.parse, &nodes);
        const info = try d.a.alloc(Info, nodes.items.len);
        @memset(info, .{});
        return .{ .a = d.a, .src = src, .nodes = nodes.items, .meta = d.meta, .opts = d.opts, .info = info, .labels = d.labels, .frag = true };
    }
};

/// `text` with any line that would open a block escaped, so it parses as one
/// paragraph: a heading's text `1. Introduction` is not a list, `- x` not a
/// bullet, `# x` not a heading, `> x` not a quote, a fence not code. Returns
/// `text` itself when nothing needs escaping.
fn inlineOnly(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    var copied: usize = 0;
    while (start <= text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        var i = start;
        while (i < end and i - start < 3 and text[i] == ' ') i += 1; // up to 3 spaces still open a block
        if (blockMark(text[i..end])) |at| {
            try out.appendSlice(a, text[copied .. i + at]);
            try out.append(a, '\\');
            copied = i + at;
        }
        start = end + 1;
    }
    if (copied == 0 and out.items.len == 0) return text;
    try out.appendSlice(a, text[copied..]);
    return out.toOwnedSlice(a);
}

/// Where to put a backslash in `line` so it opens no block, or null.
fn blockMark(line: []const u8) ?usize {
    if (line.len == 0) return null;
    const spaceAfter = struct {
        fn f(l: []const u8, k: usize) bool {
            return k >= l.len or l[k] == ' ' or l[k] == '\t';
        }
    }.f;
    switch (line[0]) {
        '-', '+', '*' => if (spaceAfter(line, 1) or std.mem.startsWith(u8, line, "---") or std.mem.startsWith(u8, line, "***")) return 0,
        '_' => if (std.mem.startsWith(u8, line, "___")) return 0,
        '>' => return 0,
        '#' => {
            var k: usize = 0;
            while (k < line.len and line[k] == '#') k += 1;
            if (k <= 6 and spaceAfter(line, k)) return 0;
        },
        '`', '~' => if (line.len >= 3 and line[1] == line[0] and line[2] == line[0]) return 0,
        '0'...'9' => {
            var k: usize = 0;
            while (k < line.len and k < 10 and std.ascii.isDigit(line[k])) k += 1;
            if (k < line.len and (line[k] == '.' or line[k] == ')') and spaceAfter(line, k + 1)) return k;
        },
        else => {},
    }
    return null;
}

test "a fragment is inline: text that would open a block stays text" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "1. Introduction", "1\\. Introduction" },
        .{ "12) Twelve", "12\\) Twelve" },
        .{ "1.1 Motivation", "1.1 Motivation" },
        .{ "- dash", "\\- dash" },
        .{ "# not a heading", "\\# not a heading" },
        .{ "#hashtag", "#hashtag" },
        .{ "> quoted", "\\> quoted" },
        .{ "```", "\\```" },
        .{ "plain *emphasis*", "plain *emphasis*" },
        .{ "first\n2. second", "first\n2\\. second" },
    };
    for (cases) |c| {
        const got = try inlineOnly(a, c[0]);
        defer if (got.ptr != c[0].ptr) a.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

pub fn idOf(block: []const u8) []const u8 {
    var it = attrs.Iterator.init(block);
    while (it.next() catch null) |a| if (a.kind == .id) return a.key;
    return "";
}

test "footnotes and citations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const d = try build(arena.allocator(),
        \\---
        \\references:
        \\  - id: smith
        \\    author: [Jane Smith, John Doe]
        \\    title: On Graphs
        \\    year: 2020
        \\  - id: irs
        \\    author: {family: IRS}
        \\    title: Rev. Proc. 2015-13
        \\    issued: 2015-01-16
        \\---
        \\## A
        \\
        \\B[^z] then A[^a] and B again[^z]. See [@irs, p. 4] and [@smith; @irs] and [@s1].
        \\
        \\[^a]: Note a.
        \\[^z]: Note z.
        \\[^unused]: Never cited.
        \\
    , .{});
    try std.testing.expectEqual(@as(usize, 2), d.notes.items.len);
    try std.testing.expectEqualStrings("z", d.notes.items[0].label);
    try std.testing.expect(d.notes.items[0].def != none);
    try std.testing.expectEqual(@as(usize, 2), d.refs.items.len);
    try std.testing.expectEqualStrings("irs", d.refs.items[0].key);
    try std.testing.expectEqualStrings("2015", d.refs.items[0].year);
    try std.testing.expectEqualStrings("Smith and Doe", d.refs.items[1].short);
    var texts: std.ArrayList([]const u8) = .empty;
    for (d.nodes, 0..) |n, i| if (n.kind == .xref) {
        if (d.citesOf(@intCast(i))) |cs| for (cs) |c| try texts.append(arena.allocator(), c.text);
    };
    try std.testing.expectEqualStrings("1, p. 4", texts.items[0]);
    try std.testing.expectEqualStrings("2", texts.items[1]);
    try std.testing.expectEqualStrings("1", texts.items[2]);
    try std.testing.expectEqual(@as(usize, 3), texts.items.len); // [@s1] stays a cross-reference
    try std.testing.expectEqual(@as(usize, 1), d.warnings.items.len); // the unused footnote
}

test "numbering helpers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("XIV", try toRoman(arena.allocator(), 14));
}

test "resolution" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const d = try build(arena.allocator(),
        \\---
        \\title: T
        \\---
        \\# Part
        \\
        \\## A
        \\
        \\### B
        \\
        \\| x |
        \\|---|
        \\| ^ |
        \\
        \\: cap
        \\
        \\## C {.appendix}
        \\
        \\| y |
        \\|---|
        \\| z |
        \\
        \\: cap
    , .{});
    try std.testing.expectEqualStrings("T", d.str("title"));
    try std.testing.expectEqualStrings("Part I", d.labels.get("part1").?);
    try std.testing.expectEqualStrings("Section 01", d.labels.get("s1").?);
    try std.testing.expectEqualStrings("Section 1.1", d.labels.get("s1-1").?);
    try std.testing.expectEqualStrings("Table 1", d.labels.get("tab1").?);
    try std.testing.expectEqualStrings("Appendix A", d.labels.get("appA").?);
    try std.testing.expectEqualStrings("Table A1", d.labels.get("tabA1").?);
    try std.testing.expectEqual(@as(usize, 4), d.toc.items.len);
}

test "three numbered levels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const d = try build(arena.allocator(), "## A\n\n### B\n\n#### C\n\n#### D\n\n### E\n\n## F\n\n#### orphan\n", .{});
    try std.testing.expectEqualStrings("Section 1.1.2", d.labels.get("s1-1-2").?);
    try std.testing.expectEqualStrings("Section 1.2", d.labels.get("s1-2").?);
    try std.testing.expectEqualStrings("Section 02", d.labels.get("s2").?);
    try std.testing.expect(d.labels.get("s2-0-1") == null);
    try std.testing.expectEqual(@as(usize, 6), d.toc.items.len);
}

test "parts: none keeps # out of the contents; unnumbered lists them by text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const body = "# One {toc=\"First\"}\n\n## A\n\n### A.1\n\n# Two\n\n## B\n";
    const none_doc = try build(arena.allocator(), "---\nnumbering:\n  parts: none\n---\n" ++ body, .{});
    for (none_doc.toc.items) |e| try std.testing.expect(e.kind != .part);
    try std.testing.expectEqual(@as(usize, 3), none_doc.toc.items.len);

    const d = try build(arena.allocator(), "---\nnumbering:\n  parts: unnumbered\n---\n" ++ body, .{});
    const t = d.toc.items;
    try std.testing.expectEqual(@as(usize, 5), t.len);
    try std.testing.expect(t[0].kind == .part);
    try std.testing.expectEqualStrings("part1", t[0].id);
    try std.testing.expectEqualStrings("First", t[0].text); // the toc= label
    try std.testing.expectEqualStrings("", t[0].num);
    try std.testing.expect(t[1].kind == .entry and t[2].kind == .sub);
    try std.testing.expectEqualStrings("Two", t[3].text);
    try std.testing.expectEqualStrings("Two", d.labels.get("part2").?); // a reference shows the heading
    // numbered parts keep their label, and now carry their id
    const n = try build(arena.allocator(), body, .{});
    try std.testing.expectEqualStrings("Part I · First", n.toc.items[0].text);
    try std.testing.expectEqualStrings("part1", n.toc.items[0].id);
}
