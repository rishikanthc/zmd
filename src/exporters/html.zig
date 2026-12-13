//! HTML exporter: a resolved document → vanilla, semantic HTML.
//!
//! Every construct of the dialect maps to the plainest element that means
//! it, with no styling decisions: numbered sections are `<section>`s,
//! figures `<figure>`/`<figcaption>`, captioned tables `<caption>`,
//! callouts `<aside class="callout callout-tip">`, a `::: name` container
//! `<div class="name">`, a `[span]{.x}` `<span class="x">`. Attributes
//! written in the source (`{#id .class key=val}`) are carried over.
//!
//! A style layer flavors this through `Extension`s (see core.zig): it can
//! take over any node, add `::: components`, and write the page frame. All
//! the building blocks below (`Attrs`, `esc`, `dest`, `image`, `inlines` …)
//! are public so that an extension composes them instead of copying.
//!
//!   const out = try zmd.exporters.html.render(arena, &doc, .{ .standalone = true });

const std = @import("std");
const node = @import("../node.zig");
const attrs = @import("../syntax/attrs.zig");
const doc_mod = @import("../doc/root.zig");
const yaml = @import("../yaml.zig");
const core = @import("core.zig");
pub const widgets = @import("widgets.zig");
pub const highlight = @import("highlight.zig");

const Doc = doc_mod.Doc;
const Kind = node.Kind;
const none = node.none;
const Allocator = std.mem.Allocator;

pub const Extension = core.Extension(Writer);
pub const UrlKind = core.UrlKind;
pub const Resolved = core.Resolved;
pub const UrlResolver = core.UrlResolver;
pub const MathRenderer = core.MathRenderer;
pub const Output = core.Output;

pub const Options = struct {
    /// Consulted in order before the vanilla rendering of every node.
    extensions: []const Extension = &.{},
    /// Rewrites link and image destinations.
    url: ?UrlResolver = null,
    /// Renders TeX to HTML (KaTeX at build time). Without one, math is
    /// written as TeX in `<span class="math">` for the page to typeset.
    math: ?MathRenderer = null,
    /// A whole page (head, title block, body) rather than the body alone.
    standalone: bool = false,
    page: Page = .{},
    /// Attribute keys the exporter (or a flavor) consumes itself: not
    /// written out as HTML attributes.
    reserved: []const []const u8 = &default_reserved,
    /// Interactive widgets: where their files come from and go (see widgets.zig).
    widgets: widgets.Options = .{},
    /// Draws ```` ```mermaid ```` blocks as SVG at build time. Without one
    /// they are left in `<pre class="mermaid">` for the page to draw.
    diagrams: ?core.DiagramRenderer = null,
    /// Colour code in the languages highlight.zig knows: its tokens in
    /// `<span class="hl-k">` (keyword), `hl-s` (string) … for a stylesheet.
    highlight: bool = false,
};

pub const default_reserved = [_][]const u8{ "cols", "toc", "kicker" };

/// What a standalone page carries besides the document.
pub const Page = struct {
    lang: []const u8 = "en",
    /// `<meta name="generator">`, if set.
    generator: []const u8 = "",
    /// Raw HTML at the top of the head, after the meta tags.
    head: []const u8 = "",
    /// Stylesheet URLs before the document's own `styles:` …
    styles: []const []const u8 = &.{},
    /// … and after them.
    styles_after: []const []const u8 = &.{},
    /// Script URLs (deferred), before the document's own `scripts:`.
    scripts: []const []const u8 = &.{},
};

/// Export `d` as HTML.
pub fn render(arena: Allocator, d: *const Doc, opts: Options) !Output {
    var w = try Writer.init(arena, d, opts);
    try w.document();
    return w.out.output(d);
}

