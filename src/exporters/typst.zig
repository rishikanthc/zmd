//! Typst exporter: a resolved document → vanilla Typst markup.
//!
//! Native Typst for what Typst has a form for (lists, terms, tables that
//! break across pages, footnotes, links and labels, emphasis), and hook
//! functions for what a style should decide, so that a template can give
//! them a look without touching the exporter:
//!
//!   ## Intro                 #zmd-heading(2, num: "01")[Intro] <s1>
//!   ::: name {.c k=v}        #zmd-block("name", classes: ("c",), attrs: ("k": "v"))[…]
//!   [text]{.cls}             #zmd-span(("cls",))[text]
//!   > [!TIP] Title           #zmd-callout("tip", [Title])[…]
//!   $x$ / $$…$$              #zmd-math("x") / #zmd-equation(…)[#zmd-math("…", display: true)]
//!   ::: figure, tables       #zmd-figure(…)[…], #zmd-table(…, table(…))
//!   ```{=svg}                #zmd-svg("<svg …>")
//!
//! The vanilla `prelude` defines every hook plainly; a style redefines the
//! ones it cares about after it (`Options.preamble`, or an `#import … : *`
//! there), since a later `#let` shadows an earlier one. Math stays TeX (a
//! string): the prelude shows it as code, a template typesets it (with the
//! `mitex` package, say).
//!
//! Numbers are the resolved document's ("01", "2.1", "A1", "Table 3"), passed
//! to the hooks as strings; a cross-reference is a link to its target's label
//! with the same text the HTML shows.
//!
//!   const out = try zmd.exporters.typst.render(arena, &doc, .{ .standalone = true });

const std = @import("std");
const node = @import("../node.zig");
const attrs = @import("../syntax/attrs.zig");
const doc_mod = @import("../doc/root.zig");
const core = @import("core.zig");
const rawFormat = @import("html.zig").rawFormat;
const widgets = @import("widgets.zig");

const Doc = doc_mod.Doc;
const Kind = node.Kind;
const none = node.none;
const Allocator = std.mem.Allocator;

pub const Extension = core.Extension(Writer);
pub const UrlKind = core.UrlKind;
pub const Resolved = core.Resolved;
pub const UrlResolver = core.UrlResolver;
pub const Output = core.Output;

pub const Options = struct {
    /// Consulted in order before the vanilla rendering of every node.
    extensions: []const Extension = &.{},
    /// Rewrites link and image destinations (to paths Typst can read).
    url: ?UrlResolver = null,
    /// A whole document (prelude, title, body) rather than the body alone.
    standalone: bool = false,
    /// Typst after the prelude: a style's imports and hook definitions.
    preamble: []const u8 = "",
    /// Tables span the line: columns get shares of it (`fr`) even when their
    /// text would fit at natural widths.
    table_fill: bool = false,
    /// The line, in characters of a table's type: past it, columns wrap.
    table_line: f64 = 90,
    /// Draws ```` ```mermaid ```` blocks as SVG; without one they stay code.
    diagrams: ?core.DiagramRenderer = null,
};

/// Export `d` as Typst.
pub fn render(arena: Allocator, d: *const Doc, opts: Options) !Output {
    var w = try Writer.init(arena, d, opts);
    try w.document();
    return w.out.output(d);
}

/// The vanilla hooks: plain Typst, so an unstyled export compiles and reads.
pub const prelude =
    \\// ---- zmd hooks: a style redefines these after the prelude.
    \\#let zmd-document(title: none, author: (), body) = {
    \\  set document(title: title, author: author)
    \\  body
    \\}
    \\#let zmd-title(title: none, subtitle: none, authors: (), date: none) = {
    \\  if title != none { align(center, text(1.6em, strong(title))) }
    \\  if subtitle != none { align(center, text(1.15em, subtitle)) }
    \\  if authors.len() > 0 { align(center, authors.join(", ")) }
    \\  if date != none { align(center, date) }
    \\}
    \\#let zmd-heading(level, num: none, kicker: none, attrs: (:), body) = heading(level: level, numbering: none, if num == none { body } else [#num#h(0.6em)#body])
    \\#let zmd-block(name, classes: (), attrs: (:), title: none, body) = block(width: 100%, { if title != none { strong(title); parbreak() }; body })
    \\#let zmd-span(classes, body) = body
    \\#let zmd-callout(kind, title, body) = block(width: 100%, inset: (left: 1em, y: 0.4em), stroke: (left: 1pt + gray), { strong(title); parbreak(); body })
    \\#let zmd-quote(body) = quote(block: true, body)
    \\#let zmd-math(tex, display: false) = if display { align(center, raw(tex)) } else { raw(tex) }
    \\#let zmd-equation(num: none, caption: none, attrs: (:), body) = block(width: 100%, { body; if caption != none { align(center, text(0.9em, caption)) } })
    \\#let zmd-figure(num: none, caption: none, attrs: (:), body) = figure(body, numbering: none, caption: if caption != none { if num != none [Figure #num. #caption] else { caption } })
    \\#let zmd-cell(classes: (), rowspan: 1, colspan: 1, body) = table.cell(rowspan: rowspan, colspan: colspan, body)
    \\#let zmd-table(num: none, caption: none, columns: 1, classes: (), attrs: (:), body) = figure(body, numbering: none, kind: table, caption: if caption != none { figure.caption(position: top, if num != none [Table #num. #caption] else { caption }) })
    \\#let zmd-code(lang, text) = raw(text, lang: lang, block: true)
    \\#let zmd-svg(src) = image(bytes(src), format: "svg", width: 100%)
    \\// a drawn diagram at its own size (an SVG's px are CSS px, 0.75pt), up to the line's
    \\#let zmd-diagram(src) = layout(size => {
    \\  let w = measure(image(bytes(src), format: "svg")).width * 0.75
    \\  align(center, image(bytes(src), format: "svg", width: calc.min(w, size.width)))
    \\})
    \\#let zmd-image(path, alt: none, width: auto, inline: false) = if inline { box(image(path, alt: alt, width: width)) } else { image(path, alt: alt, width: width) }
    \\#let zmd-image-missing(path, alt: none, inline: false) = box(stroke: 0.5pt + gray, inset: 4pt)[#if alt != none { alt } else { raw(path) }]
    \\#let zmd-hr() = line(length: 100%, stroke: 0.5pt)
    \\#let zmd-task(checked) = if checked [☒] else [☐]
    \\#let zmd-references(body) = { heading(level: 2, numbering: none)[References]; body }
    \\
;