pub const Writer = struct {
    a: Allocator,
    doc: *const Doc,
    out: core.Sink,
    opts: Options,
    math: core.MathMap = .empty,
    /// Drawn diagrams (SVG) by node (with `Options.diagrams`).
    diagrams: core.DiagramMap = .empty,
    /// What the page's widgets need, collected as they are written.
    wg: Collected = .{},

    pub const Collected = struct {
        count: u32 = 0,
        /// Widget modules (classic scripts), by key, in order.
        modules: std.ArrayList(struct { key: []const u8, file: []const u8, code: []const u8 }) = .empty,
        keys: std.StringHashMapUnmanaged(void) = .empty,
        css: std.ArrayList([]const u8) = .empty,
        /// ```{=js} / ```{=css} blocks in the page.
        page_js: std.ArrayList([]const u8) = .empty,
        assets: std.ArrayList([]const u8) = .empty,
    };

    pub fn init(a: Allocator, d: *const Doc, opts: Options) !Writer {
        var w: Writer = .{ .a = a, .doc = d, .out = .{ .a = a }, .opts = opts };
        w.math = try core.renderMath(&w.out, d, opts.math);
        if (opts.diagrams != null) w.diagrams = try core.renderDiagrams(&w.out, d, opts.diagrams);
        return w;
    }

    // ============================================================ dispatch

    /// The document: an extension's frame, or the vanilla one.
    pub fn document(w: *Writer) !void {
        if (try Extension.dispatchDocument(w.opts.extensions, w)) return;
        if (w.opts.standalone) try w.page() else try w.body();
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

    /// Inline Markdown from a metadata string (title, byline, subtitle).
    pub fn fragment(w: *Writer, text: []const u8) !void {
        try core.fragment(w, text);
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

    pub fn warn(w: *Writer, comptime fmt: []const u8, args: anytype) !void {
        try w.out.warn(fmt, args);
    }

    /// Text, HTML-escaped.
    pub fn esc(w: *Writer, s: []const u8) !void {
        for (s) |c| switch (c) {
            '&' => try w.raw("&amp;"),
            '<' => try w.raw("&lt;"),
            '>' => try w.raw("&gt;"),
            '"' => try w.raw("&quot;"),
            else => try w.out.byte(c),
        };
    }

    /// Link destination: backslash escapes resolved, then attribute-escaped.
    pub fn escUrl(w: *Writer, s: []const u8) !void {
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            var c = s[i];
            if (c == '\\' and i + 1 < s.len and std.ascii.isPrint(s[i + 1]) and !std.ascii.isAlphanumeric(s[i + 1])) {
                i += 1;
                c = s[i];
            }
            switch (c) {
                ' ' => try w.raw("%20"),
                '&' => try w.raw("&amp;"),
                '"' => try w.raw("%22"),
                '<' => try w.raw("%3C"),
                '>' => try w.raw("%3E"),
                else => try w.out.byte(c),
            }
        }
    }

    /// The URL of another page of the series: `url:` in the metadata is
    /// the pattern ("{slug}.html" by default).
    pub fn pageUrl(w: *Writer, slug: []const u8) ![]const u8 {
        const pattern = w.doc.meta.getStr("url") orelse "{slug}.html";
        return std.mem.replaceOwned(u8, w.a, pattern, "{slug}", slug);
    }

    // ========================================================== attributes

    /// Attributes gathered from `{…}` blocks, ready to write on an element.
    pub const Attrs = struct {
        id: []const u8 = "",
        classes: std.ArrayList([]const u8) = .empty,
        extra: std.ArrayList(attrs.Attr) = .empty,

        pub fn hasClass(s: *const Attrs, name: []const u8) bool {
            for (s.classes.items) |c| if (std.mem.eql(u8, c, name)) return true;
            return false;
        }

        pub fn get(s: *const Attrs, key: []const u8) ?[]const u8 {
            for (s.extra.items) |x| if (std.mem.eql(u8, x.key, key)) return x.value;
            return null;
        }

        /// Drop the classes in `names` (classes that steer the exporter).
        pub fn removeClasses(s: *Attrs, names: []const []const u8) void {
            var k: usize = 0;
            for (s.classes.items) |c| {
                const drop = for (names) |n| {
                    if (std.mem.eql(u8, c, n)) break true;
                } else false;
                if (!drop) {
                    s.classes.items[k] = c;
                    k += 1;
                }
            }
            s.classes.items.len = k;
        }
    };

    /// Merge `{…}` attribute texts (later ids win; classes accumulate).
    pub fn attrsOf(w: *Writer, texts: []const []const u8) !Attrs {
        var s: Attrs = .{};
        for (texts) |text| {
            var it = attrs.Iterator.init(text);
            while (it.next() catch null) |x| switch (x.kind) {
                .id => s.id = x.key,
                .class => try s.classes.append(w.a, x.key),
                .pair => {
                    const skip = for (w.opts.reserved) |r| {
                        if (std.mem.eql(u8, r, x.key)) break true;
                    } else false;
                    if (!skip) try s.extra.append(w.a, x);
                },
                .flag => {},
            };
        }
        return s;
    }

    /// ` class="base … own" id="…"` plus the other pairs. `id_override`
    /// (if not empty) replaces the source's id: a resolved id.
    pub fn writeAttrs(w: *Writer, s: *const Attrs, base: []const []const u8, id_override: []const u8) !void {
        const id = if (id_override.len > 0) id_override else s.id;
        var first = true;
        for (base) |b| if (b.len > 0) {
            try w.raw(if (first) " class=\"" else " ");
            first = false;
            try w.esc(b);
        };
        for (s.classes.items) |c| {
            try w.raw(if (first) " class=\"" else " ");
            first = false;
            try w.esc(c);
        }
        if (!first) try w.raw("\"");
        if (id.len > 0) {
            try w.raw(" id=\"");
            try w.esc(id);
            try w.raw("\"");
        }
        for (s.extra.items) |x| {
            try w.raw(" ");
            try w.esc(x.key);
            try w.raw("=\"");
            try w.esc(x.value);
            try w.raw("\"");
        }
    }

    /// `<tag attrs>`: the common case of an element opened from attributes.
    pub fn open(w: *Writer, tag: []const u8, s: *const Attrs, base: []const []const u8, id_override: []const u8) !void {
        try w.raw("<");
        try w.raw(tag);
        try w.writeAttrs(s, base, id_override);
        try w.raw(">");
    }

    // ============================================================= inlines

    /// The `text` children of `i`, joined by `sep` (code spans, raw HTML).
    pub fn pieces(w: *Writer, i: u32, sep: []const u8, escape: bool) !void {
        var c = w.doc.child(i);
        var first = true;
        while (c) |x| : (c = w.doc.next(x)) {
            if (!first) try w.raw(sep);
            first = false;
            if (escape) try w.esc(w.doc.content(x)) else try w.raw(w.doc.content(x));
        }
    }

    pub fn defaultInline(w: *Writer, i: u32) anyerror!void {
        const n = w.doc.nodes[i];
        const src = w.doc.src;
        switch (n.kind) {
            .text => try w.esc(n.content(src)),
            .soft_break => try w.raw("\n"),
            .hard_break => try w.raw("<br>\n"),
            .emph => try w.wrapInlines("em", i),
            .strong => try w.wrapInlines("strong", i),
            .strikethrough => try w.wrapInlines("del", i),
            .code_span => {
                try w.raw("<code>");
                try w.pieces(i, " ", true);
                try w.raw("</code>");
            },
            .math_span => try w.mathHtml(i, false),
            .link => {
                try w.raw("<a href=\"");
                try w.dest(.link, n.aux(src));
                try w.raw("\">");
                try w.inlines(i);
                try w.raw("</a>");
            },
            .image => try w.image(i, false),
            .autolink => {
                try w.raw("<a href=\"");
                if ((n.flags & node.autolink_email) != 0) try w.raw("mailto:");
                if ((n.flags & node.autolink_www) != 0) try w.raw("http://");
                try w.escUrl(n.aux(src));
                try w.raw("\">");
                try w.esc(n.content(src));
                try w.raw("</a>");
            },
            .wikilink => {
                try w.raw("<a href=\"");
                try w.escUrl(try w.pageUrl(n.aux(src)));
                try w.raw("\">");
                try w.esc(n.content(src));
                try w.raw("</a>");
            },
            .footnote_ref => {
                const inf = w.doc.info[i];
                if (inf.num.len == 0) return w.esc(n.outer(src)); // fragments: no numbering
                try w.print("<sup class=\"fnref\"><a href=\"#fn-{s}\"", .{inf.num});
                if (inf.id.len > 0) try w.print(" id=\"{s}\"", .{inf.id});
                try w.print(">{s}</a></sup>", .{inf.num});
            },
            .entity => try w.raw(n.content(src)),
            .html_inline => try w.pieces(i, "\n", false),
            .span => {
                var s = try w.attrsOf(&.{n.aux(src)});
                try w.open("span", &s, &.{}, "");
                try w.inlines(i);
                try w.raw("</span>");
            },
            .xref => try w.xref(i),
            else => {},
        }
    }

    fn wrapInlines(w: *Writer, tag: []const u8, i: u32) !void {
        try w.print("<{s}>", .{tag});
        try w.inlines(i);
        try w.print("</{s}>", .{tag});
    }

    /// A citation (`[1, p. 4]`, `(Smith 2020)`) or a cross-reference
    /// (`<a href="#s2">Section 02</a>`).
    pub fn xref(w: *Writer, i: u32) !void {
        if (w.doc.citesOf(i)) |cites| {
            const numeric = w.doc.cite_style == .numeric;
            try w.raw(if (numeric) "<span class=\"citation\">[" else "<span class=\"citation\">(");
            for (cites, 0..) |c, k| {
                if (k > 0) try w.raw(if (numeric) ", " else "; ");
                try w.raw("<a href=\"#ref-");
                try w.esc(c.key);
                try w.raw("\">");
                try w.esc(c.text);
                try w.raw("</a>");
            }
            return w.raw(if (numeric) "]</span>" else ")</span>");
        }
        const id = w.doc.aux(i);
        try w.raw("<a href=\"#");
        try w.esc(id);
        try w.raw("\">");
        if (w.doc.labels.get(id)) |label| try w.esc(label) else {
            if (!w.doc.frag) try w.warn("unresolved cross-reference [@{s}]", .{id});
            try w.esc(id);
        }
        try w.raw("</a>");
    }

    /// Rendered math, or the TeX in `<span|div class="math">`.
    pub fn mathHtml(w: *Writer, i: u32, display: bool) !void {
        if (!w.doc.frag) if (w.math.get(i)) |h| return w.raw(h);
        try w.raw(if (display) "<div class=\"math\">" else "<span class=\"math\">");
        try w.esc(try w.doc.mathTex(i));
        try w.raw(if (display) "</div>" else "</span>");
    }

    // ============================================================== blocks

    /// A paragraph rendered without `<p>`: in a tight list item, or the
    /// only paragraph of a definition.
    pub fn tightPara(w: *const Writer, i: u32) bool {
        const p = w.doc.nodes[i].parent;
        if (p == none) return false;
        const pk = w.doc.nodes[p].kind;
        if (pk == .list_item) return (w.doc.nodes[w.doc.nodes[p].parent].flags & node.list_tight) != 0;
        if (pk == .def_desc) return w.doc.countChildren(p) == 1;
        return false;
    }

    pub fn defaultBlock(w: *Writer, i: u32) anyerror!void {
        const n = w.doc.nodes[i];
        switch (n.kind) {
            .paragraph => {
                if (w.doc.isImplicitFigure(i)) return w.implicitFigure(i);
                if (w.tightPara(i)) return w.inlines(i);
                var s = try w.attrsOf(&.{ w.doc.lineAttrs(i), w.doc.aux(i) });
                try w.cr();
                try w.open("p", &s, &.{}, "");
                try w.inlines(i);
                try w.raw("</p>\n");
            },
            .heading => try w.heading(i),
            .block_quote => {
                try w.cr();
                if (n.flags == 0) {
                    try w.raw("<blockquote>\n");
                    try w.blocks(i);
                    try w.cr();
                    return w.raw("</blockquote>\n");
                }
                const name = @tagName(@as(node.Callout, @fromBackingInt(@intCast(n.flags))));
                try w.print("<aside class=\"callout callout-{s}\">\n<p class=\"callout-title\">", .{name});
                if (n.aux_len > 0) try w.esc(w.doc.aux(i)) else {
                    try w.out.byte(std.ascii.toUpper(name[0]));
                    try w.esc(name[1..]);
                }
                try w.raw("</p>\n");
                try w.blocks(i);
                try w.cr();
                try w.raw("</aside>\n");
            },
            .list => try w.list(i),
            .code_block => try w.codeBlock(i),
            .math_block => {
                try w.cr();
                var s = try w.attrsOf(&.{w.doc.lineAttrs(i)});
                try w.open("div", &s, &.{"eq"}, "");
                try w.mathHtml(i, true);
                const cap = w.doc.info[i].caption;
                if (cap != none) {
                    try w.raw("<div class=\"caption\">");
                    try w.inlines(cap);
                    try w.raw("</div>");
                }
                try w.raw("</div>\n");
            },
            .thematic_break => {
                try w.cr();
                try w.raw("<hr>\n");
            },
            .html_block => {
                try w.cr();
                try w.raw(try w.codeText(i));
            },
            .table => try w.table(i),
            .caption => {
                if (w.doc.info[i].role != .none) return; // rendered by its block
                var s = try w.attrsOf(&.{w.doc.aux(i)});
                try w.cr();
                try w.open("p", &s, &.{"caption"}, "");
                try w.inlines(i);
                try w.raw("</p>\n");
            },
            .def_list => try w.defList(i),
            .div => try w.div(i),
            .footnote_def => {}, // collected into the notes after the body
            else => {}, // frontmatter, link_def, attributes
        }
    }

    pub fn heading(w: *Writer, i: u32) !void {
        const n = w.doc.nodes[i];
        const level = n.flags & 7;
        const inf = w.doc.info[i];
        var s = try w.attrsOf(&.{ w.doc.lineAttrs(i), w.doc.aux(i) });
        s.removeClasses(&.{ "appendix", "unnumbered" });
        // A top-level part or section heading: its <section> carries the id.
        if (w.isSectionHeading(i)) s.id = "";
        try w.cr();
        try w.print("<h{d}", .{level});
        try w.writeAttrs(&s, &.{}, if (w.isSectionHeading(i)) "" else inf.id);
        try w.raw(">");
        if (inf.num.len > 0) {
            try w.raw("<span class=\"secno\">");
            try w.esc(inf.num);
            try w.raw("</span> ");
        }
        try w.inlines(i);
        try w.print("</h{d}>\n", .{level});
    }

    pub fn list(w: *Writer, i: u32) !void {
        const n = w.doc.nodes[i];
        try w.cr();
        const ordered = (n.flags & node.list_ordered) != 0;
        var s = try w.attrsOf(&.{w.doc.lineAttrs(i)});
        try w.raw(if (ordered) "<ol" else "<ul");
        if (ordered and n.aux_off != 1) try w.print(" start=\"{d}\"", .{n.aux_off});
        try w.writeAttrs(&s, &.{}, "");
        try w.raw(">\n");
        var c = w.doc.child(i);
        while (c) |item| : (c = w.doc.next(item)) {
            // A tight item's paragraph attributes belong to the item.
            const first = w.doc.child(item);
            const pa = if (first != null and w.doc.nodes[first.?].kind == .paragraph and w.tightPara(first.?)) w.doc.aux(first.?) else "";
            var ia = try w.attrsOf(&.{pa});
            try w.open("li", &ia, &.{}, "");
            const it = w.doc.nodes[item];
            if ((it.flags & node.item_task) != 0) {
                try w.raw(if ((it.flags & node.item_checked) != 0) "<input type=\"checkbox\" checked disabled> " else "<input type=\"checkbox\" disabled> ");
            }
            try w.blocks(item);
            try w.raw("</li>\n");
        }
        try w.raw(if (ordered) "</ol>\n" else "</ul>\n");
    }

    /// The lines of a code, math or HTML block, each with its indent and a
    /// newline.
    pub fn codeText(w: *Writer, i: u32) ![]const u8 {
        return w.doc.codeTextAlloc(w.a, i);
    }

    /// ```` ```lang ```` → `<pre><code class="language-lang">`; ```` ```{=html} ````
    /// (or `{=svg}`) is passed through; other `{=format}` blocks are for
    /// other exporters and left out.
    pub fn codeBlock(w: *Writer, i: u32) !void {
        try w.cr();
        const info = std.mem.trim(u8, w.doc.aux(i), " \t");
        if (rawFormat(info)) |fmt| {
            if (std.mem.eql(u8, fmt, "html") or std.mem.eql(u8, fmt, "svg")) try w.raw(try w.codeText(i));
            // page code and style for the widgets, written with them
            if (std.mem.eql(u8, fmt, "js") and w.opts.widgets.enabled) try w.wg.page_js.append(w.a, try w.codeText(i));
            if (std.mem.eql(u8, fmt, "css") and w.opts.widgets.enabled) try w.wg.css.append(w.a, try w.codeText(i));
            return;
        }
        if (w.doc.isDiagram(i)) return w.diagram(i);
        try w.raw("<pre><code");
        if (info.len > 0) {
            const lang_end = std.mem.indexOfAny(u8, info, " \t{") orelse info.len;
            try w.raw(" class=\"language-");
            try w.esc(info[0..lang_end]);
            try w.raw("\"");
        }
        try w.raw(">");
        const text = try w.codeText(i);
        const toks = if (w.opts.highlight) try highlight.tokens(w.a, w.doc.codeLang(i), text) else null;
        if (toks) |ts| {
            for (try highlight.pieces(w.a, text, ts)) |p| {
                if (p.kind) |k| try w.print("<span class=\"hl-{s}\">", .{k.short()});
                try w.esc(p.text);
                if (p.kind != null) try w.raw("</span>");
            }
        } else try w.esc(text);
        try w.raw("</code></pre>\n");
    }

    /// ```` ```mermaid ````: a `<figure class="diagram">` holding the drawn SVG,
    /// or the source in `<pre class="mermaid">` for the page to draw (Mermaid's convention), its
    /// `{…}` (the fence's and the line's) on the figure, then its caption.
    pub fn diagram(w: *Writer, i: u32) !void {
        var s = try w.attrsOf(&w.doc.diagramAttrs(i));
        s.extra.clearRetainingCapacity();
        const id = if (w.doc.info[i].id.len > 0) w.doc.info[i].id else s.id;
        try w.open("figure", &s, &.{"diagram"}, id);
        if (w.diagrams.get(i)) |drawn| {
            try w.raw("\n");
            try w.raw(std.mem.trim(u8, drawn.svg, " \n"));
            try w.raw("\n");
        } else {
            try w.raw("\n<pre class=\"mermaid\">");
            try w.esc(try w.codeText(i));
            try w.raw("</pre>\n");
        }
        try w.figcaption(i);
        try w.raw("</figure>\n");
    }

    pub fn defList(w: *Writer, i: u32) !void {
        try w.cr();
        var s = try w.attrsOf(&.{w.doc.lineAttrs(i)});
        try w.open("dl", &s, &.{}, "");
        try w.raw("\n");
        var c = w.doc.child(i);
        while (c) |x| : (c = w.doc.next(x)) {
            if (w.doc.nodes[x].kind == .def_term) {
                var ta = try w.attrsOf(&.{w.doc.aux(x)});
                try w.open("dt", &ta, &.{}, "");
                try w.inlines(x);
                try w.raw("</dt>");
            } else {
                try w.raw("<dd>");
                try w.blocks(x);
                try w.raw("</dd>\n");
            }
        }
        try w.raw("</dl>\n");
    }

    // ============================================================== images

    /// A link or image destination, through the URL resolver.
    pub fn dest(w: *Writer, kind: UrlKind, d: []const u8) !void {
        _ = try w.destResolved(kind, d);
    }

    pub fn destResolved(w: *Writer, kind: UrlKind, d: []const u8) !Resolved {
        if (w.opts.url == null) {
            try w.escUrl(d);
            return .{ .url = d };
        }
        const r = try core.resolveUrl(w.a, w.opts.url, kind, d);
        try w.escUrl(r.url);
        return r;
    }

    /// `<img>` with the image's own `{…}` attributes; in a figure the id and
    /// classes went to the figure.
    pub fn image(w: *Writer, i: u32, in_figure: bool) !void {
        const n = w.doc.nodes[i];
        var s = try w.attrsOf(&.{w.doc.imageAttrs(i)});
        try w.raw("<img src=\"");
        const r = try w.destResolved(.image, w.doc.aux(i));
        try w.raw("\" alt=\"");
        var alt = try w.doc.plainText(i);
        if (alt.len == 0 and in_figure) alt = try w.doc.plainText(w.doc.info[n.parent].caption);
        try w.esc(alt);
        try w.raw("\"");
        // The intrinsic size, unless the source gives a width or height.
        if (s.get("width") == null and s.get("height") == null and r.width > 0 and r.height > 0)
            try w.print(" width=\"{d}\" height=\"{d}\"", .{ r.width, r.height });
        if (in_figure) {
            s.id = "";
            s.classes.clearRetainingCapacity();
        }
        try w.writeAttrs(&s, &.{}, "");
        try w.raw(">");
    }

    /// `<figcaption>Figure 3. …</figcaption>` for a numbered figure's caption.
    pub fn figcaption(w: *Writer, i: u32) !void {
        const inf = w.doc.info[i];
        if (inf.caption == none) return;
        try w.raw("<figcaption>");
        if (inf.num.len > 0) try w.print("<span class=\"label\">Figure {s}.</span> ", .{inf.num});
        try w.inlines(inf.caption);
        try w.raw("</figcaption>\n");
    }

    /// The id and classes of an implicit figure: its `{…}` line, the
    /// caption's and the image's own.
    pub fn implicitFigureAttrs(w: *Writer, i: u32) !Attrs {
        const inf = w.doc.info[i];
        const img = w.doc.loneImage(i).?;
        var s = try w.attrsOf(&.{ w.doc.lineAttrs(i), w.doc.aux(inf.caption) });
        const is = try w.attrsOf(&.{w.doc.imageAttrs(img)});
        for (is.classes.items) |c| try s.classes.append(w.a, c);
        s.extra.clearRetainingCapacity();
        return s;
    }

    /// A captioned lone image: a `<figure>` like `::: figure`.
    pub fn implicitFigure(w: *Writer, i: u32) !void {
        var s = try w.implicitFigureAttrs(i);
        try w.cr();
        try w.open("figure", &s, &.{}, w.doc.info[i].id);
        try w.raw("\n");
        try w.image(w.doc.loneImage(i).?, true);
        try w.raw("\n");
        try w.figcaption(i);
        try w.raw("</figure>\n");
    }

    // ================================================================ divs

    /// The attributes of a `::: name {…}` container: its `{…}` line and
    /// the ones after its name.
    pub fn divAttrs(w: *Writer, i: u32) !Attrs {
        return w.attrsOf(&.{ w.doc.lineAttrs(i), w.doc.divAttrs(i) });
    }

    /// The containers the resolved document knows (`figure`, `abstract`,
    /// `references`); any other is `<div class="name">`.
    pub fn div(w: *Writer, i: u32) anyerror!void {
        const name = w.doc.divName(i);
        var s = try w.divAttrs(i);
        const inf = w.doc.info[i];
        try w.cr();
        if (std.mem.eql(u8, name, "figure")) {
            try w.open("figure", &s, &.{}, inf.id);
            try w.raw("\n");
            var c = w.doc.child(i);
            while (c) |x| : (c = w.doc.next(x)) if (x != inf.caption) try w.block(x);
            try w.cr();
            try w.figcaption(i);
            return w.raw("</figure>\n");
        }
        if (std.mem.eql(u8, name, "abstract")) {
            try w.open("section", &s, &.{"abstract"}, inf.id);
            try w.raw("\n<h2>Abstract</h2>\n");
            try w.blocks(i);
            try w.cr();
            return w.raw("</section>\n");
        }
        if (std.mem.eql(u8, name, "references")) return w.references();
        if (std.mem.eql(u8, name, "widget")) return w.widget(i);
        try w.open("div", &s, &.{name}, "");
        try w.raw("\n");
        try w.blocks(i);
        try w.cr();
        try w.raw("</div>\n");
    }

    // ============================================================= widgets

    /// `::: widget`: its mount point (`data-widget`, `data-module`), its data
    /// as a JSON island, its fallback (or the placeholder) until it mounts.
    /// Its code and style are collected for `widgetScripts`.
    pub fn widget(w: *Writer, i: u32) anyerror!void {
        const d = w.doc;
        const texts = [_][]const u8{ d.lineAttrs(i), d.divAttrs(i) };
        var s = try w.attrsOf(&texts);
        const name_attr = attrs.Iterator.get(d.divAttrs(i), "name") orelse attrs.Iterator.get(d.lineAttrs(i), "name");
        const src = attrs.Iterator.get(d.divAttrs(i), "src") orelse attrs.Iterator.get(d.lineAttrs(i), "src");
        const height = attrs.Iterator.get(d.divAttrs(i), "height") orelse attrs.Iterator.get(d.lineAttrs(i), "height");
        const opts = w.opts.widgets;
        w.wg.count += 1;
        const id = if (s.id.len > 0) s.id else try std.fmt.allocPrint(w.a, "widget-{d}", .{w.wg.count});
        const name = name_attr orelse id;

        // its code: a file, or a ```js block inside
        var key: ?[]const u8 = null;
        var inline_js: ?[]const u8 = null;
        var c = d.child(i);
        while (c) |x| : (c = d.next(x)) switch (widgets.partOf(d, x)) {
            .js => inline_js = try w.codeText(x),
            .css => if (opts.enabled) try w.wg.css.append(w.a, try w.codeText(x)),
            else => {},
        };
        if (opts.enabled) {
            if (inline_js) |js| {
                key = id;
                try w.addModule(id, try std.fmt.allocPrint(w.a, "{s}.js", .{id}), js);
            } else if (src) |path| {
                key = path;
                if (!w.wg.keys.contains(path)) {
                    if (try w.readFile(path)) |code| try w.addModule(path, path, code) else try w.warn("widget {s}: {s} not found", .{ name, path });
                }
            }
            if (attrs.Iterator.get(d.divAttrs(i), "assets")) |names| {
                var it = std.mem.tokenizeAny(u8, names, " ,");
                while (it.next()) |p| try w.wg.assets.append(w.a, p);
            }
        }

        try w.cr();
        try w.raw("<div");
        s.id = "";
        // name, src, height and assets are the widget's, not HTML's
        var keep: std.ArrayList(attrs.Attr) = .empty;
        for (s.extra.items) |e| if (!(std.mem.eql(u8, e.key, "name") or std.mem.eql(u8, e.key, "src") or std.mem.eql(u8, e.key, "height") or std.mem.eql(u8, e.key, "assets"))) try keep.append(w.a, e);
        s.extra = keep;
        try w.writeAttrs(&s, &.{"widget"}, id);
        if (opts.enabled) {
            try w.raw(" data-widget=\"");
            try w.esc(name);
            try w.raw("\"");
            if (key) |k| {
                try w.raw(" data-module=\"");
                try w.esc(k);
                try w.raw("\"");
            }
            if (height) |h| {
                const px = std.mem.trimEnd(u8, h, "px");
                try w.raw(" style=\"min-height:");
                try w.esc(px);
                if (px.len == h.len and std.mem.indexOfAny(u8, px, "abcdefghijklmnopqrstuvwxyz%") == null) try w.raw("px");
                try w.raw("\"");
            }
        }
        try w.raw(">\n");
        if (opts.enabled) if (try widgets.dataJson(w.a, d, i)) |data| {
            try w.raw("<script type=\"application/json\">");
            try w.raw(try widgets.scriptSafe(w.a, data));
            try w.raw("</script>\n");
        };
        if (widgets.hasFallback(d, i)) {
            try w.raw("<div class=\"widget-fallback\">\n");
            var f = d.child(i);
            while (f) |x| : (f = d.next(x)) if (!widgets.isPart(d, x)) try w.block(x);
            try w.cr();
            try w.raw("</div>\n");
        } else if (opts.placeholder.len > 0) {
            try w.raw(try std.mem.replaceOwned(u8, w.a, opts.placeholder, "{name}", try escaped(w.a, name)));
        }
        try w.cr();
        try w.raw("</div>\n");
    }

    fn addModule(w: *Writer, key: []const u8, file: []const u8, code: []const u8) !void {
        if (w.wg.keys.contains(key)) return;
        try w.wg.keys.put(w.a, key, {});
        try w.wg.modules.append(w.a, .{ .key = key, .file = file, .code = try widgets.module(w.a, key, code, &w.out.warnings) });
    }

    fn readFile(w: *Writer, path: []const u8) !?[]const u8 {
        const f = w.opts.widgets.files orelse return null;
        return f.read(f.ctx, path);
    }

    /// Everything the widgets need, at the end of the body: their style, the
    /// asset map, the runtime, the page's scripts, the widgets' code, and the
    /// call that mounts them. Inline (one file), or files beside the page
    /// (`Options.widgets.out`). Nothing when the page has no widgets.
    pub fn widgetScripts(w: *Writer) !void {
        const opts = w.opts.widgets;
        if (!opts.enabled) return;
        const d = w.doc;
        var scripts: std.ArrayList([]const u8) = .empty;
        for (try core.strings(w.a, d.meta.get("widgets"))) |p| try scripts.append(w.a, p);
        for (opts.scripts) |p| try scripts.append(w.a, p);
        if (w.wg.count == 0 and w.wg.page_js.items.len == 0) return;

        // page scripts and styles, read
        var page_js: std.ArrayList(struct { file: []const u8, code: []const u8 }) = .empty;
        var css: std.ArrayList([]const u8) = .empty;
        for (scripts.items) |p| {
            const data = try w.readFile(p) orelse {
                try w.warn("widgets: {s} not found", .{p});
                continue;
            };
            if (std.ascii.endsWithIgnoreCase(p, ".css")) try css.append(w.a, data) else try page_js.append(w.a, .{ .file = p, .code = data });
        }
        for (w.wg.page_js.items, 0..) |js, k| try page_js.append(w.a, .{ .file = try std.fmt.allocPrint(w.a, "page-{d}.js", .{k + 1}), .code = js });
        try css.appendSlice(w.a, w.wg.css.items);

        // assets: the frontmatter's and the widgets' own, a directory listed
        var paths: std.ArrayList([]const u8) = .empty;
        var asked: std.ArrayList([]const u8) = .empty;
        for (try core.strings(w.a, d.meta.get("assets"))) |p| try asked.append(w.a, p);
        try asked.appendSlice(w.a, w.wg.assets.items);
        for (asked.items) |p| {
            const dir = std.mem.endsWith(u8, p, "/");
            if (dir) {
                if (opts.list) |l| {
                    for (try l.list(l.ctx, std.mem.trimEnd(u8, p, "/"))) |f| try paths.append(w.a, f);
                } else try w.warn("widgets: can't list {s} here; name its files", .{p});
            } else try paths.append(w.a, p);
        }
        var map: std.ArrayList(u8) = .empty;
        try map.append(w.a, '{');
        var n_assets: usize = 0;
        for (paths.items) |p| {
            const data = try w.readFile(p) orelse {
                try w.warn("widgets: asset {s} not found", .{p});
                continue;
            };
            const url = if (opts.out) |o| try o.put(o.ctx, p, data) else try dataUrl(w.a, widgets.mediaType(p), data);
            if (n_assets > 0) try map.append(w.a, ',');
            n_assets += 1;
            try map.appendSlice(w.a, try widgets.jsonString(w.a, std.mem.trimStart(u8, p, "./")));
            try map.append(w.a, ':');
            try map.appendSlice(w.a, try widgets.jsonString(w.a, url));
        }
        try map.append(w.a, '}');

        try w.cr();
        if (css.items.len > 0) {
            const all = try std.mem.join(w.a, "\n", css.items);
            if (opts.out) |o| {
                try w.raw("<link rel=\"stylesheet\" href=\"");
                try w.escUrl(try o.put(o.ctx, "widgets.css", all));
                try w.raw("\">\n");
            } else {
                try w.raw("<style>\n");
                try w.raw(try std.mem.replaceOwned(u8, w.a, all, "</style", "<\\/style"));
                try w.raw("</style>\n");
            }
        }
        if (n_assets > 0) {
            try w.raw("<script type=\"application/json\" id=\"zmd-assets\">");
            try w.raw(map.items);
            try w.raw("</script>\n");
        }
        try w.script("zmd-widgets.js", widgets.runtime);
        for (page_js.items) |p| try w.script(p.file, p.code);
        for (w.wg.modules.items) |m| try w.script(m.file, m.code);
        try w.raw("<script>zmd.start()</script>\n");
    }

    /// A script: inline, or a file beside the page.
    fn script(w: *Writer, file: []const u8, code: []const u8) !void {
        if (w.opts.widgets.out) |o| {
            try w.raw("<script src=\"");
            try w.escUrl(try o.put(o.ctx, file, code));
            return w.raw("\"></script>\n");
        }
        try w.raw("<script>\n");
        try w.raw(try widgets.scriptSafe(w.a, code));
        try w.raw("\n</script>\n");
    }

    pub fn firstChildOfKind(w: *const Writer, i: u32, kind: Kind) ?u32 {
        var c = w.doc.child(i);
        while (c) |x| : (c = w.doc.next(x)) if (w.doc.nodes[x].kind == kind) return x;
        return null;
    }

    // ============================================================== tables

    /// Per-column classes from `{cols="key . num"}` (`.` skips a column).
    pub fn columnClasses(w: *Writer, i: u32) ![]const []const u8 {
        const ncols: usize = w.doc.nodes[i].flags;
        const spec = attrs.Iterator.get(w.doc.blockAttrs(i), "cols") orelse "";
        const cls = try w.a.alloc([]const u8, ncols);
        @memset(cls, "");
        var it = std.mem.tokenizeScalar(u8, spec, ' ');
        var k: usize = 0;
        while (it.next()) |tok| : (k += 1) {
            if (k < ncols and !std.mem.eql(u8, tok, ".")) cls[k] = tok;
        }
        return cls;
    }

    pub fn table(w: *Writer, i: u32) !void {
        const inf = w.doc.info[i];
        var s = try w.attrsOf(&.{w.doc.blockAttrs(i)});
        const col_class = try w.columnClasses(i);
        const g = try w.doc.grid(i);
        try w.cr();
        try w.open("table", &s, &.{}, inf.id);
        try w.raw("\n");
        if (inf.caption != none) {
            try w.print("<caption><span class=\"label\">Table {s}.</span> ", .{inf.num});
            try w.inlines(inf.caption);
            try w.raw("</caption>\n");
        }
        for (g.rows, 0..) |cells, ri| {
            const header = ri == 0;
            if (header) try w.raw("<thead>\n") else if (ri == 1) try w.raw("<tbody>\n");
            const row_node = w.doc.nodes[cells[0].node].parent;
            var ra = try w.attrsOf(&.{if (cells[0].node != none) w.doc.aux(row_node) else ""});
            try w.open("tr", &ra, &.{}, "");
            for (cells, 0..) |cell, ci| {
                if (cell.hidden) continue;
                const tag = if (header) "th" else "td";
                var ca = try w.attrsOf(&.{w.doc.aux(cell.node)});
                try w.print("<{s}", .{tag});
                try w.writeAttrs(&ca, &.{if (header) "" else col_class[ci]}, "");
                switch (@as(node.Align, @fromBackingInt(@intCast(w.doc.nodes[cell.node].flags)))) {
                    .left => try w.raw(" style=\"text-align: left\""),
                    .center => try w.raw(" style=\"text-align: center\""),
                    .right => try w.raw(" style=\"text-align: right\""),
                    .none => {},
                }
                if (cell.rowspan > 1) try w.print(" rowspan=\"{d}\"", .{cell.rowspan});
                if (cell.colspan > 1) try w.print(" colspan=\"{d}\"", .{cell.colspan});
                try w.raw(">");
                try w.inlines(cell.node);
                try w.print("</{s}>", .{tag});
            }
            try w.raw("</tr>\n");
            if (header) try w.raw("</thead>\n");
        }
        if (g.rows.len > 1) try w.raw("</tbody>\n");
        try w.raw("</table>\n");
    }

    // ================================================================ body

    /// The document's blocks, a `<section>` per top-level part or section
    /// heading, then the footnotes and (unless `::: references` placed it)
    /// the reference list.
    pub fn body(w: *Writer) !void {
        var open_section = false;
        var c = w.doc.child(0);
        while (c) |x| : (c = w.doc.next(x)) {
            if (w.isSectionHeading(x)) {
                if (open_section) try w.raw("</section>\n");
                open_section = true;
                const inf = w.doc.info[x];
                try w.cr();
                try w.raw("<section");
                if ((w.doc.nodes[x].flags & 7) == 1) try w.raw(" class=\"part\"");
                if (inf.id.len > 0) {
                    try w.raw(" id=\"");
                    try w.esc(inf.id);
                    try w.raw("\"");
                }
                try w.raw(">\n");
            }
            try w.block(x);
        }
        if (open_section) try w.raw("</section>\n");
        try w.notes();
        if (!w.hasReferencesDiv()) try w.references();
    }

    /// A top-level `#` or `##` heading: it opens a `<section>`.
    pub fn isSectionHeading(w: *const Writer, i: u32) bool {
        const n = w.doc.nodes[i];
        return n.parent == 0 and n.kind == .heading and (n.flags & 7) <= 2;
    }

    /// The document places its reference list itself with `::: references`.
    pub fn hasReferencesDiv(w: *const Writer) bool {
        for (w.doc.nodes, 0..) |n, i| if (n.kind == .div and w.doc.isDiv(@intCast(i), "references")) return true;
        return false;
    }

    /// The text of footnote `note`: a one-paragraph note inline (so the
    /// back-link can follow it), else its blocks.
    pub fn noteBody(w: *Writer, note: doc_mod.Note) !void {
        if (note.def == none) return;
        const only = if (w.doc.countChildren(note.def) == 1) w.doc.child(note.def) else null;
        if (only != null and w.doc.nodes[only.?].kind == .paragraph) try w.inlines(only.?) else try w.blocks(note.def);
    }

    /// Footnotes, numbered by first reference, as one list after the body.
    pub fn notes(w: *Writer) !void {
        if (w.doc.notes.items.len == 0) return;
        try w.cr();
        try w.raw("<section class=\"footnotes\" id=\"notes\">\n<h2>Notes</h2>\n<ol>\n");
        for (w.doc.notes.items) |note| {
            try w.print("<li id=\"fn-{d}\">", .{note.num});
            try w.noteBody(note);
            try w.print(" <a class=\"back\" href=\"#fnref-{d}\" aria-label=\"Back to the text\">\u{21A9}</a></li>\n", .{note.num});
        }
        try w.raw("</ol>\n</section>\n");
    }

    /// The reference list: every cited bibliography entry.
    pub fn references(w: *Writer) !void {
        if (w.doc.refs.items.len == 0) return;
        try w.cr();
        try w.raw("<section class=\"references\" id=\"refs\">\n<h2>References</h2>\n<ol>\n");
        for (w.doc.refs.items) |r| try w.refItem(r);
        try w.raw("</ol>\n</section>\n");
    }

    pub fn refItem(w: *Writer, r: doc_mod.Ref) !void {
        try w.raw("<li id=\"ref-");
        try w.esc(r.key);
        try w.raw("\">");
        if (w.doc.cite_style == .numeric) try w.print("<span class=\"n\">[{d}]</span>", .{r.num});
        try w.raw("<span class=\"entry\">");
        try w.refEntry(r);
        try w.raw("</span></li>\n");
    }

    /// Author (Year). <em>Title</em>. Container. Publisher. Note. URL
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
            if (part.em) try w.raw("<em>");
            try w.esc(std.mem.trimEnd(u8, part.text, "."));
            if (part.em) try w.raw("</em>");
        };
        if (!first) try w.raw(".");
        if (r.url.len > 0) {
            try w.raw(" <a href=\"");
            try w.escUrl(r.url);
            try w.raw("\">");
            try w.esc(r.url);
            try w.raw("</a>");
        }
    }

    // ================================================================ page

    /// A whole page: the head (title, description, `styles:`/`scripts:`
    /// from the metadata), a title block (title, subtitle, author, date)
    /// and the body in `<main>`.
    pub fn page(w: *Writer) !void {
        try w.head();
        try w.raw("<body>\n");
        try w.titleBlock();
        try w.raw("<main>\n");
        try w.body();
        try w.raw("</main>\n");
        try w.widgetScripts();
        try w.raw("</body>\n</html>\n");
    }

    /// `<!DOCTYPE html>` through `</head>`.
    pub fn head(w: *Writer) !void {
        const d = w.doc;
        const pg = w.opts.page;
        try w.print("<!DOCTYPE html>\n<html lang=\"{s}\">\n<head>\n<meta charset=\"utf-8\">\n", .{pg.lang});
        try w.raw("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>");
        try w.esc(d.str("title"));
        if (d.str("title_suffix").len > 0) {
            try w.raw(" · ");
            try w.esc(d.str("title_suffix"));
        }
        try w.raw("</title>\n");
        try w.metaTag("description", d.str("description"));
        try w.metaTag("generator", pg.generator);
        try w.raw(pg.head);
        for (pg.styles) |href| try w.linkTag(href, false);
        // `styles:` / `scripts:` in the metadata: paths relative to the page
        for (yaml.Value.items(d.meta.get("styles"))) |st| if (st == .str) try w.linkTag(st.str, true);
        for (pg.styles_after) |href| try w.linkTag(href, false);
        for (pg.scripts) |src| try w.scriptTag(src, false);
        for (yaml.Value.items(d.meta.get("scripts"))) |sc| if (sc == .str) try w.scriptTag(sc.str, true);
        try w.raw("</head>\n");
    }

    fn metaTag(w: *Writer, name: []const u8, content: []const u8) !void {
        if (content.len == 0) return;
        try w.print("<meta name=\"{s}\" content=\"", .{name});
        try w.esc(content);
        try w.raw("\">\n");
    }

    /// `<link rel="stylesheet">`; `from_doc`: a path written in the
    /// document, so resolved like its links.
    pub fn linkTag(w: *Writer, href: []const u8, from_doc: bool) !void {
        try w.raw("<link rel=\"stylesheet\" href=\"");
        if (from_doc) try w.dest(.link, href) else try w.escUrl(href);
        try w.raw("\">\n");
    }

    pub fn scriptTag(w: *Writer, src: []const u8, from_doc: bool) !void {
        try w.raw("<script src=\"");
        if (from_doc) try w.dest(.link, src) else try w.escUrl(src);
        try w.raw("\" defer></script>\n");
    }

    /// Title, subtitle, author (`author:`, a string or a list) and date.
    pub fn titleBlock(w: *Writer) !void {
        const d = w.doc;
        if (d.str("title").len == 0) return;
        try w.raw("<header class=\"title-block\">\n<h1 class=\"title\">");
        try w.fragment(d.str("title"));
        try w.raw("</h1>\n");
        if (d.str("subtitle").len > 0) {
            try w.raw("<p class=\"subtitle\">");
            try w.fragment(d.str("subtitle"));
            try w.raw("</p>\n");
        }
        const authors = try core.strings(w.a, d.meta.get("author"));
        if (authors.len > 0) {
            try w.raw("<p class=\"author\">");
            for (authors, 0..) |au, k| {
                if (k > 0) try w.raw(", ");
                try w.fragment(au);
            }
            try w.raw("</p>\n");
        }
        if (d.str("date").len > 0) {
            try w.raw("<p class=\"date\">");
            try w.esc(d.str("date"));
            try w.raw("</p>\n");
        }
        try w.raw("</header>\n");
    }
};

fn escaped(a: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        else => try out.append(a, c),
    };
    return out.items;
}

fn dataUrl(a: Allocator, mime: []const u8, data: []const u8) ![]const u8 {
    const enc = std.base64.standard.Encoder;
    const head = try std.fmt.allocPrint(a, "data:{s};base64,", .{mime});
    const out = try a.alloc(u8, head.len + enc.calcSize(data.len));
    @memcpy(out[0..head.len], head);
    _ = enc.encode(out[head.len..], data);
    return out;
}

/// `{=html}` → "html": a raw block for one output format (Pandoc's syntax).
pub fn rawFormat(info: []const u8) ?[]const u8 {
    if (info.len < 4 or info[0] != '{' or info[1] != '=' or info[info.len - 1] != '}') return null;
    return info[2 .. info.len - 1];
}

// ================================================================== tests

fn expectHas(h: []const u8, wants: []const []const u8) !void {
    for (wants) |want| if (std.mem.indexOf(u8, h, want) == null) {
        std.debug.print("missing: {s}\n--- in:\n{s}\n", .{ want, h });
        return error.TestUnexpectedResult;
    };
}

test "vanilla: semantic elements for the dialect" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a,
        \\## Intro {.lead}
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
        \\::: aside {#side}
        \\Body [span]{.hl}, see [@tab1][^n].
        \\:::
        \\
        \\- [x] done
        \\
        \\```{=latex}
        \\\newpage
        \\```
        \\
        \\[^n]: A note.
        \\
    , .{});
    const out = try render(a, &d, .{});
    try expectHas(out.bytes, &.{
        "<section id=\"s1\">\n<h2 class=\"lead\"><span class=\"secno\">01</span> Intro</h2>",
        "<aside class=\"callout callout-tip\">\n<p class=\"callout-title\">Tip</p>",
        "<table id=\"tab1\">\n<caption><span class=\"label\">Table 1.</span> Caption.</caption>",
        "<td rowspan=\"2\">x</td><td style=\"text-align: right\">1</td>",
        "<div class=\"aside\" id=\"side\">",
        "<span class=\"hl\">span</span>",
        "<a href=\"#tab1\">Table 1</a>",
        "<input type=\"checkbox\" checked disabled> done",
        "<section class=\"footnotes\" id=\"notes\">",
    });
    try std.testing.expect(std.mem.indexOf(u8, out.bytes, "newpage") == null);
    try std.testing.expectEqual(@as(usize, 0), out.warnings.len);
}