pub const Writer = struct {
    a: Allocator,
    doc: *const Doc,
    out: core.Sink,
    opts: Options,
    /// Labels that will exist in the output: a link to anything else is text.
    ids: std.StringHashMapUnmanaged(void) = .empty,
    /// Footnotes already given (by number): later references point back.
    notes_done: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Drawn diagrams (SVG) by node.
    diagrams: core.DiagramMap = .empty,

    pub fn init(a: Allocator, d: *const Doc, opts: Options) !Writer {
        var w: Writer = .{ .a = a, .doc = d, .out = .{ .a = a }, .opts = opts };
        w.diagrams = try core.renderDiagrams(&w.out, d, opts.diagrams);
        try w.collectIds();
        return w;
    }

    /// Every id the export will label: resolved ids, `{#id}` on paragraphs,
    /// divs and spans, and the references.
    fn collectIds(w: *Writer) !void {
        const d = w.doc;
        for (d.nodes, 0..) |n, k| {
            const i: u32 = @intCast(k);
            if (d.info[i].id.len > 0) try w.ids.put(w.a, d.info[i].id, {});
            const id = switch (n.kind) {
                .paragraph, .math_block => doc_mod.idOf(d.lineAttrs(i)),
                .heading => doc_mod.idOf(d.aux(i)),
                .div => doc_mod.idOf(d.divAttrs(i)),
                .span => doc_mod.idOf(d.aux(i)),
                else => "",
            };
            if (id.len > 0) try w.ids.put(w.a, id, {});
            if (n.kind == .paragraph) {
                const pid = doc_mod.idOf(d.aux(i));
                if (pid.len > 0) try w.ids.put(w.a, pid, {});
            }
        }
        for (d.refs.items) |r| try w.ids.put(w.a, try std.fmt.allocPrint(w.a, "ref-{s}", .{r.key}), {});
    }

    pub fn hasId(w: *const Writer, id: []const u8) bool {
        return id.len > 0 and w.ids.contains(id);
    }

    // ============================================================ dispatch

    pub fn document(w: *Writer) !void {
        if (try Extension.dispatchDocument(w.opts.extensions, w)) return;
        if (w.opts.standalone) try w.standaloneDocument() else try w.body();
    }

    pub fn block(w: *Writer, i: u32) anyerror!void {
        if (try Extension.dispatchBlock(w.opts.extensions, w, i)) return;
        try w.defaultBlock(i);
    }

    pub fn inlineNode(w: *Writer, i: u32) anyerror!void {
        if (try Extension.dispatchInline(w.opts.extensions, w, i)) return;
        try w.defaultInline(i);
    }

    pub fn blocks(w: *Writer, parent: u32) anyerror!void {
        var c = w.doc.child(parent);
        while (c) |x| : (c = w.doc.next(x)) try w.block(x);
    }

    pub fn inlines(w: *Writer, parent: u32) anyerror!void {
        var c = w.doc.child(parent);
        while (c) |x| : (c = w.doc.next(x)) try w.inlineNode(x);
    }

    pub fn fragment(w: *Writer, text: []const u8) !void {
        try core.fragment(w, text);
    }

    /// `[…]`: inline Markdown from a metadata string as Typst content.
    pub fn contentOf(w: *Writer, text: []const u8) !void {
        try w.raw("[");
        try w.fragment(text);
        try w.raw("]");
    }

    // ================================================================ emit

    pub fn raw(w: *Writer, s: []const u8) !void {
        try w.out.raw(s);
    }

    pub fn print(w: *Writer, comptime fmt: []const u8, args: anytype) !void {
        try w.out.print(fmt, args);
    }

    pub fn cr(w: *Writer) !void {
        try w.out.cr();
    }

    /// A blank line before a block (a paragraph break), unless the block is
    /// the first thing in the output or in a content block.
    pub fn par(w: *Writer) !void {
        const b = w.out.buf.items;
        if (b.len == 0 or b[b.len - 1] == '[' or (b[b.len - 1] == '\n' and b.len >= 2 and b[b.len - 2] == '[')) return;
        try w.cr();
        const b2 = w.out.buf.items;
        if (b2.len >= 2 and b2[b2.len - 2] == '\n') return;
        try w.out.byte('\n');
    }

    pub fn warn(w: *Writer, comptime fmt: []const u8, args: anytype) !void {
        try w.out.warn(fmt, args);
    }

    /// The line so far is a run of digits (so a `.` now would make it a list marker).
    fn digitsAtLineStart(w: *const Writer) bool {
        const b = w.out.buf.items;
        var k = b.len;
        while (k > 0 and std.ascii.isDigit(b[k - 1])) k -= 1;
        if (k == b.len) return false;
        var j = k;
        while (j > 0 and (b[j - 1] == ' ' or b[j - 1] == '\t')) j -= 1;
        return j == 0 or b[j - 1] == '\n' or b[j - 1] == '[';
    }

    /// Text as Typst markup: every character with a meaning escaped. Quotes
    /// stay as they are (Typst sets them smart); newlines become spaces.
    pub fn esc(w: *Writer, s: []const u8) !void {
        for (s) |c| switch (c) {
            // `12. ` at the start of a line would start a numbered list
            '.' => {
                if (w.digitsAtLineStart()) try w.out.byte('\\');
                try w.out.byte('.');
            },
            '\\', '#', '*', '_', '`', '$', '<', '>', '@', '[', ']', '~', '/', '=', '-', '+' => {
                try w.out.byte('\\');
                try w.out.byte(c);
            },
            '\n', '\r' => try w.out.byte(' '),
            else => try w.out.byte(c),
        };
    }

    /// A Typst string literal, quotes included.
    pub fn str(w: *Writer, s: []const u8) !void {
        try w.out.byte('"');
        for (s) |c| switch (c) {
            '\\' => try w.raw("\\\\"),
            '"' => try w.raw("\\\""),
            '\n' => try w.raw("\\n"),
            '\r' => {},
            '\t' => try w.raw("\\t"),
            else => try w.out.byte(c),
        };
        try w.out.byte('"');
    }

    /// An id as a label's name (letters, digits and `_-:.` kept).
    pub fn labelName(w: *Writer, id: []const u8) !void {
        for (id) |c| try w.out.byte(if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "_-:.", c) != null) c else '-');
    }

    /// ` <id>` after an element, when it has an id.
    pub fn label(w: *Writer, id: []const u8) !void {
        if (id.len == 0) return;
        try w.raw(" <");
        try w.labelName(id);
        try w.raw(">");
    }

    /// An anchor where there is no element to hang a label on.
    pub fn anchor(w: *Writer, id: []const u8) !void {
        if (id.len == 0) return;
        try w.raw("#metadata(none)");
        try w.label(id);
        try w.raw("\n");
    }

    /// `("a", "b", )`: a block's classes, from each of its attribute texts.
    pub fn classes(w: *Writer, texts: []const []const u8) !void {
        try w.raw("(");
        for (texts) |t| {
            var it = attrs.Iterator.init(t);
            while (it.next() catch null) |x| if (x.kind == .class) {
                try w.str(x.key);
                try w.raw(", ");
            };
        }
        try w.raw(")");
    }

    /// `("key": "value", …)`: a block's key=value attributes as a dictionary.
    pub fn attrDict(w: *Writer, texts: []const []const u8) !void {
        try w.raw("(");
        var n: usize = 0;
        for (texts) |t| {
            var it = attrs.Iterator.init(t);
            while (it.next() catch null) |x| if (x.kind == .pair) {
                try w.str(x.key);
                try w.raw(": ");
                try w.str(x.value);
                try w.raw(", ");
                n += 1;
            };
        }
        if (n == 0) try w.raw(":");
        try w.raw(")");
    }

    pub fn pageUrl(w: *Writer, slug: []const u8) ![]const u8 {
        const pattern = w.doc.meta.getStr("url") orelse "{slug}.html";
        return std.mem.replaceOwned(u8, w.a, pattern, "{slug}", slug);
    }

    // ============================================================= inlines

    pub fn pieces(w: *Writer, i: u32, sep: []const u8) ![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        var c = w.doc.child(i);
        while (c) |x| : (c = w.doc.next(x)) {
            if (buf.items.len > 0) try buf.appendSlice(w.a, sep);
            try buf.appendSlice(w.a, w.doc.content(x));
        }
        return buf.items;
    }

    pub fn defaultInline(w: *Writer, i: u32) anyerror!void {
        const n = w.doc.nodes[i];
        const src = w.doc.src;
        switch (n.kind) {
            .text => try w.esc(n.content(src)),
            .soft_break => try w.out.byte(' '),
            .hard_break => try w.raw("#linebreak();"),
            .emph => try w.wrap("#emph[", i),
            .strong => try w.wrap("#strong[", i),
            .strikethrough => try w.wrap("#strike[", i),
            .code_span => {
                try w.raw("#raw(");
                try w.str(try w.pieces(i, " "));
                try w.raw(");");
            },
            .math_span => try w.math(i, (n.flags & node.math_display) != 0),
            .link => {
                const dest = (try core.resolveUrl(w.a, w.opts.url, .link, n.aux(src))).url;
                if (dest.len > 0 and dest[0] == '#') {
                    if (!w.hasId(dest[1..])) return w.inlines(i);
                    try w.raw("#link(<");
                    try w.labelName(dest[1..]);
                    try w.raw(">)[");
                } else {
                    try w.raw("#link(");
                    try w.str(try core.unescapeDest(w.a, dest));
                    try w.raw(")[");
                }
                try w.inlines(i);
                try w.raw("];");
            },
            .image => try w.image(i, true),
            .autolink => {
                var url: std.ArrayList(u8) = .empty;
                if ((n.flags & node.autolink_email) != 0) try url.appendSlice(w.a, "mailto:");
                if ((n.flags & node.autolink_www) != 0) try url.appendSlice(w.a, "http://");
                try url.appendSlice(w.a, n.aux(src));
                try w.raw("#link(");
                try w.str(url.items);
                try w.raw(")[");
                try w.esc(n.content(src));
                try w.raw("];");
            },
            .wikilink => {
                try w.raw("#link(");
                try w.str(try w.pageUrl(n.aux(src)));
                try w.raw(")[");
                try w.esc(n.content(src));
                try w.raw("];");
            },
            .footnote_ref => try w.footnoteRef(i),
            .entity => try w.entity(n.content(src)),
            // HTML has no meaning here, but for a line break
            .html_inline => if (isBr(n.content(src))) try w.raw("#linebreak();"),
            .span => {
                const s = n.aux(src);
                const id = doc_mod.idOf(s);
                if (id.len > 0) {
                    try w.raw("#box[");
                }
                try w.raw("#zmd-span(");
                try w.classes(&.{s});
                try w.raw(")[");
                try w.inlines(i);
                try w.raw("]");
                if (id.len > 0) {
                    try w.raw("]");
                    try w.label(id);
                } else try w.raw(";");
            },
            .xref => try w.xref(i),
            else => {},
        }
    }

    fn isBr(tag: []const u8) bool {
        const t = std.mem.trim(u8, tag, " ");
        if (t.len < 4 or !std.ascii.startsWithIgnoreCase(t, "<br")) return false;
        const rest = std.mem.trim(u8, t[3..], " /");
        return std.mem.eql(u8, rest, ">");
    }

    fn wrap(w: *Writer, open: []const u8, i: u32) !void {
        try w.raw(open);
        try w.inlines(i);
        try w.raw("];");
    }

    /// `&amp;` → `&`: the reference decoded, then escaped.
    fn entity(w: *Writer, ref: []const u8) !void {
        const entities = @import("../syntax/entities.zig");
        var buf: [8]u8 = undefined;
        if (ref.len > 2 and ref[1] == '#') {
            const hex = ref[2] == 'x' or ref[2] == 'X';
            const digits = ref[(if (hex) @as(usize, 3) else 2) .. ref.len - 1];
            const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch 0xFFFD;
            const len = std.unicode.utf8Encode(if (cp == 0) 0xFFFD else cp, &buf) catch return w.esc(ref);
            return w.esc(buf[0..len]);
        }
        if (entities.lookup(ref[1 .. ref.len - 1])) |cps| {
            for (cps) |cp| if (cp != 0) {
                const len = std.unicode.utf8Encode(cp, &buf) catch continue;
                try w.esc(buf[0..len]);
            };
            return;
        }
        try w.esc(ref);
    }

    /// `#footnote[…] <fn-n>` the first time, `#footnote(<fn-n>)` after.
    pub fn footnoteRef(w: *Writer, i: u32) !void {
        const inf = w.doc.info[i];
        if (inf.num.len == 0) return w.esc(w.doc.nodes[i].outer(w.doc.src));
        const num = std.fmt.parseInt(u32, inf.num, 10) catch return;
        if (w.notes_done.contains(num)) return w.print("#footnote(<zmd-fn-{d}>);", .{num});
        try w.notes_done.put(w.a, num, {});
        const note = w.doc.notes.items[num - 1];
        try w.raw("#footnote[");
        if (note.def != none) {
            const only = if (w.doc.countChildren(note.def) == 1) w.doc.child(note.def) else null;
            if (only != null and w.doc.nodes[only.?].kind == .paragraph) try w.inlines(only.?) else try w.blocks(note.def);
        }
        try w.print("] <zmd-fn-{d}>", .{num});
    }

    /// A citation (`[1]` linked to its reference) or a cross-reference
    /// (`Section 01` linked to its target).
    pub fn xref(w: *Writer, i: u32) !void {
        if (w.doc.citesOf(i)) |cites| {
            const numeric = w.doc.cite_style == .numeric;
            try w.raw(if (numeric) "\\[" else "(");
            for (cites, 0..) |c, k| {
                if (k > 0) try w.raw(if (numeric) ", " else "; ");
                try w.raw("#link(<ref-");
                try w.labelName(c.key);
                try w.raw(">)[");
                try w.esc(c.text);
                try w.raw("];");
            }
            return w.raw(if (numeric) "\\]" else ")");
        }
        const id = w.doc.aux(i);
        const text = w.doc.labels.get(id) orelse {
            if (!w.doc.frag) try w.warn("unresolved cross-reference [@{s}]", .{id});
            return w.esc(id);
        };
        const linked = w.hasId(id);
        if (linked) {
            try w.raw("#link(<");
            try w.labelName(id);
            try w.raw(">)[");
        }
        // "Section 01" → "Section~01": the number stays with its word
        if (std.mem.lastIndexOfScalar(u8, text, ' ')) |sp| {
            try w.esc(text[0..sp]);
            try w.raw("~");
            try w.esc(text[sp + 1 ..]);
        } else try w.esc(text);
        if (linked) try w.raw("];");
    }

    /// `#zmd-math("tex")`: the TeX as written, for the style to typeset.
    pub fn math(w: *Writer, i: u32, display: bool) !void {
        const tex = std.mem.trim(u8, try w.doc.mathTex(i), " \n");
        try w.raw("#zmd-math(");
        try w.str(tex);
        if (display) try w.raw(", display: true");
        try w.raw(");");
    }

    // ============================================================== blocks

    pub fn defaultBlock(w: *Writer, i: u32) anyerror!void {
        const n = w.doc.nodes[i];
        switch (n.kind) {
            .paragraph => {
                if (w.doc.isImplicitFigure(i)) return w.implicitFigure(i);
                try w.par();
                const ids = [_][]const u8{ doc_mod.idOf(w.doc.lineAttrs(i)), doc_mod.idOf(w.doc.aux(i)) };
                for (ids) |id| try w.anchor(id);
                try w.inlines(i);
                try w.cr();
            },
            .heading => try w.heading(i),
            .block_quote => {
                try w.par();
                if (n.flags == 0) {
                    try w.raw("#zmd-quote[\n");
                    try w.blocks(i);
                    try w.cr();
                    return w.raw("]\n");
                }
                const kind = @tagName(@as(node.Callout, @fromBackingInt(@intCast(n.flags))));
                try w.print("#zmd-callout(\"{s}\", [", .{kind});
                if (n.aux_len > 0) try w.esc(w.doc.aux(i)) else {
                    try w.out.byte(std.ascii.toUpper(kind[0]));
                    try w.esc(kind[1..]);
                }
                try w.raw("])[\n");
                try w.blocks(i);
                try w.cr();
                try w.raw("]\n");
            },
            .list => try w.list(i),
            .code_block => try w.codeBlock(i),
            .math_block => {
                try w.par();
                const inf = w.doc.info[i];
                try w.raw("#zmd-equation(");
                if (inf.num.len > 0) {
                    try w.raw("num: ");
                    try w.str(inf.num);
                    try w.raw(", ");
                }
                if (inf.caption != none) {
                    try w.raw("caption: [");
                    try w.inlines(inf.caption);
                    try w.raw("], ");
                }
                try w.raw("attrs: ");
                try w.attrDict(&.{w.doc.lineAttrs(i)});
                try w.raw(")[");
                try w.math(i, true);
                try w.raw("]");
                try w.label(if (inf.id.len > 0) inf.id else doc_mod.idOf(w.doc.lineAttrs(i)));
                try w.raw("\n");
            },
            .thematic_break => {
                try w.par();
                try w.raw("#zmd-hr()\n");
            },
            .html_block => {
                if (std.mem.trim(u8, try w.codeText(i), " \n").len > 0) try w.warn("a raw HTML block was left out of the Typst", .{});
            },
            .table => try w.table(i),
            .caption => {
                if (w.doc.info[i].role != .none) return; // written by its block
                try w.par();
                try w.raw("#text(0.9em)[");
                try w.inlines(i);
                try w.raw("]\n");
            },
            .def_list => try w.defList(i),
            .div => try w.div(i),
            .footnote_def => {}, // written where it is referenced
            else => {}, // frontmatter, link_def, attributes
        }
    }

    /// `#zmd-heading(level, num: "01", kicker: "…")[Title] <id>`.
    pub fn heading(w: *Writer, i: u32) !void {
        const n = w.doc.nodes[i];
        const level = n.flags & 7;
        const inf = w.doc.info[i];
        const texts = [_][]const u8{ w.doc.lineAttrs(i), w.doc.aux(i) };
        try w.par();
        try w.print("#zmd-heading({d}", .{level});
        if (inf.num.len > 0) {
            try w.raw(", num: ");
            try w.str(inf.num);
        }
        var kicker: ?[]const u8 = null;
        for (texts) |t| if (attrs.Iterator.get(t, "kicker")) |k| {
            kicker = k;
        };
        if (kicker) |k| {
            try w.raw(", kicker: ");
            try w.contentOf(k);
        }
        try w.raw(", attrs: ");
        try w.attrDict(&texts);
        try w.raw(")[");
        try w.inlines(i);
        try w.raw("]");
        try w.label(if (inf.id.len > 0) inf.id else doc_mod.idOf(w.doc.aux(i)));
        try w.raw("\n");
    }

    pub fn list(w: *Writer, i: u32) !void {
        const n = w.doc.nodes[i];
        const ordered = (n.flags & node.list_ordered) != 0;
        const tight = (n.flags & node.list_tight) != 0;
        try w.par();
        try w.raw(if (ordered) "#enum(" else "#list(");
        if (ordered and n.aux_off != 1) try w.print("start: {d}, ", .{n.aux_off});
        try w.raw(if (tight) "tight: true,\n" else "tight: false,\n");
        var c = w.doc.child(i);
        while (c) |item| : (c = w.doc.next(item)) {
            const f = w.doc.nodes[item].flags;
            try w.raw("  [");
            if ((f & node.item_task) != 0) try w.raw(if ((f & node.item_checked) != 0) "#zmd-task(true) " else "#zmd-task(false) ");
            var first = true;
            var b = w.doc.child(item);
            while (b) |x| : (b = w.doc.next(x)) {
                // a tight item's paragraph is its text alone
                if (first and w.doc.nodes[x].kind == .paragraph and !w.doc.isImplicitFigure(x)) {
                    // an item's classes (`- under 10,000 {.heat-1}`) go to the style as a span
                    const pa = w.doc.aux(x);
                    if (hasClass(pa)) {
                        try w.raw("#zmd-span(");
                        try w.classes(&.{pa});
                        try w.raw(")[");
                        try w.inlines(x);
                        try w.raw("]");
                    } else try w.inlines(x);
                } else {
                    try w.raw("\n");
                    try w.block(x);
                }
                first = false;
            }
            try w.raw("],\n");
        }
        try w.raw(")\n");
    }

    pub fn codeText(w: *Writer, i: u32) ![]const u8 {
        return w.doc.codeTextAlloc(w.a, i);
    }

    /// A raw code block; ```` ```{=typst} ```` is passed through, an SVG is
    /// drawn, other `{=format}` blocks are for other exporters.
    pub fn codeBlock(w: *Writer, i: u32) !void {
        const info = std.mem.trim(u8, w.doc.aux(i), " \t");
        try w.par();
        if (rawFormat(info)) |fmt| {
            const text = try w.codeText(i);
            if (std.mem.eql(u8, fmt, "typst") or std.mem.eql(u8, fmt, "typ")) return w.raw(text);
            if (std.mem.eql(u8, fmt, "svg")) {
                try w.raw("#zmd-svg(");
                try w.str(try svgFix(w.a, std.mem.trim(u8, text, " \n")));
                return w.raw(")\n");
            }
            if (std.mem.trim(u8, text, " \n").len > 0) try w.warn("a raw {s} block was left out of the Typst", .{fmt});
            return;
        }
        if (w.diagrams.get(i)) |drawn| return w.diagram(i, drawn.svg);
        const lang = info[0 .. std.mem.indexOfAny(u8, info, " \t{") orelse info.len];
        try w.raw("#zmd-code(");
        if (lang.len > 0) try w.str(lang) else try w.raw("none");
        try w.raw(", ");
        try w.str(std.mem.trimEnd(u8, try w.codeText(i), "\n"));
        try w.raw(")\n");
    }

    /// A drawn diagram: `#zmd-diagram("<svg …>")` at its own size up to the
    /// line's, in a figure when it has a caption or an id.
    pub fn diagram(w: *Writer, i: u32, svg: []const u8) !void {
        const inf = w.doc.info[i];
        const texts = w.doc.diagramAttrs(i);
        const framed = inf.caption != none or inf.id.len > 0;
        if (framed) try w.beginFigureAttrs(i, &texts);
        try w.raw("#zmd-diagram(");
        try w.str(try svgFix(w.a, std.mem.trim(u8, svg, " \n")));
        try w.raw(")\n");
        if (framed) {
            try w.raw("]");
            try w.label(inf.id);
            try w.raw("\n");
        }
    }

    pub fn defList(w: *Writer, i: u32) !void {
        try w.par();
        try w.raw("#terms(\n");
        var c = w.doc.child(i);
        while (c) |x| : (c = w.doc.next(x)) {
            if (w.doc.nodes[x].kind != .def_term) continue;
            try w.raw("  terms.item([");
            try w.inlines(x);
            try w.raw("], [");
            var d = w.doc.next(x);
            var first = true;
            while (d) |y| : (d = w.doc.next(y)) {
                if (w.doc.nodes[y].kind != .def_desc) break;
                if (!first) try w.raw("\n\n");
                first = false;
                const only = if (w.doc.countChildren(y) == 1) w.doc.child(y) else null;
                if (only != null and w.doc.nodes[only.?].kind == .paragraph) try w.inlines(only.?) else try w.blocks(y);
            }
            try w.raw("]),\n");
        }
        try w.raw(")\n");
    }

    // ============================================================== images

    /// `#zmd-image("path", alt: "…", width: 300pt)`; `width=` in pixels
    /// becomes points at 96 dpi.
    pub fn image(w: *Writer, i: u32, inline_image: bool) !void {
        const written = try core.unescapeDest(w.a, w.doc.aux(i));
        const r = try core.resolveUrl(w.a, w.opts.url, .image, w.doc.aux(i));
        const alt = try w.doc.plainText(i);
        // Typst reads local files only, in the formats it knows; a resolver
        // returns "" for a file it can't find
        if (r.url.len == 0 or std.mem.indexOf(u8, r.url, "://") != null or !includable(r.url)) {
            const why: []const u8 = if (r.url.len == 0) "not found" else if (std.mem.indexOf(u8, r.url, "://") != null) "remote" else "a format Typst can't read";
            try w.warn("image {s}: {s}; left as a placeholder", .{ written, why });
            try w.raw("#zmd-image-missing(");
            try w.str(written);
            if (alt.len > 0) {
                try w.raw(", alt: ");
                try w.str(alt);
            }
            if (inline_image) try w.raw(", inline: true");
            return w.raw(");");
        }
        try w.raw("#zmd-image(");
        try w.str(try core.unescapeDest(w.a, r.url));
        if (alt.len > 0) {
            try w.raw(", alt: ");
            try w.str(alt);
        }
        const ia = w.doc.imageAttrs(i);
        if (attrs.Iterator.get(ia, "width")) |px| if (std.fmt.parseFloat(f64, std.mem.trimEnd(u8, px, "px")) catch null) |v| {
            try w.print(", width: {d:.1}pt", .{v * 0.75});
        };
        if (inline_image) try w.raw(", inline: true");
        try w.raw(");");
    }

    /// The image formats Typst includes.
    pub fn includable(path: []const u8) bool {
        const exts = [_][]const u8{ ".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp", ".pdf" };
        const cut = std.mem.indexOfAny(u8, path, "?#") orelse path.len;
        for (exts) |e| if (std.ascii.endsWithIgnoreCase(path[0..cut], e)) return true;
        return false;
    }

    pub fn implicitFigure(w: *Writer, i: u32) !void {
        try w.par();
        const inf = w.doc.info[i];
        try w.beginFigure(i, w.doc.figureAttrs(i));
        try w.image(w.doc.loneImage(i).?, false);
        try w.raw("]");
        try w.label(inf.id);
        try w.raw("\n");
    }

    /// `#zmd-figure(num: …, caption: […], attrs: …)[` — the caller writes
    /// the body and the closing `]`.
    pub fn beginFigure(w: *Writer, i: u32, attr_text: []const u8) !void {
        return w.beginFigureAttrs(i, &.{attr_text});
    }

    pub fn beginFigureAttrs(w: *Writer, i: u32, attr_texts: []const []const u8) !void {
        const inf = w.doc.info[i];
        try w.raw("#zmd-figure(");
        if (inf.num.len > 0) {
            try w.raw("num: ");
            try w.str(inf.num);
            try w.raw(", ");
        }
        if (inf.caption != none) {
            try w.raw("caption: [");
            try w.inlines(inf.caption);
            try w.raw("], ");
        }
        try w.raw("attrs: ");
        try w.attrDict(attr_texts);
        try w.raw(")[\n");
    }

    // ================================================================ divs

    /// `figure` and `references` as the document has them; any other
    /// `::: name` is a `zmd-block` for a style to define.
    pub fn div(w: *Writer, i: u32) anyerror!void {
        const name = w.doc.divName(i);
        const inf = w.doc.info[i];
        try w.par();
        if (std.mem.eql(u8, name, "figure")) {
            try w.beginFigure(i, w.doc.divAttrs(i));
            var c = w.doc.child(i);
            while (c) |x| : (c = w.doc.next(x)) if (x != inf.caption) try w.block(x);
            try w.cr();
            try w.raw("]");
            try w.label(if (inf.id.len > 0) inf.id else doc_mod.idOf(w.doc.divAttrs(i)));
            return w.raw("\n");
        }
        if (std.mem.eql(u8, name, "references")) return w.references();
        try w.beginBlock(i, name);
        if (std.mem.eql(u8, name, "widget")) {
            // a widget's code, style and data are the web's: its fallback only
            // (none: an empty body, `[]`, for the style's placeholder)
            if (!widgets.hasFallback(w.doc, i)) {
                w.out.buf.shrinkRetainingCapacity(w.out.buf.items.len - 1); // the "\n" after "["
                try w.raw("]");
                try w.label(if (inf.id.len > 0) inf.id else doc_mod.idOf(w.doc.divAttrs(i)));
                return w.raw("\n");
            }
            var c = w.doc.child(i);
            while (c) |x| : (c = w.doc.next(x)) if (!widgets.isPart(w.doc, x)) try w.block(x);
        } else try w.blocks(i);
        try w.endBlock(i);
    }

    /// `#zmd-block("name", classes: …, attrs: …, title: […])[`.
    pub fn beginBlock(w: *Writer, i: u32, name: []const u8) !void {
        const texts = [_][]const u8{ w.doc.lineAttrs(i), w.doc.divAttrs(i) };
        try w.raw("#zmd-block(");
        try w.str(name);
        try w.raw(", classes: ");
        try w.classes(&texts);
        try w.raw(", attrs: ");
        try w.attrDict(&texts);
        if (attrs.Iterator.get(w.doc.divAttrs(i), "title")) |t| {
            try w.raw(", title: ");
            try w.contentOf(t);
        }
        try w.raw(")[\n");
    }

    pub fn endBlock(w: *Writer, i: u32) !void {
        try w.cr();
        try w.raw("]");
        const inf = w.doc.info[i];
        try w.label(if (inf.id.len > 0) inf.id else doc_mod.idOf(w.doc.divAttrs(i)));
        try w.raw("\n");
    }

    // ============================================================== tables

    /// `#zmd-table(num:, caption:, columns:, attrs:, table(…))`: a native
    /// table (it breaks across pages, its header repeats), merged cells as
    /// `table.cell(rowspan:, colspan:)`, alignment per column.
    pub fn table(w: *Writer, i: u32) !void {
        const inf = w.doc.info[i];
        const g = try w.doc.grid(i);
        const ncols: usize = w.doc.nodes[i].flags;
        try w.par();
        try w.raw("#zmd-table(");
        if (inf.num.len > 0) {
            try w.raw("num: ");
            try w.str(inf.num);
            try w.raw(", ");
        }
        if (inf.caption != none) {
            try w.raw("caption: [");
            try w.inlines(inf.caption);
            try w.raw("], ");
        }
        try w.print("columns: {d}, classes: ", .{ncols});
        try w.classes(&.{w.doc.blockAttrs(i)});
        try w.raw(", attrs: ");
        try w.attrDict(&.{w.doc.blockAttrs(i)});
        try w.raw(", table(\n  columns: ");
        try w.columnWidths(g, ncols);
        try w.raw(",\n  align: (");
        const first_row = if (g.rows.len > 0) g.rows[0] else &.{};
        for (0..ncols) |ci| {
            const al: node.Align = if (ci < first_row.len and first_row[ci].node != none) @fromBackingInt(@intCast(w.doc.nodes[first_row[ci].node].flags)) else .none;
            try w.raw(switch (al) {
                .center => "center",
                .right => "right",
                else => "left",
            });
            try w.raw(", ");
        }
        try w.raw("),\n");
        for (g.rows, 0..) |cells, ri| {
            try w.raw(if (ri == 0) "  table.header(" else "  ");
            for (cells) |cell| {
                if (cell.hidden) continue;
                // a cell's own classes (`| x {.heat-2} |`): for the style, through `zmd-cell`
                const cell_attrs = if (cell.node != none) w.doc.aux(cell.node) else "";
                // and its row's (`| … | {.tint}`)
                const row_attrs = if (cell.node != none and w.doc.nodes[cell.node].parent != none) w.doc.aux(w.doc.nodes[cell.node].parent) else "";
                if (hasClass(cell_attrs) or hasClass(row_attrs)) {
                    try w.raw("zmd-cell(classes: ");
                    try w.classes(&.{ row_attrs, cell_attrs });
                    try w.print(", rowspan: {d}, colspan: {d})[", .{ cell.rowspan, cell.colspan });
                } else if (cell.rowspan > 1 or cell.colspan > 1) {
                    try w.print("table.cell(rowspan: {d}, colspan: {d})[", .{ cell.rowspan, cell.colspan });
                } else try w.raw("[");
                if (cell.node != none) try w.inlines(cell.node);
                try w.raw("], ");
            }
            try w.raw(if (ri == 0) "),\n" else "\n");
        }
        try w.raw("))");
        try w.label(inf.id);
        try w.raw("\n");
    }

    /// Natural widths (`auto`) when the table's text fits the line
    /// (`Options.table_line` characters); otherwise shares of it (`fr`): a
    /// column that fits its fair share keeps its natural width, the rest share
    /// what is left by content, none narrower than its longest word. With
    /// `table_fill`, a table that fits gets shares too, so it spans the line.
    fn columnWidths(w: *Writer, g: Doc.Grid, ncols: usize) !void {
        const longest = try w.a.alloc(usize, ncols);
        const word = try w.a.alloc(usize, ncols);
        @memset(longest, 3);
        @memset(word, 3);
        for (g.rows) |cells| for (cells, 0..) |cell, ci| {
            if (ci >= ncols or cell.hidden or cell.node == none or cell.colspan > 1) continue;
            const text = try w.doc.plainText(cell.node);
            longest[ci] = @max(longest[ci], chars(text));
            var it = std.mem.tokenizeAny(u8, text, " \t\n");
            while (it.next()) |t| word[ci] = @max(word[ci], chars(t));
        };
        const line = w.opts.table_line;
        var natural: f64 = 0;
        for (longest) |x| natural += @floatFromInt(x + 3);
        const width = try w.a.alloc(f64, ncols);
        if (natural <= line) {
            if (!w.opts.table_fill) return w.print("{d}", .{ncols});
            for (width, longest) |*x, l| x.* = @floatFromInt(l + 3);
        } else {
            // water-filling: columns that fit their fair share keep their natural width
            const fixed = try w.a.alloc(bool, ncols);
            @memset(fixed, false);
            var left = line;
            var open = ncols;
            var changed = true;
            while (changed and open > 0) {
                changed = false;
                const share = left / @as(f64, @floatFromInt(open));
                for (longest, 0..) |x, ci| if (!fixed[ci] and @as(f64, @floatFromInt(x + 3)) <= share) {
                    width[ci] = @floatFromInt(x + 3);
                    fixed[ci] = true;
                    left -= width[ci];
                    open -= 1;
                    changed = true;
                };
            }
            var weight_sum: f64 = 0;
            for (longest, 0..) |x, ci| if (!fixed[ci]) {
                weight_sum += @floatFromInt(@min(x, 60));
            };
            for (longest, word, 0..) |x, wd, ci| if (!fixed[ci]) {
                // capitals and figures run wider than an average character
                const floor = @as(f64, @floatFromInt(wd)) * 1.35 + 3;
                width[ci] = @max(floor, left * @as(f64, @floatFromInt(@min(x, 60))) / weight_sum);
            };
        }
        try w.raw("(");
        for (width) |x| try w.print("{d:.1}fr, ", .{x});
        try w.raw(")");
    }

    fn hasClass(text: []const u8) bool {
        var it = attrs.Iterator.init(text);
        while (it.next() catch null) |x| if (x.kind == .class) return true;
        return false;
    }

    fn chars(s: []const u8) usize {
        return std.unicode.utf8CountCodepoints(s) catch s.len;
    }

    // ================================================================ body

    pub fn body(w: *Writer) !void {
        var c = w.doc.child(0);
        while (c) |x| : (c = w.doc.next(x)) try w.block(x);
        if (!w.hasReferencesDiv()) try w.references();
    }

    pub fn hasReferencesDiv(w: *const Writer) bool {
        for (w.doc.nodes, 0..) |n, i| if (n.kind == .div and w.doc.isDiv(@intCast(i), "references")) return true;
        return false;
    }

    /// The reference list: `[n]` labels (numeric) or hanging entries
    /// (author-year), each a link target for its citations.
    pub fn references(w: *Writer) !void {
        if (w.doc.refs.items.len == 0) return;
        try w.par();
        const numeric = w.doc.cite_style == .numeric;
        try w.raw("#zmd-references[\n");
        for (w.doc.refs.items, 1..) |r, k| {
            if (numeric) try w.print("#block[\\[{d}\\] ", .{k}) else try w.raw("#block[");
            try w.refEntry(r);
            try w.raw("] <ref-");
            try w.labelName(r.key);
            try w.raw(">\n");
        }
        try w.raw("]\n");
    }

    /// Author (Year). _Title_. Container. Publisher. Note. URL
    pub fn refEntry(w: *Writer, r: doc_mod.Ref) !void {
        var first = true;
        if (r.authors.len > 0) {
            try w.esc(r.authors);
            first = false;
        }
        if (r.year.len > 0) {
            try w.raw(if (first) "(" else " (");
            try w.esc(r.year);
            try w.raw(")");
            first = false;
        }
        const parts = [_]struct { text: []const u8, em: bool }{
            .{ .text = r.title, .em = true },      .{ .text = r.container, .em = false },
            .{ .text = r.publisher, .em = false }, .{ .text = r.note, .em = false },
        };
        for (parts) |part| if (part.text.len > 0) {
            if (!first) try w.raw(". ");
            first = false;
            if (part.em) try w.raw("#emph[");
            try w.esc(std.mem.trimEnd(u8, part.text, "."));
            if (part.em) try w.raw("];");
        };
        if (!first) try w.raw(".");
        if (r.url.len > 0) {
            try w.raw(" #link(");
            try w.str(r.url);
            try w.raw(");");
        }
    }

    // ============================================================ document

    pub fn standaloneDocument(w: *Writer) !void {
        const d = w.doc;
        try w.raw(prelude);
        try w.raw(w.opts.preamble);
        try w.cr();
        try w.raw("#show: zmd-document.with(title: ");
        if (d.str("title").len > 0) try w.str(try plainOf(d, d.str("title"))) else try w.raw("none");
        try w.raw(", author: (");
        for (try core.strings(w.a, d.meta.get("author"))) |au| {
            try w.str(au);
            try w.raw(", ");
        }
        try w.raw("))\n");
        if (d.str("title").len > 0) {
            try w.raw("#zmd-title(title: ");
            try w.contentOf(d.str("title"));
            if (d.str("subtitle").len > 0) {
                try w.raw(", subtitle: ");
                try w.contentOf(d.str("subtitle"));
            }
            try w.raw(", authors: (");
            for (try core.strings(w.a, d.meta.get("author"))) |au| {
                try w.contentOf(au);
                try w.raw(", ");
            }
            try w.raw(")");
            if (d.str("date").len > 0) {
                try w.raw(", date: ");
                try w.contentOf(d.str("date"));
            }
            try w.raw(")\n");
        }
        if (std.mem.eql(u8, d.str("toc"), "true")) try w.raw("#outline()\n");
        try w.body();
        try w.cr();
    }
};