test "vanilla: images, implicit figures, the url resolver" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a,
        \\![Recall](figs/r.png){#fig-r .wide}
        \\
        \\: Recall rises.
        \\
        \\See [@fig-r], [next](next.md#s2) and ![](i.svg){width=40} inline.
        \\
        \\![](u.png)
        \\
    , .{});
    const Resolver = struct {
        fn url(_: ?*anyopaque, kind: UrlKind, dest_: []const u8) anyerror!Resolved {
            if (kind == .link) return .{ .url = "../next/#s2" };
            const map = [_][2][]const u8{ .{ "figs/r.png", "../figs/r.png" }, .{ "i.svg", "../i.svg" }, .{ "u.png", "../u.png" } };
            for (map) |m| if (std.mem.eql(u8, m[0], dest_)) return .{ .url = m[1], .width = 64, .height = 32 };
            return error.Unexpected;
        }
    };
    const h = (try render(a, &d, .{ .url = .{ .resolve = Resolver.url } })).bytes;
    try expectHas(h, &.{
        "<figure class=\"wide\" id=\"fig-r\">",
        "<figcaption><span class=\"label\">Figure 1.</span> Recall rises.</figcaption>",
        "<a href=\"#fig-r\">Figure 1</a>",
        "<a href=\"../next/#s2\">next</a>",
        "alt=\"\" width=\"40\">", // the source's width wins over the intrinsic size
        "alt=\"Recall\" width=\"64\" height=\"32\">",
        "<p><img src=\"../u.png\"", // a lone image without a caption stays an image
    });
}