/// The plain text of inline Markdown (a title for the PDF's metadata).
pub fn plainOf(d: *const Doc, text: []const u8) ![]const u8 {
    const fd = try d.fragment(text);
    return fd.plainText(0);
}

/// SVG names with their case back (see core.svgFix).
pub const svgFix = core.svgFix;

// ================================================================== tests

fn expectHas(h: []const u8, wants: []const []const u8) !void {
    for (wants) |want| if (std.mem.indexOf(u8, h, want) == null) {
        std.debug.print("missing: {s}\n--- in:\n{s}\n", .{ want, h });
        return error.TestUnexpectedResult;
    };
}

test "typst: the dialect in vanilla Typst" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a,
        \\---
        \\title: A *Paper*
        \\author: [Ann, Bo]
        \\---
        \\## Intro {kicker="Step 1"}
        \\
        \\Costs $5 & 10% of a_b, **bold** and ~~gone~~ // not a comment, see [@tab1][^n].
        \\
        \\> [!TIP]
        \\> Hi.
        \\
        \\| a | b |
        \\|---|--:|
        \\| x | 1 |
        \\| ^ | 2 |
        \\
        \\: Caption.
        \\
        \\::: aside {.wide k=v}
        \\Body [span]{.hl}, `code`, [out](#nowhere), [in](#s1).
        \\:::
        \\
        \\- [x] done
        \\
        \\```{=typst}
        \\#pagebreak()
        \\```
        \\
        \\```{=svg}
        \\<svg viewbox="0 0 10 10"><marker refx="1"></marker></svg>
        \\```
        \\
        \\$$
        \\E = mc^2
        \\$$
        \\
        \\[^n]: A note.
        \\
    , .{});
    const out = try render(a, &d, .{ .standalone = true });
    try expectHas(out.bytes, &.{
        "#let zmd-heading(",
        "#show: zmd-document.with(title: \"A Paper\", author: (\"Ann\", \"Bo\", ))",
        "#zmd-title(title: [A #emph[Paper];], authors: ([Ann], [Bo], ))",
        "#zmd-heading(2, num: \"01\", kicker: [Step 1], attrs: (\"kicker\": \"Step 1\", ))[Intro] <s1>",
        "Costs \\$5 & 10% of a\\_b, #strong[bold]; and #strike[gone]; \\/\\/ not a comment, see #link(<tab1>)[Table~1];#footnote[A note.] <zmd-fn-1>.",
        "#zmd-callout(\"tip\", [Tip])[\nHi.\n]",
        "#zmd-table(num: \"1\", caption: [Caption.], columns: 2, classes: (), attrs: (:), table(\n  columns: 2,\n  align: (left, right, ),\n  table.header([a], [b], ),\n  table.cell(rowspan: 2, colspan: 1)[x], [1], \n  [2], \n)) <tab1>",
        "#zmd-block(\"aside\", classes: (\"wide\", ), attrs: (\"k\": \"v\", ))[\nBody #zmd-span((\"hl\", ))[span];, #raw(\"code\");, out, #link(<s1>)[in];.\n]",
        "[#zmd-task(true) done],",
        "\n#pagebreak()\n",
        "#zmd-svg(\"<svg xmlns=\\\"http://www.w3.org/2000/svg\\\" viewBox=\\\"0 0 10 10\\\"><marker refX=\\\"1\\\"></marker></svg>\")",
        "#zmd-equation(attrs: (:))[#zmd-math(\"E = mc^2\", display: true);]",
    });
    try std.testing.expectEqual(@as(usize, 0), out.warnings.len);
}

test "typst: a numbered list item can't start a list by accident" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a, "2024\\. was a year. = - + 3.5\n", .{});
    const out = try render(a, &d, .{});
    try expectHas(out.bytes, &.{"2024\\. was a year. \\= \\- \\+ 3.5"});
}

test "typst: images Typst can't include become placeholders" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a, "![A plot](plot.png){width=400} ![Web](https://x.org/a.png) ![Gone](gone.png)\n", .{});
    const Resolve = struct {
        fn f(_: ?*anyopaque, _: core.UrlKind, dest: []const u8) anyerror!core.Resolved {
            if (std.mem.eql(u8, dest, "gone.png")) return .{ .url = "" };
            return .{ .url = if (std.mem.eql(u8, dest, "plot.png")) "/doc/plot.png" else dest };
        }
    };
    const out = try render(a, &d, .{ .url = .{ .resolve = Resolve.f } });
    try expectHas(out.bytes, &.{
        "#zmd-image(\"/doc/plot.png\", alt: \"A plot\", width: 300.0pt, inline: true);",
        "#zmd-image-missing(\"https://x.org/a.png\", alt: \"Web\", inline: true);",
        "#zmd-image-missing(\"gone.png\", alt: \"Gone\", inline: true);",
    });
    try std.testing.expectEqual(@as(usize, 2), out.warnings.len);
}