test "diagrams: mermaid blocks are figures to draw, captioned and numbered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a,
        \\![A](a.png)
        \\
        \\: First.
        \\
        \\```mermaid {.wide}
        \\graph LR
        \\  A --> B & C
        \\```
        \\
        \\: The flow. {.boxed}
        \\
        \\{#seq}
        \\```mermaid
        \\sequenceDiagram
        \\```
        \\
        \\```python
        \\x = 1
        \\```
        \\
        \\See [@fig2].
        \\
    , .{});
    try std.testing.expect(d.has_diagrams);
    const h = (try render(a, &d, .{})).bytes;
    try expectHas(h, &.{
        "<figure class=\"diagram wide boxed\" id=\"fig2\">\n<pre class=\"mermaid\">graph LR\n  A --&gt; B &amp; C\n</pre>\n<figcaption><span class=\"label\">Figure 2.</span> The flow.</figcaption>\n</figure>",
        "<figure class=\"diagram\" id=\"seq\">\n<pre class=\"mermaid\">sequenceDiagram\n</pre>\n</figure>",
        "<pre><code class=\"language-python\">",
        "<a href=\"#fig2\">Figure 2</a>",
    });
    const plain = try doc_mod.build(a, "```js\nx\n```\n", .{});
    try std.testing.expect(!plain.has_diagrams);
}