test "typst: an extension styles a container" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a, "::: card\nHi.\n:::\n", .{});
    const Flavor = struct {
        fn card(_: ?*anyopaque, w: *Writer, i: u32) anyerror!void {
            try w.raw("#mycard[\n");
            try w.blocks(i);
            try w.raw("]\n");
        }
    };
    const out = try render(a, &d, .{ .extensions = &.{.{ .containers = &.{.{ .name = "card", .render = Flavor.card }} }} });
    try expectHas(out.bytes, &.{"#mycard[\nHi.\n]"});
}

test "typst: diagrams drawn by the renderer, else code with a warning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a,
        \\```mermaid
        \\graph LR
        \\```
        \\
        \\: The flow.
        \\
        \\```mermaid
        \\pie
        \\```
        \\
        \\```mermaid
        \\broken
        \\```
        \\
    , .{});
    const Fake = struct {
        fn run(_: *anyopaque, ar: Allocator, items: []const core.DiagramItem) anyerror![]const ?core.Drawn {
            const out = try ar.alloc(?core.Drawn, items.len);
            for (items, out) |it, *o| o.* = if (std.mem.startsWith(u8, it.src, "broken")) null else .{ .svg = try std.fmt.allocPrint(ar, "<svg width=\"40\" height=\"20\"><text>{s}</text></svg>", .{std.mem.trimEnd(u8, it.src, "\n")}) };
            return out;
        }
    };
    var ctx: u8 = 0;
    const r = try render(a, &d, .{ .diagrams = .{ .ctx = &ctx, .renderFn = Fake.run } });
    const h = r.bytes;
    try std.testing.expect(std.mem.indexOf(u8, h, "#zmd-figure(num: \"1\", caption: [The flow.]") != null);
    try std.testing.expect(std.mem.indexOf(u8, h, "#zmd-diagram(\"<svg xmlns=\\\"http://www.w3.org/2000/svg\\\" width=\\\"40\\\" height=\\\"20\\\"><text>graph LR</text></svg>\")\n] <fig1>") != null);
    try std.testing.expect(std.mem.indexOf(u8, h, "#zmd-diagram(\"<svg xmlns=\\\"http://www.w3.org/2000/svg\\\" width=\\\"40\\\" height=\\\"20\\\"><text>pie</text></svg>\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, h, "#zmd-code(\"mermaid\", \"broken\")") != null);
    try std.testing.expectEqualStrings("diagram 3 didn't draw; left as code", r.warnings[r.warnings.len - 1]);
    // no renderer: code, and one warning
    const plain = try render(a, &d, .{});
    try std.testing.expect(std.mem.indexOf(u8, plain.bytes, "#zmd-diagram") == null);
    try std.testing.expectEqualStrings("3 diagram(s) left as code: no diagram renderer", plain.warnings[plain.warnings.len - 1]);
}