test "extensions: containers, block overrides that wrap the default, the frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a, "---\ntitle: T\nauthor: By *me*\n---\n::: card\nHi.\n:::\n\n```\ncode\n```\n", .{});
    const Flavor = struct {
        fn card(_: ?*anyopaque, w: *Writer, i: u32) anyerror!void {
            try w.raw("<article class=\"card\">");
            try w.blocks(i);
            try w.raw("</article>\n");
        }
        fn block(_: ?*anyopaque, w: *Writer, i: u32) anyerror!bool {
            if (w.doc.nodes[i].kind != .code_block) return false;
            try w.raw("<div class=\"code\">");
            try w.defaultBlock(i);
            try w.raw("</div>\n");
            return true;
        }
    };
    const ext: Extension = .{ .containers = &.{.{ .name = "card", .render = Flavor.card }}, .block = Flavor.block };
    const h = (try render(a, &d, .{ .extensions = &.{ext}, .standalone = true })).bytes;
    try expectHas(h, &.{
        "<title>T</title>",
        "<h1 class=\"title\">T</h1>",
        "<p class=\"author\">By <em>me</em></p>",
        "<article class=\"card\">\n<p>Hi.</p>\n</article>",
        "<div class=\"code\">\n<pre><code>code\n</code></pre>\n</div>",
    });
}

test "math: rendered through the renderer, else TeX with a warning" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a, "Euler $e^{i\\pi}$.\n", .{});
    const plain = try render(a, &d, .{});
    try expectHas(plain.bytes, &.{"<span class=\"math\">e^{i\\pi}</span>"});
    try std.testing.expectEqual(@as(usize, 1), plain.warnings.len);
    const Fake = struct {
        fn run(_: *anyopaque, arena_: Allocator, items: []const core.MathItem) anyerror![]const []const u8 {
            const out = try arena_.alloc([]const u8, items.len);
            for (out) |*o| o.* = "<katex/>";
            return out;
        }
    };
    var ctx: u8 = 0;
    const rendered = try render(a, &d, .{ .math = .{ .ctx = &ctx, .renderFn = Fake.run } });
    try expectHas(rendered.bytes, &.{"Euler <katex/>."});
    try std.testing.expectEqual(@as(usize, 0), rendered.warnings.len);
}

test "html: widgets inline and split" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a,
        \\---
        \\widgets: [lib/board.js, lib/board.css]
        \\assets: [data/]
        \\---
        \\
        \\::: widget {#count .wide height=120}
        \\```js
        \\export default function (root, { data }) { root.textContent = data.label }
        \\```
        \\```css
        \\#count { color: red }
        \\```
        \\```yaml
        \\label: "a </script> b"
        \\```
        \\Counting needs JavaScript.
        \\:::
        \\
        \\::: widget {src=w/gauge.js assets="img/dot.png"}
        \\:::
        \\
        \\::: widget {name=poolW}
        \\:::
        \\
        \\```{=js}
        \\window.shared = 1;
        \\```
        \\
    , .{});
    const Files = struct {
        fn read(_: ?*anyopaque, path: []const u8) anyerror!?[]const u8 {
            const table = [_][2][]const u8{
                .{ "lib/board.js", "docma.widget(\"poolW\", function (root, data, ui) {});" },
                .{ "lib/board.css", ".pool { margin: 0 }" },
                .{ "w/gauge.js", "export default (root, ctx) => { root.append(ctx.asset('img/dot.png')) }" },
                .{ "data/a.json", "{\"x\":1}" },
                .{ "img/dot.png", "PNG" },
            };
            for (table) |t| if (std.mem.eql(u8, t[0], path)) return t[1];
            return null;
        }
        fn list(_: ?*anyopaque, dir: []const u8) anyerror![]const []const u8 {
            return if (std.mem.eql(u8, dir, "data")) &.{"data/a.json"} else &.{};
        }
    };
    const wopts: widgets.Options = .{ .files = .{ .read = Files.read }, .list = .{ .list = Files.list }, .placeholder = "<p class=\"ph\">{name}</p>" };
    const one = try render(a, &d, .{ .standalone = true, .widgets = wopts });
    try expectHas(one.bytes, &.{
        "<div class=\"widget wide\" id=\"count\" data-widget=\"count\" data-module=\"count\" style=\"min-height:120px\">",
        "<script type=\"application/json\">{\"label\":\"a \\u003c/script> b\"}</script>",
        "<div class=\"widget-fallback\">\n<p>Counting needs JavaScript.</p>",
        "data-widget=\"widget-2\" data-module=\"w/gauge.js\">",
        "<div class=\"widget\" id=\"widget-3\" data-widget=\"poolW\">\n<p class=\"ph\">poolW</p>",
        "<style>\n.pool { margin: 0 }\n#count { color: red }\n",
        "\"data/a.json\":\"data:application/json;base64,eyJ4IjoxfQ==\"",
        "\"img/dot.png\":\"data:image/png;base64,UE5H\"",
        "window.zmd = {",
        "docma.widget(\"poolW\"",
        "window.shared = 1;",
        "zmd.define(\"count\", function () {\nlet __default;\n__default = function (root, { data }) {",
        "zmd.define(\"w/gauge.js\", function () {",
        "<script>zmd.start()</script>\n</body>",
    });
    try std.testing.expect(std.mem.indexOf(u8, one.bytes, "```") == null);

    // split: the same, as files beside the page
    const Out = struct {
        var names: std.ArrayList([]const u8) = .empty;
        fn put(ctx: ?*anyopaque, path: []const u8, _: []const u8) anyerror![]const u8 {
            const al: *const Allocator = @ptrCast(@alignCast(ctx.?));
            try names.append(al.*, path);
            return std.fmt.allocPrint(al.*, "page_files/{s}", .{std.fs.path.basename(path)});
        }
    };
    Out.names = .empty;
    var split_opts = wopts;
    split_opts.out = .{ .ctx = @constCast(&a), .put = Out.put };
    const split = try render(a, &d, .{ .standalone = true, .widgets = split_opts });
    try expectHas(split.bytes, &.{
        "<link rel=\"stylesheet\" href=\"page_files/widgets.css\">",
        "\"data/a.json\":\"page_files/a.json\"",
        "<script src=\"page_files/zmd-widgets.js\"></script>",
        "<script src=\"page_files/board.js\"></script>",
        "<script src=\"page_files/count.js\"></script>",
        "<script src=\"page_files/gauge.js\"></script>",
    });
    try std.testing.expect(std.mem.indexOf(u8, split.bytes, "window.zmd") == null);

    // off (an e-reader): the fallback alone, no scripts
    var off = wopts;
    off.enabled = false;
    const plain = try render(a, &d, .{ .standalone = true, .widgets = off });
    try std.testing.expect(std.mem.indexOf(u8, plain.bytes, "<script") == null and std.mem.indexOf(u8, plain.bytes, "Counting needs JavaScript.") != null);
}

test "html: code coloured when asked, in the languages it knows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try doc_mod.build(a, "```python\nx = None  # <none>\n```\n\n```brainfuck\n+[-]\n```\n", .{});
    const h = (try render(a, &d, .{ .highlight = true })).bytes;
    try expectHas(h, &.{
        "<pre><code class=\"language-python\">x = <span class=\"hl-o\">None</span>  <span class=\"hl-c\"># &lt;none&gt;</span>\n</code></pre>",
        "<pre><code class=\"language-brainfuck\">+[-]\n</code></pre>",
    });
    const plain = (try render(a, &d, .{})).bytes;
    try std.testing.expect(std.mem.indexOf(u8, plain, "hl-") == null);
}
